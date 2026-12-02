## Filesystem sandbox: policy loading, mtime reload, `3code sandbox` driver.
##
## The policy file format, parser, and rule model live in sandwall
## (`sandwall/rules`); this module is the 3code-specific wrapper: which
## file is the policy source, when to reload it, and whether the OS
## backend actually works on this host.
##
## Each line of the policy file is an access word (`allow` writable,
## `deny` deny, `readonly` read-only) plus a target: an absolute path,
## `~/` home path, `./` project-relative path (bare `allow` = the
## project dir), or a host/IP with optional `:port`. Host rules fence
## bash network egress through the per-run wall proxy (see the
## wall-proxy section below). See sandwall's rules module for the full
## grammar.
##
## There is exactly one active policy file, never a cascade: the repo
## file `.sandbox` when it exists, else the user file
## `~/.config/3code/sandbox` when the user wrote one, else the
## built-in default in memory. 3code never creates the user file, so a
## user who never configured anything always gets the current shipped
## default, not whatever default a long-ago first run froze to disk. A
## `:sandbox allow|readonly|deny` edit materializes the repo file from
## the effective policy text, so project rules start from the user's
## baseline instead of from scratch.
##
## Every policy file path the ancestor cascade can ever load — each
## ancestor's store slot `<dir>/.3code/sandbox` and legacy
## `<dir>/.sandbox`, plus `~/.config/3code/sandbox` — is always
## read-only, no matter what the active file says and whether the slot
## holds a file yet: creating an unguarded slot would hijack the next
## reload exactly like editing the active file would (the store slot
## beats the legacy file, nearer ancestors beat farther ones). They
## ride every load as hidden guard rules (`hiddenRules`), appended
## last so no file rule can weaken them, enforced by the in-process
## checks and carried through to the box subprocess, but never shown
## in `:sandbox show`. The settings files that carry the sandbox
## switches (the user config and the session's store config files)
## ride the same way, so the sandboxed tools cannot edit the files
## that would change the sandbox on the next launch. The
## private-mode transcript directory rides as an absolute deny, so no
## policy can ever let a session read private transcripts off disk.
##
## `reloadIfChanged` re-reads the active file when its mtime changed
## since the last load; it runs before every restricted operation
## (in-process read/write/patch checks and bash launches). The bash
## subprocess additionally loads the policy file itself
## (`3code sandbox --policy`), so a launch always enforces the freshest
## file contents even between parent reloads.

import std/[os, osproc, streams, strutils, times]
when defined(posix):
  from std/posix import kill, Pid
import sandwall
import sandwall/wall as sandwallWall
import runtime
import config
import defaults
import types
import util
import dirsettings
import config
import terminal
from shell import bashMutationPath

export sandwall.AccessKind, sandwall.Rule,
       sandwall.RuleKind, sandwall.parsePolicy, sandwall.checkPath,
       sandwall.renderPolicy, sandwall.resolve,
       sandwall.Resolved

const
  PolicyFile* = ".sandbox"
    ## The repo-level policy file, directly in the project root.
  UserPolicyFile* = "sandbox"
    ## The user-level policy file, next to the user config dir.

type Policy* = seq[Rule]
  ## The effective rule set. Sandwall 0.2.4 dropped the wrapper object
  ## in favour of a bare seq[Rule]; 3code keeps the alias so the rest
  ## of the codebase reads `Policy`.

proc defaultPolicyText*(): string =
  ## The shipped default policy, held in `threecode/defaults` as one
  ## inspectable literal block per OS: temp dirs and the project dir
  ## writable, the dev caches and toolchain homes the covered builds
  ## need, VCS user config readable (git and cargo are *fatal* on an
  ## unreadable config file), network open on POSIX. `ask /` floors
  ## the rest of $HOME - token files (~/.npmrc, ~/.cargo/credentials,
  ## ~/.git-credentials) and the ~/.ssh private keys stay closed, but
  ## a blocked path offers the ask gate's one-key grant instead of a
  ## silent denial. Windows ships no
  ## VCS config rules: streamexec seeds the bash child's redirected
  ## HOME with a gitconfig copy instead, because the child runs as a
  ## separate user and git's ownership check would otherwise reject
  ## every repo.
  defaults.defaultPolicyText

proc storePolicyPath*(dir: string): string =
  ## The directory's policy slot in its settings store
  ## (`<dir>/.3code/sandbox`, or the per-directory directory under the
  ## user config root when `dirconfig = "user"`). This is where a new
  ## policy materializes; a legacy root-level `.sandbox` that already
  ## exists keeps being read and edited in place.
  dirsettings.storeFileFor(dir, UserPolicyFile)

proc repoPolicyPath*(projectDir: string): string =
  ## The repo-level policy file for `projectDir`: the store slot when
  ## one already exists, else a legacy `.sandbox`, else the store slot
  ## (the write target for a first materialization).
  let store = storePolicyPath(projectDir)
  if fileExists(store): return store
  let legacy = projectDir / PolicyFile
  if fileExists(legacy): return legacy
  store

proc systemPolicyPath*(): string =
  getConfigDir() / "3code" / UserPolicyFile

# defaultPolicyText stays off this list deliberately: the module's
# own proc is visible to importers anyway, and re-exporting the name
# makes it ambiguous against the imported defaults.defaultPolicyText
# (an ambiguity Nim only surfaced once AccessKind grew its fourth
# value).
export Policy, repoPolicyPath, systemPolicyPath,
       PolicyFile, UserPolicyFile

var
  current*: Policy
    ## The effective policy. When `active` is false, this is
    ## empty and every check allows.
  active*: bool = false
    ## False means no policy was loaded and bash runs unrestricted.
  procboxExe*: string = ""
    ## Path to the binary to exec for `sandbox restrict` (this one).
  lastMtime: Time
  hiddenRules*: seq[Rule] = @[]
    ## Implicit guard rules appended after every parse: enforced by
    ## checkPath and the box backends, hidden from renderPolicy.
    ## initSandbox seeds it with the two policy file paths as
    ## read-only.

proc activePolicyPath*(projectDir: string): string =
  ## The one policy file in effect, cascading up the parents: each
  ## directory from `projectDir` to the root contributes its store's
  ## `sandbox` (or its legacy `.sandbox`), nearest one wins. The user
  ## file under the config root is the fallback, as before. Never more
  ## than one file active at a time.
  for d in dirsettings.ancestorsNearestFirst(projectDir):
    let store = storePolicyPath(d)
    if fileExists(store): return store
    let legacy = d / PolicyFile
    if fileExists(legacy): return legacy
  systemPolicyPath()

proc activePolicyRoot*(projectDir: string): string =
  ## The directory the active policy file belongs to: policy `./`
  ## targets resolve against it. A store file at `<dir>/.3code/sandbox`
  ## belongs to `<dir>` (the store's parent), a legacy `.sandbox` to its
  ## parent, and the user config file stays anchored to the session cwd
  ## like it always was.
  let f = activePolicyPath(projectDir)
  if f == systemPolicyPath(): return projectDir
  let dir = f.parentDir
  if dir.splitFile.name == StoreDirName:
    return dir.parentDir
  if f.extractFilename == PolicyFile:
    return dir
  projectDir

