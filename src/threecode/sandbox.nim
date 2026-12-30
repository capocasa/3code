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
## There is exactly one active policy file: the nearest ancestor's
## `.3code/sandbox` (or legacy `.sandbox`), else the user file
## `~/.config/3code/sandbox` when the user wrote one, else the
## built-in default in memory. 3code never creates or edits the user
## file or an ancestor's policy file: any policy edit (`:sandbox
## allow|readonly|read|deny|ask|clear|edit`, or accepting/denying an ask)
## materializes the current directory's `.3code/sandbox` from the
## active policy text first, so project rules start from the inherited
## baseline and only apply to the current directory.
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
  from std/posix import kill, Pid, stat, Stat
import sandwall
when defined(windows):
  import sandwall/wall as sandwallWall
import wallproxy as wp
import runtime
import config
import defaults
import types
import util
import sandboxcmd
import dirsettings
import hostroots
import terminal
from shell import bashMutationInStmt, shellTokens, splitStatements
from std/hashes import hash

export sandwall.AccessKind, sandwall.Rule,
       sandwall.RuleKind, sandwall.checkPath,
       sandwall.renderPolicy,
       sandwall.Resolved, sandwall.isWinAllDrivesTarget,
       sandwall.formatWindowsPolicyPath, sandwall.isFilesystemRoot,
       sandwall.DynamicVars, sandwall.expandDynamicPath,
       sandwall.splitDynamicTarget,
       wp.AllHostsTarget, wp.isAllHosts,
       wp.HostMatcher, wp.HostList,
       wp.HostConnectEvent, wp.toHostList,
       wp.checkHost, wp.allows, wp.allowsAllHosts, wp.parseHostTarget

const embeddedDenyShimPath {.strdefine.}: string = ""
  ## Build-time path to the compiled deny shim (config.nims builds it
  ## and bakes it in); empty on Windows and when the build was skipped.

const DenyShimOnLinux* = defined(linux) and not defined(android)
  ## The preload shim is a Linux instrument only: macOS reads the
  ## Seatbelt log instead, Windows has no preload hook, and Termux
  ## cannot carry a glibc .so.

const embeddedDenyShim* =
  when DenyShimOnLinux and embeddedDenyShimPath.len > 0:
    staticRead(embeddedDenyShimPath)
  else: ""

proc materializeDenyShim*(dir, content: string): string =
  ## Write the embedded shim into `dir` under a content-derived name
  ## (first use only) and return the path, "" when the write fails.
  ## Same staging discipline as materializeCa: temp plus rename, so a
  ## concurrent box never sees a torn library, and the hash in the name
  ## keeps a rotated shim from colliding with the one already on disk.
  let p = dir / ("denyshim-" & $hash(content) & ".so")
  if fileExists(p): return p
  try:
    createDir(dir)
    let tmp = p & "." & $getCurrentProcessId() & ".tmp"
    writeFile(tmp, content)
    moveFile(tmp, p)
  except CatchableError:
    if not fileExists(p): return ""
  p

proc denyShimFile*(): string =
  ## Extracted deny shim path for LD_PRELOAD/DYLD_INSERT_LIBRARIES, or
  ## "" (no injection) off Linux or when nothing was embedded.
  when DenyShimOnLinux and embeddedDenyShim.len > 0:
    materializeDenyShim(userDataRoot(), embeddedDenyShim)
  else: ""

const embeddedWinRelayPath {.strdefine.}: string = ""
  ## Build-time path to the compiled Windows restricted-token relay
  ## (config.nims builds `src/threecode/sandbox_winrelay.c` and bakes it in).

const embeddedWinRelay* =
  when defined(windows) and embeddedWinRelayPath.len > 0:
    staticRead(embeddedWinRelayPath)
  else: ""

when defined(windows):
  var winRelayCached: string = ""

  proc materializeWinRelay*(dir, content: string): string =
    ## Extract the embedded Windows relay exe under a content-derived name
    ## and grant the `sandwall` user read+execute on it once.
    let p = dir / ("sandwall-relay-" & $hash(content) & ".exe")
    if not fileExists(p):
      try:
        createDir(dir)
        let tmp = p & "." & $getCurrentProcessId() & ".tmp"
        writeFile(tmp, content)
        moveFile(tmp, p)
      except CatchableError:
        if not fileExists(p): return ""
    try:
      discard sandwallWall.grantExecute(p)
    except CatchableError: discard
    p

  proc winRelayFile*(): string =
    ## Path to the extracted `sandwall-relay-*.exe`, or "" when none was
    ## embedded. Cached per process after first materialization.
    if winRelayCached.len > 0 and fileExists(winRelayCached):
      return winRelayCached
    if embeddedWinRelay.len > 0:
      let base = getEnv("LOCALAPPDATA", userDataRoot()) / "3code" / "bin"
      winRelayCached = materializeWinRelay(base, embeddedWinRelay)
    winRelayCached

const
  PolicyFile* = ".sandbox"
    ## The repo-level policy file, directly in the project root.
  UserPolicyFile* = "sandbox"
    ## The user-level policy file, next to the user config dir.
  RuleVerbs* = ["allow", "deny", "readonly", "read", "ask"]
  ## The access words a policy line can start with. Every rule-rewriting
  ## walk matches on exactly this set, so a new access word cannot be
  ## stripped, rewritten or dropped as a host line by one site while the
  ## others know it.

type Policy* = seq[Rule]
  ## The effective rule set. Sandwall 0.2.4 dropped the wrapper object
  ## in favour of a bare seq[Rule]; 3code keeps the alias so the rest
  ## of the codebase reads `Policy`.

proc parsePolicy*(text, projectDir: string): Policy =
  ## Parse policy DSL text, supporting `%` as the canonical "all hostnames"
  ## target alongside deprecated `*` (normalized to `%`) and `ask` host rules.
  wp.parsePolicyWithHosts(text, projectDir)

proc resolve*(rules: openArray[Rule]; includeBaseline: bool = true): Resolved =
  ## Resolve path rules via sandwall and preserve host rules (`allow`, `deny`,
  ## and `ask`) in policy order so last-match-wins holds across `%`, wildcards,
  ## and exact hostnames.
  result = sandwall.resolve(rules, includeBaseline = includeBaseline)
  result.hosts.setLen(0)
  for r in rules:
    if r.kind == rkHost and r.access in {akWritable, akDeny, akAsk}:
      result.hosts.add r

proc defaultPolicyText*(): string =
  ## The shipped default policy, held in `threecode/defaults` as one
  ## inspectable literal block per OS: temp dirs and the project dir
  ## writable, ~/.cache writable, VCS user config and the system
  ## binary dirs readable (git is *fatal* on an unreadable config
  ## file, the file tools need the shells), only ~/.ssh/config and
  ## ~/.ssh/known_hosts open under ~/.ssh. `ask /` floors everything
  ## else, toolchain caches and binaries included: token files
  ## (~/.npmrc, ~/.cargo/credentials, ~/.git-credentials) and the
  ## ~/.ssh private keys, default-named or not, stay closed, but a
  ## blocked path offers the ask gate's one-key grant instead of a
  ## silent denial. Windows ships no
  ## VCS config rules: streamexec points GIT_CONFIG_GLOBAL at a seeded
  ## gitconfig copy instead (keeping HOME at the real user profile),
  ## because the child runs as a separate user and git's ownership check
  ## would otherwise reject every repo.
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
  userConfigRoot() / UserPolicyFile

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
  lastPolicyPath: string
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
  ## targets resolve against it. A store file (whether `<dir>/.3code/sandbox`
  ## or its `dirconfig = "user"` twin under the config root) or a legacy
  ## `<dir>/.sandbox` belongs to `<dir>`, and the user config file stays
  ## anchored to the session cwd like it always was.
  for d in dirsettings.ancestorsNearestFirst(projectDir):
    if fileExists(storePolicyPath(d)) or fileExists(d / PolicyFile):
      return d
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
  wallProxy: wp.WallProxy
    ## .port == 0 means not running.
  wallProxyBoundDir: string = ""
    ## The dir the running proxy's policy file lives in. On POSIX the
    ## unix listener is rebound when the bash tmp dir changes; Windows
    ## has no unix listener, only the loopback TCP port.

when defined(posix):
  var
    wallProxyDir*: string = ""
      ## Per-run temp dir holding the merged policy file + unix socket.

proc wallProxyNeeded*(pol: Policy): bool =
  ## Fencing is off when no host rules are present, or (on POSIX) when the
  ## host rules unconditionally allow every host and port (e.g. `allow %` /
  ## `allow *` with no later `deny`/`ask`): entering an isolated network
  ## namespace just to proxy everything breaks direct DNS/TCP clients like
  ## `mbsync`. On Windows the persistent WFP kernel fence blocks direct
  ## egress for the sandbox user unconditionally, so any host rule
  ## (including `allow %`) still needs the wall proxy to carry traffic out.
  let hosts = pol.resolve().hosts
  if hosts.len == 0: return false
  when defined(windows):
    true
  else:
    not wp.toHostList(hosts).allowsAllHosts()

proc checkRawHostAccess*(host: string; port: uint16): AccessKind =
  ## Effective host access (`akWritable`, `akDeny`, or `akAsk`) under the
  ## current policy. Matches what the wall proxy enforces per connection.
  wp.toHostList(current.resolve().hosts).checkHost(host, port)

proc checkRawHost*(host: string; port: uint16): bool =
  ## The in-process half of the network fence, for tool calls that run
  ## in the parent and so never pass through the wall proxy (web_fetch).
  ## Applies the exact matcher the proxy consults per CONNECT/SOCKS5
  ## request, so both halves of a fenced session decide identically.
  ## Unfenced (no host rules / sandbox off) is the caller's business:
  ## this proc says allow and is only consulted when wallProxyNeeded.
  checkRawHostAccess(host, port) == akWritable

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
  ## file's contents, or the built-in default when no file exists yet,
  ## matching loadPolicy.
  readPolicyText(projectDir) & "\n"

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
      let sockOk = when defined(linux):
        var st: Stat
        let sp = proxySockPath()
        sp.len == 0 or stat(sp.cstring, st) == 0
      else:
        true
      if sockOk:
        wp.updatePolicy(wallProxy, current)
        return true
  else:
    if wallProxy.port != 0:
      wp.updatePolicy(wallProxy, current)
      return true
  if wallProxy.port != 0:
    wp.stopWallProxy(wallProxy)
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
      wallProxy = wp.startWallProxy(polFile, root,
        port = 0, unixSockPath = proxySockPath())
    else:
      # port = 0 picks a free port in the WFP fence range on Windows
      wallProxy = wp.startWallProxy(polFile, root)
    wp.updatePolicy(wallProxy, current)
    wallProxyBoundDir = dir
  except CatchableError as e:
    raise newException(IOError, "wall proxy: " & e.msg)
  true

proc wallProxyPort*(): uint16 =
  ## The proxy's loopback port; 0 when not running.
  wallProxy.port

proc syncWallProxyPolicy*(projectDir: string) =
  ## Push the reloaded policy into the running wall proxy immediately (no
  ## mtime-granularity race on fast retries) and rewrite its policy file
  ## when the bound dir is still alive.
  if wallProxy.port == 0: return
  wp.updatePolicy(wallProxy, current)
  if wallProxyBoundDir.len == 0 or not dirExists(wallProxyBoundDir): return
  try:
    writeFile(wallProxyBoundDir / "policy", wallPolicyText(projectDir))
  except CatchableError:
    discard

proc beginHostDenyCapture*() =
  ## Arm wall-proxy host-denial capture before launching a fenced bash child.
  if wallProxy.port != 0:
    wp.beginCapture(wallProxy)

proc endHostDenyCapture*(): tuple[events: seq[HostConnectEvent],
                                  allowedCount: int] =
  ## Collect host denials and allowed-connect count observed during the command.
  if wallProxy.port != 0:
    return wp.endCapture(wallProxy)

proc cancelHostDenyCapture*() =
  if wallProxy.port != 0:
    wp.cancelCapture(wallProxy)

proc stopWall*() =
  ## Proxy + temp dir teardown, called from 3code's cleanup exit proc.
  if wallProxy.port != 0:
    wp.stopWallProxy(wallProxy)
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

proc writeWallConf*(dir, port, sockPath: string; denyDir = ""): string =
    ## Write the internal config file (`[wall]` with `port`/`sock`,
    ## `[deny]` with the deny shim's log directory) the sandbox parent
    ## hands to its `sandbox restrict` / `wall connect` children instead
    ## of environment handoffs. Lives in the bash launch's temp dir,
    ## which the fenced child can read. No 3code environment variable
    ## crosses into the child: the box reads `[deny] dir` from this
    ## file and the shim derives its log from its own loaded path.
    let path = dir / "wall.conf"
    var text = ""
    if port.len > 0 or sockPath.len > 0:
      text.add "[wall]\nport = " & port & "\n"
      if sockPath.len > 0:
        text.add "sock = " & sockPath.cfgString & "\n"
    if denyDir.len > 0:
      text.add "[deny]\ndir = " & denyDir.cfgString & "\n"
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

