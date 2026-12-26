## Entry point and outer REPL loop.
##
## `main` parses CLI args, sets up the session, and runs the interactive loop.
## `turns.runTurns` is the inner driver: it calls the model, dispatches
## tool calls, updates the session, and handles compaction - repeating until
## the model emits no tool calls.
##
## Module graph overview::
##
##   threecode (entry)
##     ├── turns        turn lifecycle + API/tool orchestration
##     ├── api          HTTP + SSE streaming + spinner
##     ├── actions      tool_call JSON → Action → execute
##     ├── compact      supersede elision + LLM summarization
##     ├── session      .3log persistence (save + load)
##     ├── display      terminal rendering (markdown, token bar, replays)
##     ├── ui           REPL :commands + provider wizard
##     ├── config       config file parse + profile resolution
##     ├── prompts      KnownGoodCombos + per-family (prompt, tools)
##     ├── shell        shell command parsing for the read cache
##     ├── web          native web search + URL fetch
##     ├── update       background auto-update
##     ├── fatprompt    volatile prompt/token/ticker state and frame bytes
##     ├── util         string utils, ANSI palette, markdown helpers
##     ├── types        shared types + globals
##     └── minline      readline-style input

import std/[atomics, json, locks, options, os, parseopt, strformat, strutils,
  tables, terminal, times]
import std/exitprocs
when defined(posix):
  import std/posix
import threecode/runtime
import threecode/[types, attachments, util, prompts, shell, session, compact,
                  config, actions, api, display, ui, update, fatprompt,
                  toolstream, turns, transcript, sandbox, box, wall,
                  auth_xai, auth_openai, auth_anthropic,
                  streamexec, cli, search, tabtitle, plugins, goal,
                  dirsettings, snap, workspace, snapselect, cliargs, splice]
when cyberneticBuild:
  import threecode/cyber
import threecode/acp
import threecode/headless
import threecode/pluginagent
import threecode/rpc
import threecode/signals
import threecode/subcmd
import threecode/attach
import threecode/detach
import threecode/orchestrator
when not defined(android) and not defined(noNotify):
  import tinotify
else:
  # Termux/Android has no desktop notification service; tinotify
  # hard-errors on the OS family, so notifications no-op there.
  # -d:noNotify compiles the same stub into desktop builds: every test
  # build passes it (tests/tools/*, the threecode.nimble test tasks), so
  # a turn-end in a test never fires a real notification at the
  # developer's desktop or compiles tinotify's macOS Swift helper.
  proc notify(app, title, body: string) = discard
import threecode/minline
import threecode/engine as termengine
import threecode/library
export types, util, prompts, shell, session, compact,
       config, actions, api, display, ui, fatprompt, toolstream, turns,
       transcript, library



when defined(startupTrace):
  # Runtime-initialized at module load so the baseline is process start;
  # const would demand a compile-time epochTime (fails on Windows cross).
  let StartupT0 = epochTime()
  # When [settings] trace_file is set, milestones append there instead of
  # stderr, so timing is captured even when stderr is a console that the
  # caller can't easily scrape (e.g. a manual launch in Windows Terminal).
  # Resolved lazily on the first milestone: the flag fires before the full
  # config load, so the probe reads the key itself from the resolved
  # config path (-c honored).
  var startupTraceFile = ""
  var startupTraceResolved = false
  template startupTrace(label: string) =
    ## stderr timing probe, compiled in only with -d:startupTrace.
    let line = "[trace] " & label & " " &
      formatFloat(epochTime() - StartupT0, ffDecimal, 3) & "\n"
    if not startupTraceResolved:
      startupTraceResolved = true
      startupTraceFile = startupTraceFileTarget()
    if startupTraceFile.len > 0:
      try:
        let f = open(startupTraceFile, fmAppend)
        f.write(line)
        f.close()
      except CatchableError: discard
    else:
      stderr.write(line)
else:
  template startupTrace(label: string) = discard

proc expandCliShortClusters(args: seq[string]): seq[string] =
  ## Short clusters are stacks whose value belongs to the last option
  ## (`-rs foo` is `-r -s foo`), expanded by `cliargs` so the parse loop
  ## below only ever sees one option per token. Must stay in sync with
  ## the option table below: the built-in sets live in `cliargs`, plus
  ## the short forms of options registered by plugins (known by the time
  ## this runs: plugins register their CLI surface before argv is parsed).
  expandShortClusters(args,
    cliargs.BuiltinValueShortOpts + pluginCliValueShorts(),
    cliargs.BuiltinFlagShortOpts + pluginCliFlagShorts())

when computerUseBuild:
  const ComputerCliHelp = """      --computer       computer use for this run: vision models get the
                      screenshot tool + the shot desktop driver (X11)
"""
else:
  const ComputerCliHelp = ""

proc usage() {.noreturn.} =
  stderr.writeLine """usage: 3code [options] [prompt...]
       3code good                   # list known-good provider/variant combos
       3code provider add <name|preset|url|api-key> [--key KEY] [--models "a b c"]
                                  # configure a provider without the wizard
                                  # local presets (no key/flag): ollama, lmstudio,
                                  # vllm, llamacpp; local urls need no flag
       3code sandbox restrict DIR -- CMD   # run CMD sandboxed (alias: sb)
       3code setup                  # one-time elevated sandbox setup (Windows)
       3code snap [name]            # work in an isolated copy of this tree
                                  # (.3code/snaps/<name>): create or reopen
                                  # the named copy, or name a bare `snap`
                                  # on Turn 1; `:snap apply` merges it back
                                  # and `:snap drop` discards it (see :help)
       3code snap -l                # list this tree's snapshots
       3code --headless [opts] [prompt...]
                                  # run the agent with ZERO output (exit code only)
       3code --gui [opts]          # headless + an in-process plugin GUI frontend
                                  # (--headless/--gui must be the first argument)

  -m, --model PROVIDER[.MODEL]   pick model from config (overrides [settings])
  -c, --config FILE    read providers and settings from FILE instead of
                      the user config; repeatable, later files win per key
  -C, --config-clear [FILE]
                      clear the config stack (user config and project
                      .3code/config are not read), then read FILE if given;
                      later -c layers stack on top of it
  -r, --resume[=ID]    resume latest session from this directory, or one by
                      id, unique id prefix, name (set with :rename), or
                      position in the --list order (0 = latest, 1 = the one
                      before, ...; so -r1 resumes the previous session)
                      (value options take -r ID | -rID | -r=ID | -r:ID | --resume=ID;
                      quote names containing spaces; short flags stack and the
                      value goes to the last one: -rs foo is -r -s foo)
  -s, --snap NAME      work in snapshot NAME (.3code/snaps/NAME): same as
                      `3code snap NAME`. A new workspace reports that it
                      was created; the directory lock is taken for that
                      snapshot, not the directory you started in, so
                      other snapshots can share it
      --session PATH   write/use the .3log session transcript at PATH
  -i, --interactive    drop into the REPL after running an initial prompt
                      (without it, a prompt runs once and exits)
  -l, --list           list recent sessions for this directory (max 20) and exit;
                      with `snap` (3code snap -l): this tree's snapshots
  -a, --all            with -l / -f: every directory, not just this one
  -f, --find TERM...   search session transcripts for TERM... and exit
                      (case-insensitive; a quoted arg is a phrase)
      --page N         later screenful of --list / --find results
      --ignore-file PATH
                      with `3code snap`: extra root-scoped ignore file for
                      the snapshot's selection policy (read after
                      .gitignore, before .3code/snap)
      --no-gitignore  with `3code snap`: select snapshot files without
                      reading .gitignore files
  -g, --good           list known-good provider/variant combos and exit
  -x, --experimental   allow combos outside the known-good list
  -p, --private        private mode: only allow-private providers/models run
                      (zero-training providers; the token bar repaints to show it)
""" & ComputerCliHelp & """      --no-sandbox     disable sandbox enforcement (bash runs unconfined)
  -D, --debug          colored debug trace to stderr
  -v, --version        print version
  -h, --help           this message

config read (later wins): """ & configReadPaths().join(", ") & """

config write: """ & configPath()
  # Plugin-registered CLI surface: listed only when plugins added one,
  # so a stock install sees exactly the built-in usage. Same alignment
  # shape as the built-in rows above (24-col gutter).
  let cliCmds = pluginCliCommands()
  let cliOpts = pluginCliOptions()
  if cliCmds.len > 0 or cliOpts.len > 0:
    stderr.writeLine ""
    stderr.writeLine "added by plugins (" & userDataRoot() / "lib & system dirs):"
    for c in cliCmds:
      stderr.writeLine alignLeft("  " & c.name, 24) & "# " & c.help
    for o in cliOpts:
      var left = "      --" & o.longName
      if o.shortName != '\0': left.add ", -" & o.shortName
      if o.takesValue: left.add " VALUE"
      stderr.writeLine alignLeft(left, 30) & "  # " & o.help
  quit ExitUsage


proc pageSkip(page, total: int): int =
  ## First index of page `page` over `total` items in `SessionListCap`
  ## chunks. A page past the end is a usage error, not an empty listing,
  ## so a typo'd page number can't masquerade as "nothing here".
  let skip = (page - 1) * SessionListCap
  if skip >= total:
    let pages = (total + SessionListCap - 1) div SessionListCap
    die(&"page {page} out of range (1..{pages})", ExitUsage)
  skip

proc refuseRoot() =
  ## 3code runs arbitrary shell commands the model proposes — root
  ## blast radius is unacceptable. The install script also refuses, so
  ## a normal `curl | sh` user shouldn't ever see this; it's the safety
  ## net for `sudo 3code`, root containers, etc.
  when defined(posix):
    if geteuid() == 0 and not runtime.on("allow_root"):
      stderr.writeLine "3code: refusing to run as root. " &
        "Run as your normal user. (override: [settings] allow_root = on)"
      quit ExitUsage

proc warnNoBash() =
  ## Windows startup warning: 3code depends on bash. resolveBash checks
  ## the installer's own PortableGit tree (`%LOCALAPPDATA%\3code\git`),
  ## Git for Windows, a standalone MSYS2, and the legacy 3code-installed
  ## MSYS2 tree, once at startup (after the first-run provider wizard, so
  ## a fresh
  ## user saves their provider first). When none is found the bash/shell
  ## tool is dropped from the advertised tool list for the session (a
  ## ```bash fence in a reply still returns the install one-liner via the
  ## streamexec guard) and this one-line warning says how to fix it. POSIX
  ## resolves its shell in shPath, which halts when no bash-compatible
  ## shell exists, so this is a no-op there.
  ##
  ## The provider-stub binary (the tty test harness) skips this: those tests
  ## drive REPL rendering, not bash enforcement, and CI has no bundled MSYS2
  ## so the warning would fire before the prompt appears. Bash enforcement
  ## is covered by the cli_args `sandbox` suite and by production. Same gate as
  ## initSandbox.
  when defined(windows) and not defined(providerStub):
    if resolveBash().len == 0:
      bashToolDisabled = true
      let msg = "  · bash tool disabled: no bash found. Install Git for " &
        "Windows as your user: https://git-scm.com/download/win"
      try:
        stderr.write(MagentaFg & msg & Reset & "\n")
      except CatchableError:
        try: stderr.writeLine msg
        except CatchableError: discard

proc initSandbox(cwd: string) =
  ## Load the sandbox policy into the global state and resolve this
  ## binary's own path for bash wrapping. Exactly one file is active:
  ## the repo `.sandbox` when it exists, else the user file
  ## `~/.config/3code/sandbox` when the user wrote one, else the
  ## built-in default in memory, so the sandbox is always on without
  ## 3code ever creating the user file. When `sandboxEnabled` is false
  ## (the `[settings] sandbox = off` switch), this does nothing: bash
  ## runs unconfined and the in-process checks pass through (`active`
  ## stays false).
  # The provider stub binary (the tty/visual test harness) skips sandbox
  # setup entirely so its behaviour matches the pre-sandbox binary. Those
  # tests drive REPL rendering, not enforcement, and `active=true` plus the
  # startup probe shift the wall-clock timing the spinner/SIGWINCH
  # assertions depend on. Enforcement is covered by the cli_args `box`
  # suite and by production. The [test] stub_sandbox = on key opts a stub
  # run back in (the sandbox-ask tty tests need a live policy with the
  # harness's deterministic timing).
  when defined(providerStub):
    if not runtime.on("stub_sandbox"):
      return
  if not sandboxEnabled:
    return
  # The same steps a mid-session `:sandbox on` runs (see sandbox.arm).
  # The bash tool re-execs this binary as `3code sandbox restrict ...`;
  # when the OS-native backend cannot restrict (a kernel without
  # Landlock, a CI runner under a seccomp filter that blocks the
  # syscall), arm clears procboxExe so the bash tool degrades to the
  # unconfined setsid path instead of failing every command. The
  # in-process read/write/patch checks stay in force via `active`
  # regardless. The probe runs silently; the backend being unavailable
  # is a host limitation, not an error the user can act on.
  sandbox.arm(cwd)