proc readPolicyText*(projectDir: string): string =
  ## The active file's contents, or the built-in default when no
  ## policy file exists at all: the sandbox stays on either way.
  let f = activePolicyPath(projectDir)
  if fileExists(f): readFile(f) else: defaultPolicyText()

proc defaultPolicyFilePath*(projectDir: string): string =
  ## Path to a file holding the effective policy text for
  ## `projectDir`, creating one in the per-run temp area when no repo
  ## or user policy file exists. The bash box child only accepts a
  ## file (`3code sandbox --policy`), so the in-memory default needs
  ## this materialization; the user file is never written.
  ##
  ## The file is deliberately not named `.sandbox`: the box child
  ## resolves relative targets against the parent of a `.sandbox`-named
  ## policy file, which for a temp-dir materialization would redirect
  ## the default's `allow ./` from the project dir to the temp dir. A
  ## plain name falls through to cwd, which is the project dir.
  let f = activePolicyPath(projectDir)
  if fileExists(f): return f
  let dir = tempDir() / ("3code-default-policy-" & $getCurrentProcessId())
  createDir(dir)
  let p = dir / "policy"
  writeFile(p, defaultPolicyText())
  p

# ------------------------------------------------------------- wall proxy
#
# One wall proxy per 3code run, started lazily when the effective
# policy first shows host rules and shared by every fenced bash launch
# (the sandwall accept loop is sequential and fork-safe; per-launch
# proxies are both wasteful and wrong - see sandwall wall/proxy.nim).

var
  wallProxy: sandwallWall.WallProxy
    ## .sock == nil means not running.
  wallProxyBoundDir: string = ""
    ## The dir the running proxy's policy file lives in. On POSIX the
    ## unix listener is rebound when the bash tmp dir changes; Windows
    ## has no unix listener, only the loopback TCP port.

when defined(posix):
  var
    wallProxyDir*: string = ""
      ## Per-run temp dir holding the merged policy file + unix socket.

proc wallProxyNeeded*(pol: Policy): bool =
  ## Fencing is off until the effective policy names its first host.
  pol.resolve().hosts.len > 0

proc checkRawHost*(host: string; port: uint16): bool =
  ## The in-process half of the network fence, for tool calls that run
  ## in the parent and so never pass through the wall proxy (web_fetch).
  ## Applies the exact matcher the proxy consults per CONNECT/SOCKS5
  ## request, so both halves of a fenced session decide identically.
  ## Unfenced (no host rules / sandbox off) is the caller's business:
  ## this proc says allow and is only consulted when wallProxyNeeded.
  sandwallWall.toHostList(current.resolve().hosts).allows(host, port)

when defined(posix):

  proc proxySockPath*(): string =
    ## The proxy's AF_UNIX listener (Linux bridge target); "" on macOS,
    ## where the sandbox reaches host loopback directly.
    when defined(linux):
      if wallProxyDir.len > 0: wallProxyDir / "proxy.sock" else: ""
    else:
      ""

  proc moveWallSock*(dir: string) =
    ## Repoint the unix listener path at `dir` (the bash tmp dir, which
    ## the fenced policy leaves writable). Must run before
    ## ensureWallProxy; the proxy binds lazily there.
    wallProxyDir = dir

proc wallPolicyText*(projectDir: string): string =
  ## The effective policy text the proxy enforces: the active policy
  ## file's contents, matching loadPolicy.
  let f = activePolicyPath(projectDir)
  (if fileExists(f): readFile(f) else: "") & "\n"

proc wallProxyPolicyDir(): string =
  ## Temp dir holding the proxy's merged policy file.
  tempDir() / ("3code-wall-" & $getCurrentProcessId())

proc ensureWallProxy*(projectDir: string): bool =
  ## Start the per-run proxy when the policy needs it. On POSIX, when
  ## it is already running but bound in a different (since-deleted)
  ## bash tmp dir, restart it so the unix socket lives in the current
  ## launch's writable dir; the bridge connects there. True when
  ## fenced bash may launch.
  if not wallProxyNeeded(current): return false
  when defined(posix):
    if wallProxyDir.len == 0:
      wallProxyDir = wallProxyPolicyDir()
      createDir(wallProxyDir)
    if wallProxy.port != 0 and wallProxyBoundDir == wallProxyDir:
      return true
  else:
    if wallProxy.port != 0:
      return true
  if wallProxy.port != 0:
    sandwallWall.stopWallProxy(wallProxy)
    wallProxy.port = 0
  let dir = when defined(posix): wallProxyDir else: wallProxyPolicyDir()
  createDir(dir)
  let polFile = dir / "policy"
  writeFile(polFile, wallPolicyText(projectDir))
  # `./` targets in an ancestor's policy resolve against the ancestor,
  # the directory that owns the active policy file.
  let root = activePolicyRoot(projectDir)
  try:
    when defined(posix):
      wallProxy = sandwallWall.startWallProxy(polFile, root,
        port = 0, unixSockPath = proxySockPath())
    else:
      # port = 0 picks a free port in the WFP fence range on Windows
      wallProxy = sandwallWall.startWallProxy(polFile, root)
    wallProxyBoundDir = dir
  except CatchableError as e:
    raise newException(IOError, "wall proxy: " & e.msg)
  true

proc wallProxyPort*(): uint16 =
  ## The proxy's loopback port; 0 when not running.
  wallProxy.port

proc syncWallProxyPolicy*(projectDir: string) =
  ## Rewrite the proxy's policy file after a reload; the proxy
  ## hot-reloads on mtime. The bound dir is a per-run bash tmp dir that
  ## runStreamingBash's finally deletes; once it is gone the proxy is
  ## stale by construction and the next fenced launch rebinds it with
  ## fresh policy text anyway, so the write is skipped instead of
  ## raising out of the caller (the sandbox-ask grant retries a fenced
  ## command exactly in this window and used to die with "cannot open").
  if wallProxy.port == 0 or wallProxyBoundDir.len == 0: return
  if not dirExists(wallProxyBoundDir): return
  writeFile(wallProxyBoundDir / "policy", wallPolicyText(projectDir))

proc stopWall*() =
  ## Proxy + temp dir teardown, called from 3code's cleanup exit proc.
  if wallProxy.port != 0:
    sandwallWall.stopWallProxy(wallProxy)
    wallProxy.port = 0
    wallProxyBoundDir = ""
  when defined(posix):
    if wallProxyDir.len > 0:
      try: removeDir(wallProxyDir)
      except CatchableError: discard
      wallProxyDir = ""

proc cfgString(s: string): string =
  ## `s` as a parseCfg string literal: double quotes, backslashes
  ## doubled. The reader tokenizes a bare value as a symbol, and a
  ## symbol holds no colon and no space, so a Windows drive path came
  ## back as "C" (seen on beck).
  "\"" & s.replace("\\", "\\\\").replace("\"", "\\\"") & "\""

proc writeWallConf*(dir, port, sockPath: string): string =
    ## Write the internal `[wall]` config file (`port`, `sock`) the
    ## sandbox parent hands to its `sandbox restrict` / `wall connect`
    ## children instead of environment handoffs. Lives in the
    ## bash launch's temp dir, which the fenced child can read.
    let path = dir / "wall.conf"
    var text = "[wall]\nport = " & port & "\n"
    if sockPath.len > 0:
      text.add "sock = " & sockPath.cfgString & "\n"
    writeFile(path, text)
    path