proc sweepStaleMaskScratch*() =
  ## Best-effort removal of sandwall's deny-mask scratch entries
  ## (`sandwall-mask-file-<pid>-<hash>`, `sandwall-mask-<pid>-<hash>`)
  ## left behind by dead 3code processes. sandwall unlinks each scratch
  ## once its bind is in place, so only a box killed in between (or a
  ## binary built against an older sandwall that never unlinked) leaves
  ## one; without the sweep every denied path ever masked stays in temp
  ## for good. Runs at startup. A live pid's scratch is kept: that box
  ## may still be about to bind it.
  let tmp = tempDir()
  const prefix = "sandwall-mask-"
  for kind, path in walkDir(tmp):
    if kind notin {pcFile, pcDir}: continue
    let name = path.lastPathPart
    if not name.startsWith(prefix): continue
    var i = prefix.len
    if name.len > i + 4 and name[i ..< i + 5] == "file-": i += 5
    let digitsStart = i
    while i < name.len and name[i] in Digits: inc i
    if i == digitsStart or i >= name.len or name[i] != '-': continue
    let pid = try: parseInt(name[digitsStart ..< i])
              except ValueError: continue
    if pid <= 0 or pid == getCurrentProcessId(): continue
    if pidAlive(pid): continue
    try:
      if kind == pcDir: removeDir(path) else: removeFile(path)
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
      # The probe runs the effective policy, the same one the bash tool
      # launches with (streamexec passes `--policy`): a bare
      # `sandbox restrict` would check only the static FHS baseline and
      # report "backend unavailable" on hosts whose binaries live in a
      # package store, even though a real launch would work.
      var probePolicy = ""
      try: probePolicy = defaultPolicyFilePath(getCurrentDir())
      except CatchableError: discard
      var probeArgs = @["sandbox"]
      if probePolicy.len > 0: probeArgs.add ["--policy", probePolicy]
      probeArgs.add ["restrict", tmp, "--", "true"]
      var p = startProcess(exe, args = probeArgs,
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

  proc setupNeedsUpgrade*(): bool =
    ## True when an existing pre-slot Windows sandbox setup is present
    ## (sandwall user + credentials exist) without the 32 slot groups, so
    ## the user should re-run `3code setup` to upgrade.
    sandwallWall.setupState() == sandwallWall.ssNeedsUpgrade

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
  # When the `.3code` store lives out-of-tree (`dirconfig = "user"`),
  # give the project's store directory full sandbox access just like an
  # in-tree `.3code` directory. Added before the read-only guards below
  # (last-match-wins) so `<store>/sandbox` and `<store>/config` remain
  # strictly read-only.
  if dirsettings.dirConfigLocation == "user":
    let storeDir = dirsettings.storeDirFor(projectDir)
    if storeDir.len > 0:
      result.add Rule(access: akWritable, kind: rkPath, hidden: true,
                      path: storeDir)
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

func winPolicyTargetForSandwall*(target: string): string =
  ## Legacy compatibility helper retained for unmodified unit tests;
  ## `sandwall` now parses these Windows spellings directly.
  let t = target.strip()
  if t.len == 0:
    return ""
  if isWinAllDrivesTarget(t) or t == "\\":
    return "/"
  if t.startsWith("\\\\"):
    return t.replace('\\', '/')
  let msys = msysDrivePath(t)
  if msys != t:
    return msys
  if t.len >= 2 and t[0] in {'a'..'z'} and t[1] == ':':
    return t[0].toUpperAscii & t[1 .. ^1]
  if t.startsWith("\\"):
    return "/" & t[1 .. ^1].replace('\\', '/')
  t

func preprocessWindowsPolicyText*(text: string): string =
  ## Legacy compatibility helper retained for unmodified unit tests;
  ## `sandwall.parsePolicy` now handles Windows spellings directly.
  var lines = text.splitLines()
  if lines.len > 0 and lines[^1].len == 0:
    lines.setLen(lines.len - 1)
  for raw in lines:
    let line = raw.strip(leading = true, trailing = false)
    if line.len == 0 or line[0] == '#':
      result.add raw & "\n"
    else:
      let first = line.split(Whitespace, 1)[0]
      if first in RuleVerbs:
        let rest = line[first.len .. ^1].strip()
        if rest.len > 0:
          result.add first & " " & winPolicyTargetForSandwall(rest) & "\n"
        else:
          result.add first & "\n"
      else:
        result.add raw & "\n"

proc loadPolicy*(projectDir: string): Policy =
  ## Load the active policy file and remember its path and mtime for
  ## reloadIfChanged. Host roots (the package store this machine's
  ## binaries live in) are injected ahead of any narrower file rule so
  ## `exec` of the shell and its commands stays granted; guard rules
  ## (`hiddenRules`) are appended last so no rule in the file can
  ## weaken them.
  let p = activePolicyPath(projectDir)
  lastPolicyPath = p
  lastMtime = mtimeOf(p)
  result = parsePolicy(readPolicyText(projectDir),
                       activePolicyRoot(projectDir))
  injectHostRoots(result)
  result.add hiddenRules

proc reloadIfChanged*(projectDir: string): bool =
  ## Re-load the policy when the active file path or mtime changed on
  ## disk since the last load. Returns true when a reload happened.
  ## Called before every restricted operation so a mid-session policy
  ## edit (or newly created local `.3code/sandbox`) takes effect on the
  ## next tool call.
  if not active: return false
  let p = activePolicyPath(projectDir)
  let now = mtimeOf(p)
  if p == lastPolicyPath and now == lastMtime: return false
  current = loadPolicy(projectDir)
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
  when defined(windows):
    if procboxExe.len > 0:
      let relay = winRelayFile()
      if relay.len > 0:
        setRelayExe(relay)

proc retargetRoot*(projectDir: string) =
  ## Re-anchor the armed policy at `projectDir` after a working-directory
  ## transition: which policy file is nearest, the paths the cascade
  ## guards and the root `./` targets resolve against all belong to the
  ## directory the session runs in, and the destination tree may carry a
  ## different policy entirely. `active` and the resolved fence backend
  ## stay as they are — the same binary runs either way, so no re-probe.
  if not active: return
  hiddenRules = guardRules(projectDir)
  current = loadPolicy(projectDir)
  syncWallProxyPolicy(projectDir)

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
  let f = activePolicyPath(getCurrentDir())
  "policy: " & (if fileExists(f): f else: "built-in default")

proc sandboxPathInCwd*(): string =
  ## The repo-level policy file for the current working directory.
  repoPolicyPath(getCurrentDir())

proc resolveRawPath*(p: string; baseDir = ""): string =
  ## Canonical form of `p`: ~-expanded, absolute, and resolved
  ## left-to-right with symlinks expanded BEFORE collapsing `..`
  ## (matching OS kernel lookup semantics). Collapsing `..` lexically
  ## before symlink resolution would let `<proj>/link/../passwd` (where
  ## `link -> /etc/ssl`) look like `<proj>/passwd` to the gate while
  ## OS `open()` follows `link` first and escapes the policy. Write
  ## targets may not exist yet, so once a component does not exist on
  ## disk the remaining tail is appended lexically. Empty for empty input.
  ## When `baseDir` is non-empty and absolute, relative paths resolve
  ## against `baseDir` instead of `getCurrentDir()`.
  ## On Windows the MSYS drive spelling and `*:\` universal root are
  ## mapped first, so a path from a bash child and the native path the
  ## policy names resolve alike.
  if p.len == 0: return ""
  var q = p
  if q.startsWith("~"): q = expandTilde(q)
  when defined(windows):
    if isWinAllDrivesTarget(q): return "\\"
    q = msysDrivePath(q)
  var abs =
    try:
      if baseDir.len > 0 and isAbsolute(baseDir): absolutePath(q, baseDir)
      else: absolutePath(q)
    except CatchableError:
      q
  when defined(windows):
    abs = abs.replace('/', '\\')
    var root = ""
    var rest = abs
    if rest.len >= 2 and rest[1] == ':':
      # Drive-letter root (e.g. C:\ or C:)
      let drive = rest[0].toUpperAscii
      if rest.len >= 3 and rest[2] == '\\':
        root = drive & ":\\"
        rest = rest[3 .. ^1]
      else:
        return drive & abs[1 .. ^1].normalizedPath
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
    elif rest.startsWith("\\"):
      # Drive-relative / POSIX-shaped root (`\` or `\etc\hosts`, including
      # the universal policy root `ask *:\` / `ask /`). Keep the leading `\`.
      root = "\\"
      rest = rest[1 .. ^1]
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
            root = tRest[0].toUpperAscii & ":\\"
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
  ## The user-facing and policy-file form of an absolute cleaned path:
  ## under the cwd as the relative form (`./x` on POSIX, `.\x` on Windows),
  ## under home as `~/...` (`~\...` on Windows), universal root as `/`
  ## (`*:\` on Windows), else absolute. A rule covers the whole tree,
  ## so a target carries no trailing separator (display and rule
  ## writes only; the project dir itself keeps its `./` / `.\`
  ## spelling, the tree form every policy file has used).
  result = sandwall.contractPath(resolved, getCurrentDir())
  if result == ".":
    result = (when defined(windows): ".\\" else: "./")

proc canonicalRules*(rules: Policy): Policy =
  ## The policy with every path rule root run through resolveRawPath,
  ## matching what the OS backends enforce: they canonicalize rule
  ## paths (sandwall paths.normalize, symlink-resolving) before handing
  ## them to Landlock/Seatbelt, so `allow ./` covers the project also
  ## when its path reaches through a symlink (macOS /var -> /private/var
  ## makes getTempDir and every fixture under it such a case). Rules
  ## stay literal in `current` so :sandbox rendering shows the paths the
  ## user wrote; only comparisons and backend resolution see canonical
  ## form. Every path rule is a subtree rule: the syntax has no
  ## one-level spelling, so a rule written without a trailing separator
  ## (the form grants and the defaults use) covers the whole tree.
  result = rules
  for i in 0 ..< result.len:
    if result[i].kind == rkPath:
      result[i].path = resolveRawPath(result[i].path)
      result[i].selfOnly = false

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
  let parentParent = path.parentDir.parentDir
  let inUserDirs = parentParent.extractFilename == "dirs" and
    parentParent.parentDir.extractFilename == "3code"
  holder == ".3code" or holder == "3code" or inUserDirs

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
  of akReadAsk:
    # Reads are what the fence already granted; a write is what the ask
    # gate redeems (the bash and file-tool ask flows intercept it before
    # this message, so it only surfaces where nobody can be asked).
    if not needsWrite: (true, "")
    else:
      (false, util.SandboxChangeIcon & " " & shown &
        " is read-only, a write needs an approval (" & policyHint() & ")")
  of akDeny, akAsk:
    # akAsk denies identically here; only the bash tool's ask flow
    # redeems it (see the ask-gate section below).
    (false, util.SandboxChangeIcon & " " & shown & " is denied by the policy (" & policyHint() & ")")

proc ensureRepoPolicy*(dir: string): bool =
  ## Materialize `dir`'s policy file (`<dir>/.3code/sandbox`, or the
  ## `dirconfig = "user"` store slot; keeping a legacy `dir/.sandbox`
  ## when one already exists) from the effective policy text (the
  ## nearest ancestor policy, else the user file when one exists, else
  ## the built-in default). Runs before the first policy edit
  ## (`:sandbox allow|readonly|read|deny|ask|clear|edit`, or accepting/denying
  ## an ask) so project rules start from the inherited baseline instead
  ## of modifying an ancestor or user policy file.
  let path = repoPolicyPath(dir)
  if fileExists(path): return true
  try:
    createDir(path.parentDir)
    writeFile(path, readPolicyText(dir))
  except CatchableError:
    return false
  fileExists(path)

proc renderSandbox*(p: Policy): string =
  ## The `:sandbox show` dump, newest rule last (matching file order).
  ## Hidden guard rules are enforced but not shown. Path targets render
  ## in the same form the ask card and the policy file use: `./x` under
  ## the project dir, `~/x` under home, absolute otherwise - with
  ## native separators on Windows, where the card and the file carry
  ## them too.
  sandwall.renderPolicy(p, getCurrentDir())

proc targetKey(target: string; projectDir: string): string =
  ## The identity a rule line is matched on: paths compare on their
  ## canonical symlink-resolved form (so `./foo`, `<proj>/foo`, macOS
  ## `/tmp/x` vs `/private/tmp/x`, Windows `C:\Foo` vs `/c/foo`, `*:\`
  ## vs `/`, and a symlink vs its target all identify the same rule),
  ## hosts on the (host, port) pair.
  if classifyTarget(target) == rkPath:
    let norm = normalizePolicyPath(target, projectDir)
    if norm.len == 0:
      # An unresolvable `$var` (unknown token, or `$repo` outside a git
      # repository): key on the raw spelling so such rules never collide
      # with each other or with a real path.
      return "\x01\x03" & target.strip
    let resolved = resolveRawPath(norm)
    let pathKey = if resolved.len > 0: resolved else: norm
    "\x01" & pathRuleKey(pathKey)
  else:
    try:
      let (h, p) = parseHostTarget(target)
      "\x00" & h.toLowerAscii & ":" & $p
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
      if first in RuleVerbs:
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

proc replaceRuleAtEnd(text, target, verb: string; projectDir: string): string =
  ## `text` with every existing rule matching `target` (by canonical
  ## `targetKey`) removed and `verb target` appended at the end. Like
  ## `sandwall.replaceAccess`, except symlink-equivalent paths collapse
  ## to one rule instead of leaving a stale `ask`/`deny` line behind the
  ## new grant.
  let key = targetKey(target, projectDir)
  var lines = text.splitLines
  if lines.len > 0 and lines[^1].len == 0: lines.setLen(lines.len - 1)
  result = ""
  for raw in lines:
    let line = raw.strip(leading = true, trailing = false)
    var isMatch = false
    if line.len > 0 and line[0] != '#':
      let first = line.split(Whitespace, 1)[0]
      if first in RuleVerbs:
        let rest = line[first.len .. ^1].strip(leading = true, trailing = false)
        if targetKey(rest, projectDir) == key:
          isMatch = true
    if not isMatch:
      result.add raw & "\n"
  result.add verb & (if target.len > 0: " " & target else: "") & "\n"

proc policyLinesFromText(text: string): seq[string] =
  result = text.splitLines()
  while result.len > 0 and result[^1].strip.len == 0:
    result.setLen(result.len - 1)

proc policyLinesOf(f: string): seq[string] =
  ## The policy file's lines, trailing blank dropped: every writer
  ## terminates with a newline, so splitLines yields a phantom empty
  ## tail that would round-trip into the diff as a removed blank.
  try:
    if fileExists(f): policyLinesFromText(readFile(f)) else: @[]
  except CatchableError:
    @[]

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

proc appendRule*(sandboxFile, argPath: string; access: AccessKind;
                 atEnd = false): bool =
  ## Set a rule in the repo policy file, materializing it from the user
  ## file first when absent. Used by `:sandbox allow|readonly|read|deny|ask`.
  ## A rule for the same target keeps its line's position (upsertRule);
  ## a new target appends at the end. Either way, reload so the change
  ## is live for the next check. The edit's diff lands in `lastRuleDiff`
  ## for the scrollback item. `atEnd` strips every existing rule for the
  ## target and appends the new one last (sandwall's replaceAccess)
  ## instead: a widened ask grant must land behind the ask rule that
  ## denied it, and the policy is last-match-wins.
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
    of akReadAsk: "read"
    of akWritable: "allow"
    of akAsk: "ask"
  var t = argPath
  if t.strip.startsWith("$"):
    # A `$var` target is written to the file the way the user spelled
    # it: the rule stays portable and readable instead of pinning
    # today's resolved directory. `targetKey` still dedupes it against
    # any rule naming the same path literally.
    t = t.strip()
  elif t.len > 0 and classifyTarget(t) == rkPath:
    t = contractPolicyPath(normalizePolicyPath(t, getCurrentDir()))
  elif t.len > 0 and classifyTarget(t) == rkHost:
    try:
      let (h, p) = parseHostTarget(t)
      if h == AllHostsTarget:
        t = if p == 0: AllHostsTarget else: AllHostsTarget & ":" & $p
    except ValueError:
      discard
  try:
    let text = if fileExists(sandboxFile): readFile(sandboxFile) else: ""
    let newText =
      if atEnd: replaceRuleAtEnd(text, t, word, getCurrentDir())
      else: upsertRule(text, t, word, getCurrentDir())
    writeFile(sandboxFile, newText)
  except CatchableError:
    return false
  noteRuleChange(before, policyLinesOf(sandboxFile))
  current = loadPolicy(getCurrentDir())
  syncWallProxyPolicy(getCurrentDir())
  true

proc removeRule*(sandboxFile, argPath: string): bool =
  ## Drop every rule line whose target matches `argPath` exactly (same
  ## identity `upsertRule` matches on: paths compare normalized, hosts
  ## on host:port), regardless of its verb - the rule is gone, not
  ## flipped to anything. Used by `:sandbox clear`. When `sandboxFile`
  ## is the cwd's slot and does not exist yet, checks the effective
  ## cascaded policy and materializes the cwd file only when a matching
  ## rule is actually removed (never mutating an ancestor or user file).
  ## Reloads so the removal is live for the next check; the diff lands
  ## in `lastRuleDiff`. False when no matching rule exists.
  let cwd = getCurrentDir()
  let lines =
    if fileExists(sandboxFile):
      policyLinesOf(sandboxFile)
    elif cmpPaths(resolveRawPath(sandboxFile),
                  resolveRawPath(repoPolicyPath(cwd))) == 0:
      policyLinesFromText(readPolicyText(cwd))
    else:
      return false
  let key = targetKey(argPath, cwd)
  var kept: seq[string]
  var removed: seq[string]
  for line in lines:
    let stripped = line.strip
    if stripped.len == 0 or stripped[0] == '#':
      kept.add line
      continue
    let sp = stripped.find(Whitespace)
    let target = if sp < 0: "" else: stripped[sp+1 .. ^1].strip
    if target.len > 0 and targetKey(target, cwd) == key:
      removed.add line
    else:
      kept.add line
  if removed.len == 0: return false
  try:
    createDir(sandboxFile.parentDir)
    writeFile(sandboxFile, kept.join("\n") & "\n")
  except CatchableError:
    return false
  noteRuleChange(removed, @[])
  current = loadPolicy(cwd)
  syncWallProxyPolicy(cwd)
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

proc askCoveredPath*(rawPath: string; forWrite = true): bool =
  ## Whether the ask flow must fire for `rawPath`: the policy marked it
  ## `ask` (denied until approved) or `read` (the read-only fence
  ## already lets a read through, so only a write asks). `forWrite =
  ## false` is for an operation that only reads, which a `read` path
  ## allows outright. Never true for hard denies or the deny-by-default
  ## fallthrough.
  if not active or not sandboxEnabled: return false
  let resolved = resolveRawPath(rawPath)
  if resolved.len == 0: return false
  let access = canonicalRules(current).checkPath(resolved)
  access == akAsk or (forWrite and access == akReadAsk)

proc coveringAskRule(rawPath: string): Rule =
  ## The ask-flagged path rule that covers `rawPath`: the last `ask` or
  ## `read` rule covering the canonical path (last-match-wins, like
  ## checkPath). The zero Rule (empty path) when nothing covers it.
  let resolved = resolveRawPath(rawPath)
  if resolved.len == 0: return
  for r in canonicalRules(current):
    if r.kind == rkPath and r.access in {akAsk, akReadAsk} and
        isPathUnder(resolved, r.path):
      result = r

proc askRuleRoot*(rawPath: string): string =
  ## The ask rule root that denies `rawPath`: the last `ask` or `read`
  ## path rule covering the canonical path (last-match-wins, like
  ## checkPath). This is also the (f) folder offer's target when the rule
  ## names a directory: on Linux an ask DIRECTORY under an allowed root is
  ## enforced with a mount mask over the whole subtree, and no subpath
  ## allow can pierce a mask, so a grant on the root itself is the
  ## narrowest one that lifts the fence. Empty when nothing covers the
  ## path.
  coveringAskRule(rawPath).path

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
  ## The last path an ask requested. The display form is what `@^` (`@d`
  ## under its old spelling) splices into a prompt and what a bare answer
  ## names; the canonical form is what a grant writes. Set when the ask
  ## card renders, and it survives the ask, so the idle prompt can still
  ## talk about the path a timed-out question was about.
  lastGrantDisplay: string
  ## The display path the last ask grant actually wrote (a widened
  ## grant names the ask root, not the answer's literal target).

proc noteAskRequested*(rawPath: string) =
  lastAskDisplay = askPathDisplay(rawPath)
  lastAskTarget = askCanonical(rawPath)

proc noteAskHostRequested*(display: string) =
  lastAskDisplay = display
  lastAskTarget = display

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

const MultiLabelPublicSuffixes = [
  # Country-code second-level domains
  "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "net.uk",
  "co.jp", "ne.jp", "or.jp", "ac.jp", "go.jp",
  "com.au", "net.au", "org.au", "edu.au", "gov.au",
  "co.nz", "net.nz", "org.nz",
  "com.br", "net.br", "org.br", "gov.br",
  "com.cn", "net.cn", "org.cn", "gov.cn",
  "com.tw", "com.hk", "com.sg",
  "co.kr", "or.kr", "co.in", "net.in", "org.in",
  "co.za", "co.il", "com.mx", "com.ar", "com.tr", "com.ua",
  "com.pl", "com.es", "com.ru", "co.id", "com.my", "com.ph",
  "com.vn", "co.th", "com.ng", "com.eg", "com.sa", "com.ae",
  # Shared multi-tenant hosting suffixes (widening would allow every tenant)
  "github.io", "gitlab.io", "pages.dev", "workers.dev",
  "netlify.app", "vercel.app", "herokuapp.com", "appspot.com",
  "cloudfront.net", "amazonaws.com", "azurewebsites.net",
  "googleusercontent.com", "githubusercontent.com",
  "fastly.net", "akamaized.net"
]

func isIpLiteralHost(h: string): bool =
  if h.len == 0: return false
  if ':' in h: return true
  if h.allCharsInSet({'0'..'9', '.'}):
    let parts = h.split('.')
    return parts.len == 4
  false

func hostDomainComponent*(target: string): string =
  ## `:allow-dir` (`:f` / `Ctrl-O`) widening for a hostname target:
  ## maps a subdomain like `foo.example.org` (or `a.b.example.org`) to
  ## `*.example.org` (which in wallproxy matches both `example.org` and
  ## `*.example.org`). Preserves an explicit `:port` suffix when present.
  ## Apex domains (`google.com`, `example.co.uk`), IP literals, single-label
  ## hostnames (`localhost`), `%`, and existing wildcards return unchanged.
  let t = target.strip()
  if t.len == 0: return t
  var host: string
  var port: uint16
  try:
    (host, port) = parseHostTarget(t)
  except ValueError:
    return t
  let h = host.toLowerAscii.strip(leading = false, chars = {'.'})
  if h.len == 0 or isAllHosts(h) or h.startsWith("*.") or isIpLiteralHost(h):
    return t
  let labels = h.split('.')
  if labels.len <= 2:
    return t
  let lastTwo = labels[^2] & "." & labels[^1]
  let baseDomain =
    if lastTwo in MultiLabelPublicSuffixes:
      if labels.len <= 3: return t
      labels[^3] & "." & lastTwo
    else:
      lastTwo
  result = "*." & baseDomain
  if port != 0:
    result.add ":" & $port

proc expandScopeTarget*(target: string): string =
  ## `:f` / `:allow-dir` target expansion: parent directory for paths,
  ## complete domain (`*.example.org`) for subdomains. A `$var` target
  ## resolves first: `dirComponent` needs a real directory to stat, and
  ## the grant lands on the resolved parent in policy-file form.
  if classifyTarget(target) == rkPath:
    let t = target.strip()
    if t.startsWith("$"):
      let (ok, path) = expandDynamicPath(t, getCurrentDir())
      if not ok: return t
      return contractPolicyPath(dirComponent(path))
    dirComponent(target)
  else:
    hostDomainComponent(target)

proc formatHostTarget*(host: string; port: uint16): string =
  ## Canonical policy spelling of a host (with optional `:port`).
  let h =
    if isAllHosts(host): AllHostsTarget
    else: host.toLowerAscii.strip(leading = false, chars = {'.'})
  if port == 0:
    h
  elif ':' in h and not h.startsWith("["):
    "[" & h & "]:" & $port
  else:
    h & ":" & $port

proc askCoveredHost*(host: string; port: uint16): bool =
  ## Whether `host:port`'s effective access is `ask` (not allowed and not
  ## hard-denied).
  if not active or not sandboxEnabled: return false
  wallProxyNeeded(current) and checkRawHostAccess(host, port) == akAsk

proc askHostRule*(host: string; port: uint16):
    tuple[found: bool, host: string, port: uint16] =
  ## The last `ask` host rule covering `host:port` when its effective access
  ## is `akAsk`.
  if not active or not sandboxEnabled: return
  wp.coveringAskHostRule(current, host, port)

proc askHostTarget*(host: string; port: uint16): string =
  ## The rule target an ask for `host:port` offers: bare host when the
  ## covering `ask` rule has no port (e.g. `ask %`, `ask *.example.org`),
  ## or `host:port` when the covering rule restricted a specific port.
  let rule = askHostRule(host, port)
  if rule.found and rule.port != 0:
    formatHostTarget(host, port)
  else:
    formatHostTarget(host, 0'u16)


proc pathLike(s: string): bool =
  ## Loose predicate for tokens scraped from an error line. Over-matching
  ## is harmless: candidates are then verified against the policy, and
  ## only ask-covered ones survive.
  ## The bare `.` and `..` spellings count: `ls` in a fenced cwd fails
  ## with "cannot open directory '.': Permission denied", and under the
  ## `ask /` default floor the cwd itself is the ask-covered target.
  ## Backslash paths (`C:\...`, `vault\k.txt`) count so native Windows
  ## tools match alongside POSIX ones.
  (s.len > 1 and (s[0] == '/' or s[0] == '~' or s[0] == '.' or
    '/' in s or '\\' in s)) or s == "." or s == ".."

const denialPhrases =
  ["permission denied", "operation not permitted", "access is denied",
   "read-only file system"]

proc denialShaped*(s: string): bool =
  ## Whether `s` contains a line shaped like a sandbox denial. The
  ## fenced child prints these shapes across the backends and runtimes:
  ## POSIX EACCES/EPERM/EROFS ("Permission denied", "Operation not
  ## permitted", "Read-only file system" - Go and Node spell the
  ## errno, Java prints AccessDeniedException), and the Windows ACL
  ## denial ("Access is denied", cmd.exe and native tools; the msys
  ## bash maps the same error to "Permission denied"). Case-insensitive
  ## because every runtime capitalizes differently. Used by the bash
  ## ask gate, the ask-path scraper, and the deny-hint appenders so
  ## they all agree on what a denial looks like.
  let lo = s.toLowerAscii
  for phrase in denialPhrases:
    if phrase in lo: return true
  "eacces" in lo or "eperm" in lo or "accessdeniedexception" in lo

const ShimDenyMarker* = "3code sandbox deny: "
  ## One canonical line per sandboxed path denial, appended by the deny
  ## shim (sandbox_denyshim.c) to `<denyDir>/deny.log` (Linux), or
  ## parsed by the parent from the Seatbelt unified log (macOS):
  ## `<marker><W|X|R|M> <call> <path>: <errstr>`. The shim's
  ## per-process cap closes with a `further reports suppressed` line.
  ## Legacy shim lines carry no operation letter and default to a read.

type
  DenyOpKind* = enum
    doMeta, doRead, doWrite, doExec, doConnect

  DenyEvent* = object
    op*: DenyOpKind
    call*: string
    path*: string
    host*: string
    port*: uint16
    err*: string

  AskVerdictKind* = enum
    avNone, avAsk, avOptionalNotice

  AskVerdict* = object
    kind*: AskVerdictKind
    isHost*: bool
    path*: string
    host*: string
    port*: uint16
    readOnly*: bool
      ## True when the denied access only needs read/execute, not write:
      ## the grant lands as `read`, which allows the read and asks
      ## again for a write instead of denying it.
    hardDenied*: bool
      ## True when a real denial hit a hard-deny or readonly rule: no
      ## ask can redeem it.

proc parseShimDenyLine*(line: string): tuple[ok: bool, ev: DenyEvent] =
  ## Parse a deny shim line. Current shape:
  ## `<marker><W|X|R|M> <call> <path>: <err>`; the legacy shape
  ## `<marker><call> <path>: <err>` (no operation letter) reads as a
  ## read. The path runs to the last `": "`, so paths with spaces and
  ## colons survive. The cap's suppression line and anything else under
  ## the marker is not an event.
  if not line.startsWith(ShimDenyMarker): return
  var rest = line[ShimDenyMarker.len ..^ 1].strip(leading = false)
  if rest.startsWith("further reports suppressed"): return
  var ev: DenyEvent
  if rest.len > 2 and rest[1] == ' ' and rest[0] in {'W', 'X', 'R', 'M'}:
    ev.op = case rest[0]
      of 'W': doWrite
      of 'X': doExec
      of 'R': doRead
      else: doMeta
    rest = rest[2 ..^ 1]
  else:
    ev.op = doRead
  let sp = rest.find(' ')
  if sp < 1: return
  ev.call = rest[0 ..< sp]
  let tail = rest[sp + 1 ..^ 1]
  let ci = tail.rfind(": ")
  if ci <= 0: return
  ev.path = tail[0 ..< ci]
  if ev.path.len == 0 or ev.path[^1] == ':': return
  ev.err = tail[ci + 2 ..^ 1]
  (true, ev)

proc shimDenyPath*(line: string): string =
  ## The denied path in a shim marker line, "" when the line is not an
  ## event. Shape: <marker><op> <call> <path>: <errstr>.
  let (ok, ev) = parseShimDenyLine(line)
  if ok: ev.path else: ""

proc shimDenialPresent*(s: string): bool =
  ## Whether `s` carries at least one shim marker line.
  ShimDenyMarker in s

proc denialDetected*(s: string): bool =
  ## The ask gate's smell test: a shim marker line, or wording shaped
  ## like a denial. The phrase shapes matter on every platform: Windows
  ## and macOS have no shim line in the output, and on Linux a static
  ## binary the preload cannot interpose prints only strerror text.
  shimDenialPresent(s) or denialShaped(s)

proc parseSeatbeltDenyLine*(line: string): tuple[ok: bool, ev: DenyEvent] =
  ## Parse a macOS Seatbelt denial from `log show --style compact`
  ## output: `... Sandbox: cat(123) deny(1) file-read-data /path`.
  ## Operations outside the file and exec families (mach-lookup,
  ## sysctl-read, network-*) are not path asks, and the system paths
  ## SIP and the OS itself probe constantly are noise on every macOS
  ## run.
  let at = line.find("Sandbox: ")
  if at < 0: return
  # macOS coalesces repeated denials and flushes "N duplicate report(s) for
  # Sandbox: ..." only when a *later* (possibly unrelated) denial fires.
  # The first occurrence was already logged immediately, so skip delayed
  # duplicate summaries to prevent prior commands from contaminating new ones.
  if "duplicate report" in line[0 ..< at]: return
  var rest = line[at + "Sandbox: ".len ..^ 1]
  let d = rest.find("deny(")
  if d < 0: return
  rest = rest[d + "deny(".len ..^ 1]
  let close = rest.find(')')
  if close < 0: return
  for c in rest[0 ..< close]:
    if c notin Digits: return
  rest = rest[close + 1 ..^ 1].strip()
  if rest.len == 0: return
  let sp = rest.find(' ')
  let op = if sp < 0: rest else: rest[0 ..< sp]
  var path = if sp < 0: "" else: rest[sp + 1 ..^ 1].strip()
  var ev: DenyEvent
  if op.startsWith("file-write"): ev.op = doWrite
  elif op.startsWith("process-exec"): ev.op = doExec
  elif op == "file-read-metadata" or op == "file-read-xattr":
    ev.op = doMeta
  elif op.startsWith("file-read"): ev.op = doRead
  else: return
  ev.call = op
  ev.path = path
  if path.len == 0 or path[0] != '/': return
  for noise in ["/System/", "/Library/Preferences/", "/private/var/db/", "/dev/"]:
    if path.startsWith(noise): return
  if "/Library/Preferences/.GlobalPreferences" in path: return
  ev.err = "Operation not permitted"
  (true, ev)

func barePathToken(s: string): bool =
  ## Single-component relative name (`vault`, `admin`, `note.txt`) with no
  ## separator, not a flag, and no shell/error punctuation. Callers verify
  ## host existence or quote+argument corroboration so reporter prefixes
  ## like `sh:` or `error:` never match.
  if s.len == 0 or s[0] == '-': return false
  for c in s:
    if c in Whitespace or c in {':', ';', '|', '&', '<', '>', '\'', '"', '\0'}:
      return false
  true

func isRelativeRawPath(p: string): bool =
  ## Whether `p` depends on a working directory (not absolute, not `~`,
  ## not a Windows drive/UNC/all-drives root).
  if p.len == 0: return false
  if p[0] in {'/', '\\', '~'}: return false
  if isWinAllDrivesTarget(p): return false
  if p.len >= 2 and p[0] in {'a'..'z', 'A'..'Z'} and p[1] == ':':
    return false
  true

type
  ShellStmt = object
    dir: string
    tokens: seq[string]

  ShellWalkState = object
    curDir: string
    prevDir: string
    dirStack: seq[string]
    subshellStack: seq[tuple[curDir, prevDir: string]]
    stmts: seq[ShellStmt]

func shellCmdBaseName(tok: string): string =
  ## Lowercase command basename with any `.exe` suffix stripped.
  var i = tok.len - 1
  while i >= 0 and tok[i] notin {'/', '\\'}:
    dec i
  result = tok[i + 1 .. ^1].toLowerAscii
  if result.endsWith(".exe"):
    result.setLen(result.len - 4)

func skipCmdPrefixes(toks: openArray[string]): int =
  ## Index of the command word after leading `VAR=val` assignments and
  ## `builtin`/`command`/`env` wrappers.
  result = 0
  while result < toks.len:
    let t = toks[result]
    let eq = t.find('=')
    if eq > 0 and t[0] notin {'-', '/', '\\', '.'}:
      inc result
    elif t in ["builtin", "command", "env"]:
      inc result
    else:
      break

func isDirChangeCmd(toks: openArray[string]): bool =
  let idx = skipCmdPrefixes(toks)
  idx < toks.len and shellCmdBaseName(toks[idx]) in ["cd", "chdir", "pushd", "popd"]

proc applyDirChange(state: var ShellWalkState; toks: openArray[string];
    cmdExe: bool) =
  let idx = skipCmdPrefixes(toks)
  if idx >= toks.len: return
  let head = shellCmdBaseName(toks[idx])
  case head
  of "cd", "chdir":
    var target = ""
    var seenDashDash = false
    for i in idx + 1 ..< toks.len:
      let t = toks[i]
      if not seenDashDash:
        if t == "--":
          seenDashDash = true
        elif t in ["-L", "-P", "-e", "-@"] or t.toLowerAscii == "/d":
          discard
        else:
          target = t
          break
      else:
        target = t
        break
    if target.len == 0:
      if not cmdExe:
        let home = resolveRawPath("~")
        if home.len > 0:
          state.prevDir = state.curDir
          state.curDir = home
    elif target == "-":
      if state.prevDir.len > 0:
        swap(state.curDir, state.prevDir)
    else:
      let nextDir = resolveRawPath(target, state.curDir)
      if nextDir.len > 0:
        state.prevDir = state.curDir
        state.curDir = nextDir
  of "pushd":
    var target = ""
    var seenDashDash = false
    for i in idx + 1 ..< toks.len:
      let t = toks[i]
      if not seenDashDash:
        if t == "--":
          seenDashDash = true
        elif t == "-n":
          discard
        else:
          target = t
          break
      else:
        target = t
        break
    if target.len > 0:
      let nextDir = resolveRawPath(target, state.curDir)
      if nextDir.len > 0:
        state.dirStack.add state.curDir
        state.prevDir = state.curDir
        state.curDir = nextDir
  of "popd":
    if state.dirStack.len > 0:
      state.prevDir = state.curDir
      state.curDir = state.dirStack.pop()
  else:
    discard

proc unwrapShellInvocation(toks: openArray[string]): tuple[script: string, cmdExe: bool] =
  ## Extract the inner command string from `sh -c "..."`, `bash -lc "..."`,
  ## or `cmd /c "..."`. Empty when `toks` is not a shell wrapper.
  let idx = skipCmdPrefixes(toks)
  if idx >= toks.len: return
  let head = shellCmdBaseName(toks[idx])
  if head in ["sh", "bash", "dash", "zsh", "ash"]:
    var i = idx + 1
    while i < toks.len:
      let t = toks[i]
      if t == "--": break
      if t.len >= 2 and t[0] == '-' and t[1] != '-':
        var allAlpha = true
        for c in t[1 .. ^1]:
          if c notin Letters:
            allAlpha = false
            break
        if allAlpha and t[^1] == 'c' and i + 1 < toks.len:
          return (toks[i + 1], false)
      inc i
  elif head == "cmd":
    var i = idx + 1
    while i < toks.len:
      if toks[i].toLowerAscii == "/c" and i + 1 < toks.len:
        if i + 2 == toks.len:
          return (toks[i + 1], true)
        return (toks[i + 1 .. ^1].join(" "), true)
      inc i

proc walkShellScript(state: var ShellWalkState; script: string;
    cmdExe = false; depth = 0) =
  if depth > 4 or script.len == 0: return
  for rawStmt in splitStatements(script, cmdExe = cmdExe):
    var s = rawStmt.strip
    while s.len > 0 and (s[0] == '(' or
        (s[0] == '{' and (s.len == 1 or s[1] in Whitespace))):
      if s[0] == '(':
        state.subshellStack.add (state.curDir, state.prevDir)
      s = s[1 .. ^1].strip
    var closeParens = 0
    while s.len > 0 and (s[^1] == ')' or
        (s[^1] == '}' and (s.len == 1 or s[^2] in Whitespace))):
      if s[^1] == ')':
        inc closeParens
      s = s[0 .. ^2].strip
    if s.len > 0:
      let toks = shellTokens(s, cmdExe = cmdExe)
      if toks.len > 0:
        state.stmts.add ShellStmt(dir: state.curDir, tokens: toks)
        let wrapped = unwrapShellInvocation(toks)
        if wrapped.script.len > 0:
          var sub = ShellWalkState(curDir: state.curDir, prevDir: state.prevDir)
          walkShellScript(sub, wrapped.script, cmdExe = wrapped.cmdExe,
                          depth = depth + 1)
          for st in sub.stmts:
            state.stmts.add st
        applyDirChange(state, toks, cmdExe)
    for _ in 0 ..< closeParens:
      if state.subshellStack.len > 0:
        let saved = state.subshellStack.pop()
        state.curDir = saved.curDir
        state.prevDir = saved.prevDir

proc collectShellStmts(cmd, startDir: string): seq[ShellStmt] =
  var state = ShellWalkState(curDir: startDir, prevDir: startDir)
  walkShellScript(state, cmd)
  state.stmts

func collapseDoubleSlashes(s: string): string =
  ## Collapse runs of `/` into a single `/` so canonical paths (`/a/b`)
  ## match tool output or command tokens spelled with repeated separators
  ## (`/a//b`, e.g. `mbsync` joining a trailing-slash `Path` with `/`).
  result = newStringOfCap(s.len)
  var prevSlash = false
  for c in s:
    if c == '/':
      if not prevSlash:
        result.add c
      prevSlash = true
    else:
      result.add c
      prevSlash = false

func normMatchPath(s: string): string =
  result = s.strip(chars = {'\'', '"'}).replace('\\', '/')
  if "//" in result:
    result = collapseDoubleSlashes(result)
  while result.len > 2 and result.startsWith("./"):
    result = result[2 .. ^1]
  while result.len > 1 and result[^1] == '/':
    result.setLen(result.len - 1)
  when defined(windows):
    result = result.toLowerAscii

func stripRedirectPrefix(tok: string): string =
  for pfx in ["2>>", ">>", "2>", "&>", ">", "<"]:
    if tok.startsWith(pfx) and tok.len > pfx.len:
      return tok[pfx.len .. ^1]
  tok

func stmtMatchesTarget(stmt: ShellStmt; target: string; argOnly = false): bool =
  let want = normMatchPath(target)
  if want.len == 0: return false
  let startIdx = if argOnly: skipCmdPrefixes(stmt.tokens) + 1 else: 0
  for i in startIdx ..< stmt.tokens.len:
    let raw = stripRedirectPrefix(stmt.tokens[i])
    if argOnly and raw.startsWith("-"):
      discard
    elif normMatchPath(raw) == want:
      return true
  false

func stmtMatchesPrefix(stmt: ShellStmt; target: string): bool =
  let want = normMatchPath(target)
  if want.len == 0: return false
  let startIdx = skipCmdPrefixes(stmt.tokens) + 1
  for i in startIdx ..< stmt.tokens.len:
    let cand = normMatchPath(stripRedirectPrefix(stmt.tokens[i]))
    if cand.len > 0 and want.len > cand.len and want.startsWith(cand) and
        want[cand.len] == '/':
      return true
  false

func addUniqueDir(dirs: var seq[string]; d: string) =
  if d.len > 0 and d notin dirs:
    dirs.add d

proc candidateDirTiers(target: string; stmts: openArray[ShellStmt];
    initialCwd: string): tuple[exact, prefix, cdDirs: seq[string]] =
  ## Rank candidate working directories for a relative path scraped from
  ## output: statements that name `target` directly, then statements that
  ## name a path prefix of `target`, then other `cd`-shifted directories.
  for st in stmts:
    if stmtMatchesTarget(st, target):
      addUniqueDir(result.exact, st.dir)
  for st in stmts:
    if st.dir notin result.exact and stmtMatchesPrefix(st, target):
      addUniqueDir(result.prefix, st.dir)
  for st in stmts:
    if st.dir != initialCwd and not isDirChangeCmd(st.tokens) and
        st.dir notin result.exact and st.dir notin result.prefix:
      addUniqueDir(result.cdDirs, st.dir)
  for st in stmts:
    if st.dir != initialCwd and st.dir notin result.exact and
        st.dir notin result.prefix:
      addUniqueDir(result.cdDirs, st.dir)

func hasQuotedArgInDir(target: string; stmts: openArray[ShellStmt];
    dir: string): bool =
  for st in stmts:
    if st.dir == dir:
      let idx = skipCmdPrefixes(st.tokens)
      if idx < st.tokens.len and
          shellCmdBaseName(st.tokens[idx]) notin ["echo", "printf"] and
          stmtMatchesTarget(st, target, argOnly = true):
        return true
  false

proc tryCandidateDir(t: string; looksLikePath, quoted: bool;
    stmts: openArray[ShellStmt]; rules: Policy; initialCwd, dir: string;
    sawHardDeny: var bool): string =
  let resolved = resolveRawPath(t, dir)
  if resolved.len == 0: return ""
  if not looksLikePath:
    let exists = fileExists(resolved) or dirExists(resolved)
    if not exists and not (quoted and hasQuotedArgInDir(t, stmts, dir)):
      return ""
  let access = rules.checkPath(resolved)
  if access in {akAsk, akReadAsk}:
    if dir == initialCwd and looksLikePath: return t
    return resolved
  if access == akDeny:
    sawHardDeny = true
  ""

proc resolveAskCandidate(t: string; quoted: bool; stmts: openArray[ShellStmt];
    initialCwd: string): string =
  ## Resolve a scraped path token against the command's working directory
  ## (accounting for `cd`/`pushd` in `cmd`) and return it when ask-covered.
  ## Preserves the raw token when cwd did not change and `pathLike(t)` holds,
  ## and returns the canonical resolved path when `cd` shifted cwd or `t` is
  ## a bare single-component name.
  if t.len == 0: return ""
  let looksLikePath = pathLike(t)
  if not looksLikePath and not barePathToken(t): return ""
  if not isRelativeRawPath(t):
    return if askCoveredPath(t): t else: ""
  let rules = canonicalRules(current)
  let tiers = candidateDirTiers(t, stmts, initialCwd)
  var sawHardDeny = false
  for d in tiers.exact:
    let hit = tryCandidateDir(t, looksLikePath, quoted, stmts, rules,
                              initialCwd, d, sawHardDeny)
    if hit.len > 0: return hit
  if sawHardDeny: return ""
  for d in tiers.prefix:
    let hit = tryCandidateDir(t, looksLikePath, quoted, stmts, rules,
                              initialCwd, d, sawHardDeny)
    if hit.len > 0: return hit
  if sawHardDeny: return ""
  for d in tiers.cdDirs:
    let hit = tryCandidateDir(t, looksLikePath, quoted, stmts, rules,
                              initialCwd, d, sawHardDeny)
    if hit.len > 0: return hit
  if not sawHardDeny and initialCwd notin tiers.exact and
      initialCwd notin tiers.prefix:
    let hit = tryCandidateDir(t, looksLikePath, quoted, stmts, rules,
                              initialCwd, initialCwd, sawHardDeny)
    if hit.len > 0: return hit
  ""

proc pathBeforePhraseWithQuote(line, phrase: string):
    tuple[path: string, quoted: bool] =
  ## The denied path an error line names, extracted by anchoring on the
  ## denial phrase and taking what sits directly before it, quote-aware
  ## (`prog: cannot touch '/a b/x': Permission denied`); the phrase
  ## matches case-insensitively. Anchoring is
  ## what keeps reporter prefixes out: a bash wrapper line like
  ## `cmd.sh: line 4: /x: Permission denied` also contains earlier
  ## path-shaped tokens (the wrapper's own path) that a whole-line scan
  ## would rank first even though they are not what was denied.
  let idx = line.toLowerAscii.find(phrase)
  if idx <= 0: return ("", false)
  var s = strip(line[0 ..< idx])
  while s.len > 0 and s[^1] in {':', ' ', '\t'}:
    s.setLen(s.len - 1)
  if s.len >= 2 and s[^1] in {'\'', '"'}:
    # Cut between the matching quotes; rfind skips earlier apostrophes
    # (e.g. `can't open 'Users/admin'`).
    let open = s.rfind(s[^1], last = s.len - 2)
    if open >= 0 and open < s.len - 1:
      return (s[open + 1 ..< s.len - 1], true)
    return ("", false)
  var lastTok = ""
  for tok in s.split(Whitespace):
    if tok.len > 0: lastTok = tok
  (lastTok, false)

proc denialNamesPath(t: string; quoted: bool): bool =
  ## Whether a token scraped from a denial line is the path that line
  ## was about, as opposed to the reporter word before the phrase
  ## (`error: Permission denied`) or unrelated noise: spelled like a
  ## path (`/x`, `./x`, `~/x`, `a/b`), quoted by the reporter, or a
  ## bare name that exists on the host.
  ##
  ## A named-but-not-ask-covered target means the denial hit a hard
  ## rule, so the command's own mutation target must not be asked
  ## about in its place: `cp /tmp/x /dev/null; touch ~/.local/bin/app`
  ## fails on the readonly `~/.local/bin/app` while the (successful)
  ## `cp` mutates `/dev/null`, and asking to allow the device node
  ## would neither lift the fence nor name what was denied.
  if t.len == 0: return false
  if quoted or pathLike(t): return true
  if not barePathToken(t): return false
  let r = resolveRawPath(t)
  r.len > 0 and (fileExists(r) or dirExists(r))

proc deniedAskPath*(cmd, rawOut: string): string =
  ## The path whose sandbox denial failed a bash command, when that path
  ## is ask-covered. Structured shim marker lines win first wherever
  ## present. Next error lines are scraped for path tokens (`touch:
  ## cannot touch '/x': Permission denied`, `ls: cannot open directory
  ## 'Users/admin': Permission denied`, `tee: /x: Permission denied`,
  ## `sh: 1: cannot create /x: Permission denied`, plus the Windows
  ## `Access is denied` shape), on every platform: Windows has no shim
  ## and a static Linux binary escapes the preload. Relative tokens
  ## resolve against the working directory established by `cd`/`pushd`
  ## in `cmd` when present. Only a denial that names no path at all
  ## falls back to the parsed mutation target
  ## (shell.bashMutationInStmt, static, quote-aware, and `cd`-aware):
  ## a command may hold several statements and the `cp`/`mv`/redirect
  ## destination of one that succeeded is not what the output denied.
  ## "" when nothing ask-covered turns up, which includes every
  ## hard-deny denial.
  for line in rawOut.splitLines():
    let t = shimDenyPath(line)
    if t.len > 0 and pathLike(t) and askCoveredPath(t): return t
  let initialCwd = resolveRawPath(getCurrentDir())
  let stmts = collectShellStmts(cmd, initialCwd)
  var namedDenial = false
  # Phrase-anchored extraction first: the token before the denial
  # phrase is the denied path, not some earlier path-shaped token in
  # the same line (the bash `cmd.sh: line 4:` prefix names the wrapper
  # script, which an `ask /` floor happily classifies as ask-covered
  # and would shadow the real target).
  for line in rawOut.splitLines():
    if denialShaped(line):
      for phrase in denialPhrases:
        let (t, quoted) = pathBeforePhraseWithQuote(line, phrase)
        if t.len > 0:
          let hit = resolveAskCandidate(t, quoted, stmts, initialCwd)
          if hit.len > 0: return hit
          if denialNamesPath(t, quoted): namedDenial = true
  # Fallback: whole-line token scan for shapes the anchor misses
  # (path after the phrase, multi-line reports).
  for line in rawOut.splitLines():
    if denialShaped(line):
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
        if pathLike(t):
          let hit = resolveAskCandidate(t, false, stmts, initialCwd)
          if hit.len > 0: return hit
  # No denial line named a path: the command's parsed mutation target is
  # the only evidence left (a static binary or a shell shape printing a
  # bare strerror).
  if namedDenial: return ""
  for st in stmts:
    let mut = bashMutationInStmt(st.tokens)
    if mut.len > 0:
      let resolved = resolveRawPath(mut, st.dir)
      if resolved.len > 0 and askCoveredPath(resolved):
        if st.dir == initialCwd and (not isRelativeRawPath(mut) or pathLike(mut)):
          return mut
        return resolved
  ""

const noStrerrorPrefixes =
  ["cannot open: ", "cannot open file: ", "failed to open: ", "unable to open: "]
    ## Failure prefixes that name the path without a strerror (Nim's
    ## readFile raises "cannot open: <path> [IOError]"), matched
    ## case-insensitively.

proc cleanPathToken*(t: string): string =
  ## A path token scraped from an error line: the Nim `[IOError]`
  ## suffix, wrapping quotes and trailing separators removed. The
  ## token may contain spaces (an unquoted path), so the caller takes
  ## the whole remainder of the line.
  var t = t.strip
  let br = t.find('[')
  if br > 0: t = t[0 ..< br].strip
  if t.len >= 2 and t[0] in {'\'', '"'} and t[^1] == t[0]:
    t = t[1 ..< ^1]
  while t.len > 1 and t[^1] in {':', ','}:
    t.setLen(t.len - 1)
  t

proc allCandidateDirs(t: string; stmts: openArray[ShellStmt];
    initialCwd: string): seq[string] =
  if not isRelativeRawPath(t):
    return @[""]
  let tiers = candidateDirTiers(t, stmts, initialCwd)
  for d in tiers.exact: addUniqueDir(result, d)
  for d in tiers.prefix: addUniqueDir(result, d)
  for d in tiers.cdDirs: addUniqueDir(result, d)
  addUniqueDir(result, initialCwd)

proc extractNoStrerrorAskPath*(rawOut: string; cmd = ""): string =
  ## The ask-covered path behind a strerror-less open failure (Nim's
  ## `cannot open: <path> [IOError]`), for the platforms and binaries
  ## where no shim ran (Windows, static executables). The parent checks
  ## from outside the fence that the path really exists: a missing
  ## file is a genuine ENOENT the ask gate must not redeem.
  let initialCwd = resolveRawPath(getCurrentDir())
  let stmts = if cmd.len > 0: collectShellStmts(cmd, initialCwd) else: @[]
  for line in rawOut.splitLines():
    let lo = line.toLowerAscii
    for pfx in noStrerrorPrefixes:
      let i = lo.find(pfx)
      if i >= 0:
        let p = cleanPathToken(line[i + pfx.len ..^ 1])
        let looksLikePath = pathLike(p)
        if p.len > 0 and (looksLikePath or barePathToken(p)):
          for d in allCandidateDirs(p, stmts, initialCwd):
            let resolved = resolveRawPath(p, d)
            if resolved.len > 0 and (fileExists(resolved) or dirExists(resolved)) and
                askCoveredPath(resolved):
              if d.len == 0 or (d == initialCwd and looksLikePath):
                return p
              return resolved
  ""

proc extractWindowsEisdirPath*(rawOut: string; cmd = ""):
    tuple[askPath: string, hardDenied: bool] =
  ## MSYS2 / Git-Bash on Windows translates `STATUS_ACCESS_DENIED` to
  ## `EISDIR` (`Is a directory`) when a sandboxed command tries to write
  ## (`>` or `touch`) an existing regular file inside an ungranted
  ## directory. Check from the unsandboxed parent whether the named path
  ## is actually a regular file on disk (`fileExists and not dirExists`):
  ## genuine directory errors never match, an ask-covered regular file
  ## triggers the ask gate, and a hard-denied/readonly regular file flags
  ## `hardDenied` so the deny hint fires instead of confusing the model.
  let initialCwd = resolveRawPath(getCurrentDir())
  let stmts = if cmd.len > 0: collectShellStmts(cmd, initialCwd) else: @[]
  let rules = canonicalRules(current)
  for line in rawOut.splitLines():
    let (t, _) = pathBeforePhraseWithQuote(line, "is a directory")
    let looksLikePath = pathLike(t)
    if t.len > 0 and (looksLikePath or barePathToken(t)):
      for d in allCandidateDirs(t, stmts, initialCwd):
        let resolved = resolveRawPath(t, d)
        if resolved.len > 0 and fileExists(resolved) and not dirExists(resolved):
          let access = rules.checkPath(resolved)
          if access in {akAsk, akReadAsk}:
            let shown =
              if d.len == 0 or (d == initialCwd and looksLikePath): t
              else: resolved
            return (shown, false)
          elif access in {akDeny, akReadOnly}:
            result.hardDenied = true
            break

proc pathMentionedIn*(path, text: string): bool =
  ## Whether `text` (command or output) names `path` in any of its
  ## spellings: as given, canonical, display-contracted (`./x`,
  ## `~/y`, or `.\x`, `~\y` on Windows), MSYS drive spelling on Windows,
  ## or relative to the cwd. Also tolerates repeated `/` separators in
  ## `text` (e.g. `/home/u/Maildir//.mbsyncstate.lock`).
  if path.len == 0 or text.len == 0: return false
  if path in text: return true
  let r = resolveRawPath(path)
  if r.len == 0: return false
  if r in text: return true
  let collapsed = if "//" in text: collapseDoubleSlashes(text) else: ""
  if collapsed.len > 0 and r in collapsed: return true
  when defined(windows):
    let textLow = text.toLowerAscii
    let collapsedLow = if collapsed.len > 0: collapsed.toLowerAscii else: ""
    if r.toLowerAscii in textLow: return true
    let rSlashLow = r.replace('\\', '/').toLowerAscii
    if rSlashLow in textLow or
        (collapsedLow.len > 0 and rSlashLow in collapsedLow): return true
    let mp = toMsysDrivePath(r)
    if mp.len > 0:
      let mpLow = mp.toLowerAscii
      if mpLow in textLow or
          (collapsedLow.len > 0 and mpLow in collapsedLow): return true
  when defined(macosx):
    # Seatbelt reports canonical /private/{tmp,var,etc} paths while commands
    # and error output normally spell them /tmp, /var, /etc.
    for pfx in ["/private/tmp", "/private/var", "/private/etc"]:
      if r == pfx or r.startsWith(pfx & "/"):
        let short = r["/private".len ..^ 1]
        if short in text or (collapsed.len > 0 and short in collapsed):
          return true
  let d = askPathDisplay(path)
  if d.len > 0:
    if d in text or (collapsed.len > 0 and d in collapsed): return true
    when defined(windows):
      let dSlashLow = d.replace('\\', '/').toLowerAscii
      if d.toLowerAscii in textLow or dSlashLow in textLow or
          (collapsedLow.len > 0 and dSlashLow in collapsedLow):
        return true
  let cwd = getCurrentDir()
  when defined(windows):
    let cwdPrefix = (if cwd.endsWith(DirSep): cwd else: cwd & DirSep).toLowerAscii
    if r.toLowerAscii.startsWith(cwdPrefix):
      let rel = r[cwdPrefix.len ..^ 1]
      let relSlashLow = rel.replace('\\', '/').toLowerAscii
      if rel.toLowerAscii in textLow or relSlashLow in textLow or
          (collapsedLow.len > 0 and relSlashLow in collapsedLow):
        return true
  else:
    if r.startsWith(cwd & DirSep):
      let rel = r[cwd.len + 1 ..^ 1]
      if rel in text or (collapsed.len > 0 and rel in collapsed): return true
  false

proc pathExistsOnHost*(path: string): bool =
  ## Whether `path` exists as seen from the unsandboxed parent. A
  ## read or metadata probe of something that does not exist is a
  ## phantom (Seatbelt logs the OS's own misses), not an ask.
  let r = resolveRawPath(path)
  r.len > 0 and (fileExists(r) or dirExists(r))

proc hardDeniedEvent*(e: DenyEvent): bool =
  ## Whether `e` hit a rule no grant can lift: a write on a
  ## hard-deny or read-only path, or a read/exec on a hard-deny path. A
  ## `read` write is not hard-denied: that fence is what raises the
  ## next ask.
  if e.op == doMeta: return false
  let r = resolveRawPath(e.path)
  if r.len == 0: return false
  let access = canonicalRules(current).checkPath(r)
  access == akDeny or (access == akReadOnly and e.op == doWrite)

const opRank: array[DenyOpKind, int] = [0, 1, 2, 2, 2]
  ## Within one tier a write/exec/connect outranks a read, which outranks a
  ## metadata probe.

func hostMentionedIn*(host, text: string): bool =
  ## Whether `text` (command or output) names `host` (case-insensitively),
  ## or names its base domain when `host` is a subdomain (e.g. `google.com`
  ## in `curl -L https://google.com` redirecting to `www.google.com`).
  if host.len == 0 or text.len == 0: return false
  let loText = text.toLowerAscii
  let loHost = host.toLowerAscii.strip(leading = false, chars = {'.'})
  if loHost in loText: return true
  let dom = hostDomainComponent(loHost)
  if dom.startsWith("*.") and dom[2 .. ^1] in loText:
    return true
  false

const readOnlyProbeCmds = [
  "cat", "head", "tail", "wc", "ls", "dir", "stat", "file", "readlink",
  "realpath", "which", "where", "whereis", "type", "grep", "egrep", "fgrep",
  "rg", "diff", "cmp", "comm", "md5sum", "sha1sum", "sha256sum", "sha512sum",
  "shasum", "cksum", "sum", "b2sum", "xxd", "hexdump", "od", "strings", "nm",
  "objdump", "readelf", "ldd", "otool", "size", "tree", "du", "test", "[",
  "[[", "nl", "cut", "uniq", "bat"
]
  ## Commands that never write to file/directory arguments on their own
  ## (absent a shell output redirection): used only on the stderr-scraping
  ## fallback path where no structured deny events exist (Windows, static
  ## Linux binaries). Unknown or multi-purpose commands stay conservatively
  ## writable so a wrong guess never dead-ends into a readonly hard deny.

proc resolvedMutationPath(cmd: string): string =
  ## Canonical mutation target of `cmd`, resolved against the statement's
  ## `cd`-tracked working directory.
  let initialCwd = resolveRawPath(getCurrentDir())
  for st in collectShellStmts(cmd, initialCwd):
    let mut = bashMutationInStmt(st.tokens)
    if mut.len > 0:
      return resolveRawPath(mut, st.dir)
  ""

proc pathSharesAskScope(candidateCanon, targetCanon, targetRoot: string): bool =
  ## Whether `candidateCanon` lands on the same path or covering ask subtree
  ## as `targetCanon` (so a write to `candidateCanon` means granting
  ## `readonly` on `targetCanon` would block that write).
  if candidateCanon.len == 0 or targetCanon.len == 0:
    return false
  if pathRuleKey(candidateCanon) == pathRuleKey(targetCanon):
    return true
  if targetRoot.len > 0 and not isFilesystemRoot(targetRoot) and
      isPathUnder(candidateCanon, targetRoot):
    return true
  dirExists(targetCanon) and isPathUnder(candidateCanon, targetCanon)

proc targetHasMutation(stmts: openArray[ShellStmt];
    targetCanon, targetRoot: string): bool =
  ## Whether any statement in `stmts` mutates `targetCanon` or its ask scope.
  for st in stmts:
    let mut = bashMutationInStmt(st.tokens)
    if mut.len > 0:
      let mutCanon = resolveRawPath(mut, st.dir)
      if pathSharesAskScope(mutCanon, targetCanon, targetRoot):
        return true
  false

proc stmtRefsTarget(st: ShellStmt; targetCanon: string): bool =
  ## Whether any non-flag argument of `st` resolves to `targetCanon` or an
  ## ancestor directory of `targetCanon`.
  if targetCanon.len == 0:
    return false
  let startIdx = skipCmdPrefixes(st.tokens) + 1
  let wantKey = pathRuleKey(targetCanon)
  for i in startIdx ..< st.tokens.len:
    let raw = stripRedirectPrefix(st.tokens[i])
    if raw.len > 0 and not raw.startsWith("-"):
      let resolved = resolveRawPath(raw, st.dir)
      if resolved.len > 0 and (pathRuleKey(resolved) == wantKey or
          isPathUnder(targetCanon, resolved)):
        return true
  false

proc eventAskIsReadOnly(e: DenyEvent; askEvents: openArray[DenyEvent];
    cmd: string): bool =
  ## Whether a structured-event ask only requires `readonly` access: the
  ## winning event is not a write, no other ask-covered event for the same
  ## target/root is a write, and no parsed shell mutation targets it (e.g.
  ## `sed -i` reads before writing).
  if e.op == doWrite:
    return false
  let targetCanon = resolveRawPath(e.path)
  let targetRoot = askRuleRoot(e.path)
  for ev in askEvents:
    if ev.op == doWrite:
      let evCanon = resolveRawPath(ev.path)
      if pathSharesAskScope(evCanon, targetCanon, targetRoot):
        return false
  let stmts = collectShellStmts(cmd, resolveRawPath(getCurrentDir()))
  not targetHasMutation(stmts, targetCanon, targetRoot)

proc fallbackAskIsReadOnly(cmd, targetPath: string): bool =
  ## Whether a stderr-scraped ask (no structured deny events) clearly came
  ## from a pure read-only probe command with no mutation on `targetPath`.
  ## Conservative: unknown commands return false (`allow`).
  let targetCanon = resolveRawPath(targetPath)
  if targetCanon.len == 0:
    return false
  let targetRoot = askRuleRoot(targetCanon)
  let stmts = collectShellStmts(cmd, resolveRawPath(getCurrentDir()))
  if targetHasMutation(stmts, targetCanon, targetRoot):
    return false
  var candidateHeads: seq[string]
  var allHeads: seq[string]
  var sawDirChange = false
  for st in stmts:
    if unwrapShellInvocation(st.tokens).script.len == 0:
      if isDirChangeCmd(st.tokens):
        sawDirChange = true
      else:
        let idx = skipCmdPrefixes(st.tokens)
        if idx < st.tokens.len:
          let head = shellCmdBaseName(st.tokens[idx])
          allHeads.add head
          if stmtRefsTarget(st, targetCanon):
            candidateHeads.add head
  let heads = if candidateHeads.len > 0: candidateHeads else: allHeads
  if heads.len == 0:
    return sawDirChange
  for head in heads:
    if head notin readOnlyProbeCmds:
      return false
  true

func isSystemRuntimePath(path: string): bool =
  ## OS runtime / IPC trees (`/run`, `/var/run`) where libc, NSS,
  ## systemd, dbus, and resolvers routinely probe sockets and state
  ## directories in the background. Uncorroborated read probes there
  ## are optional plumbing, not user data the command failed to read;
  ## explicit references (tiers 1-2) and writes/execs (tier 3) still
  ## ask normally.
  when defined(posix):
    path == "/run" or path.startsWith("/run/") or
      path == "/var/run" or path.startsWith("/var/run/")
  else:
    false

proc isPassiveReadProbe(e: DenyEvent): bool =
  ## Whether an uncorroborated read (`doRead`, neither named in the
  ## command nor in its output) is a passive discovery/runtime probe
  ## that stays a quiet notice (`avOptionalNotice`) instead of being
  ## promoted to an ask card when the command exits non-zero for an
  ## unrelated reason:
  ## - directory enumeration (`opendir`, or `open`/`openat` on an
  ##   existing directory — e.g. `libnss_systemd` scanning
  ##   `/run/systemd/userdb`, or a library scanning plugin/font dirs);
  ## - uncorroborated reads under OS runtime trees (`/run`, `/var/run`).
  ## Explicit `chdir` is excluded so a failing directory change can
  ## still ask.
  if e.op != doRead: return false
  let r = resolveRawPath(e.path)
  if isSystemRuntimePath(e.path) or (r.len > 0 and isSystemRuntimePath(r)):
    return true
  if e.call == "opendir":
    return true
  if e.call in ["open", "open64", "openat", "openat64", "file-read-data"] and
      r.len > 0 and dirExists(r):
    return true
  false

func isPassiveWriteProbe(e: DenyEvent): bool =
  ## Whether an uncorroborated write (`doWrite`, neither named in the
  ## command nor in its output) is an opportunistic runtime cache write
  ## that stays a quiet notice (`avOptionalNotice`) instead of popping
  ## an ask card or masking a real write denial:
  ## - Python bytecode cache (`__pycache__`, `*.pyc`) written lazily
  ##   when importing modules from a `read`-covered library directory.
  if e.op != doWrite: return false
  let norm = e.path.replace('\\', '/')
  norm.endsWith("/__pycache__") or "/__pycache__/" in norm

const remoteShellCmds = [
  "ssh", "mosh", "sftp", "scp", "autossh", "sshpass", "plink", "putty"]
  ## Clients that run a command on another host and relay that host's
  ## stderr verbatim.

func isRemoteShellCmd(toks: openArray[string]): bool =
  ## Whether a shell statement invokes a remote session client: the
  ## command word past `VAR=val`/`builtin`/`env` prefixes and
  ## `timeout`/`nice`/`nohup`/`sudo` wrappers, with any `*ssh` wrapper
  ## script (`vmssh`, `autossh`) counting alongside stock `ssh`.
  var i = skipCmdPrefixes(toks)
  while i < toks.len:
    let head = shellCmdBaseName(toks[i])
    if head in ["timeout", "nice", "nohup", "sudo", "ionice", "stdbuf"]:
      inc i
      while i < toks.len and toks[i].startsWith("-"): inc i
      if head == "timeout" and i < toks.len: inc i
      continue
    return head in remoteShellCmds or (head.len > 3 and head.endsWith("ssh"))
  false

proc invokesRemoteShell(cmd: string): bool =
  for st in collectShellStmts(cmd, resolveRawPath(getCurrentDir())):
    if isRemoteShellCmd(st.tokens): return true
  false

proc scrapedPathAnchoredLocally(path: string): bool =
  ## Whether a text-scraped denial names something this host has: the
  ## path itself, or an existing ancestor directory below the filesystem
  ## root (a write grant lands on the nearest existing one). A path with
  ## no such anchor cannot have been denied by this host's fence, and no
  ## grant on it could lift anything.
  let r = resolveRawPath(path)
  if r.len == 0: return false
  if fileExists(r) or dirExists(r): return true
  var cur = parentDir(r)
  while cur.len > 0:
    if dirExists(cur): return not isFilesystemRoot(cur)
    let next = parentDir(cur)
    if next == cur: break
    cur = next
  false

proc scrapedAskCredible(cmd, path: string): bool =
  ## Whether a denial line scraped from a command's output is evidence of
  ## a LOCAL fence denial, the only kind the ask card's grant can lift.
  ## Two shapes reach the text-scrape fallback without one: a remote
  ## session (`ssh` relays the remote host's stderr, so its denial lines
  ## name paths on the machine it connected to, not this one) and
  ## denial-shaped text a command merely printed (a source file, a build
  ## log). The local fence's own denials arrive as structured events and
  ## never need the scrape, so a remote client in the command is
  ## disqualifying and the path must be anchored on this host.
  if invokesRemoteShell(cmd): return false
  scrapedPathAnchoredLocally(path)

proc detectAskNecessity*(cmd, rawOut: string; code: int;
    events: openArray[DenyEvent]; semanticExit = false;
    allowedConnects = 0): AskVerdict =
  ## Whether a finished sandboxed bash command needs the user's ask
  ## to proceed, and for which path or host. Structured deny events (the
  ## shim's log, Seatbelt's log, and the wall proxy's capture) are ranked
  ## into tiers by how well the command corroborates them:
  ## 1. the path appears in the output (a stderr line named it);
  ## 2. the path appears in the command, or is its parsed mutation
  ##    target;
  ## 3. a write or exec was denied (the command could not have been
  ##    trying to do nothing; asks even on exit 0 or semantic exit so
  ##    piped commands like `vdirsyncer sync 2>&1 | tail -20` that mask
  ##    the producer's exit code and omit the path still trigger the ask
  ##    gate);
  ## 4. a read of an existing ask-covered file, uncorroborated (on macOS
  ##    the traversal probe of the ask-coverage DIRECTORY stands in for it:
  ##    Seatbelt denies the metadata lookup before the read is attempted).
  ## Passive read probes (uncorroborated directory enumerations such as
  ## `opendir`, and uncorroborated reads under OS runtime trees like
  ## `/run`) and passive write probes (Python `__pycache__` bytecode
  ## cache writes) are held aside from tiers 3-4 so they never trigger
  ## spurious ask cards or mask a real denial.
  ## Phantom probes of nonexistent paths are dropped first, and a
  ## denial that hit a hard rule instead of an ask is reported as
  ## `hardDenied` for the policy hint.
  ##
  ## Host denials (`doConnect`) from the wall proxy are explicit network
  ## connection attempts: on a failing command (or when zero connections
  ## succeeded, e.g. plain-HTTP 403 where `curl` exits 0), an ask-covered
  ## host asks immediately (outranking uncorroborated file probes like
  ## `~/.curlrc`); on a succeeding command that already connected
  ## elsewhere, an uncorroborated background host (like Windows OCSP)
  ## becomes an `avOptionalNotice` instead of a prompt.
  if not active or not sandboxEnabled: return
  var hardDenied = false
  var hardDeniedHost = false
  var askEvents: seq[DenyEvent]
  var askHostEvents: seq[DenyEvent]
  for e in events:
    if e.op == doConnect:
      if e.host.len == 0: continue
      let acc = checkRawHostAccess(e.host, e.port)
      if acc == akAsk:
        askHostEvents.add e
      elif acc == akDeny:
        hardDenied = true
        hardDeniedHost = true
      continue
    if e.path.len == 0: continue
    # Device nodes are the fence's own business (a shell probing
    # /dev/tty is not a path the user could meaningfully grant).
    if e.path.startsWith("/dev/"): continue
    # A sub-path ask/deny mount mask returns ENOENT for files hidden
    # inside the empty tmpfs; only accept ENOENT when the unsandboxed
    # parent confirms the path (or parent dir for a write) exists on
    # disk so genuine missing-file ENOENT never triggers an ask.
    if e.err == "No such file or directory":
      if e.op == doWrite:
        let r = resolveRawPath(e.path)
        if r.len == 0 or (not fileExists(r) and not dirExists(r) and
                          not dirExists(parentDir(r))):
          continue
      elif not pathExistsOnHost(e.path):
        continue
    elif e.op in {doMeta, doRead} and not pathExistsOnHost(e.path):
      continue
    if askCoveredPath(e.path, forWrite = e.op == doWrite):
      askEvents.add e
    elif hardDeniedEvent(e) and
        (code != 0 or pathMentionedIn(e.path, rawOut) or
         pathMentionedIn(e.path, cmd)):
      hardDenied = true

  var corrHostEv: DenyEvent
  var hasCorrHost = false
  var anyHostEv: DenyEvent
  var hasAnyHost = false
  for e in askHostEvents:
    if not hasAnyHost:
      anyHostEv = e
      hasAnyHost = true
    if not hasCorrHost and
        (hostMentionedIn(e.host, cmd) or hostMentionedIn(e.host, rawOut)):
      corrHostEv = e
      hasCorrHost = true

  when defined(macosx):
    var metaProbe = ""
  var passiveProbe = ""
  var best: array[1 .. 4, DenyEvent]
  var hasTier: array[1 .. 4, bool]
  let mutResolved = if askEvents.len > 0: resolvedMutationPath(cmd) else: ""
  # SSH lists missing default identities even when it connects. Those
  # diagnostics alone don't make an optional read necessary.
  var evidence = rawOut
  if askEvents.len > 0 and (code == 0 or semanticExit) and "no such identity: " in rawOut:
    evidence = ""
    for line in rawOut.splitLines:
      if line.startsWith("no such identity: ") and
          line.endsWith(": No such file or directory"): continue
      evidence.add line & "\n"
  # Seatbelt denies the traversal metadata lookup of the parent directory
  # before the read of the file inside it is attempted, so `cat
  # ext/b.txt` can report a metadata event for `ext` and nothing for the
  # file. The ask belongs to the path the command named (the shell's
  # denial line repeats it), not to the whole directory: retarget such an
  # event when the output names an ask-covered path under it.
  block:
    let named = deniedAskPath(cmd, rawOut)
    if named.len > 0:
      let r = resolveRawPath(named)
      for i in 0 ..< askEvents.len:
        let e = askEvents[i]
        if e.op != doMeta: continue
        let d = resolveRawPath(e.path)
        if d.len == 0 or d == r or not dirExists(d): continue
        if isPathUnder(r, d):
          askEvents[i].path = named
  for e in askEvents:
    let tier = if pathMentionedIn(e.path, evidence): 1
      elif pathMentionedIn(e.path, cmd) or
           (mutResolved.len > 0 and mutResolved == resolveRawPath(e.path)): 2
      elif e.op in {doWrite, doExec}:
        if isPassiveWriteProbe(e):
          if passiveProbe.len == 0:
            passiveProbe = e.path
          0
        else:
          3
      elif e.op == doRead:
        if isPassiveReadProbe(e):
          if passiveProbe.len == 0:
            passiveProbe = e.path
          0
        else:
          4
      else: 0
    if tier == 0:
      when defined(macosx):
        # Seatbelt denies the traversal probe of an ask-covered DIRECTORY
        # before the read inside it is attempted (`cd vault && cat k.txt`
        # dies on the metadata lookup of `vault`), so a successful command
        # that only probed the directory reports no read at all. Remember
        # it for the skipped-access notice the success path paints; it
        # never becomes a question, so a stray `ls` cannot pop a card.
        if metaProbe.len == 0 and e.op == doMeta and
            dirExists(resolveRawPath(e.path)):
          metaProbe = e.path
      continue
    # Within tiers 1..3 (corroborated or write/exec denials), keep the
    # first failure on equal opRank so a batch tool failing on a parent dir
    # and its subdirectories asks for the primary/first error first; within
    # tier 4 (uncorroborated reads), let a later read override an early
    # startup probe.
    let beats =
      if not hasTier[tier]: true
      elif tier <= 3: opRank[e.op] > opRank[best[tier].op]
      else: opRank[e.op] >= opRank[best[tier].op]
    if beats:
      best[tier] = e
      hasTier[tier] = true

  template askPath(e: DenyEvent): AskVerdict =
    AskVerdict(kind: avAsk, path: e.path,
               readOnly: eventAskIsReadOnly(e, askEvents, cmd),
               hardDenied: hardDenied)

  template fallbackAsk(p: string): AskVerdict =
    AskVerdict(kind: avAsk, path: p,
               readOnly: fallbackAskIsReadOnly(cmd, p),
               hardDenied: hardDenied)

  template askHost(e: DenyEvent): AskVerdict =
    AskVerdict(kind: avAsk, isHost: true, host: e.host, port: e.port,
               hardDenied: hardDenied)

  if code == 0 or semanticExit:
    if hasTier[1]: return askPath(best[1])
    if hasCorrHost: return askHost(corrHostEv)
    if hasTier[2]: return askPath(best[2])
    if hasAnyHost and allowedConnects == 0: return askHost(anyHostEv)
    if hasTier[3] and not hardDeniedHost: return askPath(best[3])
    if denialShaped(rawOut):
      let p = deniedAskPath(cmd, rawOut)
      if p.len > 0 and scrapedAskCredible(cmd, p): return fallbackAsk(p)
      if p.len == 0: hardDenied = true
    when defined(windows):
      let eisdir = extractWindowsEisdirPath(rawOut, cmd)
      if eisdir.askPath.len > 0 and scrapedAskCredible(cmd, eisdir.askPath):
        return AskVerdict(kind: avAsk, path: eisdir.askPath, hardDenied: hardDenied)
      if eisdir.hardDenied: hardDenied = true
    if hasAnyHost:
      return AskVerdict(kind: avOptionalNotice, isHost: true,
                        host: anyHostEv.host, port: anyHostEv.port,
                        hardDenied: hardDenied)
    if hasTier[4]:
      return AskVerdict(kind: avOptionalNotice, path: best[4].path,
                        hardDenied: hardDenied)
    if passiveProbe.len > 0:
      return AskVerdict(kind: avOptionalNotice, path: passiveProbe,
                        hardDenied: hardDenied)
    when defined(macosx):
      if metaProbe.len > 0:
        return AskVerdict(kind: avOptionalNotice, path: metaProbe,
                          hardDenied: hardDenied)
    return AskVerdict(hardDenied: hardDenied)

  if hasTier[1]: return askPath(best[1])
  if hasCorrHost: return askHost(corrHostEv)
  if hasTier[2]: return askPath(best[2])
  if hasAnyHost: return askHost(anyHostEv)
  if hardDeniedHost:
    # A network connection hit an explicit hard-deny host rule: don't fall
    # through to uncorroborated startup file probes (e.g. libcurl probing
    # ~/.ssh/known_hosts or ~/.curlrc).
    return AskVerdict(hardDenied: true)
  for tier in 3 .. 4:
    if hasTier[tier]: return askPath(best[tier])
  if denialShaped(rawOut):
    let p = deniedAskPath(cmd, rawOut)
    if p.len > 0 and scrapedAskCredible(cmd, p): return fallbackAsk(p)
    if p.len == 0: return AskVerdict(hardDenied: true)
  when defined(windows):
    let eisdir = extractWindowsEisdirPath(rawOut, cmd)
    if eisdir.askPath.len > 0 and scrapedAskCredible(cmd, eisdir.askPath):
      return AskVerdict(kind: avAsk, path: eisdir.askPath, hardDenied: hardDenied)
    if eisdir.hardDenied: return AskVerdict(hardDenied: true)
  let p = extractNoStrerrorAskPath(rawOut, cmd)
  if p.len > 0 and scrapedAskCredible(cmd, p): return fallbackAsk(p)
  if passiveProbe.len > 0 and not hardDenied:
    return AskVerdict(kind: avOptionalNotice, path: passiveProbe)
  AskVerdict(hardDenied: hardDenied)

proc nodeExistsOnHost(path: string): bool =
  ## Whether anything at all sits at `path`: a regular file, a directory,
  ## or a special node (`/dev/null`, a fifo, a socket). `fileExists` and
  ## `dirExists` answer the first two only, so a device node reads as
  ## "not there yet" and a widen-to-parent grant turns `ask /dev/null`
  ## into `allow /dev`: every device node on the box, for a path that
  ## exists and needs no parent write at all.
  when defined(posix):
    var st: Stat
    stat(path.cstring, st) == 0
  else:
    fileExists(path) or dirExists(path) or symlinkExists(path)

proc nearestExistingParentDir(resolved: string): string =
  ## Nearest existing ancestor directory of a not-yet-existing canonical
  ## path, or "" when walking up hits a filesystem root (`/` or `C:\`).
  var cur = parentDir(resolved)
  while cur.len > 0:
    if dirExists(cur):
      return if isFilesystemRoot(cur): "" else: cur
    let next = parentDir(cur)
    if next == cur: break
    cur = next
  ""

var sessionGrantRules*: seq[string]
  ## Rule lines (`allow /path`, `deny host:port`) granted during this session.
  ## Carried across a detach/promote handoff in the sidecar so the new owner
  ## sees the same session-scoped grants; cleared when the session ends.

proc sessionGrantsSnapshot*(): seq[string] = sessionGrantRules

proc clearSessionGrants*() = sessionGrantRules.setLen 0

proc noteSessionGrant(rule: string) =
  let line = rule.strip
  if line.len > 0 and line notin sessionGrantRules:
    sessionGrantRules.add line

proc grantAskAccess*(target: string; access: AccessKind;
    widenMissing = false): bool

proc applySessionGrantRule*(ruleLine: string): bool =
  ## Re-apply one sidecar grant line (`allow /p`, `readonly /p`, `deny /p`,
  ## `ask /p`, or host forms) into the current directory's policy.
  let line = ruleLine.strip
  if line.len == 0: return false
  let sp = line.find(' ')
  let word = if sp < 0: line else: line[0 ..< sp]
  let target = if sp < 0: "" else: line[sp + 1 .. ^1].strip
  if target.len == 0: return false
  let access =
    case word
    of "allow": akWritable
    of "readonly": akReadOnly
    of "read": akReadAsk
    of "deny": akDeny
    of "ask": akAsk
    else: return false
  let ok = grantAskAccess(target, access)
  if ok: noteSessionGrant(line)
  ok

proc grantRuleLine(f, cwd: string; word, target: string): string =
  ## The exact rule line `appendRule` landed for `target`, for sidecar
  ## capture.
  for raw in policyLinesOf(f):
    let line = raw.strip
    if line.startsWith(word & " "):
      let rest = line[word.len + 1 .. ^1].strip
      if targetKey(rest, cwd) == targetKey(target, cwd):
        return line
  ""

proc grantAskAccess*(target: string; access: AccessKind;
    widenMissing = false): bool =
  ## Persist `<verb> <target>` into the current directory's policy file
  ## and reload, so the grant outlives the session and the retried bash
  ## child (which re-reads the file at launch) enforces it. Accepting or
  ## denying an ask is a sandbox edit for the current directory: when
  ## cwd has no policy file yet (even if an ancestor policy or the user
  ## file `~/.config/3code/sandbox` exists), materialize cwd's
  ## `.3code/sandbox` as a copy of the active cascaded policy (or the
  ## built-in default) first, so the change only applies to cwd and
  ## never mutates an ancestor or user/system policy file.
  ##
  ## When the ask rule that caused the denial names the granted target -
  ## the exact answer, or the ask root a widened grant lands on - that
  ## rule flips to the new access in its own line position: rewriting
  ## what the user wrote, not re-stacking it, so rules below it keep
  ## their last word. Any other covering rule keeps its meaning, so the
  ## new rule appends at the end. False means "no write, treat as
  ## denied".
  let cwd = getCurrentDir()
  let f = repoPolicyPath(cwd)
  if not fileExists(f):
    if not ensureRepoPolicy(cwd): return false
  let resolved = resolveRawPath(target)
  let rootRule = coveringAskRule(resolved)
  let root = rootRule.path
  let exact = resolved.len > 0 and pathRuleKey(root) == pathRuleKey(resolved)
  # An allow or readonly grant under a directory ask rule must land on
  # the root itself: on Linux the ask DIRECTORY is enforced with a mount
  # mask over the whole subtree and no subpath rule pierces it, so the
  # narrowed grant persists but the retry is denied anyway - permission
  # chosen, access still denied. The root is the narrowest grant that
  # lifts the fence, so a grant whose target sits strictly inside the ask
  # root widens to the root (the deny answer keeps its file scope: a hard
  # file deny needs no fence to lift). `read` needs no such
  # widening: its fence is a read-only grant the backends let a subpath
  # rule pierce. A filesystem root (`ask /`,
  # `ask *:\`, `ask C:\`, `ask \\host\share`) is exempt: widening to it
  # would grant the whole drive or machine.
  var grantPath = target
  if not exact and rootRule.access == akAsk and
      access in {akWritable, akReadOnly, akReadAsk} and
      not isFilesystemRoot(root) and dirExists(root):
    grantPath = root
  elif widenMissing and not exact and access == akWritable and
      resolved.len > 0 and not nodeExistsOnHost(resolved):
    # OS-level bash backends (Landlock on Linux, NTFS ACLs on Windows)
    # cannot attach a write rule to a file that does not exist yet, and
    # creating the file requires write access on its existing parent
    # directory. Under `ask /` the root check above deliberately skips
    # widening to `/`, so widen to the nearest existing ask-covered
    # ancestor directory instead (never to a filesystem root, and never
    # over an explicit readonly/deny parent).
    let parent = nearestExistingParentDir(resolved)
    if parent.len > 0 and
        canonicalRules(current).checkPath(parent) in {akAsk, akReadAsk}:
      grantPath = parent
  let before = policyLinesOf(f)
  # A grant whose target IS the rule that denied - the exact answer, or
  # the widened ask root, which is by construction that rule's own target -
  # rewrites the rule in its own line. Appending it instead would move the
  # allow below every rule that follows the ask rule, so a deny nested
  # under the ask subtree would outrank a grant the user aimed at one
  # path.
  let inPlace = resolved.len > 0 and root.len > 0 and
    pathRuleKey(grantPath) == pathRuleKey(root)
  result =
    if inPlace: appendRule(f, grantPath, access)
    else: appendRule(f, grantPath, access, atEnd = true)
  if result:
    # The path the rule actually landed on: a widened grant names the
    # ask root, and the receipt/marker must match the file, not the
    # answer's literal target.
    lastGrantDisplay = askPathDisplay(if exact: target else: grantPath)
    noteRuleChange(before, policyLinesOf(f))
    let word = case access
      of akDeny: "deny"
      of akReadOnly: "readonly"
      of akReadAsk: "read"
      of akWritable: "allow"
      of akAsk: "ask"
    let landed = grantRuleLine(f, cwd, word, grantPath)
    if landed.len > 0: noteSessionGrant(landed)
    current = loadPolicy(cwd)
    syncWallProxyPolicy(cwd)

proc grantAskHostAccess*(target: string; access: AccessKind;
    host: string; port: uint16): bool =
  ## Persist `<verb> <target>` for a hostname ask into the current
  ## directory's policy file, reload, and push to the wall proxy. Flips
  ## an exact covering `ask` rule in-place (e.g. `ask foo.example.org` or
  ## `ask *.example.org` when granting `*.example.org`); appends at the
  ## end when covered by a broader rule (`ask %` or `ask *.example.org`
  ## when granting a single subdomain).
  let cwd = getCurrentDir()
  let f = repoPolicyPath(cwd)
  if not fileExists(f):
    if not ensureRepoPolicy(cwd): return false
  let rule = askHostRule(host, port)
  let ruleTarget =
    if rule.found: formatHostTarget(rule.host, rule.port) else: ""
  let inPlace = rule.found and not isAllHosts(rule.host) and
    targetKey(target, cwd) == targetKey(ruleTarget, cwd)
  let before = policyLinesOf(f)
  result =
    if inPlace: appendRule(f, target, access)
    else: appendRule(f, target, access, atEnd = true)
  if result:
    lastGrantDisplay = target
    noteRuleChange(before, policyLinesOf(f))
    let word = case access
      of akDeny: "deny"
      of akReadOnly: "readonly"
      of akReadAsk: "read"
      of akWritable: "allow"
      of akAsk: "ask"
    let landed = grantRuleLine(f, cwd, word, target)
    if landed.len > 0: noteSessionGrant(landed)
    current = loadPolicy(cwd)
    syncWallProxyPolicy(cwd)

proc grantAskAllowHost*(target, host: string; port: uint16): bool =
  grantAskHostAccess(target, akWritable, host, port)

proc grantAskAllow*(target: string; widenMissing = false): bool =
  ## `grantAskAccess` for the allow answer: the denied path (or its
  ## covering ask root, or nearest existing ask-covered parent directory
  ## when `widenMissing` is set for an OS-level bash write of a
  ## not-yet-existing path) becomes writable.
  grantAskAccess(target, akWritable, widenMissing = widenMissing)

proc grantAskReadAsk*(target: string): bool =
  ## `grantAskAccess` for a read ask - the default answer when a read
  ## was what the fence blocked: the denied path (or its covering
  ## non-root directory ask root) becomes readable, and a later write
  ## there asks again instead of hitting a hard readonly denial.
  grantAskAccess(target, akReadAsk)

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
  syncWallProxyPolicy(getCurrentDir())
  noteRuleChange(before, policyLinesOf(sandboxFile))
  "sandbox updated: edited " & sandboxFile


# ------------------------------------------------------- rule executor
#
# `:a ./x`, `:sandbox allow ./x` and `:f @^` all end in the same place:
# resolve the target, write or clear the rule, reload, and report what
# actually changed. The REPL dispatcher and the waiting ask both call
# this, so an ask-time edit and an idle one cannot drift apart.

type
  SandboxApply* = object
    ok*: bool
    error*: string       ## user-facing error; `ok` is false when set
    message*: string     ## the model-facing note ("sandbox allow ./x")
    receipt*: string     ## a status line when the operation has no diff
    diff*: tuple[removed, added: seq[string]]
    changed*: bool       ## the reloaded policy differs from the snapshot
    addedAllow*: bool    ## the change added at least one allow rule
    addedReadOnly*: bool ## the change added at least one readonly rule

proc ruleKeys*(f: string): seq[string] =
  ## The policy's rules as ordered identities: verb plus the canonical
  ## target key, one entry per line. Comments, blank lines and whitespace
  ## drop out, so an edit that only touches those is not a change; two
  ## spellings of one rule collapse to one identity, while a second
  ## identical `allow ./x` counts as one more rule (multiplicity).
  let dir = getCurrentDir()
  for raw in policyLinesOf(f):
    let line = raw.strip
    if line.len == 0 or line[0] == '#': continue
    let sp = line.find(Whitespace)
    let verb = if sp < 0: line else: line[0 ..< sp]
    if verb notin RuleVerbs: continue
    let target = if sp < 0: "" else: line[sp+1 .. ^1].strip
    result.add verb & "\x00" & targetKey(target, dir)

func addedRuleWithPrefix(before, after: seq[string]; prefix: string): bool =
  ## Whether `after` holds more rules starting with `prefix` than `before`,
  ## matched by identity and multiplicity.
  for i in 0 ..< after.len:
    if after[i].startsWith(prefix):
      var had = 0
      for b in before:
        if b == after[i]: inc had
      var now = 0
      for j in 0 .. i:
        if after[j] == after[i]: inc now
      if now > had: return true
  false

proc addedAllowRule*(before, after: seq[string]): bool =
  ## Whether `after` holds more `allow` rules than `before`, matched by
  ## identity and multiplicity: an allow added next to other edits counts,
  ## removing a deny alone does not.
  addedRuleWithPrefix(before, after, "allow\x00")

proc addedReadOnlyRule*(before, after: seq[string]): bool =
  ## Whether `after` holds more read-flavoured rules (`readonly` or
  ## `read`) than `before`, matched by identity and multiplicity: both
  ## are the grant a read ask's card takes.
  addedRuleWithPrefix(before, after, "readonly\x00") or
    addedRuleWithPrefix(before, after, "read\x00")

proc resolveSandboxArg*(arg: string; askShown: string):
    tuple[ok: bool, path, error: string] =
  ## Resolve a rule command's argument to the target it applies to.
  ## `@^` names the sandbox ask the caller is answering (`askShown`); from
  ## the idle prompt it falls back to the most recent ask this session
  ## named. `@d` is the same token under its legacy spelling. The whole
  ## argument is the path - it is substituted, never reparsed - so a path
  ## with spaces arrives intact.
  let a = arg.strip
  if a == "@^" or a == "@d":
    let shown = if askShown.len > 0: askShown else: lastAskDisplayPath()
    if shown.len == 0:
      return (false, "", "no sandbox ask yet: " & a &
        " is the last path an ask requested")
    return (true, shown, "")
  if a.len == 0:
    return (false, "", "missing path")
  (true, a, "")

proc dynamicTargetError*(target: string): string =
  ## Why `target` cannot be written as a `$var` rule, or "" when it can
  ## (or is not a dynamic target at all). An unknown token, or a `$repo`
  ## with no git repository above the cwd, is an error rather than a
  ## silently dead rule in the policy file.
  let t = target.strip()
  let (isDyn, name, _) = splitDynamicTarget(t)
  if not isDyn: return ""
  if name notin DynamicVars:
    var known: seq[string]
    for v in DynamicVars: known.add "$" & v
    return "unknown dynamic directory: $" & name & " (known: " &
      known.join(", ") & ")"
  let (ok, _) = expandDynamicPath(t, getCurrentDir())
  if ok: return ""
  if name == "repo":
    return "$repo needs a git repository: no .git found in " &
      getCurrentDir() & " or any parent directory"
  "cannot resolve $" & name & " on this system"

proc applySandboxCmd*(cmd: SandboxCmd; askShown = ""): SandboxApply =
  ## Apply one parsed policy operation and report what it did. The caller
  ## owns every byte it shows: the model-facing `message`, the diff
  ## receipt and the status `receipt`, each emitted once.
  let sf = sandboxPathInCwd()
  if cmd.verb == svEdit:
    if not fileExists(sf) and not ensureRepoPolicy(getCurrentDir()):
      return SandboxApply(error: "could not create sandbox file at " & sf)
    let before = ruleKeys(sf)
    let status = editPolicy(sf)
    if status.startsWith("error:"):
      # Keep the editor's own wording, prefix included: it is what the
      # prompt printed before the executor existed. A failing editor may
      # still have written the file, so reload: the active policy and the
      # disk never disagree, whatever the caller reports.
      current = loadPolicy(getCurrentDir())
      syncWallProxyPolicy(getCurrentDir())
      return SandboxApply(error: status)
    let after = ruleKeys(sf)
    result.ok = true
    result.receipt = status
    result.diff = lastRuleDiff
    result.changed = before != after
    result.addedAllow = addedAllowRule(before, after)
    result.addedReadOnly = addedReadOnlyRule(before, after)
    return
  let (rok, target, rerr) = resolveSandboxArg(cmd.arg, askShown)
  if not rok: return SandboxApply(error: rerr)
  # The argument is resolved first, then scope widening applies:
  # `:f @^` names the ask path's directory or the ask host's entire domain.
  let path = if cmd.dir: expandScopeTarget(target) else: target
  if cmd.verb == svClear:
    if not removeRule(sf, path):
      return SandboxApply(error: "no sandbox rule for " & path & " in " & sf)
    result.ok = true
    result.changed = true
    result.message = "sandbox clear " & path
    result.diff = lastRuleDiff
    return
  let dynErr = dynamicTargetError(path)
  if dynErr.len > 0: return SandboxApply(error: dynErr)
  if not fileExists(sf) and not ensureRepoPolicy(getCurrentDir()):
    return SandboxApply(error: "could not write sandbox file at " & sf)
  # Snapshot AFTER materialization: a first-ever edit materializes the
  # whole baseline, and only what this operation adds is its change.
  let before = ruleKeys(sf)
  let access =
    case cmd.verb
    of svAllow: akWritable
    of svReadonly: akReadOnly
    of svReadAsk: akReadAsk
    of svAsk: akAsk
    of svDeny: akDeny
    else: akDeny
  if not appendRule(sf, path, access):
    return SandboxApply(error: "could not write sandbox file at " & sf)
  let after = ruleKeys(sf)
  result.ok = true
  result.diff = lastRuleDiff
  result.changed = before != after
  result.addedAllow = addedAllowRule(before, after)
  result.addedReadOnly = addedReadOnlyRule(before, after)
  result.message = "sandbox " & $cmd.verb & " " & path