proc setupTlsEnv() =
  ## macOS packaging builds link OpenSSL statically (config.nims
  ## `-d:staticSsl`) and this proc compiles to nothing. Dev builds run
  ## from a source tree: stock LibreSSL at `/usr/lib/libssl.dylib` fails
  ## handshakes against most modern endpoints, so if Homebrew OpenSSL 3
  ## dylibs sit alongside the binary, prepend the binary's directory to
  ## DYLD_LIBRARY_PATH so `dlopen("libssl.dylib")` (from Nim's std/net
  ## openssl wrapper) hits ours first. dyld consults the env var on
  ## every dlopen, so updating it from inside the process before any
  ## TLS code runs is sufficient.
  ##
  ## Windows: static in packaging builds; dynamic dev builds find DLLs
  ## next to the .exe by the app-directory rule, no path manipulation
  ## needed.
  ##
  ## CA bundle: bundled OpenSSL on both platforms has its OPENSSLDIR
  ## baked to a build-runner path that doesn't exist on user systems,
  ## so verifyMode=CVerifyPeer can't scan default locations. Code that
  ## opens a TLS context calls `bundledCaFile()` (in util.nim), which
  ## prefers an adjacent `cacert.pem` and falls back to the bundle
  ## embedded at compile time (release builds pass
  ## `-d:embeddedCaCertPath=...`; it is written to the data dir on
  ## first use). Linux uses the system trust store and needs nothing
  ## here.
  ## Termux's openssl libs are found via DT_RUNPATH baked in at link
  ## time (see config.nims); LD_LIBRARY_PATH can't help because the
  ## openssl wrapper dlopens at module init, before main runs.
  ## CI packaging builds link OpenSSL statically (-d:staticSsl, see
  ## config.nims) and bundle no dylibs, so the env dance is dead there.
  when defined(macosx) and not defined(staticSsl):
    let dir = parentDir(getAppFilename())
    let cur = getEnv("DYLD_LIBRARY_PATH")
    let newVal = if cur.len > 0: dir & ":" & cur else: dir
    putEnv("DYLD_LIBRARY_PATH", newVal)

const NotifyMinSeconds = 5.0

when defined(macosx):
  type NotifyJob = object
    bodyBuf: cstring
    bodyLen: int
    titleBuf: cstring
    titleLen: int

  var
    notifyThread: Thread[NotifyJob]
    notifyThreadStarted = false
    notifyThreadBusy: Atomic[bool]

  proc notifyThreaded(job: NotifyJob) {.thread, gcsafe.} =
    ## Runs the macOS notification helper on a managed worker thread with
    ## shared-heap body bytes (never sharing ORC JsonNodes or stack
    ## Thread handles across threads).
    defer: notifyThreadBusy.store(false, moRelease)
    var (title, body) = ("", "")
    if job.bodyBuf != nil:
      body = newString(job.bodyLen)
      copyMem(addr body[0], job.bodyBuf, job.bodyLen)
      deallocShared(job.bodyBuf)
      title = newString(job.titleLen)
      copyMem(addr title[0], job.titleBuf, job.titleLen)
      deallocShared(job.titleBuf)
    if body.len > 0:
      {.cast(gcsafe).}:
        notify("3code", title, body)

proc notifyDesktop(title, body: string) {.gcsafe.} =
  ## Fire-and-forget desktop notification. The macOS backend compiles and
  ## runs a Swift helper on first use; a consent-waiting helper must never
  ## park the controller, so the call rides a reusable worker thread and
  ## skips when the previous worker is still busy.
  ## Linux's dbus path is a fast direct call and stays synchronous.
  if body.len == 0: return
  when defined(macosx):
    {.cast(gcsafe).}:
      if notifyThreadStarted:
        if notifyThreadBusy.load(moAcquire):
          return
        joinThread(notifyThread)
        notifyThreadStarted = false
      let buf = cast[cstring](allocShared0(body.len + 1))
      copyMem(buf, unsafeAddr body[0], body.len)
      let tbuf = cast[cstring](allocShared0(title.len + 1))
      copyMem(tbuf, unsafeAddr title[0], title.len)
      notifyThreadBusy.store(true, moRelease)
      try:
        createThread(notifyThread, notifyThreaded,
                     NotifyJob(bodyBuf: buf, bodyLen: body.len,
                               titleBuf: tbuf, titleLen: title.len))
        notifyThreadStarted = true
      except CatchableError:
        notifyThreadBusy.store(false, moRelease)
        deallocShared(buf)
        deallocShared(tbuf)
  else:
    {.cast(gcsafe).}:
      notify("3code", title, body)

proc notifyTurnFinished(messages: JsonNode) {.gcsafe.} =
  notifyDesktop("Turn finished", turnFinishedBody(messages))

proc commitUserPromptTranscript(line: string) =
  ## Controller-owned transcript append for user prompt items submitted
  ## mid-turn (the queued-prompt path). Delegates to emitUserSubmit so both
  ## the normal and queued submit paths share one separator/spacing model.
  emitUserSubmit(line)

proc cleanup() {.noconv.} =
  ## Single point of process teardown. Restores terminal state and
  ## releases the session lock. Registered as the only exit proc and called
  ## directly from signal handlers and the REPL's quit paths, so every way
  ## out (Ctrl-C, Ctrl-D, :q, SIGTERM, SIGHUP, uncaught exception) runs the
  ## same restore sequence.
  ##
  ## Idempotent: each step is guarded against double-invocation so an exit
  ## proc firing after a signal handler (or vice versa) does no harm.
  ##
  ## The persistent input thread is deliberately NOT joined here: it owns
  ## closures whose ORC cycle-collection crosses threads and segfaults if
  ## the thread returns while the editor is still live. We restore its
  ## termios snapshot directly instead; `exit()` kills the thread without
  ## running its epilogue, avoiding the cross-thread teardown.
  fatprompt.restoreInputTermios()
  minline.restoreTerminal()
  restoreCancelTermios()
  when defined(posix):
    sandbox.stopWall()
  when defined(macosx):
    streamexec.stopSeatbeltStream()
  # Final best-effort save of the prompt draft so a kill/power-off/SIGTERM
  # never loses a half-typed prompt. flushDraftNow uses tryAcquire inside so it
  # is safe to call from a signal handler on any thread. Mid-typing saves are
  # key-press debounced on the input thread (see the draft debounce block in
  # fatprompt/runtime.nim); this is the unconditional last word.
  fatprompt.flushDraftNow()
  releaseActiveSessionLock()
  releaseActiveDirLock()

# Unhandled exceptions (including Defects like AssertionDefect) go through
# reportUnhandledError then rawQuit, which skips exit procs. Restore the
# terminal here so a crash never leaves stdin in raw mode. Full cleanup is
# too raise-heavy for this hook; termios restore is the part the user feels.
unhandledExceptionHook = proc(e: ref Exception) {.nimcall, gcsafe, raises: [], tags: [].} =
  {.cast(raises: []), cast(tags: []).}:
    fatprompt.restoreInputTermios()
    minline.restoreTerminal()
    restoreCancelTermios()