proc wallEnv*(selfExe, port: string;
              existingGitSsh, wallConf: string): seq[(string, string)] =
    ## Environment additions for a fenced bash launch: the standard
    ## proxy vars pointing at the loopback proxy (socks5h = remote DNS)
    ## and a ProxyCommand GIT_SSH_COMMAND unless the user already set
    ## one. The 3code children on the other side (box, `wall connect`)
    ## find the proxy through `wallConf` (see writeWallConf), not the
    ## environment. Pure helper; streamexec merges the result into the
    ## child's env table.
    let hp = "http://127.0.0.1:" & port
    let sp = "socks5h://127.0.0.1:" & port
    result.add ("http_proxy", hp)
    result.add ("https_proxy", hp)
    result.add ("HTTP_PROXY", hp)
    result.add ("HTTPS_PROXY", hp)
    result.add ("ALL_PROXY", sp)
    result.add ("all_proxy", sp)
    when defined(linux):
      # The netns fence leaves the child a loopback whose only
      # occupant is the bridge: loopback targets must go through the
      # proxy like everything else (the allowlist decides), matching
      # sandwall's setProxyEnv. A loopback NO_PROXY here would just
      # make every local target die on the empty netns loopback.
      result.add ("NO_PROXY", "")
      result.add ("no_proxy", "")
    else:
      # macOS seatbelt and the Windows WFP fence permit loopback
      # directly; local servers stay reachable without a proxy hop.
      result.add ("NO_PROXY", "127.0.0.1,localhost")
      result.add ("no_proxy", "127.0.0.1,localhost")
    if existingGitSsh.len == 0:
      result.add ("GIT_SSH_COMMAND",
        "ssh -o ProxyCommand=\"" & selfExe &
        (if wallConf.len > 0: " wall --config " & wallConf else: "") &
        " connect %h %p\"")