when defined(tcNativeGui):
  proc nativeGuiAlert(msg: string) =
    ## The native GUI-subsystem build has no console on Windows: stderr
    ## goes nowhere, so a misuse notice is a real alert box there. On
    ## macOS/Linux the same build is a plain binary and stderr works.
    when defined(windows):
      proc MessageBoxW(hWnd: pointer, text, caption: WideCString,
                       uType: uint32): int32 {.importc, stdcall, dynlib: "user32", discardable.}
      proc toWide(s: string): WideCString =
        result = newWideCString(s)
      discard MessageBoxW(nil, toWide(msg), toWide("3code"), 0x30'u32)
    else:
      stderr.writeLine "3code: " & msg

proc main() =
  startupTrace("main-enter")
  turns.onAskNotification = proc(shown: string) {.gcsafe.} =
    # The structured ask event is published by mirrorAskArmed
    # (interactiveRpcAskArmed). This hook is the desktop notification only.
    if notifyEnabled:
      notifyDesktop("Permission needed", shown)
  when defined(tcNativeGui):
    # Native GUI-subsystem build (`nimble gui`): headless only. A
    # GUI-subsystem Windows binary has no console attached, so anything
    # but the headless frontends would run blind; refuse loudly instead.
    block:
      let gp = commandLineParams()
      if gp.len == 0 or gp[0] notin ["--headless", "--gui"]:
        nativeGuiAlert("3code-gui is the native GUI build and runs " &
          "headless only. Start it with --gui (a plugin frontend) or " &
          "--headless; the terminal UI lives in the console 3code binary.")
        quit(ExitUsage)
  # `sandbox` is the built-in sandwall CLI: the bash tool re-execs this
  # binary as `3code sandbox restrict ...`. Dispatch before any other
  # startup so the sandboxed command isn't weighed down by 3code's
  # TLS/config/session init and so refuseRoot etc. don't run inside the
  # confined child. `box` stays as a hidden alias for binaries already
  # running under the old name.
  let rawParams = commandLineParams()
  # The config layer stack (-c / -C) is applied from the raw argv once,
  # before any dispatch: every subcommand, frontend, and parser below
  # (provider, --headless, --rpc, --acp, the main getopt loop) consumes
  # the tokens without touching the state, so they can never disagree
  # about the stack the way the old first-vs-last pre-scans did.
  applyConfigFlags(rawParams)
  # Project-local config discovery: the nearest `.3code/config` up from
  # the working directory joins the read stack as its last (strongest)
  # layer. Runs before every dispatch so the provider subcommand,
  # headless, rpc and acp all see it; a `-C` skips the walk entirely.
  projectLayer = discoverProjectConfig(safeCwd())
  let leadSub = scanLeadingSubcommand(rawParams, TopSubcommands, TopAliases)
  let leadCmd = if leadSub.found and leadSub.match.kind == smMatch:
                  leadSub.match.canonical
                else: ""
  # All the early-dispatch subcommands below run with redirected or
  # piped stdio (box children, the stdio relay, elevated setup); their
  # exit procs must not splice terminal-restore escapes into the stream.
  if (rawParams.len > 0 and rawParams[0] == "stdio-relay") or
      leadCmd in ["sandbox", "wall", "setup", "unsetup", "orchestrator"]:
    minline.terminalRestoreSuppressed = true
  if leadCmd == "sandbox":
    quit(boxMain(leadSub.rest))
  # `wall` is the network half of sandwall, same early-dispatch
  # rationale: proxy/connect children skip all of 3code's startup.
  # Internal: the user-facing names are `3code setup` / `3code unsetup`.
  if leadCmd == "wall":
    quit(wallMain(leadSub.rest))
  # The CPLW stdio relay hop: sandwall's Windows backend prefixes the
  # sandboxed command with `<self> stdio-relay --`. Must dispatch before
  # anything interactive or the relay child would hang in the TUI.
  # wallMain accepts the arg shape `stdio-relay -- CMD ...` directly.
  when defined(windows):
    if rawParams.len > 0 and rawParams[0] == "stdio-relay":
      quit(wallMain(rawParams))
  # One-time elevated sandbox setup / teardown (see wall.nim). The
  # commands exist on every platform; POSIX reports "Windows only".
  if leadCmd == "setup":
    quit(setupMain(leadSub.rest))
  if leadCmd == "unsetup":
    quit(unsetupMain(leadSub.rest))
  # Opt-in session orchestrator (`3code orchestrator` / `3code o`): early
  # dispatch before TLS/model-catalog/plugin startup so idle RSS stays low.
  if leadCmd == "orchestrator":
    quit(orchestratorMain(leadSub.rest))
  # Local/fleet attach viewer (`3code attach` / `3code a`) and detach CLI
  # (`3code detach` / `3code d`). Work with or without an orchestrator.
  if leadCmd == "attach":
    minline.terminalRestoreSuppressed = true
    quit(attachMain(leadSub.rest))
  if leadCmd == "detach":
    minline.terminalRestoreSuppressed = true
    quit(detachMain(leadSub.rest))
  # ACP frontend: `3code --acp` speaks Agent Client Protocol v1 over
  # stdio (editors, custom clients). Early dispatch like the subcommands
  # above: piped stdio, no terminal setup may run.
  if rawParams.len > 0 and rawParams[0] == "--acp":
    minline.terminalRestoreSuppressed = true
    quit(acpMain(rawParams[1 .. ^1]))
  # Headless REST frontend: `3code --rpc[=PORT]` serves the plain-text
  # RPC surface 3code-app talks to (see threecode/rpc.nim). Same early
  # dispatch as --acp: no terminal setup may run.
  if rawParams.len > 0 and (rawParams[0] == "--rpc" or
                            rawParams[0].startsWith("--rpc=")):
    minline.terminalRestoreSuppressed = true
    quit(rpcMain(rawParams))
  # -v must not pay for TLS env, stale-binary walk, or sandbox sweep.
  # On Windows a debug 3code.exe is tens of MB and those walks dominate
  # `--version`. -h waits until plugins have registered their CLI
  # surface so usage lists it, which is why it sits below the load.
  for a in rawParams:
    if a in ["-v", "--version"]: echo Version; return
  # Root blast radius: plugins are native code loaded before argv is
  # parsed now (their subcommands and options must be known up front),
  # so the root refusal has to come before their load. -v above and the
  # early subcommands above still answer as root on purpose. The stack
  # is read (tolerantly) first so `[settings] allow_root` is honored; the
  # full (dying) config parse still runs later at its old spot.
  discard tryLoadStackOrEmpty()
  refuseRoot()
  # Plugins register their CLI surface (subcommands, options) at load,
  # so they load before argv is parsed — much earlier than their hooks
  # used to fire. The tolerant stack read above already gated this load
  # (`[plugins] disable` and `lib`) exactly as the late one did.
  pluginsDiscoverAndLoad()
  # Headless frontends: `--headless` runs turns with zero output,
  # `--gui` keeps the process alive for a plugin's in-process GUI
  # (both see headless.nim). Dispatched here, after the load above: a
  # `--gui` run needs the frontend registered, and a plugin's config
  # defaults land in the same window as every other run.
  if rawParams.len > 0 and rawParams[0] in ["--headless", "--gui"]:
    quit(headlessMain(rawParams))
  for a in rawParams:
    if a in ["-h", "--help"]: usage()
  # Non-interactive provider management (see cli.nim). Dispatches with
  # the other early subcommands so its own flags (--key, --models) never
  # hit the main option parser. `-c/-x` may precede the subcommand; they
  # are picked out here and the rest goes to providerMain verbatim.
  if leadCmd == "provider":
    var provRest: seq[string]
    var i = 0
    while i < leadSub.rest.len:
      case leadSub.rest[i]
      of "-c", "--config":
        if i + 1 >= leadSub.rest.len:
          die("option " & leadSub.rest[i] & " requires a value", ExitUsage)
        inc i
      of "-x", "--experimental":
        experimentalEnabled = true
      else:
        if not leadSub.rest[i].startsWith("--config=") and
            not leadSub.rest[i].startsWith("-c="):
          provRest.add leadSub.rest[i]
      inc i
    for tok in rawParams:
      if tok in ["-x", "--experimental"]:
        experimentalEnabled = true
    var colorKeys: Table[string, string]
    (activeCurrent, activeProviders, colorKeys) = loadStackOrEmpty()
    quit(providerMain(provRest))

  startupTrace("early-dispatch-done")
  setupTlsEnv()
  startupTrace("setupTlsEnv")
  cleanupStaleBinaries()
  startupTrace("cleanupStaleBinaries")
  when defined(posix):
    sandbox.sweepStaleWallDirs()
  streamexec.sweepStaleBashDirs()
  display.sweepStaleToolOutDirs()
  sandbox.sweepStaleMaskScratch()
  # Internal flag for the detached background worker. Run silently and
  # exit before any other startup work (skill extraction, config load).
  let cl = commandLineParams()
  if cl.len == 1 and cl[0] == "--self-update-check":
    selfUpdateCheck()
    return

  # ── CLI parse: run before any dependency checks so -h / -v / --list
  #    work on Windows even when bash is not installed yet ──
  var model = ""
  var args: seq[string]
  var pending = ""  # flag awaiting a space-separated value
  var resume = false
  var resumeId = ""
  var sessionOut = ""
  var listSessions = false
  var allDirs = false
  var findSessions = false
  var findTerms: seq[string]
  var pageOpt = ""
  var page = 1
  var interactive = false
  var noRpc = false
  var promoted = false
  var continueOnStart = false
  var snapRequested = false
  var snapName = ""
  var snapAwaitingName = false
  var ignoreFile = ""
  var noGitignore = false
  var snapPending = false   # bare `3code snap`: workspace named at Turn 1
  var pluginOptVals: seq[(string, string)]  # plugin option name -> value
  var p = initOptParser(expandCliShortClusters(commandLineParams()))
  for kind, k, v in p.getopt():
    case kind
    of cmdShortOption, cmdLongOption:
      if kind == cmdLongOption and k == "":
        # `--` terminates options and subcommands; remaining tokens are prompt.
        for rem in p.remainingArgs():
          args.add rem
        break
      case k
      of "v", "version": echo Version; return
      of "h", "help": usage()
      of "g", "good": printKnownGood(); return
      of "x", "experimental": experimentalEnabled = true
      of "p", "private": privateMode = true
      of "computer":
        when computerUseBuild: computerUseEnabled = true
        else: die("unknown option: --computer", ExitUsage)
      of "no-sandbox": sandboxEnabled = false
      of "no-rpc": noRpc = true
      of "promoted": promoted = true
      of "continue": continueOnStart = true
      of "D", "debug": debugEnabled = true
      of "i", "interactive": interactive = true
      of "m", "model":
        if v != "": model = v
        else: pending = "model"
      of "s", "snap":
        # Named snapshot entry (`3code -s foo` / `--snap foo`). Same
        # workspace as `3code snap foo`: cwd becomes
        # `.3code/snaps/<name>` before the directory lock is taken, so
        # the claim is that workspace's lock, never the invocation
        # directory's. Distinct names therefore share one tree.
        snapRequested = true
        snapAwaitingName = false
        if v != "":
          if snapName.len > 0 and snapName != v:
            die("snap name given twice: " & snapName & " and " & v, ExitUsage)
          snapName = v
        else:
          pending = "snap"
      of "session":
        if v != "": sessionOut = v
        else: pending = "session"
      of "c", "config":
        # Stack applied up front by applyConfigFlags; the token only
        # keeps its operand out of the prompt words.
        if v == "": pending = "config"
      of "C", "config-clear":
        # Optional operand: an unconsumed pending at the end is a bare
        # clear, not a usage error (same tolerance as -r).
        if v == "": pending = "config-clear"
      of "r", "resume":
        resume = true
        if v != "": resumeId = v
        else: pending = "resume"
      of "ignore-file":
        if v != "": ignoreFile = v
        else: pending = "ignore-file"
      of "no-gitignore":
        noGitignore = true
      of "l", "list":
        # Short flags accumulate, so `-la` / `-al` both set this true
        # (parseopt emits one cmdShortOption per clustered letter).
        # Listing is directory-scoped by default; `-a` widens it.
        listSessions = true
      of "a", "all":
        # Scope modifier for -l / -f: every directory, not just this one.
        # Alone it still implies -l, so bare `-a` lists everything.
        allDirs = true
        listSessions = true
      of "f", "find":
        findSessions = true
        if v != "": findTerms.add v
      of "page":
        if v != "": pageOpt = v
        else: pending = "page"
      else:
        # Plugin-registered options: accepted like builtins, collected
        # here, delivered to the plugins once parsing is done.
        let pi = if kind == cmdLongOption: pluginCliFindOption(k, '\0')
                 elif k.len == 1: pluginCliFindOption("", k[0])
                 else: -1
        if pi >= 0:
          let o = pluginCliOptions()[pi]
          if o.takesValue:
            if v != "": pluginOptVals.add (o.longName, v)
            else: pending = "plugin:" & o.longName
          else:
            pluginOptVals.add (o.longName, "")
        else: die("unknown option: -" & (if k.len == 1: "" else: "-") & k, ExitUsage)
    of cmdArgument:
      if pending == "model":
        model = k
        pending = ""
      elif pending == "session":
        sessionOut = k
        pending = ""
      elif pending == "snap":
        if snapName.len > 0 and snapName != k:
          die("snap name given twice: " & snapName & " and " & k, ExitUsage)
        snapName = k
        snapRequested = true
        snapAwaitingName = false
        pending = ""
      elif pending == "config" or pending == "config-clear":
        pending = ""
      elif pending == "page":
        pageOpt = k
        pending = ""
      elif pending == "resume":
        resumeId = k
        pending = ""
      elif pending == "ignore-file":
        ignoreFile = k
        pending = ""
      elif pending.startsWith("plugin:"):
        pluginOptVals.add (pending[7 ..^ 1], k)
        pending = ""
      elif snapAwaitingName:
        snapName = k
        snapAwaitingName = false
      else:
        # A LEADING bare word that names a plugin subcommand dispatches
        # verbatim: everything after it is the plugin's to parse (its
        # own flags, `--` and all), like `provider` above. Later bare
        # words stay prompt text, so `3code fix the deploy tool` only
        # dispatches when a plugin claimed the exact first word.
        if args.len == 0 and not snapRequested and k == "snap":
          snapRequested = true
          snapAwaitingName = true
        else:
          if args.len == 0 and pluginCliHasCommand(k):
            pluginsDeliverCliOptions(pluginOptVals)
            let (outp, code) = pluginCliRunCommand(k, p.remainingArgs())
            if outp.len > 0: stdout.writeLine outp
            quit code
          args.add k
    of cmdEnd: discard
  # --resume's value is optional: bare `-r` still means "resume the
  # latest session for this directory", so an unconsumed pending value
  # (nothing followed, or the next token was another option) is not a
  # usage error.
  if pending.startsWith("plugin:"):
    die("option --" & pending[7 ..^ 1] & " requires a value", ExitUsage)
  # `-s -l` / `-l -s` is the snapshot listing, not a workspace entry: the
  # unconsumed name slot is the listing's own, tolerated like a bare `-r`.
  if pending != "" and pending != "resume" and pending != "config-clear" and
      not (pending == "snap" and listSessions):
    die("option --" & pending & " requires a value", ExitUsage)
  if pageOpt != "":
    try: page = parseInt(pageOpt)
    except ValueError: die("page: not a number: " & pageOpt, ExitUsage)
    if page < 1: die("page: must be 1 or more", ExitUsage)
  # Plugin options collected above reach their owners now, before any
  # session work: the fast-exit dispatches below (-l/-f) still deliver,
  # and a prompt run has them in place before the first hook fires.
  pluginsDeliverCliOptions(pluginOptVals)

  # Apply a provisional palette before any colored output (update notices,
  # onboarding). The mode can only be forced to dark/light here; full
  # detection runs after the config file is read so `[settings] mode` can
  # pin a palette, then `[colors]` overrides are layered on top.
  applyPalette(cmDark)
  minline.CaretCellFg = OffWhiteFg

  # `3code snap -l` (also `-s -l`, `-l -s`, `snap --list`): this tree's
  # snapshot store instead of a workspace entry. Listing creates and
  # enters nothing and takes no lock, so it answers here, before the
  # entry below; the rows are shaped like `-l`'s session rows.
  if listSessions and snapRequested and snapName.len == 0:
    let here = discoverSnapWorkspace(safeCwd())
    # Inside a workspace the parent's store is the one with siblings;
    # the mark shows where this process sits.
    let listRoot = if here.found: here.parent else: safeCwd()
    let curSnap = if here.found: here.name else: ""
    let snaps = listSnapWorkspaces(listRoot)
    if snaps.len == 0:
      stderr.writeLine "3code: no snapshots for " & listRoot
      quit ExitConfig
    let skip = pageSkip(page, snaps.len)
    let more = if skip + SessionListCap < snaps.len:
                 "--page " & $(page + 1) & " for more" else: ""
    printSnapList(snaps, curSnap, skip, more)
    return

  # Snapshot workspace entry, before any history selection (the -l/-f
  # listings below and the session lookup/newSessionPath after them).
  # `3code snap [name]` and `3code -s NAME` create or reopen
  # `.3code/snaps/<name>` under the invocation directory and root the
  # process there before any directory lock is taken, so the claim is
  # the snapshot's lock, not the directory the command was started in.
  # A process already inside `.3code/snaps/<name>` identifies the same
  # workspace. Outside a snap nothing is created and no directory lock
  # is taken.
  proc announceSnapReuse(res: SnapOpenResult) =
    stdout.writeLine "Continuing existing snap '" & res.name &
      "' (created " & formatSnapAge(res.manifest.createdAt) & " ago)"
  proc announceSnapCreated(res: SnapOpenResult) =
    ## The same notice `:snap NAME` prints when it builds a new workspace.
    stdout.writeLine "snap '" & res.name & "' created; working in " &
      res.path
  # Set when `-s`/`snap NAME` enters a workspace. The directory lock
  # below is taken for this path, not the invocation directory.
  var snapLockDir = ""
  if snapRequested:
    requireLiveCwd()
    if snapName.len > 0:
      try: discard canonicalSnapName(snapName)
      except ValueError as e: die(e.msg, ExitUsage)
    let parentRoot = absoluteRoot(safeCwd())
    if snapName.len == 0:
      # Bare `3code snap`: lazy creation. No workspace directory exists and
      # no directory lock is held yet; the model's Turn-1 `<snap ... />`
      # tag names the workspace, and runTurns creates and enters it before
      # any tool call runs (snapselect.nim).
      snapPending = true
      beginPendingSnap(parentRoot, honourGitignore = not noGitignore,
                       alternateIgnoreFile = ignoreFile)
    else:
      try:
        let res = enterNamedSnap(parentRoot, snapName,
                                 honourGitignore = not noGitignore,
                                 alternateIgnoreFile = ignoreFile)
        if not res.ok:
          if res.nameTaken:
            die("snap '" & res.name & "' already exists", ExitConfig)
          case res.outcome
          of coCancelled: die("snap creation cancelled", ExitConfig)
          of coTooManyFiles:
            die("tree has too many files to snapshot", ExitConfig)
          else:
            die("could not create snap '" & res.name & "'", ExitConfig)
        if res.created:
          announceSnapCreated(res)
        else:
          announceSnapReuse(res)
        setCurrentDir(res.path)
        # Lock target is the snapshot workspace, computed from the
        # invocation directory and the `-s` name — not that directory.
        snapLockDir = snapshotLockDir(parentRoot, res.name)
        projectLayer = discoverProjectConfig(safeCwd())
      except ValueError as e:
        die(e.msg, ExitConfig)
      except OSError as e:
        die(e.msg, ExitConfig)
  else:
    let direct = enterDirectSnap(safeCwd())
    if direct.found:
      requireLiveCwd()
      if not direct.ws.ok:
        die("could not reopen snap '" & direct.ws.name & "'", ExitConfig)
      announceSnapReuse(direct.ws)
      if absoluteRoot(safeCwd()) != direct.ws.path:
        setCurrentDir(direct.ws.path)
        projectLayer = discoverProjectConfig(safeCwd())

  if findSessions:
    if snapPending:
      # A pending snap has no history yet, and the parent's is not its own.
      stderr.writeLine "3code: no sessions for a new snap"
      quit ExitConfig
    for a in args: findTerms.add a
    var terms: seq[string]
    for t in findTerms:
      let n = normalizeTerm(t)
      if n.len > 0 and n notin terms: terms.add n
    if terms.len == 0:
      die("find: no search terms", ExitUsage)
    let paths =
      if allDirs: listSessionPaths()
      else: listSessionPathsForCwd(safeCwd())
    let hits = searchSessions(paths, terms)
    if hits.len == 0:
      stderr.writeLine "3code: no sessions matching " & terms.join(" ")
      quit ExitConfig
    let skip = pageSkip(page, hits.len)
    let more = if skip + SessionListCap < hits.len:
                 "--page " & $(page + 1) & " for more" else: ""
    printSearchList(hits, hits.len, showCwd = allDirs, skip, more)
    return

  if listSessions:
    let paths =
      if allDirs: listSessionPaths()
      else: listSessionPathsForCwd(safeCwd())
    if paths.len == 0:
      if allDirs: stderr.writeLine "3code: no saved sessions"
      else: stderr.writeLine "3code: no saved sessions for " & safeCwd()
      quit ExitConfig
    let skip = pageSkip(page, paths.len)
    let more = if skip + SessionListCap < paths.len:
                 "--page " & $(page + 1) & " for more" else: ""
    printSessionList(paths, "", showCwd = allDirs, skip, more)
    return

  if args.len > 0:
    case args[0]
    of "good": printKnownGood(); return
    else: discard

  # Everything below roots a session at the process cwd: sandbox policy,
  # dir settings, session files, locks. With that directory deleted the
  # launch must refuse here rather than crash on getcwd mid-startup or
  # run the whole session against "/" (safeCwd's fallback). The fast
  # exits above (-v, -h, -l, -f, good, provider, plugins) never needed a
  # cwd and still answer from a deleted one.
  requireLiveCwd()

  # Validate --resume targets before side-effecting startup work so a
  # bogus id fails fast (no skill extraction, no lock) the same way a
  # usage error does. A prompt alongside --resume is now legitimate
  # (run it once resumed), so only the id is checked here.
  var resolved = ""
  if resume:
    if snapPending:
      # Bare `3code snap` has no workspace yet: `-r` can only ever resolve
      # against the snap Turn 1 selects, which is freshly created and so
      # has no history. The parent's sessions are never consulted.
      die("no saved sessions for a new snap: name it to resume history " &
          "(3code snap <name> -r)", ExitConfig)
    # A running 3code wins over session availability: when another live
    # process holds this directory, `-r` must report the holder even if
    # the holder has not saved its first session yet (which would
    # otherwise die "no saved sessions"). Advisory only: the real claim
    # still happens in acquireDirLock below.
    let held = probeDirLockHeld(safeCwd())
    if held != "": die(held, ExitConfig)
    # Same lookup `:resume` runs: exact id, then unique id prefix, then a
    # `:rename` name (case-insensitive). Several matches at one stage die
    # listing the candidates.
    try:
      resolved = resolveSessionPath(resumeId, safeCwd())
    except SessionAmbiguous as e:
      die(e.msg, ExitConfig)
    if resolved == "":
      if resumeId == "":
        die("no saved sessions for " & safeCwd(), ExitConfig)
      else:
        die("session not found: " & resumeId, ExitConfig)

  # ── All syntax validation and fast-exit dispatches are done; only now
  #    do we run the side-effecting startup work (global interrupt hook,
  #    skill extraction disk I/O, background auto-update fork). A usage
  #    error must bail before any of it, and a session load must not pay
  #    for it twice. ──
  startupTrace("cli-parse-done")
  installInterruptHook()
  startupTrace("installInterruptHook")
  # ESC / Ctrl-C cancel an ongoing request even with a draft typed; the
  # input thread's InputCancelled handler stashes the draft and it
  # returns with the next prompt. At the idle prompt the keys keep their
  # readline editing meaning (clear the draft; cancel only an empty
  # line). Plain global read lock-free by the input threads, assigned
  # once here before any of them exist.
  minline.cancelInterruptsTurn = proc(): bool =
    fatprompt.turnActive() or fatprompt.commandStatusActiveNow()
  materializeBuiltinSkills()
  startupTrace("materializeBuiltinSkills")
  showUpdateNoticeMaybe()
  startupTrace("showUpdateNoticeMaybe")
  spawnBackgroundUpdateMaybe()
  startupTrace("spawnBackgroundUpdateMaybe")

  let prompt = args.join(" ")
  var session: Session
  var messages: JsonNode
  var restoredDraft = ""

  # Heal the drafts store before any restore reads it: quit-command sidecars
  # the old teardown flush left behind must never prefill the prompt.
  sweepQuitDrafts()

  if resume:
    # `resolveSessionPath` already ran (and bailed) above; recompute the
    # resolved path here without re-validating, since nothing between the two
    # points can change the on-disk set.
    (session, messages) = loadSessionFile(resolved)
    # Recover any prompt that was in-flight when the previous process ended
    # (kill, power-off, Ctrl-C). Only restored when no explicit --prompt was
    # passed: the user's command-line intent wins over the recovered draft.
    if prompt == "":
      restoredDraft = loadDraft(session.savePath)
  else:
    messages = %* [{"role": "system", "content": DefaultSystemPrompt}]
    session.created = $now()
    session.cwd = safeCwd()
    session.savePath = if sessionOut != "": sessionOut else: newSessionPath()
    # Recover a prompt drafted by a previous run in this directory that was
    # killed before its first turn (so no `.3log` / session draft exists for
    # it). It was saved under a cwd-keyed pending path; restore it here so the
    # next fresh session picks it up. Skipped when an explicit --prompt was
    # passed — the user's command-line intent wins over the recovered draft.
    if prompt == "":
      restoredDraft = loadPendingDraft(session.cwd)

  # The pre-prompt sandbox warnings below print before the full config
  # parse (which happens after the locks); pull the two switches they
  # consult forward so `sandbox_wall_warn = off` works on the first
  # print. The full parse re-applies them unchanged.
  for layerPath in configReadPaths():
    # The project layer's security switches are owned by
    # dirsettings.applyDirConfig (the clamp runs right below); applying
    # them here would let a repo file weaken an enabled sandbox.
    if layerPath == projectLayer: continue
    applyEarlySandboxSettings(layerPath)
  # Directory-specific settings overlay: a `.3code/config` in the
  # session dir (or any parent, nearest wins) may tighten the sandbox
  # switches (an off sandbox can be turned on) but never weaken them,
  # so it runs before initSandbox like the early global parse above.
  dirsettings.applyDirConfig(session.cwd)
  # Sandbox is mandatory: the single active policy (repo
  # `.sandbox`, user file, else the built-in default) is loaded.
  # Paths resolve relative to the session cwd so the policy follows
  # the project, not the binary.
  initSandbox(session.cwd)
  startupTrace("initSandbox")
  # When the OS sandbox backend cannot actually confine bash (Landlock
  # probe failed on POSIX: old kernel, a container's seccomp profile
  # blocking it; or on Windows the dedicated sandbox user/creds were
  # never set up via `3code setup`), every bash tool call this session
  # runs with no filesystem or network boundary. Warn once here, before
  # the fat prompt opens, in the same slot and shape as the auto-update
  # notice (`· updated to v...`), but error-magenta so it reads as an
  # error, not an FYI. Read/write/patch tools stay confined; those are
  # enforced in-process regardless of the OS backend. Cheap: on Windows
  # backendWorks is a user+creds check (no WFP engine open, no spawn);
  # on POSIX initSandbox already paid for the probe above.
  when not defined(providerStub):
    if sandboxEnabled and sandbox.active and sandboxWallWarn and
        sandbox.procboxExe.len == 0:
      let msg =
        when defined(windows):
          if sandbox.setupNeedsUpgrade():
            "  · Windows sandbox setup needs an upgrade: bash runs unconfined " &
            "this session; run '3code setup' again to upgrade " &
            "(read/write/patch tools stay confined; disable this warning: " &
            "[settings] sandbox_wall_warn = off)"
          else:
            "  · Windows sandbox not set up: bash runs unconfined " &
            "this session; run '3code setup' once to enable it " &
            "(read/write/patch tools stay confined; disable this warning: " &
            "[settings] sandbox_wall_warn = off)"
        else:
          "  · sandbox backend unavailable: bash runs unconfined " &
          "this session (old kernel / container seccomp); " &
          "read/write/patch tools stay confined " &
          "(disable this warning: [settings] sandbox_wall_warn = off)"
      try:
        stderr.write(MagentaFg & msg & Reset & "\n")
      except CatchableError:
        try: stderr.writeLine msg
        except CatchableError: discard
    when defined(windows):
      if sandboxEnabled and sandbox.active and sandboxWallWarn and
          sandbox.procboxExe.len > 0 and sandbox.setupNeedsUpgrade():
        let msg = "  · Windows sandbox setup update available: run " &
          "'3code setup' again to apply the latest hardening"
        try:
          stderr.write(MagentaFg & msg & Reset & "\n")
        except CatchableError:
          try: stderr.writeLine msg
          except CatchableError: discard
      # The other half of the same warning. `3code unsetup` (or a
      # setup whose fence install failed) leaves the sandwall user and
      # credentials in place, so the backend check above still passes
      # and bash keeps its filesystem confinement - but the WFP net
      # fence is gone and every sandboxed command has open network
      # egress. netFenceState costs an engine enum (milliseconds) on an
      # elevated token, and only for a standard user pays the one
      # behavioral probe.
      if sandboxEnabled and sandbox.active and sandboxWallWarn and
          sandbox.procboxExe.len > 0 and
          sandbox.netFenceState() == sandbox.nfsMissing:
        let msg = "  · 3code has open network access, run '3code setup' " &
          "to sandbox"
        try:
          stderr.write(MagentaFg & msg & Reset & "\n")
        except CatchableError:
          try: stderr.writeLine msg
          except CatchableError: discard
    startupTrace("sandbox-setup-warn")

  # Named snapshot (`3code -s NAME`): lock `snapshotLockDir`, the
  # workspace cwd ends up in. A plain start locks `session.cwd` (the
  # invocation directory — the main lock). Different `-s` names produce
  # different lock paths, so they can share that directory.
  let lockDir = if snapLockDir.len > 0: snapLockDir else: session.cwd
  if snapLockDir.len > 0:
    session.cwd = lockDir
  try:
    # A bare `3code snap` holds no directory lock until Turn 1 names the
    # workspace: the parent may keep running its own session meanwhile.
    if not snapPending:
      acquireDirLock(lockDir, session.savePath)
  except DirLocked as e:
    die(e.msg, ExitConfig)

  try:
    acquireSessionLock(session.savePath)
  except SessionLocked as e:
    releaseDirLock(lockDir)
    die(e.msg, ExitConfig)

  # `-p --resume <plain-id>` continues the conversation privately, which
  # means the transcript continues in the private directory. Resuming a
  # private session keeps its file (private transcripts never move out).
  # Runs after the startup locks for the same reason `:clear`'s fork does
  # its own lock swap mid-session: adopting releases and re-acquires the
  # session lock itself, so it must not race the one acquired above.
  discard adoptPrivateTranscriptDir(session)

  # Subscription auth: oauth-marked providers resolve their bearer
  # through the token store (auto-refresh) instead of a static key.
  # ChatGPT additionally needs its Codex-backend headers on every call.
  subscriptionTokenForImpl = proc(provider: string): string {.closure.} =
    result = auth_xai.subscriptionTokenFor(provider)
    if result == "":
      result = auth_openai.subscriptionTokenFor(provider)
    if result == "":
      result = auth_anthropic.subscriptionTokenFor(provider)
  extraHeadersImpl = chatgptExtraHeaders
  api.codexModelsHook = auth_openai.fetchCodexModels
  api.bearerHook = subscriptionBearer
  api.extraHeadersHook = extraHeadersFor

  var activeColorKeys: Table[string, string]
  (activeCurrent, activeProviders, activeColorKeys) = loadStackOrEmpty()
  # Re-apply the directory overlay after the full parse: every
  # [settings] key cascades (compiled default < user config < nearest
  # store), and the parse just re-applied the user config's own values,
  # which would otherwise undo a directory's setting. The
  # default-provider ladder (directory store cascade, config current,
  # most-used ledger, first section) lives in
  # config.resolveDefaultCurrent; selectableProviders() keeps a
  # limitproviders whitelist ahead of every rung — unless the project
  # layer pinned `current`: the repo pin owns selection, and the
  # per-directory sticky must not defeat it on every later start (an
  # accidental switch in one directory would move every start off the
  # pin).
  applyDirSettingsOverlay(safeCwd())
  dirsettings.dirCurrentBaseline = dirsettings.dirCurrentFor(safeCwd())
  if not (projectLayer != "" and currentOriginLayer == projectLayer):
    activeCurrent = resolveDefaultCurrent(safeCwd(), activeCurrent,
                                         selectableProviders())
  if activeProviders.len == 0 and activeCurrent != "":
    # A config that sets `current` but has no [provider] section used to
    # fall through to the first-run wizard, which then refused every name
    # with "already configured" (the wizard's ledger check reads the same
    # `current`). Diagnose the config instead of pretending it's a first
    # run.
    let origin = if currentOriginLayer != "": currentOriginLayer else: configPath()
    die(origin & ": no [provider] section; add one or remove " &
        "'current' from [settings]", ExitConfig)
  # Resolve the real mode now that `[settings] mode` has been read: detect
  # the terminal background unless the config pinned a palette. The palette
  # is re-applied so the welcome screen (rendered next) uses the resolved
  # colors before `[colors]` overrides are layered on top.
  startupTrace("locks-acquired")
  applyPalette(detectColorMode(colorModePref))
  minline.CaretCellFg = OffWhiteFg
  startupTrace("palette-detect")
  if activeColorKeys.len > 0:
    let (both, lightOnly) = splitColorOverrides(activeColorKeys)
    applyColorOverrides(both, lightOnly)
    minline.CaretCellFg = OffWhiteFg
  let wantedProfile =
    if model != "": model
    elif resume and session.profileName != "": session.profileName
    else: ""
  var prof = resolveSessionProfile(wantedProfile, session.profileName)
  if prof.name.len > 0:
    bumpProviderUsage(prof.name)
  var editor = welcome(prof, quiet = promoted)
  startupTrace("welcome")
  # Terminal, session lock, and thread cleanup all funnel through a single
  # exit proc so every exit path restores the same state. SIGTERM/SIGHUP get
  # their own handler because the default disposition skips exit procs.
  addExitProc(cleanup)
  when defined(posix):
    # Fatal-signal terminal restore: termios restore plus one write(2)
    # of the mode-reset escapes only - the stdio lock may be held by
    # whichever thread crashed, so buffered output would hang instead of
    # dying. Registration policy (which signals) lives in signals.nim.
    proc fatalSignalRestore(sig: cint) {.noconv, gcsafe.} =
      signal(sig, SIG_DFL)  # first: no recursive re-entry
      fatprompt.restoreCancelTermios()
      fatprompt.restoreInputTermios()
      # One literal, one write: no allocation on a possibly-corrupt heap.
      # Mirrors minline.restoreTerminal (cursor, attrs, bracketed paste,
      # kitty pop) plus DECSET 2026l, which restoreTerminal balances only
      # on balanced paints - a crash mid-paint would otherwise leave the
      # terminal swallowing output until the next reset.
      if isatty(1.cint) != 0:
        let resetModes = "\x1b[?2026l\x1b[?25h\x1b[0m\x1b[?2004l\x1b[<1u\x1b[>4;0m"
        discard posix.write(1.cint, unsafeAddr resetModes[0], resetModes.len)
      when defined(macosx):
        streamexec.stopSeatbeltStream()
      discard posix.raise(sig)
    # SIGTERM/SIGHUP handler is strictly async-signal-safe: records the
    # signal atomically and wakes any blocked turn/tool so the main
    # thread runs cleanup() (draft flush, lock release, wall teardown,
    # terminal restore) in normal context and re-raises the signal. A
    # second signal escalates immediately to fatalSignalRestore.
    proc signalCleanup(sig: cint) {.noconv, gcsafe.} =
      when defined(macosx):
        streamexec.stopSeatbeltStream()
      if recordTermSignal(sig):
        requestTurnInterruptFromSignal()
      else:
        fatalSignalRestore(sig)
    signal(SIGTERM, signalCleanup)
    signal(SIGHUP, signalCleanup)
    signals.installFatalHandlers(fatalSignalRestore)

    proc exitIfPendingTermSignal() =
      let sig = pendingTermSignal()
      if sig != 0:
        cleanup()
        signal(sig, SIG_DFL)
        discard posix.raise(sig)
  else:
    proc exitIfPendingTermSignal() = discard
  editor.completionCallback = proc(ed: minline.LineEditor): seq[string] =
    completionFor(ed.lineText)
  # The bootstrap provider wizard (and every later prompt) reads via the
  # input thread, whose startup guard is `inputEditor != nil`. Wire the
  # module-global pointers before the wizard can run, or the first-run
  # wizard raises `IOError("input thread stopped")` at its first prompt.
  inputEditor = addr(editor)
  inputMessages = addr(messages)
  inputSession = addr(session)
  inputProfile = addr(prof)
  # The wizard's verification pool cancels via stdin polling on the main
  # thread while the input thread is parked between wizard prompts.
  wizardVerifyCancelHook = installWizardVerifyCancel
  if prof.name == "":
    # First run means no config file anywhere. An existing config with
    # no usable provider is a config problem, not a first run: the
    # wizard would just refuse every name with "already configured".
    let cfgFile = firstExistingConfigFile()
    if cfgFile == "":
      prof = bootstrapProvider(editor)
    else:
      stdout.styledWriteLine fgYellow,
        "no usable provider in " & cfgFile &
        ". use :provider add to configure one.", resetStyle
  session.profileName = prof.name
  # Bash warning (Windows): after the first-run provider wizard, so a fresh
  # user saves their provider before being told to install a bash. The tool
  # itself stays reachable and reports the disable on call.
  warnNoBash()
  startupTrace("warnNoBash")
  # `:btw` typed mid-turn fires and lands on the controller's in-turn
  # beats (stream, backoff, tool waits), not at the next turn boundary.
  installAsideTicks()
  setActiveCommandHook(proc(cmd: string) {.gcsafe.} =
    {.cast(gcsafe).}:
      if fatprompt.askGateArmed():
        # One parse decides what this line is while a card waits: a bare
        # answer or a policy operation goes to the waiting owner, which
        # applies it (the input thread never writes policy). Anything else
        # keeps its ordinary deferral. The generation is read before the
        # parse, so a card that is replaced mid-submit cannot have this
        # line applied to the next question.
        let gen = fatprompt.askGateGeneration()
        let sc = parseSandboxCmd(cmd)
        if sc.kind in {sckAnswer, sckRule}:
          # The typed line is echoed once, exactly as typed, so the
          # decision is visible in scrollback; the waiting turn applies the
          # rule, paints the receipt and retries.
          let echoBytes = formatItem(userPromptItem(cmd))
          termengine.noteNonMessageTail(echoBytes, inputMessages[].len)
          commitTranscriptBytes(echoBytes, restoreEditor = true,
                                reserveFooter = true, clearEditor = true)
          if sc.kind == sckAnswer:
            fatprompt.postAskAnswer(sc.answer, gen)
          else:
            fatprompt.postAskRule(sc, gen)
          dropQueuedCommand(cmd)
          return
      let cStripped = colonForm(cmd).strip
      if cStripped.startsWith(":"):
        let sp = cStripped.find({' ', '\t', '\n'})
        var nm = if sp < 0: cStripped else: cStripped[0 ..< sp]
        let arg = if sp < 0: "" else: cStripped[sp + 1 .. ^1].strip.toLowerAscii
        let forced = nm.len > 1 and nm.endsWith("!")
        if forced: nm = nm[0 ..< ^1]
        let (canon, ambig) = canonicalCommandName(nm)
        if ambig.len == 0 and canon == ":detach":
          # Mid-turn detach: graceful yields at the next step boundary,
          # forced interrupts the running turn now. Either way the main
          # loop picks the pending handoff up once the turn unwinds.
          let headless = arg in ["headless", "--headless", "-h"]
          interactiveRpcRequestHandoff(forced,
            if headless: "headless" else: "")
          if forced:
            requestTurnInterrupt("detach-command")
          dropQueuedCommand(cmd)
          return
      let kind = classifyCommand(cmd)
      case kind
      of ckSafeImmediate:
        if inputMessages == nil or inputSession == nil or inputProfile == nil or
            inputEditor == nil:
          return
        var res = handleCommandResult(cmd, inputMessages[], inputSession[],
                                      inputProfile[], inputEditor[])
        if not res.recognized:
          res = CommandResult(recognized: true, ok: false, name: "command",
                              body: "unknown command: " & cmd.strip &
                                    "  (try :help)\n")
        interactiveRpcCommandOutput(cmd, res.ok, res.body)
        let bytes = plainCommandBodyBytes(res.body)
        commitTranscriptBytes(bytes, restoreEditor = true, reserveFooter = true,
                              clearEditor = true)
        if res.btwQuestion != "":
          # The `?` question item in place of the dropped command echo,
          # the same item the idle path commits for it.
          let questionBytes = formatItem(
            agentPromptItem(res.btwQuestion, BtwQuestionIcon))
          termengine.noteNonMessageTail(questionBytes, inputMessages[].len)
          commitTranscriptBytes(questionBytes, restoreEditor = true,
                                reserveFooter = true)
        # Ran inline: the ieCommand copy onSubmit queued would otherwise
        # double-run at the drain and end the turn before the model's
        # follow-up call (hasQueuedAutosend counts it).
        dropQueuedCommand(cmd)
      of ckQuit:
        pushInputEvent(InputEvent(kind: ieQuit))
        requestTurnInterrupt("quit-command-during-turn")
      of ckMutating, ckModal:
        # Deferred to the next opportunity: the command lines up in the
        # queue behind whatever precedes it, echoed to scrollback with the
        # hourglass exactly like a queued prompt, and the post-turn drain
        # runs it (in order) before any later queued prompt is sent.
        # `:goal edit` is the one write whose editor opens at once: the
        # user is at the keyboard asking to edit now, and in goal mode the
        # running turn can be minutes away. The decision over the edited
        # text still runs at the drain.
        if isGoalEdit(cmd):
          discard ui.openGoalEditNow()
        commitQueuedEcho(cmd)
      else:
        let bytes = plainCommandBodyBytes(
          "unknown command: " & cmd.strip & "  (try :help)\n")
        commitTranscriptBytes(bytes, restoreEditor = true, reserveFooter = true,
                              clearEditor = true)
        dropQueuedCommand(cmd)
  )

  proc performInteractiveDetach(force, preferHeadless, contTurn: bool)

  proc runModeKickoff(m: ModeDesc; armText = ""): bool
    ## Forward: defined after runTurnWithSafetyNet, used by the command
    ## paths below (runDeferredCommand, the idle loop) and the startup
    ## detection after them.

  proc replayResumedHistory() =
    ## A `:resume` swapped `session`/`messages` in place: play the loaded
    ## conversation into scrollback, the same items the startup `-r`
    ## replay renders, committed above the live footer so the chrome
    ## survives. `:resume` already primed the token bar from the last
    ## assistant usage, so the returned usage is not needed here.
    discard replaySessionTail(messages, session.toolLog,
                              contextWindowFor(prof), prof.family,
                              session.goalSteps,
                              btwAsides = session.btwAsides,
                              live = true,
                              clearedSegments = session.clearedSegments)

  proc runDeferredCommand(cmd: string) =
    ## Execute one command deferred from mid-turn. Identical to the idle
    ## loop's command path except there is no prompt echo to commit: the
    ## queue-time hourglass item is unpinned into scrollback first, and
    ## the editor is left alone (it may hold an unrelated half-typed
    ## draft).
    # Unpin this command's hourglass echo into its committed scrollback
    # item (same rows where it sat, hourglass dropped now that it runs) so
    # later output lands below it and any further queued items stay
    # pinned at the bottom. A queued command never enters the messages,
    # so its echo is journal content like the idle path's echo+body
    # bundle (a queued PROMPT does become a message and needs nothing).
    # A mode-verb arm write defers the decision instead: armed, the ⚑
    # kickoff item is the whole announcement and the echo would only
    # repeat the goal text; refused, the echo commits above the refusal
    # like any command's. These handlers paint and spawn nothing, so
    # running one before the echo commit is safe.
    # A `:btw` question defers its echo the same way: committed as the
    # `?` item below when the start succeeded, echoed plainly otherwise.
    let deferEcho = modeArmWrite(cmd) or btwQuestionWrite(cmd) or
        clearFollowText(cmd).len > 0
    if not deferEcho:
      termengine.noteNonMessageTail(formatQueuedPromptItem(cmd), messages.len)
      commitQueuedEchoSend(cmd)
    if classifyCommand(cmd) == ckModal:
      # A modal wizard paints its own prompts and output flush at the
      # cursor without committing, so the idle chrome the turn-end paint
      # left (bar + prompt + drawn caret) must be consumed first, with
      # nothing repainted in its place, or the wizard's rows stack below
      # a stranded caret. The post-wizard body commit (or the input
      # thread's post-finish prompt repaint, for a cancelled wizard)
      # rebuilds the chrome. Transcript commands walk over the chrome
      # themselves inside their output commit.
      commitTranscriptBytes("", restoreEditor = true, reserveFooter = false)
    var res = handleCommandResult(cmd, messages, session, prof, editor)
    if res.recognized and res.detachRequested:
      performInteractiveDetach(res.detachForce, res.detachHeadless, contTurn = false)
    if not res.recognized:
      res = CommandResult(recognized: true, ok: false, name: "command",
                          body: "unknown command: " & cmd.strip &
                                "  (try :help)\n")
    interactiveRpcCommandOutput(cmd, res.ok, res.body)
    if res.disposition == cdModal:
      wizardFinish()
    proc clearSubmittedCommandFooter() =
      if res.clearFooter:
        emitFatPromptEvent clearPendingHintEvent()
        emitFatPromptEvent clearBarEvent()
    if deferEcho:
      if res.ok and (res.startGoalTurn or res.btwQuestion != "" or
                     res.followPrompt.len > 0):
        dropQueuedEcho()
      else:
        termengine.noteNonMessageTail(formatQueuedPromptItem(cmd), messages.len)
        commitQueuedEchoSend(cmd)
    if res.body.len > 0:
      let bodyBytes = plainCommandBodyBytes(res.body)
      termengine.noteNonMessageTail(bodyBytes, messages.len)
      commitTranscriptBytes(bodyBytes,
                            restoreEditor = true,
                            beforeRepaint = clearSubmittedCommandFooter,
                            reserveFooter = true)
    if res.btwQuestion != "":
      let questionBytes = formatItem(
        agentPromptItem(res.btwQuestion, BtwQuestionIcon))
      termengine.noteNonMessageTail(questionBytes, messages.len)
      commitTranscriptBytes(questionBytes, restoreEditor = true,
                            reserveFooter = true)
    if res.replayHistory:
      replayResumedHistory()
    if res.startGoalTurn:
      # A mid-turn mode arm (e.g. a queued `:goal`): work starts as soon
      # as the command has yielded (now). The armed mode comes with the
      # result - a transcript mode is not armed until its kickoff lands.
      discard runModeKickoff(res.armMode, res.armText)
    elif res.ok and res.followPrompt.len > 0:
      # A drained `:clear <text>`: the clear's receipt committed above;
      # the text re-enters the queue as an unechoed line so the drain's
      # ordinary prompt path runs it on the fresh context (its turn and
      # any further queued items drain after it, in order).
      pushInputEvent(InputEvent(kind: ieLine, text: res.followPrompt))

  proc saveSessionReporting(session: Session, messages: JsonNode) =
    ## Submit-path checkpoint: a failed commit is painted into the
    ## transcript once and the submit goes on — the conversation lives in
    ## memory, later checkpoints retry the save, and nothing here loops
    ## on the same failing write.
    try:
      saveSession(session, messages)
    except SessionSaveError as e:
      commitTranscriptBytes(errLnS(e.msg), true)

  proc performInteractiveDetach(force, preferHeadless, contTurn: bool) =
    let sid = sessionIdFromPath(session.savePath)
    let cwdNow = session.cwd
    let modelNow =
      if activeCurrent.len > 0: activeCurrent
      elif prof.name.len > 0: prof.name & "." & prof.model
      else: prof.model
    let terminate = interactiveRpcTerminatePending()
    when defined(posix):
      let localViewer =
        if not terminate and not preferHeadless: interactiveRpcPickLocalTtyClient()
        else: ""
    else:
      let localViewer = ""
    saveSessionReporting(session, messages)
    if not terminate:
      saveHandoffSidecar(session.savePath, HandoffState(
        continueTurn: contTurn,
        rateLimitUntil: api.currentRateLimitUntil(),
        promotedFromPid: getCurrentProcessId(),
        grants: sandbox.sessionGrantsSnapshot(),
      ))
    interactiveRpcEmitHandoff(sid, promoteClientId = localViewer)
    sleep 220
    stopInteractiveRpc()
    releaseActiveSessionLock()
    releaseActiveDirLock()
    emitFatPromptEvent clearPendingHintEvent()
    emitFatPromptEvent clearBarEvent()
    termengine.renderFooter(clearFooterFrame(), inputThreadRunning,
                            addr editor)
    if terminate:
      stdout.writeLine &"● terminated {sid}"
    elif localViewer.len > 0:
      stdout.writeLine &"● detached {sid} (promoted local viewer)"
    else:
      if not notifyOrchestratorAdopt(cwdNow, sid, modelNow, doContinue = contTurn):
        let pid = spawnDetachedHeadless(cwdNow, sid, modelNow, doContinue = contTurn)
        if pid <= 0:
          stderr.writeLine "3code: failed to spawn detached headless session"
          quit(1)
      stdout.writeLine &"● detached {sid} (headless)"
    stdout.flushFile()
    quit(0)

  proc handleBufferedAfterTurn(interrupted: bool): bool =
    ## Drain the queue in order once the turn yields: each queued prompt
    ## runs a full turn (anything queued during that turn drains after
    ## it), each deferred command runs exactly as it would at the idle
    ## prompt. Prompts echo nothing here — the send transition unpins
    ## their queue-time hourglass item into its committed prompt form
    ## (same rows, hourglass dropped) and only then consumes the idle
    ## chrome, repainting the footer + whatever draft the user is still
    ## typing. Returns true when a queued quit should end the session.
    while true:
      let ev = pollInputEvent()
      case ev.kind
      of ieQuit:
        return true
      of ieInterrupt:
        discard  # already handled
      of ieNone:
        # The turn yielded: a mid-turn settings command's deferred config
        # write is ordered with the finalize, not with the prompt repaint
        # (a slow runner surfaces the prompt first, osx), so flush here
        # and not only in the repl loop's rest spin.
        flushSettingConfig()
        if not interrupted and turnYieldedToQueue and
            not interactiveRpcHandoffPending() and
            yieldedToolResultsPending(messages):
          # The turn yielded at a tool boundary for the command(s) that
          # just ran (a queued prompt ran its own turn above and cleared
          # the flag); the model never saw those tool results. Send it
          # back in instead of parking the conversation until the next
          # prompt. An interrupted turn stays stopped: the user
          # cancelled. A command that rewrote the conversation (`:clear`)
          # took the results with it and opts out; one that merely
          # appended its own note (`:sandbox allow ...` prints as a user
          # message) does not.
          turnYieldedToQueue = false
          discard runTurnsInteractive(prof, messages, session)
          continue  # anything queued during the resumed turn drains next
        return false
      of ieCommand:
        releaseIdleSubmittedInput()
        if not ev.echoed:
          continue  # safe/unknown commands ran inline via the hook
        runDeferredCommand(ev.text)
      of ieLine:
        releaseIdleSubmittedInput()
        if prof.name == "":
          editor.prefillText = ev.text
          return false
        if ev.text.strip == "" and ev.attachments.len == 0 and
            allowEmptyPromptEnabled:
          # An empty submit that raced the drain at the turn boundary (the
          # input thread saw idle before this drain began): same contract
          # as the idle empty prompt — continue the session, append nothing.
          discard runTurnsInteractive(prof, messages, session)
          continue
        # A command that raced the same window was queued as a plain
        # line: the input thread read it after `inputTurnActive` had
        # flipped false but before this drain began, so the mid-turn
        # command branch never classified it. Interpret it exactly as
        # the idle prompt would — the command it is, never a prompt —
        # or its text goes to the model as a second request the turn
        # never asked for, and a queued :q exits through the error path
        # instead of a clean quit.
        if ev.attachments.len == 0 and isQuitLine(ev.text):
          return true
        if ev.attachments.len == 0 and startsWithCommandPrefix(ev.text):
          runDeferredCommand(ev.text)
          continue
        var promptText = ev.text
        let displayText = if ev.displayText.len > 0: ev.displayText
                          else: ev.text
        let userContent = buildUserMessage(messages, promptText,
          vision = prof.vision,
          imgDir = sessionImageDir(session.savePath),
          attachments = ev.attachments,
          lastLLM = lastAssistantText(messages, session.lastReply),
          lastPrompt = session.lastPrompt,
          lastCmd = lastBashCommand(session.toolLog, session.lastCmd),
          lastBashOut = lastBashOutput(session.toolLog, session.lastBashOut),
          lastBtw = lastBtwInclude(session.lastBtwQ, session.lastBtwA))
        if ui.lastDeliveryProblem.len > 0:
          # Refused at the drain: an echoed item has left the editor, so put
          # it back (one edit, images re-captured) and drop its hourglass
          # rows; an un-echoed one is still in the buffer untouched.
          if ev.echoed:
            if not fatprompt.restoreRefusedSubmission(addr editor, ev.text,
                ev.attachments, displayText):
              # The draft could not be restored (store closed or a modal
              # editor): keep the wording honest instead of pretending.
              showBriefStatus(messages, ui.lastDeliveryProblem &
                " (draft not restored)")
            dropQueuedEcho()
          showBriefStatus(messages, ui.lastDeliveryProblem)
          continue
        pluginOnPrompt(promptText, session.savePath, prof.name, prof.model)
        if not ev.echoed:
          # A submit that raced the drain from the idle prompt never got a
          # queue-time echo; send it through the ordinary transition.
          commitUserPromptTranscript(displayText & imageAttachEcho())
          resetEditorRowModel(addr editor)
        messages.add %*{"role": "user", "content": userContent}
        if ev.text.strip.len > 0:
          session.lastPrompt = ev.text
        refreshSystemPrompt(messages, prof, session.promptState)
        saveSessionReporting(session, messages)
        if ev.echoed:
          # Unpin this prompt's hourglass echo into its committed
          # prompt item (same rows where it sat, hourglass dropped now
          # that it runs); any further queued items stay pinned.
          # restoreEditor keeps the user's in-progress draft (if any)
          # painted and in the model.
          commitQueuedEchoSend(displayText & imageAttachEcho())
        clearDraft(session)
        discard runTurnsInteractive(prof, messages, session,
                                    pendingMessage = true)
        # keep draining: anything queued during that turn runs next

  # Run one turn + its post-turn cleanup under a single safety net.
  # `runTurnsInteractive` catches ApiError/OSError/IOError/CatchableError
  # inside the turn body, but the cleanup that follows it
  # (`notifyTurnFinished`, `handleBufferedAfterTurn`, the editor redraw)
  # writes to stdout and can raise IOError if the terminal/pipe is
  # already gone. Without this outer catch the IOError escapes main
  # and the process dies silently. We surface it on stderr and quit
  # cleanly so the user isn't left staring at a dead prompt.
  # In debug builds (`nim c`, no `-d:release`) we re-raise so the
  # developer sees the full Nim stack via the unhandled-exception
  # printer instead of the sanitized one-liner.
  proc runTurnWithSafetyNet(): bool =
    ui.publishGoalEditSnapshot(messages, session.goalSteps)
    let sidNow = sessionIdFromPath(session.savePath)
    interactiveRpcUpdateMeta(session.cwd, prof.model, sidNow,
                             busy = true, waitingAsk = false, retrying = false)
    let turnStart = epochTime()
    var turnInterrupted = false
    try:
      let interrupted = runTurnsInteractive(prof, messages, session)
      turnInterrupted = interrupted
      exitIfPendingTermSignal()
      when defined(macosx):
        debugOut "safetyNet: turn returned interrupted=" & $interrupted &
          " after " & $(epochTime() - turnStart) & "s"
      if not interrupted and notifyEnabled and
          epochTime() - turnStart >= NotifyMinSeconds:
        # Fire and forget: the desktop backends shell out (macOS compiles
        # and runs a Swift helper), and a slow or consent-waiting helper
        # must never park the controller between the turn's end and the
        # rest loop the deferred side effects ride.
        notifyTurnFinished(messages)
      result = handleBufferedAfterTurn(interrupted)
    except IOError as e:
      stderr.writeLine "3code: output stream broken (" & e.msg &
        "); session saved. If you ran 3code from a pipe or a now-closed " &
        "terminal, reattach before sending more prompts."
      result = true   # treat as quit so the REPL loop exits cleanly
    except CatchableError:
      when defined(release):
        let e = getCurrentException()
        let trace = e.getStackTrace()
        stderr.writeLine "3code: internal error during turn: " & e.msg
        if trace.len > 0:
          stderr.writeLine trace
        stderr.writeLine "3code: session saved at " & session.savePath &
          ". Please open an issue with the lines above."
        result = true
      else:
        raise
    finally:
      interactiveRpcPushEvent("end", if turnInterrupted: "cancelled" else: "end_turn")
      interactiveRpcUpdateMeta(session.cwd, prof.model,
                               sessionIdFromPath(session.savePath),
                               busy = false, waitingAsk = false, retrying = false,
                               scrollbackTsv = formatScrollbackTsv(messages),
                               updateScrollback = true)

  # A mode was just armed (`:goal TEXT`, `:cyber ...`) or detected at
  # startup: append the harness-autosent kickoff prompt and run the
  # turn now - the mode's work begins the moment the arm happens
  # (the file written, or the kickoff message itself for a transcript
  # mode), never at the next turn boundary. The kickoff item in
  # scrollback is the flag icon plus the goal text alone - no hint line
  # before it, the item itself says what started. The discipline
  # baselines bind here: the first turn is compared against the file as
  # armed, and work-happened starts from the change log as armed. No
  # refreshSystemPrompt: the kickoff rides the existing system prompt
  # exactly like the in-turn feedback continuation in turns.nim.
  # Returns true if a buffered quit/interrupt should end the session.
  # `armText` is the armed text a transcript mode's verb carried (the
  # kickoff IS the arm, so it is not in the conversation yet); file
  # modes ignore it and read their trigger file.
  proc runModeKickoff(m: ModeDesc; armText = ""): bool =
    let cwd = if session.cwd.len > 0: session.cwd else: safeCwd()
    when cyberneticBuild:
      if m.name == "cybernetic":
        var st = loadCyberState(cwd)
        if not st.active: return false
        session.goalNotified = true
        session.readCache = newReadCache()
        session.changeCountStart = 0
        let armOutcome = armSnapshotInteractive(session.readCache, cwd, messages)
        case armOutcome
        of soCancelled:
          return false
        of soTooManyFiles, soTooManyBytes:
          let why =
            if armOutcome == soTooManyFiles: "tree has too many files to snapshot"
            else: "tree is too large to snapshot"
          let bytes = receiptBytes("cybernetic: " & why & ", tracking tool-writes only")
          termengine.noteNonMessageTail(bytes, messages.len)
          commitTranscriptBytes(bytes, true)
        of soArmed: discard
        let other = conflictingMode(m, cwd, messages, session.goalSteps)
        if not noMode(other):
          let conflictBytes = receiptBytes(modeConflictLabel(m, other))
          termengine.noteNonMessageTail(conflictBytes, messages.len)
          commitTranscriptBytes(conflictBytes, true)
        let planDisplay = cyberPlanDisplayPath(cwd)
        var kickoff: JsonNode
        case st.phase
        of cpPlanning:
          let promptText = if armText.len > 0: armText else: st.prompt
          kickoff = cyberPlanningPrompt(promptText, planDisplay)
        of cpTask:
          let doc = parseCyberPlan(readCyberPlan(cwd))
          var idx = st.currentTaskIndex
          if idx < 0 or idx >= doc.tasks.len or doc.tasks[idx].status != ctsPending:
            idx = nextPendingTaskIndex(doc)
          if idx < 0:
            return false
          st.currentTaskIndex = idx
          saveCyberState(cwd, st)
          kickoff = cyberTaskKickoffPrompt(doc, idx, planDisplay)
        of cpUpdating:
          let doc = parseCyberPlan(readCyberPlan(cwd))
          let idx = if st.currentTaskIndex >= 0 and st.currentTaskIndex < doc.tasks.len:
                      st.currentTaskIndex else: 0
          let taskText = if idx < doc.tasks.len: doc.tasks[idx].text else: ""
          kickoff = cyberUpdaterPrompt(planDisplay, idx, doc.tasks.len,
                                       taskText, gvkSatisfied, "")
        of cpFinalReview, cpInactive:
          return false
        messages.add kickoff
        refreshSystemPrompt(messages, prof, session.promptState)
        saveSessionReporting(session, messages)
        commitTranscriptBytes(
          formatItem(agentPromptItemFor(kickoff, kickoff{"content"}.getStr)), true)
        return runTurnWithSafetyNet()
    let modeText =
      if m.transcript: armText else: readModeText(m, session.cwd)
    session.goalNotified = true
    session.modeSnapshot = modeText
    if session.readCache != nil:
      session.changeCountStart = session.readCache.changes.len
    # A second live mode while one starts is a refused arming: say so
    # once, right above the kickoff item (same order as the
    # turn-boundary detection in turns.nim).
    let other = conflictingMode(m, session.cwd, messages,
                                session.goalSteps)
    if not noMode(other):
      let conflictBytes = receiptBytes(modeConflictLabel(m, other))
      termengine.noteNonMessageTail(conflictBytes, messages.len)
      commitTranscriptBytes(conflictBytes, true)
    let kickoff = m.kickoffMessage(modeText)
    messages.add kickoff
    saveSessionReporting(session, messages)
    commitTranscriptBytes(
      formatItem(agentPromptItem(
        kickoffDisplayText(kickoff{"content"}.getStr),
        agentPromptMarker(kickoff))), true)
    result = runTurnWithSafetyNet()

  # Run a prompt that arrived on the command line (or was queued during
  # startup) through the exact same sequence as a typed submit in the
  # REPL loop below: append the message, refresh the system prompt, do
  # the user-submit transition (receipt repaint + prompt echo), reset the
  # editor, clear the draft, run the turn, and fire the turn-finished
  # notification under the same condition as a typed turn. Returns true
  # if a buffered quit/interrupt event should end the session.
  proc runInitialPrompt(textIn: string): bool =
    var text = textIn
    pluginOnPrompt(text, session.savePath, prof.name, prof.model)
    messages.add %*{"role": "user", "content": buildUserMessage(messages, text,
      vision = prof.vision, imgDir = sessionImageDir(session.savePath),
      lastLLM = lastAssistantText(messages, session.lastReply),
      lastPrompt = session.lastPrompt,
      lastCmd = lastBashCommand(session.toolLog, session.lastCmd),
      lastBashOut = lastBashOutput(session.toolLog, session.lastBashOut),
      lastBtw = lastBtwInclude(session.lastBtwQ, session.lastBtwA))}
    if textIn.strip.len > 0:
      session.lastPrompt = textIn
    refreshSystemPrompt(messages, prof, session.promptState)
    # Persist before the turn starts: a kill during the first model call
    # (job teardown of a detached oneshot, power loss) otherwise loses the
    # prompt entirely - the .3log stays empty until the first response and
    # a CLI prompt never passes through the draft sidecar.
    saveSessionReporting(session, messages)
    emitUserSubmit(text & imageAttachEcho())
    resetEditorRowModel(addr editor)
    clearDraft(session)
    result = runTurnWithSafetyNet()

  try:
    # Draw the initial chrome at the bottom of the welcome screen. On
    # resume with prior usage we paint bar+prompt carrying the last
    # response's tokens (typing-ready shape from `endTurn`). On resume
    # without usage and on a fresh start we paint *just* the prompt —
    # the bar stays hidden until the first model response brings real
    # values to put in it. From the first `paintBarPrompt` onward the
    # bar+prompt are always visible.
    if restoredDraft.len > 0:
      editor.prefillText = restoredDraft
    let handoffResume = loadAndClearHandoffSidecar(session.savePath)
    if handoffResume.isSome:
      let hs = handoffResume.get
      if hs.continueTurn:
        continueOnStart = true
      if hs.rateLimitUntil > 0:
        api.restoreRateLimitDeadline(hs.rateLimitUntil)
      for g in hs.grants:
        discard sandbox.applySessionGrantRule(g)
    # Interactive local RPC host (on by default, opt-out via `--no-rpc` or
    # `[settings] rpc = off`). Exposes hardened loopback RPC with real-time
    # mirroring so `3code attach` and mobile/orchestrator can observe, prompt,
    # and trigger promotion/headless detach.
    let rpcSettingOff = runtime.get("rpc").toLowerAscii in ["off", "false", "0", "no"]
    if (prompt == "" or interactive) and not noRpc and not rpcSettingOff:
      let sid0 = sessionIdFromPath(session.savePath)
      let rpcPort = startInteractiveRpc(session.cwd, prof.model, sid0,
                                        formatScrollbackTsv(messages))
      if rpcPort > 0:
        termengine.mirrorTranscriptHook = proc(bytes: string) {.gcsafe.} =
          let plain = stripAnsi(bytes).replace("\r\n", "\n").replace('\r', '\n').strip
          if plain.len == 0 or plain.startsWith("● ") or plain.startsWith("❯ "):
            return
          if plain.startsWith("» ") or plain.startsWith("⚑ ") or
              plain.startsWith("◈ "):
            interactiveRpcPushEvent("notice", plain)
          else:
            interactiveRpcPushEvent("tool", plain)
        fatprompt.mirrorContentDelta = proc(chunk: string) {.gcsafe.} =
          interactiveRpcPushEvent("delta", chunk)
        fatprompt.mirrorReasoningDelta = proc(text: string) {.gcsafe.} =
          interactiveRpcPushEvent("reasoning", text)
        fatprompt.mirrorRetryNotice = proc(msg: string) {.gcsafe.} =
          interactiveRpcPushEvent("retry", msg)
        fatprompt.mirrorFinalUsage = proc(usage: Usage; window, elapsed: int) {.gcsafe.} =
          let w = if window > 0: $window else: "-"
          interactiveRpcPushEvent("usage",
            &"prompt={usage.promptTokens} completion={usage.completionTokens} window={w} elapsed={elapsed}")
        fatprompt.mirrorAskArmed = proc(gen: int; desc: fatprompt.AskDescriptor) {.gcsafe.} =
          interactiveRpcAskArmed(gen, desc)
        fatprompt.mirrorAskResolved = proc(res: fatprompt.AskResolution) {.gcsafe.} =
          interactiveRpcAskResolved(res)
        ui.remoteInputPollHook = proc(line: var string; emptySubmit: var bool;
                                      literalPrompt: var bool;
                                      modalCommand: var bool;
                                      isDetach: var bool; detachForce: var bool;
                                      detachMode: var string): bool =
          if interactiveRpcConsumeHandoff(detachForce, detachMode):
            isDetach = true
            return true
          var pText = ""
          var isCont = false
          var isLiteral = false
          var isModal = false
          if interactiveRpcPopPrompt(pText, isCont, isLiteral, isModal):
            literalPrompt = isLiteral
            modalCommand = isModal
            if isCont:
              emptySubmit = true
              line = ""
            else:
              line = pText
            return true
          false
        turns.detachYieldHook = proc(): bool {.closure, gcsafe.} =
          interactiveRpcHandoffPending()
        api.handoffWaitHook = proc(): bool {.closure, gcsafe.} =
          interactiveRpcHandoffPending()

    if resume and not promoted:
      stdout.write "\n"
      stdout.styledWriteLine styleDim, &"● resumed {sessionIdFromPath(session.savePath)}", resetStyle
      let window = contextWindowFor(prof)
      let lastUsage = replaySessionTail(messages, session.toolLog,
                                        window, prof.family,
                                        session.goalSteps,
                                        btwAsides = session.btwAsides,
                                        clearedSegments = session.clearedSegments)
      if lastUsage.totalTokens > 0:
        # Same shape as `endTurn`: gap row + bar+prompt in typing-ready
        # state, carrying the last response's usage so
        # the bar replaces what would otherwise be the last receipt.
        # `pendingHint` is primed so the next user submit converts this
        # bar into the receipt for that response. Painted through the
        # fat-prompt runtime so the chrome's height is registered in the
        # engine: a raw paint leaves `paintedFooterRows` at 0, and every
        # keystroke repaint then under-walks and stacks a duplicate
        # gap+bar pair per keypress.
        stdout.write "\n"
        let label = tokenLineLabel(lastUsage, window)
        emitFatPromptEvent setBarEvent(label, hasGap = true)
        emitFatPromptEvent setPendingHintEvent(lastUsage, window, -1)
        emitFatPromptEvent setRestingLabelEvent(
          contextLabel(lastUsage.promptTokens, window))
        paintResumedBarPrompt(label)
      else:
        paintInitialPrompt(prof)
    else:
      if promoted:
        stdout.write "\n"
        stdout.styledWriteLine styleDim, &"● promoted {sessionIdFromPath(session.savePath)}", resetStyle
      paintInitialPrompt(prof)
    # Plugins registered their CLI surface before argv was parsed; for
    # a run that got this far the load itself already happened there, so
    # this is usually a no-op (embedding and odd entry points still hit
    # it). The session event fires with the final profile and session
    # path. Messages > 1 means a resumed session, not a fresh
    # system-only one.
    pluginsDiscoverAndLoad()
    pluginOnSessionStart(session.savePath, session.cwd, prof.name,
                         prof.model, messages.len > 1, messages.len)

    # The startup paint is a render boundary the tty harness synchronizes
    # on: without the frame event the first captured frame can predate the
    # chrome (or miss it entirely when the PTY burst is coalesced).
    tabtitle.setTabTitleLabel(safeCwd())
    tabtitle.paintTabTitleIdle()
    emitTestFrameEvent()
    startupTrace("first-prompt-painted")
    # A mode that is already armed when the session opens is just as
    # live as one armed by its verb mid-session: a trigger file on
    # disk (whoever wrote it meant work to happen) or, for goal mode,
    # the conversation's own unretired kickoff - a resumed session
    # picks the mode back up from the .3log. Kick the mode's work off
    # now - the same kickoff path `:goal TEXT` takes - instead of
    # waiting for the first prompt to hit a turn-end boundary - unless
    # the goal's work is not owed (a cancelled turn, a satisfied goal).
    # `modeWorkOwedOnLaunch` is that rule; a kickoff stanza already in
    # the conversation is no reason to idle, so a resumed session with an
    # open goal starts work. Session cwd, not process cwd: same
    # authority as the turn-end check in turns.nim.
    let mode = activeMode(session.cwd, messages, session.goalSteps)
    if modeWorkOwedOnLaunch(mode, session, messages):
      if runModeKickoff(mode):
        quit(0)
    if prompt != "" and runInitialPrompt(prompt):
      # quit, not return: unwinding `editor` while the input thread still
      # holds it is the Windows oneshot SIGSEGV (illegal storage access).
      quit(0)
    # Oneshot: a prompt given on the command line runs once and exits. Only
    # -i/--interactive keeps the REPL open afterward (and no prompt at all
    # means a fresh interactive session). The idle prompt painted by endTurn
    # is transient chrome; clear it so the process ends on the last reply
    # line rather than a dangling caret.
    if prompt != "" and not interactive:
      emitFatPromptEvent clearPendingHintEvent()
      emitFatPromptEvent clearBarEvent()
      termengine.renderFooter(clearFooterFrame(), inputThreadRunning,
                              addr editor)
      quit(0)
    if continueOnStart and prof.name != "" and messages.len > 1:
      if runTurnWithSafetyNet():
        quit(0)
    # Rebreak window source: the committed transcript tail is re-rendered
    # above the volatile block - at the new width on a width change (breaks
    # on word boundaries instead of the terminal's mid-word reflow), and at
    # the current width when Ctrl-O opens a finished block in place. Only
    # while the thread owning the live messages says it may be read: parked
    # in the input wait, or inside its own forced repaint - and never while
    # a modal wizard owns the screen. Windows stays frozen-rows for a width
    # change (ConPTY's resize model already full-repaints, and the walk math
    # would double-paint there); the engine only calls this provider for a
    # forced rebreak there.
    proc tailRowsAt(width, budget: int): seq[string] {.closure, gcsafe.} =
      if not fatprompt.tailRowsReadable(): return @[]
      if inputModalActive.load(moAcquire): return @[]
      if inputMessages == nil or inputSession == nil or
          inputProfile == nil:
        return @[]
      {.cast(gcsafe).}:
        # The reply still streaming committed rows the model cannot
        # re-render yet (its message lands at end of stream); they ride
        # the journal as one unit at the current messages length.
        var journal = termengine.tailJournalSnapshot()
        journal.add termengine.liveProseTailSnapshot(inputMessages[].len)
        result = renderTailRows(inputMessages[], inputSession[].toolLog,
          contextWindowFor(inputProfile[]), inputProfile[].family,
          journal, width, budget,
          inputSession[].goalSteps,
          btwAsides = inputSession[].btwAsides,
          clearedSegments = inputSession[].clearedSegments,
          expandedToolIdx = fatprompt.expandedToolIdxNow())
    termengine.transcriptTailRows = tailRowsAt
    while true:
      # Parked: the input wait is the one window where the session
      # messages are stable, so the rebreak provider may read them.
      when defined(macosx):
        debugOut "repl loop: iteration top"
      ui.publishGoalEditSnapshot(messages, session.goalSteps)
      markReplParked(true)
      var done = false
      var emptySubmit = false
      var submittedAttachments: seq[SubmittedAttachment]
      var displayLine = ""
      var literalPrompt = false
      var remoteModal = false
      var line = readInput(editor, done, emptySubmit, submittedAttachments,
        displayLine, literalPrompt, remoteModal)
      markReplParked(false)
      exitIfPendingTermSignal()
      journalAnchorMessagesLen = messages.len
      if done:
        echo ""
        break
      if remoteModal and line.len > 0 and submittedAttachments.len == 0:
        # A remote client asked for a ckModal command on this interactive
        # session: run the same dispatcher, with the wizard's prompts routed
        # through structured interactions (the terminal stays a live answer
        # path via the input-event queue). Local typed modal commands keep
        # the original terminal wizard path.
        interactiveRpcModalBegin()
        commitTranscriptBytes("", restoreEditor = true, reserveFooter = false)
        var cmdOk = false
        var cmdBody = ""
        let prevInterHook = ui.wizardInteractionHook
        ui.wizardInteractionHook = proc(req: ui.WizardInteractionRequest): string =
          interactiveRpcInteractionPrompt(req, line)
        try:
          let res = handleCommandResult(line, messages, session, prof, editor)
          cmdOk = res.ok
          cmdBody = res.body
        except minline.InputCancelled:
          discard
        except CatchableError as e:
          cmdBody = "error: " & e.msg
        finally:
          ui.wizardInteractionHook = prevInterHook
          discard interactiveRpcCancelInteraction("terminal")
          interactiveRpcModalEnd()
        interactiveRpcCommandOutput(line, cmdOk, cmdBody)
        if cmdBody.len > 0:
          let bodyBytes = plainCommandBodyBytes(cmdBody)
          termengine.noteNonMessageTail(bodyBytes, messages.len)
          commitTranscriptBytes(bodyBytes, restoreEditor = true,
                                reserveFooter = true)
        continue
      if line == "" and submittedAttachments.len == 0:
        # Empty prompt: continue the ongoing session. A turn runs on the
        # messages exactly as they stand — no user message appended, no
        # `❯` echo, nothing written to the .3log — with the previous turn's
        # pending receipt committed where the bar sat, the same submit
        # transition a real prompt takes. Needs an ongoing conversation
        # (a system-only session has nothing to continue) and a provider;
        # otherwise the empty submit stays the old no-op. An idle Ctrl-C /
        # ESC also returns "" here but leaves `emptySubmit` false, so it
        # never triggers a turn.
        if emptySubmit and allowEmptyPromptEnabled and
            prof.name != "" and messages.len > 1:
          commitPendingSubmitReceipt()
          receiptTouchesNextResponse = true
          resetEditorRowModel(addr editor)
          if runTurnWithSafetyNet(): break
        continue
      let commandish = not literalPrompt and submittedAttachments.len == 0
      let t = line.strip
      if commandish and isQuitLine(t): break
      if commandish and startsWithCommandPrefix(line):
        # Unpark before the command runs: an idle `:!` can block in the
        # sandbox ask gate for the whole ask window, and the parked input
        # thread would never read the typed `:a`/`:d` that answers it.
        # The command's own echo commit below clears the editor the same
        # way it does for the queued mid-turn path, which also runs
        # unparked.
        releaseIdleSubmittedInput()
      # A `:clear <text>` arm: the clear commits its receipt alone (no
      # echo of the typed line - the ❯ item the text becomes is the
      # announcement), then the text continues as an ordinary prompt on
      # the fresh context by replacing the line below.
      block:
        let followText = if not commandish: ""
                         else: clearFollowText(line)
        if followText.len > 0:
          let clearResult = handleCommandResult(":clear", messages, session,
                                                prof, editor)
          let clearBytes = plainCommandBodyBytes(clearResult.body)
          termengine.noteNonMessageTail(clearBytes, messages.len)
          commitTranscriptBytes(
            clearBytes,
            restoreEditor = true,
            reserveFooter = true,
            clearEditor = true)
          releaseIdleSubmittedInput()
          line = followText
          # The typed command line is not what gets echoed: the follow
          # text is, and it carries no attachment labels.
          displayLine = ""
      let commandResult = if not commandish:
                            CommandResult(recognized: false)
                          else:
                            handleCommandResult(line, messages, session, prof, editor)
      if commandResult.recognized:
        interactiveRpcCommandOutput(line, commandResult.ok, commandResult.body)
        if commandResult.detachRequested:
          performInteractiveDetach(commandResult.detachForce,
                                   commandResult.detachHeadless,
                                   contTurn = false)
        if commandResult.disposition == cdModal:
          # The modal wizard runs on the input thread via
          # `wizardReadLine` (see `src/threecode/fatprompt/runtime.nim`).
          # The wizard keeps `inputModalActive` held across successful
          # submits so the persistent prompt cannot race the wizard's
          # post-processing (verify round-trip, ledger write, status
          # lines). Releasing the hold here, after `handleCommandResult`
          # returns, lets the input thread repaint the persistent prompt
          # on the row directly below whatever the wizard's caller wrote
          # — instead of overlapping `❯ ` with `verifying... ok`.
          wizardFinish()
          # The wizard's status lines (`added <name>`, the resulting
          # profile) are ordinary transcript items, committed through the
          # same single history path as every other command result.
          if commandResult.body.len > 0:
            let statusBytes = plainCommandBodyBytes(commandResult.body)
            termengine.noteNonMessageTail(statusBytes, messages.len)
            commitTranscriptBytes(
              statusBytes,
              restoreEditor = true,
              reserveFooter = true)
          continue
        # This path bundles two distinct items (prompt echo + command
        # output) into a single transcript commit. `appendTranscript`
        # prepends exactly one separator before the whole blob; the blank
        # between the echo and the command output must be inserted here.
        # A mode-verb arm write echoes nothing: the `⚑` kickoff item is
        # the whole announcement, and the ⚑-led goal text below would
        # only repeat the echoed command line. With the arm receipt also
        # gone the commit is empty - it consumes the typed line's rows
        # and commits nothing, and the kickoff lands in their place.
        let suppressEcho = commandResult.ok and commandResult.startGoalTurn and
          modeArmWrite(line)
        # A `:btw` question in flight is its own `?`-led item (the goal
        # kickoff's shape): the command name is dropped, the question
        # stands where the echoed prompt line would have.
        let questionEcho = commandResult.ok and commandResult.btwQuestion != ""
        if questionEcho:
          # The aside's `?` echo is its log record too, anchored where it
          # was committed. Scrollback-only: never a wire message.
          session.btwAsides.add BtwAsideRecord(
            after: messages.len, isQuestion: true,
            text: commandResult.btwQuestion, usage: Usage())
        let echoBytes =
          if suppressEcho: ""
          elif questionEcho:
            formatItem(agentPromptItem(commandResult.btwQuestion,
                                       BtwQuestionIcon))
          else: formatItem(userPromptItem(line))
        let commandBytes = plainCommandBodyBytes(commandResult.body)
        let bytes =
          if suppressEcho: commandBytes
          elif questionEcho and commandBytes.len == 0: echoBytes
          else: echoBytes & "\r\n\r\n" & commandBytes
        proc clearSubmittedCommandEditor() =
          # No editor model reset here: the commit's walk-up must still see
          # the multi-row command the terminal is showing. clearEditor below
          # drops it inside the commit, after the walk-up.
          if commandResult.clearFooter:
            emitFatPromptEvent clearPendingHintEvent()
            emitFatPromptEvent clearBarEvent()
        # The echo + command body live in scrollback only (commands never
        # enter the messages), so the rebreak window must replay them from
        # the journal.
        termengine.noteNonMessageTail(bytes, messages.len)
        # A draft typed while the command ran (an idle `:!` shell takes
        # input the whole while) must survive the commit: the submitted
        # command text is already gone from the editor, so only an empty
        # editor takes the model reset.
        commitTranscriptBytes(
          bytes,
          restoreEditor = true,
          beforeRepaint = clearSubmittedCommandEditor,
          reserveFooter = true,
          clearEditor = not fatprompt.promptHasDraft(),
          extraWalkRows = commandResult.preNewlineRows)
        # A `:resume` body announces the swap above; the replay lands
        # the loaded conversation below it, above the footer chrome.
        if commandResult.replayHistory:
          replayResumedHistory()
        # The command's line is sent and the editor buffer is gone, so its
        # draft sidecar goes with it. A `:goal ...` arm is a message send
        # like any prompt: left on disk, the goal statement comes back
        # prefilled at the next launch (or resume) after the goal retires.
        # Both scopes go - the sidecar's scope flips with the `.3log`'s
        # first commit, which this send is about to make.
        clearDraft(session)
        releaseIdleSubmittedInput()
        if commandResult.startGoalTurn:
          if runModeKickoff(commandResult.armMode, commandResult.armText):
            break
        continue
      if prof.name == "":
        let noProvider = errLnS("no provider configured. use :provider add")
        termengine.noteNonMessageTail(noProvider, messages.len)
        commitTranscriptBytes(noProvider, true)
        releaseIdleSubmittedInput()
        continue
      let rawLine = line
      let userContent = buildUserMessage(messages, line,
        vision = prof.vision, imgDir = sessionImageDir(session.savePath),
        attachments = submittedAttachments,
        lastLLM = lastAssistantText(messages, session.lastReply),
        lastPrompt = session.lastPrompt,
        lastCmd = lastBashCommand(session.toolLog, session.lastCmd),
        lastBashOut = lastBashOutput(session.toolLog, session.lastBashOut),
        lastBtw = lastBtwInclude(session.lastBtwQ, session.lastBtwA))
      if ui.lastDeliveryProblem.len > 0:
        # Delivery cannot proceed: nothing has cleared the editor, so the
        # draft (text and live attachments) is still there to edit. Say why
        # above the prompt and stay at the prompt.
        showBriefStatus(messages, ui.lastDeliveryProblem)
        releaseIdleSubmittedInput()
        continue
      pluginOnPrompt(line, session.savePath, prof.name, prof.model)
      messages.add %*{"role": "user", "content": userContent}
      if rawLine.strip.len > 0:
        session.lastPrompt = rawLine
      refreshSystemPrompt(messages, prof, session.promptState)
      # Same mid-turn-kill window as runInitialPrompt: the draft sidecar
      # is cleared below, so without this save the typed prompt only
      # lands in the .3log after the first model response.
      saveSessionReporting(session, messages)
      # User-submit transition: walk back to the previous turn's bar
      # row, repaint it as the receipt (cyan, skipped on the first turn),
      # echo the user's input as scroll-history content. Cursor lands
      # on the row directly after the last echo line, where callModel's
      # leading `\n` will set up the new spinner-footer scratch row.
      emitUserSubmit((if displayLine.len > 0: displayLine else: line) &
        imageAttachEcho())
      interactiveRpcPushEvent("user", rawLine)
      resetEditorRowModel(addr editor)
      # The prompt is now a committed user turn: drop the draft sidecar so a
      # clean exit doesn't restore text the user already sent.
      clearDraft(session)
      let turnEnded = runTurnWithSafetyNet()
      var hForce = false
      var hMode = ""
      if interactiveRpcConsumeHandoff(hForce, hMode):
        let contTurn = not hForce and
          (turnYieldedToQueue or
           api.currentRateLimitUntil() > int64(epochTime()))
        performInteractiveDetach(hForce, hMode == "headless", contTurn = contTurn)
      if turnEnded: break
    if session.savePath.len > 0:
      let sp = handoffSidecarPath(session.savePath)
      if fileExists(sp):
        try: removeFile(sp)
        except OSError: discard
    sandbox.clearSessionGrants()
    stopInteractiveRpc()
    pluginsShutdown()

  except IOError as e:
    stderr.writeLine "3code: output stream broken (" & e.msg &
      "); session saved."
    quit(0)
  except CatchableError:
    when defined(release):
      let e = getCurrentException()
      let trace = e.getStackTrace()
      stderr.writeLine "3code: internal error: " & e.msg
      if trace.len > 0:
        stderr.writeLine trace
      stderr.writeLine "3code: session saved at " & session.savePath &
        ". Please open an issue with the lines above."
      quit(1)
    else:
      raise
when isMainModule:
  main()