when defined(posix):
  proc wallSshConfig*(dir, selfExe: string; proxied: bool;
                      wallConf = ""): string =
    ## The ssh config the fence hands to OpenSSH, written to
    ## `dir/wallbin/ssh_config`. Two jobs in one file:
    ##
    ## * when `proxied`, route every connection through the wall
    ##   proxy. OpenSSH ignores the proxy env vars, so the shim passes
    ##   this file with -F: `wall connect %h %p` is the same tunnel
    ##   GIT_SSH_COMMAND gives git, the proxy resolves the name, and
    ##   the allowlist decides, loopback and remote targets alike.
    ##   Without host rules the network is open and no tunnel is
    ##   needed, but the pw_dir repair below still is.
    ##
    ## * repair the defaults that break under the fence. With the
    ## user namespace mapped (box.nim repairs sandwall's stranded
    ## unmapped namespace) the fenced uid is the launching user's and
    ## pw_dir is right; when that repair degrades (a nested run from
    ## an already-unmapped namespace), the child is uid 65534 (nobody),
    ## whose passwd home is /, and ssh's pw_dir-based defaults would
    ## look under /.ssh: no config aliases, no default identities, no
    ## known_hosts. The file carries a copy of ~/.ssh/config with ~
    ## rewritten to the absolute home, plus explicit fallbacks.
    ##
    ## Not covered: scp and sftp, whose OpenSSH 9.8+ binaries exec
    ## /usr/bin/ssh by absolute path - no PATH shim or env reaches
    ## them, so inside the fence they die for lack of a route (rsync
    ## and git cover their use cases and are proxied).
    ##
    ## The user's stanzas come first (first-obtained wins per option,
    ## so their ProxyCommand/aliases beat the appended Host * block;
    ## IdentityFile accumulates). Empty when there is nothing to do
    ## (no ssh on PATH).
    if findExe("ssh").len == 0: return ""
    let shimDir = dir / "wallbin"
    createDir(shimDir)
    let cfgPath = shimDir / "ssh_config"
    let home = getHomeDir()
    var text = ""
    let userCfg = home & ".ssh/config"
    if fileExists(userCfg):
      try:
        # copy with ~ rewritten to the absolute home, minus the
        # multiplexing options: a ControlMaster listener needs a
        # writable ControlPath, the fence's ~/.ssh is at best
        # readonly, and OpenSSH 10 treats the bind failure as fatal
        for line in readFile(userCfg).splitLines():
          let t = line.strip().toLowerAscii
          if t.startsWith("controlmaster") or t.startsWith("controlpath") or
              t.startsWith("controlpersist"):
            continue
          text.add(line.replace("~/", home) & "\n")
      except CatchableError: discard  # unreadable: defaults only
    text.add "\n# 3code wall proxy (sandbox fence)\nHost *\n"
    # when the id mapping degrades, the fenced uid is 65534 and ssh
    # would log in as nobody@...; the launching user's name is the
    # right default (a User in the user's own stanzas, or user@host /
    # -l, still wins: first match)
    let loginName = getEnv("LOGNAME", getEnv("USER", ""))
    if loginName.len > 0:
      text.add "  User " & loginName & "\n"
    # multiplexing needs a writable ControlPath; the fence's ~/.ssh is
    # at best readonly
    text.add "  ControlMaster no\n  ControlPath none\n"
    if "userknownhostsfile" notin text.toLowerAscii:
      text.add "  UserKnownHostsFile " & home & ".ssh/known_hosts\n"
    for id in ["id_ed25519", "id_ecdsa", "id_rsa",
               "id_ecdsa_sk", "id_ed25519_sk"]:
      text.add "  IdentityFile " & home & ".ssh/" & id & "\n"
    if proxied:
      text.add "  ProxyCommand " & selfExe &
        (if wallConf.len > 0: " wall --config " & wallConf else: "") &
        " connect %h %p\n"
    writeFile(cfgPath, text)
    cfgPath

  proc installSshShim*(dir, selfExe: string; proxied: bool;
                       wallConf = ""): string =
    ## Write an `ssh` wrapper into `dir/wallbin`, first on the fenced
    ## child's PATH, for clients that find ssh through PATH (plain
    ## ssh, rsync, everything scripting `ssh ...`). It execs the real
    ## ssh with -F pointing at the wall config (see wallSshConfig),
    ## which also repairs the pw_dir defaults that break under the
    ## fence. Returns the shim dir, or "" when there is no ssh on PATH
    ## to wrap.
    let ssh = findExe("ssh")
    let cfg = wallSshConfig(dir, selfExe, proxied, wallConf)
    if ssh.len == 0 or cfg.len == 0: return ""
    let shimDir = dir / "wallbin"
    let shim = shimDir / "ssh"
    writeFile(shim, "#!/bin/sh\nexec " & ssh.quoteShell & " -F " &
      cfg.quoteShell & " \"$@\"\n")
    setFilePermissions(shim,
      {fpUserRead, fpUserWrite, fpUserExec,
       fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
    shimDir

  proc sweepStaleWallDirs*() =
    ## Best-effort removal of proxy dirs from dead 3code processes,
    ## mirroring cleanupStaleBinaries. Runs at startup.
    let tmp = tempDir()
    for kind, path in walkDir(tmp):
      if kind != pcDir: continue
      let name = path.lastPathPart
      if not name.startsWith("3code-wall-"): continue
      let pid = try: parseInt(name["3code-wall-".len .. ^1])
                except ValueError: continue
      if pid == getCurrentProcessId(): continue
      # A live pid means a live owner; check via kill(pid, 0).
      when defined(posix):
        if posix.kill(pid.Pid, 0) == 0: continue
      try: removeDir(path)
      except CatchableError: discard

proc findProcbox*(): string =
  ## The sandwall CLI is built into 3code as the `box` subcommand, so the
  ## "sandbox binary" the bash tool re-execs is just this process. Return
  ## its own path; empty only if it can't be resolved (shouldn't happen).
  try:
    result = getAppFilename()
  except CatchableError:
    result = ""

const ProbeTimeoutMs = 2000
  ## Cap on the POSIX restrict probe. A hang is unknown, not "backend
  ## broken": callers treat false as permission to clear procboxExe and
  ## run every bash command unconfined.

proc backendWorks*(exe: string): bool =
  ## Whether the OS-native sandbox backend can restrict on this host.
  ## Callers clear `procboxExe` when this returns false so the bash tool
  ## falls back to the unconfined setsid path rather than failing every
  ## bash command.
  ##
  ## Windows: a setup check, not a restrict exec. `CreateProcessWithLogonW`
  ## of this same 3code.exe as the sandwall user is what first-launch
  ## Defender/SmartScreen can block for minutes; `backendSupported` is
  ## the user+creds test and does not spawn. Missing setup is false.
  ##
  ## POSIX: re-execs this binary as `sandbox restrict <tmpdir> -- true`.
  ## Success means the kernel applied the domain. A real nonzero exit
  ## (no Landlock, seccomp-blocked syscall) is false. A hang past
  ## ProbeTimeoutMs is unknown-success (true) so a stuck probe does not
  ## silently disable confinement.
  if exe.len == 0: return false
  when defined(windows):
    result = backendSupported()
  else:
    let tmp = tempDir() / ("3code-probe-" & $getCurrentProcessId())
    try:
      if not dirExists(tmp): createDir(tmp)
      # poStdErrToStdOut + a drain of the pipe so a failing backend's
      # OSError traceback never leaks into the parent's output (tests
      # assert no "unhandled exception" appears). Redirects stay off
      # the argv: they would reach the probe child as arguments.
      var p = startProcess(exe,
        args = ["sandbox", "restrict", tmp, "--", "true"],
        options = {poStdErrToStdOut})
      let deadline = epochTime() + ProbeTimeoutMs / 1000
      var code = -1
      while epochTime() < deadline:
        code = p.peekExitCode
        if code != -1: break
        sleep(20)
      if code == -1:
        try: p.kill() except CatchableError: discard
        try: discard p.waitForExit() except CatchableError: discard
        result = true
      else:
        result = code == 0
      try:
        discard p.outputStream.readAll()
      except CatchableError:
        discard
      p.close()
      try: removeDir(tmp) except CatchableError: discard
    except CatchableError:
      result = false

when defined(windows):
  type NetFenceState* = enum
    ## The Windows net-fence half of the sandbox: the persistent WFP
    ## filters `3code setup` installs and `3code unsetup` removes.
    nfsUnknown
      ## Not resolved yet; never returned (netFenceState resolves).
    nfsMissing
    nfsInstalled

  var netFence: NetFenceState = nfsUnknown

  proc netFenceState*(): NetFenceState =
    ## Whether the WFP net fence is enforcing, resolved once per process.
    ## `3code unsetup` deliberately leaves the sandwall user and
    ## credentials in place (so re-setup keeps the account), which means
    ## `backendSupported` cannot see it go: this check can. Enumerating
    ## the filter engine answers in milliseconds but needs an elevated
    ## token; a standard user falls back to the behavioral probe (this
    ## binary spawned as the sandwall user, one connect attempt), which
    ## a working fence blocks synchronously, so only a missing fence
    ## ever waits out the connect timeout. The probe waits out sandwall's
    ## own default cap (5 s, once per process, only when the engine enum
    ## is denied): the old environment override for a tighter cap is
    ## gone with the rest of the environment knobs.
    if netFence != nfsUnknown: return netFence
    block resolve:
      try:
        let st = sandwallWall.fenceStatus()
        if st.hint.len == 0:
          netFence = if st.installed: nfsInstalled else: nfsMissing
          break resolve
      except CatchableError:
        discard
      netFence =
        if sandwallWall.verifyFenceBehavioral(): nfsInstalled else: nfsMissing
    netFence

proc mtimeOf(path: string): Time =
  try: getLastModificationTime(path)
  except OSError: fromUnix(0)

proc authorityGuardPaths*(projectDir: string): seq[string] =
  ## The files whose sandbox switches are authoritative for this
  ## session: the user config, and the store `config` of every
  ## directory in the cascade — an explicit `:sandbox off` stored in a
  ## directory is honored wherever the store lives. Paths are guarded
  ## even when they do not exist yet, like the policy slots.
  result = @[configPath()]
  for d in dirsettings.ancestorsNearestFirst(projectDir):
    result.add dirsettings.storeFileFor(d, dirsettings.StoreConfigFile)

proc guardRules*(projectDir: string): seq[Rule] =
  ## Hidden read-only rules covering every policy file path the
  ## ancestor cascade can ever load — each ancestor's store slot
  ## `<dir>/.3code/sandbox` and legacy `<dir>/.sandbox`, guarded before
  ## the slot exists because creating one hijacks the next reload —
  ## plus the user file, so neither the in-process tools nor the
  ## sandboxed command can change the policy out from under 3code, no
  ## matter what the file says. `repoPolicyPath` and
  ## `activePolicyPath` results are all members of this candidate set,
  ## so they need no separate entries. Appended last after every load;
  ## paths that collapse guard once.
  ##
  ## The settings files that carry the sandbox switches ride along as
  ## read-only guards: the user config, and every store `config` file
  ## this session's cascade consults. The same files whose switches
  ## decide the sandbox must not be editable by the sandboxed tools
  ## themselves. Only the cascade's config files are covered, not a
  ## whole store tree: goal files and policy files keep their own
  ## slots.
  ##
  ## The private-mode transcript directory rides as a hidden deny for
  ## the same reason it is separate from `sessions/`: any ordinary
  ## (non-private) session that could read it would hand private
  ## conversations to exactly the providers private mode fences them
  ## from. Stronger than the default `ask /` floor: no policy file can
  ## re-allow it, so `allow ~/` or a rubber-stamped ask never opens it.
  ## Only `[settings] sandbox = off` (guard rules never load) lifts it.
  var guarded: seq[string]
  var candidates: seq[string]
  # Every slot the active-policy cascade consults, existent or not:
  # creating an unguarded slot is the same hijack as editing the
  # active file (nearest ancestor wins, store slot beats legacy), so
  # they all ride as guards before they ever hold a file.
  for d in dirsettings.ancestorsNearestFirst(projectDir):
    candidates.add storePolicyPath(d)
    candidates.add d / PolicyFile
  candidates.add systemPolicyPath()
  # The security-switch authority itself: never editable by the model.
  candidates.add configPath()
  for d in dirsettings.ancestorsNearestFirst(projectDir):
    candidates.add dirsettings.storeFileFor(d, dirsettings.StoreConfigFile)
  for path in candidates:
    let p = path.normalizedPath
    if p.len > 0 and p notin guarded:
      guarded.add p
      result.add Rule(access: akReadOnly, kind: rkPath, hidden: true,
                      path: path)
  result.add Rule(access: akDeny, kind: rkPath, hidden: true,
                  path: privateSessionDir())

proc loadPolicy*(projectDir: string): Policy =
  ## Load the active policy file and remember its mtime for
  ## reloadIfChanged. Guard rules (`hiddenRules`) are appended last so
  ## no rule in the file can weaken them.
  lastMtime = mtimeOf(activePolicyPath(projectDir))
  result = sandwall.parsePolicy(readPolicyText(projectDir),
                               activePolicyRoot(projectDir))
  result.add hiddenRules

proc reloadIfChanged*(projectDir: string): bool =
  ## Re-load the policy when the active file changed on disk since the
  ## last load. Returns true when a reload happened. Called before
  ## every restricted operation so a mid-session policy edit takes
  ## effect on the next tool call.
  if not active: return false
  let now = mtimeOf(activePolicyPath(projectDir))
  if now == lastMtime: return false
  current = loadPolicy(projectDir)
  when defined(posix):
    syncWallProxyPolicy(projectDir)
  true

proc arm*(projectDir: string) =
  ## Arm enforcement for the running session: seed the guard rules,
  ## load the active policy, resolve the bash fence backend. Session
  ## init calls this when the setting is on and `:sandbox on` calls it
  ## mid-session; the steps and the failure semantics are identical (a
  ## backend that cannot restrict clears `procboxExe` so the bash tool
  ## degrades to the unconfined setsid path, while the in-process
  ## checks stay in force via `active`).
  hiddenRules = guardRules(projectDir)
  current = loadPolicy(projectDir)
  active = true
  procboxExe = findProcbox()
  if not backendWorks(procboxExe):
    procboxExe = ""

proc disarm*() =
  ## Lift enforcement for the running session (`:sandbox off`): the
  ## in-process checks pass through, no further bash launch is fenced,
  ## and the wall proxy shuts down. `current` drops so no rules linger
  ## in memory; a later `arm` reloads from the file.
  active = false
  current = @[]
  stopWall()

proc policyHint*(): string =
  ## Where the agent can inspect the rules that bound it. Appended to
  ## sandbox denial messages so a blocked tool call points at the
  ## unrendered policy instead of dumping a (possibly long) rule list
  ## into the conversation.
  "policy: " & activePolicyPath(getCurrentDir())

proc sandboxPathInCwd*(): string =
  ## The repo-level policy file for the current working directory.
  repoPolicyPath(getCurrentDir())

proc resolveRawPath*(p: string): string =
  ## Canonical form of `p`: ~-expanded, absolute, and resolved
  ## left-to-right with symlinks expanded BEFORE collapsing `..`
  ## (matching OS kernel lookup semantics). Collapsing `..` lexically
  ## before symlink resolution would let `<proj>/link/../passwd` (where
  ## `link -> /etc/ssl`) look like `<proj>/passwd` to the gate while
  ## OS `open()` follows `link` first and escapes the policy. Write
  ## targets may not exist yet, so once a component does not exist on
  ## disk the remaining tail is appended lexically. Empty for empty input.
  if p.len == 0: return ""
  var q = p
  if q.startsWith("~"): q = expandTilde(q)
  var abs = try: absolutePath(q) except CatchableError: q
  when defined(windows):
    abs = abs.replace('/', '\\')
    var root = ""
    var rest = abs
    if rest.len >= 2 and rest[1] == ':':
      # Drive-letter root (e.g. C:\ or C:)
      if rest.len >= 3 and rest[2] == '\\':
        root = rest[0 .. 2]
        rest = rest[3 .. ^1]
      else:
        return abs.normalizedPath
    elif rest.startsWith("\\\\"):
      # UNC root \\server\share\
      let s1 = rest.find('\\', 2)
      if s1 > 2:
        let s2 = rest.find('\\', s1 + 1)
        if s2 > s1:
          root = rest[0 .. s2]
          rest = rest[s2 + 1 .. ^1]
        else:
          return abs.normalizedPath
      else:
        return abs.normalizedPath
    var stack: seq[string] = @[]
    var pending: seq[string] = @[]
    let initParts = rest.split('\\')
    for i in countdown(initParts.len - 1, 0):
      if initParts[i].len > 0: pending.add initParts[i]
    var linkDepth = 0
    const MaxSymlinkDepth = 40
    while pending.len > 0:
      let seg = pending.pop()
      if seg.len == 0 or seg == ".": continue
      if seg == "..":
        if stack.len > 0: discard stack.pop()
        continue
      let cur = if stack.len == 0: root & seg else: root & stack.join("\\") & "\\" & seg
      if linkDepth < MaxSymlinkDepth and symlinkExists(cur):
        let target =
          try: expandSymlink(cur).replace('/', '\\')
          except CatchableError:
            try: expandFilename(cur).replace('/', '\\')
            except CatchableError: ""
        if target.len > 0:
          inc linkDepth
          var tRest = target
          if tRest.len >= 3 and tRest[1] == ':' and tRest[2] == '\\':
            root = tRest[0 .. 2]
            stack.setLen(0)
            tRest = tRest[3 .. ^1]
          elif tRest.startsWith("\\\\"):
            let s1 = tRest.find('\\', 2)
            let s2 = if s1 > 2: tRest.find('\\', s1 + 1) else: -1
            if s2 > s1:
              root = tRest[0 .. s2]
              stack.setLen(0)
              tRest = tRest[s2 + 1 .. ^1]
          let tParts = tRest.split('\\')
          for i in countdown(tParts.len - 1, 0):
            if tParts[i].len > 0: pending.add tParts[i]
          continue
      stack.add seg
    if stack.len == 0: return root
    return root & stack.join("\\")
  else:
    if not abs.startsWith("/"):
      return abs.normalizedPath
    var stack: seq[string] = @[]
    var pending: seq[string] = @[]
    let initParts = abs.split('/')
    for i in countdown(initParts.len - 1, 0):
      if initParts[i].len > 0: pending.add initParts[i]
    var linkDepth = 0
    const MaxSymlinkDepth = 40
    while pending.len > 0:
      let seg = pending.pop()
      if seg.len == 0 or seg == ".": continue
      if seg == "..":
        if stack.len > 0: discard stack.pop()
        continue
      let cur = "/" & (if stack.len == 0: seg else: stack.join("/") & "/" & seg)
      if linkDepth < MaxSymlinkDepth and symlinkExists(cur):
        let target =
          try: expandSymlink(cur)
          except CatchableError: ""
        if target.len > 0:
          inc linkDepth
          if target.startsWith("/"):
            stack.setLen(0)
          let tParts = target.split('/')
          for i in countdown(tParts.len - 1, 0):
            if tParts[i].len > 0: pending.add tParts[i]
          continue
      stack.add seg
    if stack.len == 0: return "/"
    return "/" & stack.join("/")


proc contractPolicyPath*(resolved: string): string =
  ## The user-facing form of an absolute cleaned path in sandbox
  ## messages: under the cwd as the portable relative form (`foo`,
  ## `./x`), under home as `~/...`, else absolute. Display only.
  sandwall.contractPath(resolved, getCurrentDir())

proc canonicalRules*(rules: Policy): Policy =
  ## The policy with every path rule root run through resolveRawPath,
  ## matching what the OS backends enforce: they canonicalize rule
  ## paths (sandwall paths.normalize, symlink-resolving) before handing
  ## them to Landlock/Seatbelt, so `allow ./` covers the project also
  ## when its path reaches through a symlink (macOS /var -> /private/var
  ## makes getTempDir and every fixture under it such a case). Rules
  ## stay literal in `current` so :sandbox rendering shows the paths the
  ## user wrote; only the comparison in checkRawPath sees canonical form.
  result = rules
  for i in 0 ..< result.len:
    if result[i].kind == rkPath:
      result[i].path = resolveRawPath(result[i].path)

proc policySlotShaped*(path: string): bool =
  ## Whether `path` names a sandbox policy slot under any prefix: the
  ## legacy root-level `.sandbox`, or a `sandbox` file inside a `.3code`
  ## or `3code` directory (the repo store, an ancestor's store, or the
  ## user config root). The hidden guards deny exactly these files, so
  ## the write denial says so instead of a generic read-only: no rule
  ## and no ask grant can ever open them, only the user can.
  let name = path.extractFilename
  if name == PolicyFile: return true
  if name != UserPolicyFile: return false
  let holder = path.parentDir.extractFilename
  holder == ".3code" or holder == "3code"

proc checkRawPath*(path: string; needsWrite: bool): tuple[allowed: bool, reason: string] =
  ## Check a raw (possibly relative) path against the current policy,
  ## reloading the policy first when the file changed. This is the
  ## in-process gate for the read/write/patch tools; it applies the same
  ## ordered last-match-wins walk as sandwall `checkPath`, which the box
  ## subprocess enforces at the kernel level for bash. Both the query
  ## and the rule roots are canonicalized first so a symlinked project
  ## dir matches its own rules. `needsWrite = false` allows read-only and
  ## writable; `true` requires writable.
  if not active or not sandboxEnabled: return (true, "")
  discard reloadIfChanged(getCurrentDir())
  let resolved = resolveRawPath(path)
  if resolved.len == 0: return (true, "")
  let access = canonicalRules(current).checkPath(resolved)
  let shown = contractPolicyPath(resolved)
  case access
  of akWritable: (true, "")
  of akReadOnly:
    if not needsWrite: (true, "")
    else:
      var policySlot = false
      for r in canonicalRules(current):
        if r.hidden and r.kind == rkPath and policySlotShaped(r.path) and
            isPathUnder(resolved, r.path):
          policySlot = true
          break
      if policySlot:
        (false, util.SandboxChangeIcon & " " & shown & " is a policy file (sandbox rules " &
          "can only be changed by the user, :sandbox edit)")
      else:
        (false, util.SandboxChangeIcon & " " & shown & " is read-only (" & policyHint() & ")")
  of akDeny, akAsk:
    # akAsk denies identically here; only the bash tool's ask flow
    # redeems it (see the ask-gate section below).
    (false, util.SandboxChangeIcon & " " & shown & " is denied by the policy (" & policyHint() & ")")

proc ensureRepoPolicy*(dir: string): bool =
  ## Materialize `dir/.sandbox` from the effective policy text (the
  ## user file when one exists, else the built-in default). Runs
  ## before the first `:sandbox allow|readonly|deny` edit so project
  ## rules start from the user's baseline, not from scratch.
  let path = repoPolicyPath(dir)
  if fileExists(path): return true
  try:
    createDir(path.parentDir)
    writeFile(path, readPolicyText(dir))
  except CatchableError:
    return false
  fileExists(path)

proc renderSandbox*(p: Policy): string =
  renderPolicy(p, getCurrentDir())

proc targetKey(target: string; projectDir: string): string =
  ## The identity a rule line is matched on, mirroring sandwall's
  ## replaceAccess: paths compare on their normalized absolute form
  ## (so `./foo` and `<proj>/foo` are the same rule), hosts on the
  ## (host, port) pair.
  if classifyTarget(target) == rkPath:
    "\x01" & normalizePolicyPath(target, projectDir)
  else:
    try:
      let (h, p) = parseHost(target)
      "\x00" & h & ":" & $p
    except ValueError:
      "\x00\x01" & target  # unparseable: can never match a rule line

proc upsertRule(text, target, verb: string; projectDir: string): string =
  ## `text` with `verb target` in place of the first existing rule for
  ## `target` (later duplicates for it drop), or appended at the end
  ## when none exists. Sandwall's replaceAccess strips the old line and
  ## appends the new one, moving the rule behind every later rule; the
  ## policy is ordered last-match-wins, so flipping `deny /` to `ask /`
  ## that way would swallow the `allow /tmp` written after it. Keeping
  ## the line's position keeps what the user wrote meaningful.
  let key = targetKey(target, projectDir)
  var lines = text.splitLines
  # splitLines yields a phantom empty tail for newline-terminated text;
  # drop it or it would round-trip into a growing stack of blank lines.
  if lines.len > 0 and lines[^1].len == 0: lines.setLen(lines.len - 1)
  result = ""
  var replaced = false
  for raw in lines:
    let line = raw.strip(leading = true, trailing = false)
    var isMatch = false
    if line.len > 0 and line[0] != '#':
      let first = line.split(Whitespace, 1)[0]
      if first in ["allow", "deny", "readonly", "ask"]:
        let rest = line[first.len .. ^1].strip(leading = true, trailing = false)
        if targetKey(rest, projectDir) == key:
          isMatch = true
          if not replaced:
            result.add verb & (if target.len > 0: " " & target else: "") & "\n"
            replaced = true
    if not isMatch:
      result.add raw & "\n"
  if not replaced:
    result.add verb & (if target.len > 0: " " & target else: "") & "\n"

proc policyLinesOf(f: string): seq[string] =
  ## The policy file's lines, trailing blank dropped: every writer
  ## terminates with a newline, so splitLines yields a phantom empty
  ## tail that would round-trip into the diff as a removed blank.
  result =
    try:
      if fileExists(f): readFile(f).splitLines() else: @[]
    except CatchableError:
      @[]
  while result.len > 0 and result[^1].strip.len == 0:
    result.setLen(result.len - 1)

var lastRuleDiff*: tuple[removed, added: seq[string]] = (@[], @[])
  ## The most recent policy edit, as diff rows for the scrollback item
  ## (`-ask ./vault` / `+allow ./vault`). Only meaningful after a rule
  ## write returned true; an in-place flip carries one removed and one
  ## added row, an append only the added row.

proc noteRuleChange(before, after: seq[string]) =
  ## Minimal single-edit diff between two policy snapshots: a common
  ## prefix and suffix walk leaves the changed span. Every policy write
  ## is one line replaced or appended, so the span is exactly that edit.
  var lo = 0
  while lo < before.len and lo < after.len and before[lo] == after[lo]:
    inc lo
  var hiB = before.len
  var hiA = after.len
  while hiB > lo and hiA > lo and before[hiB - 1] == after[hiA - 1]:
    dec hiB
    dec hiA
  lastRuleDiff = (before[lo ..< hiB], after[lo ..< hiA])

proc appendRule*(sandboxFile, argPath: string; access: AccessKind): bool =
  ## Set a rule in the repo policy file, materializing it from the user
  ## file first when absent. Used by `:sandbox allow|readonly|deny|ask`.
  ## A rule for the same target keeps its line's position (upsertRule);
  ## a new target appends at the end. Either way, reload so the change
  ## is live for the next check. The edit's diff lands in `lastRuleDiff`
  ## for the scrollback item.
  if not fileExists(sandboxFile):
    # Materialize against the cwd's slot, not `sandboxFile.parentDir`:
    # the file may be `<dir>/.3code/sandbox`, whose parent is the store
    # directory, not the project.
    if not ensureRepoPolicy(getCurrentDir()): return false
  # Snapshot AFTER materialization: a first-ever edit materializes the
  # whole baseline from the user file, and only the appended rule is
  # this edit's diff.
  let before = policyLinesOf(sandboxFile)
  let word =
    case access
    of akDeny: "deny"
    of akReadOnly: "readonly"
    of akWritable: "allow"
    of akAsk: "ask"
  var t = argPath
  if t.len > 0 and classifyTarget(t) == rkPath:
    t = contractPath(normalizePolicyPath(t, getCurrentDir()), getCurrentDir())
  try:
    let text = if fileExists(sandboxFile): readFile(sandboxFile) else: ""
    writeFile(sandboxFile, upsertRule(text, t, word, getCurrentDir()))
  except CatchableError:
    return false
  noteRuleChange(before, policyLinesOf(sandboxFile))
  current = loadPolicy(getCurrentDir())
  true

proc removeRule*(sandboxFile, argPath: string): bool =
  ## Drop every rule line whose target matches `argPath` exactly (same
  ## identity `upsertRule` matches on: paths compare normalized, hosts
  ## on host:port), regardless of its verb - the rule is gone, not
  ## flipped to anything. Used by `:sandbox clear`. Reloads so the
  ## removal is live for the next check; the diff lands in
  ## `lastRuleDiff`. False when the file has no matching rule.
  if not fileExists(sandboxFile): return false
  let key = targetKey(argPath, getCurrentDir())
  var kept: seq[string]
  var removed: seq[string]
  for line in policyLinesOf(sandboxFile):
    let stripped = line.strip
    if stripped.len == 0 or stripped[0] == '#':
      kept.add line
      continue
    let sp = stripped.find(Whitespace)
    let target = if sp < 0: "" else: stripped[sp+1 .. ^1].strip
    if target.len > 0 and targetKey(target, getCurrentDir()) == key:
      removed.add line
    else:
      kept.add line
  if removed.len == 0: return false
  try:
    writeFile(sandboxFile, kept.join("\n") & "\n")
  except CatchableError:
    return false
  noteRuleChange(removed, @[])
  current = loadPolicy(getCurrentDir())
  true

# ------------------------------------------------------------- ask gate
#
# An `ask` rule denies like `deny`, but a denied bash command whose
# target falls under one can be redeemed: the user approves once, the
# path (or its whole directory) is appended to the active policy file
# as `allow`, and the command is retried. These helpers decide whether
# a path is ask-covered, find the denied path in a failed command, and
# persist the grant. The prompt itself lives in the turn loop
# (runBashWithViewport), which owns the tool viewport the question
# renders into.

proc askCoveredPath*(rawPath: string): bool =
  ## Whether `rawPath`'s effective access is `ask` (not a plain deny):
  ## the ask flow must only fire for paths the policy explicitly marked
  ## ask, never for hard denies or the deny-by-default fallthrough.
  if not active or not sandboxEnabled: return false
  let resolved = resolveRawPath(rawPath)
  if resolved.len == 0: return false
  canonicalRules(current).checkPath(resolved) == akAsk

proc askRuleRoot*(rawPath: string): string =
  ## The ask rule root that denies `rawPath`: the last `ask` path rule
  ## covering the canonical path (last-match-wins, like checkPath).
  ## This is also the (f) folder offer's target when the rule names a
  ## directory: on Linux an ask DIRECTORY under an allowed root is
  ## enforced with a mount mask over the whole subtree, and no subpath
  ## allow can pierce a mask, so a grant on the root itself is the
  ## narrowest one that lifts the fence. Empty when nothing covers the
  ## path.
  let resolved = resolveRawPath(rawPath)
  if resolved.len == 0: return ""
  for r in canonicalRules(current):
    if r.kind == rkPath and r.access == akAsk and isPathUnder(resolved, r.path):
      result = r.path

proc askPathDisplay*(rawPath: string): string =
  ## The user-facing form of an ask candidate: canonical, then
  ## contracted (`./x`, `~/y`).
  contractPolicyPath(resolveRawPath(rawPath))

proc askCanonical*(rawPath: string): string =
  ## The canonical absolute form of an ask candidate. Grants must pass
  ## THIS to appendRule: a raw relative token like `dir/file.txt` does
  ## not classify as a path target (leading `d`) and would be appended
  ## as a bogus host rule.
  resolveRawPath(rawPath)

var
  lastAskDisplay: string
  lastAskTarget: string
  ## `@d`, the last path an ask requested: the display form names it in
  ## the `:a`/`:d` expansion, the canonical form is what a grant writes.
  ## Set when the ask card renders; it survives the ask (a timed-out
  ## deny can be redeemed at the idle prompt later).
  lastGrantDisplay: string
  ## The display path the last ask grant actually wrote (a widened
  ## grant names the ask root, not the answer's literal target).

proc noteAskRequested*(rawPath: string) =
  lastAskDisplay = askPathDisplay(rawPath)
  lastAskTarget = askCanonical(rawPath)

proc lastAskDisplayPath*(): string = lastAskDisplay

proc lastAskTargetPath*(): string = lastAskTarget

proc lastGrantDisplayPath*(): string = lastGrantDisplay

proc dirComponent*(p: string): string =
  ## `:allow-dir`'s grant path: an existing directory stays itself,
  ## anything else (a file, a not-yet-existing path) yields its parent,
  ## `.` for a bare filename. Canonicaled forms from askCanonical keep
  ## working here since they are absolute.
  if dirExists(p): return p
  let d = parentDir(p)
  if d.len == 0: "." else: d


proc pathLike(s: string): bool =
  ## Loose predicate for tokens scraped from an error line. Over-matching
  ## is harmless: candidates are then verified against the policy, and
  ## only ask-covered ones survive.
  ## The bare `.` and `..` spellings count: `ls` in a fenced cwd fails
  ## with "cannot open directory '.': Permission denied", and under the
  ## `ask /` default floor the cwd itself is the ask-covered target.
  (s.len > 1 and (s[0] == '/' or s[0] == '~' or s[0] == '.' or
    '/' in s)) or s == "." or s == ".."

proc denialShaped*(s: string): bool =
  ## Whether `s` contains a line shaped like a sandbox denial. The
  ## fenced child prints three shapes across the backends: POSIX
  ## EACCES/EPERM ("Permission denied", "Operation not permitted") and
  ## the Windows ACL denial ("Access is denied", cmd.exe and native
  ## tools; the msys bash maps the same error to "Permission denied").
  ## Used by the bash ask gate, the ask-path scraper, and the deny-hint
  ## appenders so they all agree on what a denial looks like.
  "Permission denied" in s or "Operation not permitted" in s or
    "Access is denied" in s

const denialPhrases =
  ["Permission denied", "Operation not permitted", "Access is denied"]

proc pathBeforePhrase(line, phrase: string): string =
  ## The denied path an error line names, extracted by anchoring on the
  ## denial phrase and taking what sits directly before it, quote-aware
  ## (`prog: cannot touch '/a b/x': Permission denied`). Anchoring is
  ## what keeps reporter prefixes out: a bash wrapper line like
  ## `cmd.sh: line 4: /x: Permission denied` also contains earlier
  ## path-shaped tokens (the wrapper's own path) that a whole-line scan
  ## would rank first even though they are not what was denied.
  let idx = line.find(phrase)
  if idx <= 0: return ""
  var s = strip(line[0 ..< idx])
  while s.len > 0 and s[^1] in {':', ' ', '\t'}:
    s.setLen(s.len - 1)
  if s.len > 0 and s[^1] in {'\'', '"'}:
    # Cut between the matching quotes; the path may contain spaces.
    let open = s.find(s[^1])
    if open < s.len - 1:
      return s[open + 1 ..< s.len - 1]
    return ""
  for tok in s.split(Whitespace):
    if tok.len > 0: result = tok

proc deniedAskPath*(cmd, rawOut: string): string =
  ## The path whose sandbox denial failed a bash command, when that path
  ## is ask-covered. The parsed mutation target (shell.bashMutationPath)
  ## wins: it is static and quote-aware. Otherwise error lines are
  ## scraped for path-shaped tokens (`touch: cannot touch '/x':
  ## Permission denied`, `tee: /x: Permission denied`, `sh: 1: cannot
  ## create /x: Permission denied`, plus the Windows `Access is denied`
  ## shape). "" when nothing ask-covered turns
  ## up, which includes every hard-deny denial.
  let mut = bashMutationPath(cmd)
  if mut.len > 0 and askCoveredPath(mut): return mut
  # Phrase-anchored extraction first: the token before the denial
  # phrase is the denied path, not some earlier path-shaped token in
  # the same line (the bash `cmd.sh: line 4:` prefix names the wrapper
  # script, which an `ask /` floor happily classifies as ask-covered
  # and would shadow the real target).
  for line in rawOut.splitLines():
    if not denialShaped(line): continue
    for phrase in denialPhrases:
      let t = pathBeforePhrase(line, phrase)
      if t.len > 0 and pathLike(t) and askCoveredPath(t): return t
  # Fallback: whole-line token scan for shapes the anchor misses
  # (path after the phrase, multi-line reports).
  for line in rawOut.splitLines():
    if not denialShaped(line): continue
    for tok in line.split(Whitespace):
      var t = tok
      if t.len > 1 and t[0] in {'\'', '"'}:
        # Cut at the matching close quote so trailing punctuation
        # (`'.':`) cannot eat it and leave an empty token.
        let close = t.find(t[0], 1)
        if close > 1:
          t = t[1 ..< close]
        else:
          t = t[1 .. ^1]
          while t.len > 0 and t[^1] in {':', ',', '.', '\'', '"'}:
            t.setLen(t.len - 1)
      else:
        if t.len > 0 and t[0] in {'\'', '"'}: t = t[1 .. ^1]
        while t.len > 0 and t[^1] in {':', ',', '.', '\'', '"'}:
          t.setLen(t.len - 1)
      if not pathLike(t): continue
      if askCoveredPath(t): return t
  ""

proc grantAskAccess*(target: string; access: AccessKind): bool =
  ## Persist `<verb> <target>` into the active policy file and reload, so
  ## the grant outlives the session and the retried bash child (which
  ## re-reads the file at launch) enforces it. When the ask rule that
  ## caused the denial names the granted target exactly, that rule
  ## flips to the new access in its own line position - rewriting what
  ## the user wrote, not re-stacking it. Any other covering rule keeps
  ## its meaning, so the new rule appends at the end, where
  ## last-match-wins puts it above the ask rule that denied the path.
  ## With no policy file anywhere the active rules are the built-in
  ## default text (readPolicyText), whose `ask /` floor is exactly what
  ## fires the gate - so the grant first materializes the repo file
  ## from that effective text, giving the rule a home the cascade
  ## reads. False means "no write, treat as denied".
  var f = activePolicyPath(getCurrentDir())
  if not fileExists(f):
    if not ensureRepoPolicy(getCurrentDir()): return false
    f = repoPolicyPath(getCurrentDir())
  let resolved = resolveRawPath(target)
  let root = if resolved.len > 0: askRuleRoot(resolved) else: ""
  let exact = resolved.len > 0 and root == resolved
  # An allow under a directory ask rule must land on the root itself:
  # on Linux the ask DIRECTORY is enforced with a mount mask over the
  # whole subtree and no subpath allow pierces it, so the narrowed
  # grant persists but the retry is denied anyway - permission chosen,
  # write still denied. The root is the narrowest grant that lifts the
  # fence, so an allow whose target sits strictly inside the ask root
  # widens to the root (the deny answer keeps its file scope: a hard
  # file deny needs no fence to lift). The `ask /` default floor is
  # exempt: it is a catch-all, not a planted mask, and widening to /
  # would grant the machine.
  var grantPath = target
  if not exact and access == akWritable and root.len > 1 and
      dirExists(root):  # root.len > 1: never widen past the `ask /` floor
    grantPath = root
  let before = policyLinesOf(f)
  result =
    if exact: appendRule(f, target, access)
    else: sandwall.appendRule(f, grantPath, access, getCurrentDir())
  if result:
    # The path the rule actually landed on: a widened grant names the
    # ask root, and the receipt/marker must match the file, not the
    # answer's literal target.
    lastGrantDisplay = askPathDisplay(if exact: target else: grantPath)
    noteRuleChange(before, policyLinesOf(f))
    current = loadPolicy(getCurrentDir())
    when defined(posix):
      syncWallProxyPolicy(getCurrentDir())

proc grantAskAllow*(target: string): bool =
  ## `grantAskAccess` for the allow answer: the denied path (or its
  ## covering ask root) becomes writable.
  grantAskAccess(target, akWritable)

proc grantAskDeny*(target: string): bool =
  ## `grantAskAccess` for the deny answer: an explicit `deny` rule for
  ## the denied path, so the next attempt hard-denies instead of asking
  ## again. In-place when the ask rule names the target exactly.
  grantAskAccess(target, akDeny)

proc editPolicy*(sandboxFile: string): string =
  ## Open the repo policy file in $VISUAL/$EDITOR (falling back to vi
  ## on POSIX, notepad on Windows), materializing it from the user file
  ## first when absent. Blocks until the editor quits, then reloads so
  ## the edit is live for the next check. Returns a user-facing status
  ## line; a leading "error:" marks failure.
  ##
  ## The editor string is deliberately passed through the shell
  ## unquoted, like git: `VISUAL="code -w"` must reach the shell as
  ## flags. An editor path containing spaces must be escaped by the
  ## user (`VISUAL="/opt/Visual Studio Code"` would try to exec
  ## `/opt/Visual`), same contract as $EDITOR everywhere else.
  if not fileExists(sandboxFile):
    if not ensureRepoPolicy(getCurrentDir()):
      return "error: could not create sandbox file at " & sandboxFile
  # Snapshot AFTER materialization: a first-ever edit materializes the
  # whole baseline from the user file, and only what the editor changed
  # is this edit's diff (lastRuleDiff, for the scrollback item).
  let before = policyLinesOf(sandboxFile)
  let code = runExternalEditor(sandboxFile)
  if code != 0:
    return "error: editor exited with status " & $code
  current = loadPolicy(getCurrentDir())
  noteRuleChange(before, policyLinesOf(sandboxFile))
  "sandbox updated: edited " & sandboxFile

