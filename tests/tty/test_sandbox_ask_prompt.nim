discard """
  ## The ask gate's answers are submitted commands on a real tty (posix
  ## PTY or Windows ConPTY): typing stays in the editor while an ask
  ## waits, and `:a` / `:d` submitted mid-turn answer it. The card is
  ## a sandbox ask card (Ctrl-G or :a to allow the path,
  ## :f or Ctrl-2 to allow its directory, :d or Ctrl-4 to deny) with the
  ## deadline counting down on the deny row; allow and deny (explicit or
  ## timeout) both persist a rule, flipping an identical ask rule in
  ## place. What the model receives from the gate is nothing but the tool's
  ## own result; the one harness note is the bash re-execution:
  ## `Note: Command was re-executed after user approval`, which rides its
  ## tool result. The diff receipt ends with `command rerun`. The stub
  ## binary normally skips
  ## sandbox init (REPL tests want the pre-sandbox timing);
  ## test.stub_sandbox=1 opts this suite back in so the ask rules are
  ## enforced for real. `:! CMD` rides the same runBashWithViewport ask
  ## gate a model bash call takes, without stubbing the model turn; the
  ## write-tool tests pin the file-tool dispatch hook with a stubbed
  ## one-write model turn. The bash legs need kernel enforcement of
  ## bash children, so they probe the backend once and skip where it is
  ## absent (Windows CI has no sandwall fence; a proven host runs them
  ## for real); the tool legs are policy-driven in-process and run
  ## everywhere. The card rides the live tool viewport and the item
  ## commit folds it away, so the durable assertions are the policy
  ## file, the retry's effect on disk, and, for bash, the re-execution
  ## note the session records.
"""
import std/[json, os, osproc, strutils, times, unittest]
import threecode/defaults
import tty_expect
from ask_catalogue import noteRowOf
import ttty/grid
import stub_helpers

func np(s: string): string =
  ## On Windows, 3code renders and writes policy paths with native `\`.
  when defined(windows):
    s.replace("./", ".\\")
     .replace("vault/", "vault\\")
     .replace("vault2/", "vault2\\")
     .replace("locked/", "locked\\")
  else:
    s

proc baselinePolLines(): seq[string] =
  for line in baselinePolicyText.strip.splitLines:
    let s = line.strip
    if s.len > 0: result.add s

func nativePolText(s: string): string =
  let base = when defined(windows):
    np(s).replace("deny /\n", "deny *:\\\n").replace("ask /\n", "ask *:\\\n")
  else:
    s
  for floor in ["deny /\n", "ask /\n", "deny *:\\\n", "ask *:\\\n"]:
    if base.startsWith(floor):
      return floor & baselinePolicyText & base[floor.len .. ^1]
  base

func nativePolSeq(lines: openArray[string]): seq[string] =
  for line in lines:
    when defined(windows):
      if line == "deny /": result.add "deny *:\\"
      elif line == "ask /": result.add "ask *:\\"
      else: result.add np(line)
    else:
      result.add line

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" /
    ("sandbox_ask_" & name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  createDir(result / "data")
  createDir(result / "run" / "vault")
  createDir(result / "run" / "locked")
  writeFile(result / "run" / ".sandbox",
    nativePolText("deny /\nallow ./\nask ./vault\ndeny ./locked\n"))

proc writeConfiguredProvider(root: string) =
  createDir(root / "xdg" / "3code")
  writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
""")

proc askEnv(root: string; askTimeoutMs: int; responses = "";
           visual = ""): seq[EnvVar] =
  createDir(root / "tmp")
  result = @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "data"),
    (key: "test.stub_sandbox", val: "1"),
    (key: "settings.ask_timeout_ms", val: $askTimeoutMs),
  ]
  if responses.len > 0:
    result.add (key: "test.stub_responses", val: responses)
  if visual.len > 0:
    # `:sandbox edit` runs $VISUAL on the policy file; a fixture script
    # makes the editor's effect deterministic.
    result.add (key: "VISUAL", val: visual)

proc writeTurnResponses(root: string; path, body: string) =
  ## A one-write model turn: the first stub response issues the write
  ## tool call, the second ends the turn with plain content.
  writeFile(root / "run" / "stub_responses.json", $(%*[
    {"content": "", "tool_calls": [{
      "id": "call_1", "type": "function",
      "function": {"name": "write",
                   "arguments": $(%*{"path": path, "body": body})}}]},
    {"content": "saved"}
  ]))

proc writeApplyPatchResponses(root: string; body: string) =
  ## A one-apply_patch model turn: the first stub response issues the
  ## apply_patch tool call (the glm family aliases it to akApplyPatch,
  ## the same dispatch a gpt-oss profile uses), the second ends the
  ## turn with plain content.
  writeFile(root / "run" / "stub_responses.json", $(%*[
    {"content": "", "tool_calls": [{
      "id": "call_1", "type": "function",
      "function": {"name": "apply_patch",
                   "arguments": $(%*{"input": body})}}]},
    {"content": "saved"}
  ]))

proc startAskSession(root: string; askTimeoutMs: int;
                      tmpDir = ""; responses = "";
                      visual = ""; keepHistory = false): TtySession =
  var env = askEnv(root, askTimeoutMs, responses, visual)
  if tmpDir.len > 0:
    for i in 0 ..< env.len:
      if env[i].key == "TMPDIR": env[i].val = tmpDir
  newTtySession(ensureStubBinary(), args = ["-x", "-i"], cwd = root / "run",
                env = env, keepHistory = keepHistory)

proc typeText(s: TtySession; text: string) =
  for ch in text:
    s.send($ch)
    s.drain(10)

proc answerAsk(s: TtySession; ans: string) =
  ## The answer is a submitted command (`:a` / `:d`), not a diverted
  ## key: type it and press Enter while the ask waits. The pre-send
  ## drain keeps the submit from outrunning the gate arming (the card's
  ## last line paints microseconds before the ask arms); an early
  ## submit would queue behind the turn instead of answering it.
  s.drain(80)
  s.typeText ans
  s.send "\n"
  s.drain(30)

proc cardStaysOff(s: TtySession; timeoutMs = 2_000): bool =
  ## Whether the ask card never reaches the live screen in the window:
  ## a run that hard-denies must not paint a question at all.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    s.drain(20)
    let scr = s.screenText()
    if "▤ allow " in scr or "▤ read " in scr: return false
    sleep(20)
  true

proc waitScreenGone(s: TtySession; text: string; timeoutMs = 2_000): bool =
  ## Whether `text` left the live screen within the window. Scrollback
  ## keeps every past frame, so a card that painted once is in
  ## `historyText` forever; only the screen shows the rows as they are
  ## now.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    s.drain(20)
    if text notin s.screenText(): return true
    sleep(20)
  false

proc blankRowsBelow(s: TtySession; needle: string): int =
  ## Blank rows between the screen row holding `needle` and the next
  ## non-blank row below it; -1 when `needle` is off screen. The one
  ## inter-item separator is the contract every commit writes, so a
  ## count above 1 is a stranded row.
  let rows = s.rows()
  for i in 0 ..< rows.len:
    if needle in rows[i]:
      var j = i + 1
      while j < rows.len and rows[j].strip.len == 0: inc j
      return j - i - 1
  -1

proc checkBlankRows(tty: TtySession; needle: string; want: int) =
  ## `blankRowsBelow` as a check that dumps the frame it judged: the
  ## screen is the whole assertion, so a bare count in a CI log says
  ## nothing about how the rows actually composed.
  let got = blankRowsBelow(tty, needle)
  if got != want:
    echo "  blank rows below \"", needle, "\": got ", got, ", want ", want
    for row in tty.rows():
      echo "  row|", row, "|"
  check got == want

var bashBackendCache = -1
var restrictBaselineCache = -1
var landlockBitesCache = -1

proc restrictBaselineBites(): bool =
  ## Whether the toggle leg's denial bites on this host: it comes from
  ## the restrict baseline (the policy's one writable root is the only
  ## writable path), not from the user-namespace mount masks that
  ## bashSandboxWorks probes — so container hosts without unprivileged
  ## userns still run it. The probe reproduces the leg's exact
  ## dependency: a policy-driven restrict with an ask rule, a write
  ## outside the writable root, and a denial in the output. Mirrors the
  ## probe pattern of bashSandboxWorks.
  if restrictBaselineCache >= 0: return restrictBaselineCache == 1
  let tmp = getTempDir() / ("restrict_baseline_" & $getCurrentProcessId())
  try: removeDir(tmp) except CatchableError: discard
  createDir(tmp / "proj")
  writeFile(tmp / ".sandbox", nativePolText("deny /\nallow ./\nask ./proj/vault\n"))
  let probe = getTempDir() / ("restrict_out_" & $getCurrentProcessId())
  try: removeFile(probe) except CatchableError: discard
  when defined(windows):
    let cmd = "cmd /c echo x > " & probe.quoteShell
  else:
    let cmd = "sh -c " & ("echo x > " & probe).quoteShell
  let quoted = "\"" & ensureStubBinary() & "\" sandbox --policy " &
    (tmp / ".sandbox").quoteShell & " restrict -- " & cmd
  try:
    let r = execCmdEx(quoted)
    let lo = r.output.toLowerAscii
    restrictBaselineCache =
      if r.exitCode != 0 and not fileExists(probe) and
          ("denied" in lo or "not permitted" in lo): 1 else: 0
  except CatchableError:
    restrictBaselineCache = 0
  try:
    removeDir(tmp)
    removeFile(probe)
  except CatchableError: discard
  restrictBaselineCache == 1

proc landlockBites(): bool =
  ## Whether the policy's hard deny bites on this host: the deny floor is
  ## landlock on posix, and kernels that refuse prctl(NO_NEW_PRIVS)
  ## cannot engage it (arm64 CI runners deny the prctl outright,
  ## observed 2026-11) - sandwall degrades with a notice and the command
  ## runs unconfined, so the hard-deny legs must skip instead of failing
  ## on the missing denial. Mirrors the probe pattern of
  ## bashSandboxWorks, but probes the landlock floor, not the mount mask.
  if landlockBitesCache >= 0: return landlockBitesCache == 1
  let tmp = getTempDir() / ("landlock_bites_" & $getCurrentProcessId())
  try: removeDir(tmp) except CatchableError: discard
  createDir(tmp)
  writeFile(tmp / ".sandbox", nativePolText("deny /\nallow ./\n"))
  let probe = getTempDir() / ("landlock_out_" & $getCurrentProcessId())
  try: removeFile(probe) except CatchableError: discard
  when defined(windows):
    let cmd = "cmd /c echo x > " & probe.quoteShell
  else:
    let cmd = "sh -c " & ("echo x > " & probe).quoteShell
  let quoted = "\"" & ensureStubBinary() & "\" sandbox --policy " &
    (tmp / ".sandbox").quoteShell & " restrict -- " & cmd
  try:
    let r = execCmdEx(quoted)
    let lo = r.output.toLowerAscii
    landlockBitesCache =
      if r.exitCode != 0 and not fileExists(probe) and
          ("denied" in lo or "not permitted" in lo): 1 else: 0
  except CatchableError:
    landlockBitesCache = 0
  try:
    removeDir(tmp)
    removeFile(probe)
  except CatchableError: discard
  landlockBitesCache == 1

proc bashSandboxWorks(): bool =
  ## Whether the ask enforcement the bash legs depend on actually bites
  ## on this host: their denial comes from the policy's ask rule, which
  ## on posix is a user-namespace mount mask over the ask subtree - and
  ## hosts without unprivileged userns (CI containers, hardened boxes)
  ## print a warning and continue WITHOUT sub-path deny enforcement, so
  ## the write succeeds and the legs would fail on the missing EACCES
  ## instead of skipping. The probe therefore reproduces the legs'
  ## exact dependency: a policy-driven restrict with an ask rule, a
  ## write into the ask dir, and a denial in the output. Mirrors the
  ## probe pattern of the `box` suite in test_cli_args.
  if bashBackendCache >= 0: return bashBackendCache == 1
  let tmp = getTempDir() / ("ask_backend_" & $getCurrentProcessId())
  try: removeDir(tmp) except CatchableError: discard
  createDir(tmp / "vault")
  writeFile(tmp / ".sandbox", nativePolText("deny /\nallow ./\nask ./vault\n"))
  let probe = tmp / "vault" / "confine_probe_out"
  when defined(windows):
    let cmd = "cmd /c echo x > " & probe.quoteShell
  else:
    let cmd = "sh -c " & ("echo x > " & probe).quoteShell
  let quoted = "\"" & ensureStubBinary() & "\" sandbox --policy " &
    (tmp / ".sandbox").quoteShell & " restrict -- " & cmd
  try:
    let r = execCmdEx(quoted)
    let lo = r.output.toLowerAscii
    # "denied" / "not permitted" separates a real confinement denial
    # (posix "Permission denied"/"Operation not permitted", windows
    # "Access is denied") from a restrict that failed to launch the child at all.
    bashBackendCache =
      if r.exitCode != 0 and not fileExists(probe) and
          ("denied" in lo or "not permitted" in lo): 1 else: 0
  except CatchableError:
    bashBackendCache = 0
  try: removeDir(tmp) except CatchableError: discard
  bashBackendCache == 1

proc runShellCmd(s: TtySession; cmd: string) =
  # Send-safety: the previous command's commit and prompt repaint can still
  # be in flight after its last output row, and keys typed into that window
  # are dropped. A `:!` that loses its two-char prefix goes to the model as
  # a prompt instead of running (seen on CI right after a grant retry).
  s.waitForQuiet(quietMs = 250, capMs = 10_000)
  s.typeText ":! " & cmd
  s.send "\n"
  s.drain(200)

proc waitForSessionText(tty: TtySession; root, want: string;
    timeoutMs = 10_000): bool =
  ## Wait until the saved session records `want`. Write tool items paint
  ## only the diff on screen, so anything the model receives must be
  ## asserted where it actually lands: the tool message content.
  ## `tty` pumps the frame-ack handshake while waiting: the grant path
  ## emits a render boundary between the policy write and the retry, and
  ## a wait that never drained would stall the child until the timeout.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    for f in walkFiles(root / "data" / "3code" / "sessions" / "*.3log"):
      try:
        if want in readFile(f): return true
      except CatchableError: discard
    if tty != nil: tty.drain(0)
    sleep(50)
  false

proc sessionText(root: string): string =
  ## Everything the saved sessions record, concatenated: the tool message
  ## content is where a model-visible marker lands (the write item paints
  ## only the diff on screen).
  for f in walkFiles(root / "data" / "3code" / "sessions" / "*.3log"):
    try: result.add readFile(f)
    except CatchableError: discard

proc policyLines(root: string): seq[string] =
  ## The active repo policy file, line by line (excluding the injected OS
  ## baseline lines): rule order and position are what the grant semantics
  ## are about.
  let base = baselinePolLines()
  for line in readFile(root / "run" / ".sandbox").strip.splitLines:
    if line notin base:
      result.add line

proc scriptedDenial(): string =
  ## A bash command that fails with a denial-shaped line naming an
  ## ask-covered path, without needing the kernel backend: the gate
  ## scrapes the error line the same way it scrapes a real EACCES.
  "sh -c \"echo ./vault/out.txt: Permission denied; exit 13\""

proc waitForFileContent(tty: TtySession; path, want: string;
    timeoutMs = 10_000): bool =
  ## Same frame-ack pumping as waitForSessionText: the retry runs after
  ## the grant's render boundary is acknowledged.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if fileExists(path):
      try:
        if readFile(path) == want: return true
      except CatchableError: discard
    if tty != nil: tty.drain(0)
    sleep(50)
  false

suite "sandbox ask prompt":
  when defined(windows):
    test "Windows sibling project writes require a fresh decision":
      if bashSandboxWorks():
        let root = newFixture("sibling")
        defer:
          try: removeDir(root)
          except CatchableError: discard
        writeConfiguredProvider(root)
        let sibling = root / "other"
        createDir(sibling)
        let target = sibling / "foo"
        writeFile(target, "original")
        let policy = nativePolText("ask /\nallow ./\n")
        writeFile(root / "run" / ".sandbox", policy)
        writeFile(sibling / ".sandbox", policy)
        let first = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
          cwd = sibling, env = askEnv(root, 20_000))
        try:
          first.expect "❯"
          runShellCmd(first, "echo original > foo")
          check waitForFileContent(first, target, "original\n", 30_000)
        finally:
          first.close()
        let tty = startAskSession(root, 20_000, keepHistory = true)
        defer: tty.close()
        tty.expect "❯"
        let before = readFile(target)
        let drive = target.replace('\\', '/').toLowerAscii
        let msys = "/" & drive[0] & drive[2..^1]
        for cmd in [
          "echo \"FOO\" > " & msys,
          "echo \"FOO\" > " & drive,
          "t=" & msys & "; echo \"FOO\" > \"$t\""
        ]:
          runShellCmd(tty, cmd)
          try:
            tty.expectInHistory "▤ allow ", 30_000
            tty.answerAsk ":d"
            tty.expectInHistory "denied; not retried", 30_000
            tty.expect "❯", 30_000
          finally:
            check readFile(target) == before
      else:
        skip()

    test "idle parent touch asks promptly and accepts a typed denial":
      let root = newFixture("parent_touch")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      writeFile(root / "run" / ".sandbox", nativePolText("ask /\nallow ./\n"))
      let tty = startAskSession(root, 20_000, keepHistory = true)
      defer: tty.close()
      tty.expect "❯"
      tty.typeText ":! touch ../foo"
      let start = epochTime()
      tty.send "\n"
      # Another Enter while the controller is busy must not park input.
      tty.send "\r"
      tty.expectInHistory "▤ allow ", 3000
      echo "ask latency: ", epochTime() - start
      check epochTime() - start < 3
      tty.answerAsk ":d"
      tty.expectInHistory "Command not run.", 3000
      check not fileExists(root / "foo")
      runShellCmd(tty, "mkdir ../second")
      tty.expectInHistory "second?", 3000
      tty.send "\e"
      tty.expect "Command not run.", 3000
      check not dirExists(root / "second")

    test "idle command interrupt leaves the next grant usable":
      if bashSandboxWorks():
        let root = newFixture("idle_cancel")
        defer: removeDir(root)
        writeConfiguredProvider(root)
        writeFile(root / "run" / ".sandbox", nativePolText("ask /\nallow ./\n"))
        var env = askEnv(root, 20_000)
        env.add (key: "test.hold_sandbox_setup", val: "1")
        let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
          cwd = root / "run", env = env, keepHistory = true)
        defer: tty.close()
        tty.expect "❯"
        tty.typeText ":! touch started; sleep 30"
        tty.send "\n"
        tty.expect "Preparing sandbox", 3000
        tty.send "\x03"
        tty.expectInHistory "interrupted by user", 15_000
        check not fileExists(root / "run" / "started")
        runShellCmd(tty, "echo approved > ../third")
        tty.expectInHistory "third?", 3000
        tty.send "\x07"
        tty.expectInHistory "Applying sandbox rule", 3000
        check waitForFileContent(tty, root / "third", "approved\n", 30_000)
      else:
        skip()

  test ":a allows the denied file and persists the allow":
    if bashSandboxWorks():
      let root = newFixture("allow")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      let tty = startAskSession(root, 20_000)
      defer: tty.close()

      tty.expect "\u276f"
      runShellCmd(tty, "echo granted > vault/out.txt")

      tty.expectInHistory "$ echo granted > vault/out.txt", 30_000
      tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
      tty.answerAsk ":a"
      # The grant's receipt is the durable answer: the card and its
      # resolution line are gone, and the retry paints under the
      # command's own banner.
      tty.expectInHistory np("+allow ./vault"), 30_000
      # The retried command's own effect is the wait: the sandboxed rerun
      # spawns via CreateProcessWithLogonW, which Defender/SmartScreen can
      # stall well past 30s on a cold runner.
      check waitForFileContent(tty, root / "run" / "vault" / "out.txt",
                               "granted\n", 240_000)
      # The model and the human are told the command ran twice: one
      # sandbox-icon note, painted above the retried run.
      tty.expectInHistory "command rerun",
        30_000
      # An allow under a directory ask lands on the ask root itself:
      # the Linux mount mask over the ask DIRECTORY outlives any
      # subpath allow, so the root grant is the narrowest one that
      # actually lifts the fence for the retry. This leg pins the
      # policy file shape and marker.
      check policyLines(root) ==
        nativePolSeq(["deny /", "allow ./", "allow ./vault", "deny ./locked"])
      tty.expect "\u276f"
      echo "  PASS: :a allows and retries"

    else:
      skip()

  test "silent read denial triggers the card through the deny log":
    # `cat vault/k.txt 2>/dev/null` prints nothing and the fenced
    # stderr carries no phrase to scrape: the only signal is the deny
    # shim's structured report (Linux) or Seatbelt log (macOS), read by
    # the parent after the child exits. The card must still appear, and
    # the grant must carry the retry through.
    when (defined(linux) and not defined(android)) or defined(macosx):
      if bashSandboxWorks():
        let root = newFixture("silent")
        defer: removeDir(root)
        writeFile(root / "run" / "vault" / "k.txt", "secret\n")
        writeConfiguredProvider(root)
        let tty = startAskSession(root, 20_000)
        defer: tty.close()

        tty.expect "\u276f"
        runShellCmd(tty, "cat vault/k.txt 2>/dev/null")

        tty.expectInHistory "▤ read ./vault/k.txt?", 30_000
        tty.answerAsk ":a"
        tty.expectInHistory np("+read ./vault"), 30_000
        # The retry is announced: a bash command a grant re-ran gets one
        # sandbox-icon note before its output.
        tty.expectInHistory "command rerun",
          30_000
        tty.expectInHistory "secret", 30_000
        check policyLines(root) ==
          @["deny /", "allow ./", "read ./vault", "deny ./locked"]
        tty.expect "\u276f"
        echo "  PASS: silent read denial asks read through the deny log"

      else:
        skip()
    else:
      skip()

  test "readonly card retries on :sandbox readonly @^ and upgrades on :a @^":
    when (defined(linux) and not defined(android)) or defined(macosx):
      if bashSandboxWorks():
        let root = newFixture("ro_rulecmd")
        defer: removeDir(root)
        let extDir = root / "ext"
        createDir(extDir)
        writeFile(extDir / "a.txt", "alpha\n")
        writeFile(extDir / "b.txt", "beta\n")
        writeFile(root / "run" / ".sandbox",
          nativePolText("ask /\nallow ./\n"))
        writeConfiguredProvider(root)
        let tty = startAskSession(root, 20_000)
        defer: tty.close()
        # macOS temp paths live under /private/var/folders/..., so the card
        # row `▤ read <path>?` is longer than the harness's 120 columns
        # and wraps mid-filename. A wrapped row splits `b.txt?` across two
        # grid rows, so the history match below only succeeds when a quiet
        # raw paint happens to keep the text contiguous. A wider pty keeps
        # the whole card on one row.
        discard tty.resize(220, 40)

        tty.expectIdleCaret(30_000)
        # Explicit `:sandbox readonly @^` at a read ask card grants and
        # retries the read command (leaving the file read-only).
        runShellCmd(tty, "cat " & quoteShell(extDir / "a.txt"))
        tty.expectInHistory "▤ read ", 30_000
        tty.answerAsk ":sandbox readonly @^"
        tty.expectInHistory "+readonly ", 30_000
        tty.expectInHistory "command rerun", 30_000
        tty.expectInHistory "alpha", 30_000
        # Let the grant-retry turn finish before typing the next `:!`: a
        # keystroke that lands while the app is still committing the retry
        # is dropped, and a command that loses its `:!` prefix goes to the
        # model as a prompt instead of running.
        tty.expectIdleCaret(30_000)
        var sawRoA = false
        for line in policyLines(root):
          if line.startsWith("readonly ") and line.endsWith("/ext/a.txt"):
            sawRoA = true
        check sawRoA
        # Explicit `:a @^` at a read ask card still upgrades to `allow`.
        runShellCmd(tty, "cat " & quoteShell(extDir / "b.txt"))
        # Wait for THIS card: the earlier `▤ read ` row is already in
        # the scrollback, so a prefix match would return before the card
        # paints and `:a @^` would land ahead of the armed gate.
        tty.expectInHistory "b.txt?", 30_000
        tty.answerAsk ":a @^"
        tty.expectInHistory "+allow ", 30_000
        tty.expectInHistory "command rerun", 30_000
        tty.expectInHistory "beta", 30_000
        tty.expect "\u276f"
        var sawAllowB = false
        for line in policyLines(root):
          if line.startsWith("allow ") and line.endsWith("/ext/b.txt"):
            sawAllowB = true
        check sawAllowB
        echo "  PASS: readonly card retries on :sandbox readonly @^ and :a @^"
      else:
        skip()
    else:
      skip()

  test "a read grant reads on and asks again for a write":
    # The read ask's default grant is `read`: the read the card
    # approved goes through the fence from then on, and a write to the
    # same path is denied by that fence and asks again instead of being
    # a hard readonly denial.
    when (defined(linux) and not defined(android)) or defined(macosx):
      if bashSandboxWorks():
        let root = newFixture("read_write")
        defer: removeDir(root)
        let extDir = root / "ext"
        createDir(extDir)
        writeFile(extDir / "a.txt", "alpha\n")
        writeFile(root / "run" / ".sandbox",
          nativePolText("deny /\nallow ./\nask " & extDir & "\n"))
        writeConfiguredProvider(root)
        let tty = startAskSession(root, 20_000)
        defer: tty.close()
        # macOS temp paths wrap a 120-column card mid-filename and split
        # `b.txt?` across rows. A wider pty keeps the write card whole.
        discard tty.resize(220, 40)

        tty.expectIdleCaret(30_000)
        runShellCmd(tty, "cat " & quoteShell(extDir / "a.txt"))
        tty.expectInHistory np("▤ read "), 30_000
        tty.answerAsk ":a"
        tty.expectInHistory np("+read "), 30_000
        tty.expectInHistory "command rerun", 30_000
        tty.expectInHistory "alpha", 30_000
        tty.expectIdleCaret(30_000)
        var sawReadAsk = false
        for line in policyLines(root):
          if line.startsWith("read "): sawReadAsk = true
        check sawReadAsk

        # The write under the same rule asks: the fence denied it, and
        # the card offers the write rather than a readonly dead end.
        runShellCmd(tty, "touch " & quoteShell(extDir / "b.txt"))
        # Wait for THIS card's own row: the earlier `▤ read ` line is
        # already in the scrollback, so a prefix match would answer before
        # the gate arms and `:a` would be dropped.
        tty.expectInHistory "b.txt?", 30_000
        tty.answerAsk ":a"
        # The retry writes the file; "command rerun" is already in history
        # from the read grant's retry, so the file itself is the signal.
        check waitForFileContent(tty, extDir / "b.txt", "", 30_000)
        tty.expectIdleCaret(30_000)
        tty.expect "\u276f"
        echo "  PASS: a read grant reads on and asks again for a write"
      else:
        skip()
    else:
      skip()

  test "two ask paths in one command ask sequentially":
    # `cat a && cat b` with both files under their own ask rule: the
    # first denial asks, the grant retries, the retry hits the second
    # path, asks again, and the second grant completes the original
    # command - one command, two questions, no model turn between.
    if bashSandboxWorks():
      let root = newFixture("twopaths")
      defer: removeDir(root)
      createDir(root / "run" / "vault2")
      writeFile(root / "run" / ".sandbox",
        nativePolText("deny /\nallow ./\nask ./vault\nask ./vault2\ndeny ./locked\n"))
      writeFile(root / "run" / "vault" / "k.txt", "one\n")
      writeFile(root / "run" / "vault2" / "k2.txt", "two\n")
      writeConfiguredProvider(root)
      let tty = startAskSession(root, 20_000)
      defer: tty.close()

      tty.expect "\u276f"
      runShellCmd(tty, "cat vault/k.txt && cat vault2/k2.txt")

      tty.expectInHistory np("▤ read ./vault/k.txt?"), 30_000
      tty.answerAsk ":a"
      tty.expectInHistory np("+read ./vault"), 30_000
      tty.expectInHistory np("▤ read ./vault2/k2.txt?"), 60_000
      tty.answerAsk ":a"
      tty.expectInHistory np("+read ./vault2"), 30_000
      tty.expectInHistory "two", 60_000
      # Each grant flips its own `ask` rule in the line that rule already
      # occupies, so the second one lands above `deny ./locked` instead of
      # being re-stacked after it (the paths are disjoint, so the order
      # changes no decision - it pins the in-place rewrite).
      check policyLines(root) ==
        nativePolSeq(["deny /", "allow ./", "read ./vault", "read ./vault2",
          "deny ./locked"])
      tty.expect "\u276f"
      echo "  PASS: two ask paths ask sequentially"

    else:
      skip()

  test ":d denies and writes no rule":
    if bashSandboxWorks():
      let root = newFixture("deny")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      let tty = startAskSession(root, 20_000)
      defer: tty.close()

      tty.expect "\u276f"
      runShellCmd(tty, "echo nope > vault/out.txt")

      tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
      tty.answerAsk ":d"
      tty.expectInHistory "denied; not retried", 30_000
      tty.drain(500)
      check not fileExists(root / "run" / "vault" / "out.txt")
      check policyLines(root) ==
        nativePolSeq(["deny /", "allow ./", "ask ./vault", "deny ./locked"])
      tty.expect "\u276f"
      echo "  PASS: :d denies"

suite "sandbox ask decisions":
  test "bare :sandbox allow answers the card exactly like :a":
    # The words are aliases of one operation, at the card and at the
    # idle prompt: the bare `:sandbox allow` spelling must grant and
    # retry the same way `:a` does, on the same widened target.
    let root = newFixture("sbalias")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let tty = startAskSession(root, 20_000)
    defer: tty.close()

    tty.expect "\u276f"
    runShellCmd(tty, scriptedDenial())
    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    tty.answerAsk ":sandbox allow"
    tty.expectInHistory np("+allow ./vault"), 30_000
    tty.expectInHistory "command rerun",
      30_000
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "allow ./vault", "deny ./locked"])
    tty.expect "\u276f"
    echo "  PASS: bare :sandbox allow answers like :a"

  test "a rule command typed at the card ends the ask and retries nothing":
    # `:sandbox readonly P` is a policy decision, not a grant: the
    # waiting owner applies it, the real change ends the question, and
    # the denied command is not re-run.
    let root = newFixture("ruleop")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let tty = startAskSession(root, 20_000)
    defer: tty.close()

    tty.expect "\u276f"
    runShellCmd(tty, scriptedDenial())
    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    tty.answerAsk ":sandbox readonly ./locked"
    # One receipt, and the typed spelling visible as typed.
    tty.expectInHistory "❯ :sandbox readonly ./locked", 30_000
    tty.expectInHistory np("+readonly ./locked"), 30_000
    tty.expectNeverInHistory "command rerun"
    check policyLines(root) == nativePolSeq(
      ["deny /", "allow ./", "ask ./vault", "readonly ./locked"])
    tty.expect "\u276f"
    echo "  PASS: a rule command typed at the card ends the ask"

  test ":d @^ at the card persists the deny, and the next attempt never asks":
    # A bare `:d` declines once; an explicit `@^` target is a rule write.
    # The deny lands on the path the card displays, survives the answer,
    # and the next attempt is a hard denial with no question.
    let root = newFixture("denyvar")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let tty = startAskSession(root, 20_000)
    defer: tty.close()

    tty.expect "\u276f"
    runShellCmd(tty, scriptedDenial())
    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    tty.answerAsk ":d @^"
    # The typed line is echoed once, exactly as typed: the token is not
    # rewritten into the path it resolved to.
    tty.expectInHistory "❯ :d @^", 30_000
    tty.expectInHistory np("+deny ./vault/out.txt"), 30_000
    tty.expectNeverInHistory "command rerun"
    check policyLines(root) == nativePolSeq(
      ["deny /", "allow ./", "ask ./vault", "deny ./locked",
       "deny ./vault/out.txt"])
    tty.expect "\u276f"
    # Second attempt: the rule denies it outright now, so no question
    # paints at all.
    runShellCmd(tty, scriptedDenial())
    check cardStaysOff(tty)
    tty.expect "\u276f"
    echo "  PASS: :d @^ persists the deny"

  test "a no-op edit leaves the card waiting and the countdown running":
    # `:sandbox edit` with an editor that changes nothing is not a rule
    # change: the question stays open with its deadline, and the next
    # answer still decides it.
    let root = newFixture("noopedit")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let tty = startAskSession(root, 20_000, visual = "true")
    defer: tty.close()

    tty.expect "\u276f"
    runShellCmd(tty, scriptedDenial())
    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    tty.answerAsk ":sandbox edit"
    tty.expectInHistory "no policy change", 30_000
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "ask ./vault", "deny ./locked"])
    # Still pending: the bare answer decides it now.
    tty.answerAsk ":a"
    tty.expectInHistory np("+allow ./vault"), 30_000
    tty.expect "\u276f"
    echo "  PASS: a no-op edit leaves the card waiting"

  test ":sandbox edit at the card: an added allow ends the ask and retries":
    if bashSandboxWorks():
      let root = newFixture("editled")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      # The "editor" is a copy of a policy with one allow added.
      let edited = root / "edited-policy"
      writeFile(edited, nativePolText(
        "deny /\nallow ./\nask ./vault\ndeny ./locked\nallow ./vault\n"))
      var visual = "cp " & quoteShell(edited)
      when defined(windows):
        visual = "copy /y " & quoteShell(edited)
      let tty = startAskSession(root, 20_000, visual = visual)
      defer: tty.close()

      tty.expect "\u276f"
      runShellCmd(tty, "echo granted > vault/out.txt")
      tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
      # The editor owns the terminal for a moment; the countdown pauses
      # while it does, so an edit on a slow host never eats the deadline.
      tty.answerAsk ":sandbox edit"
      tty.expectInHistory np("+allow ./vault"), 60_000
      # The added allow is a grant: the denied command runs once more.
      check waitForFileContent(tty, root / "run" / "vault" / "out.txt",
                               "granted\n", 240_000)
      check policyLines(root) == nativePolSeq(
        ["deny /", "allow ./", "ask ./vault", "deny ./locked", "allow ./vault"])
      tty.expect "\u276f"
      echo "  PASS: :sandbox edit at the card retries after an added allow"
    else:
      skip()

  test ":a flips an exact file ask rule in place and the retry lands":
    # The ask rule names the denied file itself: allow is the rule
    # changing, not a new rule, so it takes the ask line's position -
    # and lifts the ask subtree's fence for the retry. The file is
    # planted first: the Linux backend enforces an ask with a bind
    # mask, and a mask can only mount over a target that exists, so a
    # not-yet-created file is the one shape bash cannot be fenced for
    # (the write-tool legs cover that side in-process).
    if bashSandboxWorks():
      let root = newFixture("allow_exact")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      writeFile(root / "run" / "vault" / "out.txt", "")
      writeFile(root / "run" / ".sandbox",
        nativePolText("deny /\nallow ./\nask ./vault/out.txt\ndeny ./locked\n"))
      let tty = startAskSession(root, 20_000)
      defer: tty.close()

      tty.expect "\u276f"
      runShellCmd(tty, "echo granted > vault/out.txt")

      tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
      tty.answerAsk ":a"
      tty.expectInHistory np("+allow ./vault/out.txt"), 30_000
      # The sandboxed rerun spawns via CreateProcessWithLogonW, which
      # Defender/SmartScreen can stall well past 30s on a cold runner.
      check waitForFileContent(tty, root / "run" / "vault" / "out.txt",
                               "granted\n", 240_000)
      # The re-execution is announced once, before the retry streams.
      tty.expectInHistory "command rerun",
        30_000
      check policyLines(root) ==
        nativePolSeq(["deny /", "allow ./", "allow ./vault/out.txt", "deny ./locked"])
      tty.expect "\u276f"
      echo "  PASS: :a flips an exact file ask in place"

    else:
      skip()

  test "timeout denies and writes no rule":
    if bashSandboxWorks():
      let root = newFixture("timeout")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      let tty = startAskSession(root, 2_000)
      defer: tty.close()

      tty.expect "\u276f"
      runShellCmd(tty, "echo late > vault/out.txt")

      tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
      tty.expectInHistory "denied (timeout); not retried", 10_000
      tty.drain(300)
      check not fileExists(root / "run" / "vault" / "out.txt")
      # No answer is an answer, but a denial writes no rule: the ask
      # rule keeps its meaning, exactly like a typed :d.
      check policyLines(root) ==
        nativePolSeq(["deny /", "allow ./", "ask ./vault", "deny ./locked"])
      tty.expect "\u276f"
      echo "  PASS: timeout denies"

    else:
      skip()

  test "a key press restarts the ask countdown":
    # Any terminal byte says the user is there: a movement key, a plain
    # typing key, an unrelated chord. The card buys the whole budget
    # back (`settings.ask_timeout_ms`, 4s here) instead of expiring on
    # the deadline it had before the press, and only silence still
    # denies. Typing stays in the editor, so an answer is the only thing
    # that decides the question.
    let root = newFixture("keyreset")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let tty = startAskSession(root, 4_000, keepHistory = true)
    defer: tty.close()

    tty.expect "\u276f"
    runShellCmd(tty, scriptedDenial())
    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    # The countdown is live and unattended: 4s ticks down to 3s.
    tty.expectInHistory "no in 3s", 30_000
    # A movement key answers nothing and types nothing, and still moves
    # the deadline a whole budget away. Stamp `pressedAt` BEFORE `send`:
    # on Windows ConPTY, `tty.send` drains output up to 1s after writing
    # the key, so stamping after `send` would undercount elapsed time.
    let pressedAt = epochTime()
    tty.send "\x1b[D"
    # Past the deadline the card had before that press (the card showed
    # at t=0 and the press landed ~1s in, so 4s had ~3s left): the
    # question is still open, so the press really moved the deadline.
    while epochTime() - pressedAt < 3.5:
      tty.drain(100, recordFrame = false)
    let screen = tty.screenText()
    check ("▤ allow" in screen) or ("no in" in screen)
    check "denied (timeout)" notin tty.historyText()
    # A typing key counts the same way; the erase right after leaves the
    # draft exactly as it was. Stamp `typedAt` before the final `send`
    # for the same Windows ConPTY settle reason as `pressedAt` above.
    tty.send "z"
    let typedAt = epochTime()
    tty.send "\x7f"
    # Silence after the last press still denies, and only a whole budget
    # after it: a gate that ignored presses would have denied at the
    # card's original deadline, seconds earlier.
    tty.expectInHistory "denied (timeout); not retried", 30_000
    check epochTime() - typedAt >= 3.0
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "ask ./vault", "deny ./locked"])
    tty.expect "\u276f"
    echo "  PASS: a key press restarts the countdown"

suite "sandbox ask scripted denials":
  test "scripted denial shows the key card with a live countdown":
    # Runs on every host (no kernel backend needed): the card's shape,
    # the countdown ticking on its own line, and the viewport takeover
    # are pure policy and viewport work.
    let root = newFixture("card")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let tty = startAskSession(root, 20_000, keepHistory = true)
    defer: tty.close()

    tty.expect "\u276f"
    runShellCmd(tty, scriptedDenial())

    tty.expectInHistory "$ sh -c \"echo ./vault/out.txt: Permission denied; exit 13\"", 30_000
    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    tty.expectInHistory "Ctrl-G   :a       yes", 30_000
    tty.expectInHistory "Ctrl-O   :f       yes, with parent directory", 30_000
    tty.expectInHistory "ESC      :d       no", 30_000
    # The key rows share the question's magenta tone.
    block cardColor:
      # Frames are only recorded with keepHistory: drain until a
      # recorded frame carries the card row (same poll as the escape
      # suite's card-colour leg), then assert its leading cell.
      var checked = false
      let cardDeadline = epochTime() + 15.0
      while epochTime() < cardDeadline and not checked and not tty.exited:
        tty.drain(100, recordFrame = true)
        for frame in tty.frames:
          for r in 0 ..< frame.rows.len:
            if "Ctrl-G   :a       yes" in frame.rows[r] and
                r < frame.visual.cells.len and frame.visual.cells[r].len > 0:
              const promptColor = when defined(windows): colBrightMagenta else: colMagenta
              check frame.visual.cells[r][0].fgColor == promptColor
              checked = true
              break
          if checked: break
      check checked
    # The deadline counts down on the card's own line: the next whole
    # second replaces 20s with 19s.
    tty.expectInHistory "no in 19s", 30_000
    tty.expectNeverInHistory ":ra"
    tty.expectNeverInHistory "Shift-Ctrl"
    tty.answerAsk ":d"
    tty.expectInHistory "denied; not retried", 30_000
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "ask ./vault", "deny ./locked"])
    tty.expect "\u276f"
    echo "  PASS: scripted denial shows the card"

  test "scripted denial answers via xterm modifyOtherKeys Ctrl-4":
    # Terminals that speak xterm modifyOtherKeys (older iTerm2, tmux
    # extended-keys, xterm, VS Code) report Ctrl-4 as `CSI 27;5;52 ~`.
    # On Windows the prompt stays in native console input mode (VT input
    # off) so ConPTY delivers full KEY_EVENT_RECORDs instead of dropping
    # Ctrl+digit chords; ConPTY translates Win32 Input Mode (`CSI ... _`)
    # from Windows Terminal into those records, while dropping unknown
    # xterm modifyOtherKeys sequences. Exercise the real ConPTY Ctrl-4
    # record path on Windows (`vk=52 '4', kd=1/0, cs=8 LEFT_CTRL_PRESSED`).
    let root = newFixture("card_xmod")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let tty = startAskSession(root, 20_000)
    defer: tty.close()

    tty.expect "\u276f"
    runShellCmd(tty, scriptedDenial())

    tty.expectInHistory "ESC      :d       no", 30_000
    when defined(windows):
      tty.send "\x1b[52;0;0;1;8;1_\x1b[52;0;0;0;8;1_"
    else:
      tty.send "\x1b[27;5;52~"
    tty.expectInHistory "denied; not retried", 30_000
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "ask ./vault", "deny ./locked"])
    tty.expect "\u276f"
    echo "  PASS: modifyOtherKeys Ctrl-4 denies the ask"

  test "piped denial with a zero pipeline exit still shows the card":
    # `fenced-prog ... | tail` reports the last leg's exit code, so a
    # real sandbox denial can arrive wrapped in a zero exit. The gate
    # must fire on the denial shape plus ask coverage, not on the code.
    # Runs on every host: bash echoes the line verbatim through cat.
    let root = newFixture("card_pipe")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let tty = startAskSession(root, 20_000)
    defer: tty.close()

    tty.expect "\u276f"
    runShellCmd(tty,
      "sh -c \"echo ./vault/out.txt: Permission denied; exit 13\" | cat")

    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    tty.answerAsk ":d"
    tty.expectInHistory "denied; not retried", 30_000
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "ask ./vault", "deny ./locked"])
    tty.expect "\u276f"
    echo "  PASS: piped zero-exit denial shows the card"

  test "scripted Windows-shape denial shows the card":
    # cmd.exe and native Windows tools print "Access is denied"; the
    # gate must scrape that shape exactly like the POSIX one. Runs on
    # every host: bash echoes the line verbatim, no backend needed.
    let root = newFixture("card_win")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let tty = startAskSession(root, 20_000)
    defer: tty.close()

    tty.expect "\u276f"
    runShellCmd(tty,
      "sh -c \"echo ./vault/out.txt: Access is denied.; exit 5\"")

    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    tty.answerAsk ":d"
    tty.expectInHistory "denied; not retried", 30_000
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "ask ./vault", "deny ./locked"])
    tty.expect "\u276f"
    echo "  PASS: scripted Windows-shape denial shows the card"

  test "scripted denial :a flips an exact file ask rule in place":
    when defined(windows):
      # The sandboxed rerun (CreateProcessWithLogonW) hangs on about one
      # spawn in three on the Windows runner, past any wait the shard can
      # afford (runs 46911262155, 46917647065, 46932251557), while the
      # same spawn passes in 17-72s otherwise; the card, the answer and
      # the policy flip are covered by the scripted legs above.
      skip()
    else:
        let root = newFixture("card_exact")
        defer: removeDir(root)
        writeConfiguredProvider(root)
        writeFile(root / "run" / ".sandbox",
          nativePolText("deny /\nallow ./\nask ./vault/out.txt\ndeny ./locked\n"))
        let tty = startAskSession(root, 20_000)
        defer: tty.close()

        tty.expect "\u276f"
        runShellCmd(tty, scriptedDenial())

        tty.expectInHistory "▤ allow ./vault/out.txt?", 30_000
        tty.answerAsk ":a"
        tty.expectInHistory "+allow ./vault/out.txt", 30_000
        # The re-execution is announced once, before the retry streams.
        tty.expectInHistory "command rerun",
          30_000
        # The retried command folds into the turn's end.
        tty.expectIdleCaret(240_000)
        check policyLines(root) ==
          @["deny /", "allow ./", "allow ./vault/out.txt", "deny ./locked"]
        tty.expect "\u276f"
        echo "  PASS: scripted :a flips an exact file ask"

  test "a re-executed command renders the sandbox note":
    # The rerun line and the policy diff share one icon in the same frame.
    when defined(windows):
      # The rerun spawns via CreateProcessWithLogonW (see the legs above).
      skip()
    else:
      let root = newFixture("note_row")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                              cwd = root / "run", env = askEnv(root, 20_000),
                              keepHistory = true)
      defer: tty.close()

      tty.expect "\u276f"
      runShellCmd(tty, scriptedDenial())

      tty.expectInHistory "▤ allow ./vault/out.txt?", 30_000
      tty.answerAsk ":a"
      tty.expectInHistory "+allow ./vault", 30_000
      tty.expectIdleCaret(240_000)
      tty.drain(200)

      const want = "  command rerun"
      var nr = noteRowOf(tty, want)
      # The `:!` run is not a model turn, so the turn-idle event
      # `expectIdleCaret` waits on says nothing about this command: the
      # granted re-run can still be streaming when the caret is back. Poll
      # the recorded frames (a `drain` records each new frame) so the
      # assertion reads a rendered row without pinning which frame paints
      # it; the sibling legs wait the same 30s for the same note.
      let rowDeadline = epochTime() + 30.0
      while nr.row != want and epochTime() < rowDeadline:
        tty.drain(50)
        nr = noteRowOf(tty, want)
      if nr.row != want:
        # Another platform painted something else: print what this run
        # actually rendered, so the failure carries its own evidence.
        echo "  DIAG frames=", tty.frames.len,
             " grid=", tty.grid.width, "x", tty.grid.height
        var seen: seq[string]
        for frame in tty.frames:
          for r in frame.rows:
            if "rerun" in r or "▤" in r:
              if r notin seen:
                seen.add r
                echo "  DIAG row: ", r.repr
      else:
        echo "  note row: ", nr.row.repr, "  (icon cells: ", nr.glyphW, ")"
      check nr.row == want
      tty.expectNeverInHistory "Note: Command was re-executed after user approval"
      check nr.glyphW == 1
      # The old gate strings never rendered: no marker row, no resolution
      # hint waiting to be scraped back out of the transcript.
      for hint in ["[sandbox ask", "; not retried", "policy update failed"]:
        check hint notin tty.historyText()
        check hint notin tty.cleanRaw()
      echo "  PASS: the note renders, no gate hints"

  test "scripted denial :a flips the folder ask in place":
    when defined(windows):
      # See the exact-file leg: the sandboxed rerun hangs on Windows.
      skip()
    else:
        let root = newFixture("card_append")
        defer: removeDir(root)
        writeConfiguredProvider(root)
        let tty = startAskSession(root, 20_000)
        defer: tty.close()

        tty.expect "\u276f"
        runShellCmd(tty, scriptedDenial())

        tty.expectInHistory "▤ allow ./vault/out.txt?", 30_000
        tty.answerAsk ":a"
        # The re-execution is announced once, before the retry streams.
        tty.expectInHistory "command rerun",
          30_000
        # The retried command folds into the turn's end.
        tty.expectIdleCaret(240_000)
        check policyLines(root) ==
          @["deny /", "allow ./", "allow ./vault", "deny ./locked"]
        tty.expect "\u276f"
        echo "  PASS: scripted :a flips the folder ask in place"

  test ":sandbox off lifts the fence live, :sandbox on restores it":
    # The mid-session toggle is enforcement, not bookkeeping: a write the
    # baseline denies lands cleanly while disarmed and denies again after
    # the re-arm (same session, no restart). The denied target is outside
    # the policy's only writable root, never the ask dir: a live ask gate
    # would sit and wait for an answer this test never sends.
    if restrictBaselineBites():
      let root = newFixture("toggle")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      createDir(root / "outside")
      let tty = startAskSession(root, 20_000)
      defer: tty.close()

      # zsh, the macOS login shell, words a denial `operation not
      # permitted: <path>` while bash spells it `<path>: Operation not
      # permitted`; the shared word proves the fence held under either.
      const denyText = when defined(macosx): "permitted"
                       else: "Permission denied"
      tty.expect "\u276f"
      runShellCmd(tty, "echo x > ../outside/armed.txt")
      tty.expectInHistory denyText, 10_000
      tty.drain(300)
      check not fileExists(root / "outside" / "armed.txt")

      tty.send ":sandbox off\n"
      tty.expectInHistory "▤ off", 10_000
      tty.expectNeverInHistory "runs unconfined"
      runShellCmd(tty, "echo lifted > ../outside/lifted.txt")
      check waitForFileContent(tty, root / "outside" / "lifted.txt", "lifted\n")
      tty.expect "\u276f"

      tty.send ":sandbox on\n"
      tty.expectInHistory "▤ on  ", 10_000
      runShellCmd(tty, "echo x > ../outside/rearmed.txt")
      tty.expectInHistory denyText, 10_000
      tty.drain(300)
      check not fileExists(root / "outside" / "rearmed.txt")
      tty.expect "\u276f"
      echo "  PASS: mid-session off lifts, on re-arms"

    else:
      skip()

suite "sandbox ask tools":
  test "model write tool asks; :a grants and the write lands":
    let root = newFixture("tool_allow")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    writeTurnResponses(root, "vault/out.txt", "granted\n")
    let tty = startAskSession(root, 20_000,
                              responses = root / "run" / "stub_responses.json")
    defer: tty.close()

    tty.expect "\u276f"
    tty.send "save it\n"
    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    tty.answerAsk ":a"
    check waitForFileContent(tty, root / "run" / "vault" / "out.txt", "granted\n")
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "allow ./vault", "deny ./locked"])
    tty.expectInHistory "saved"
    # A grant is not the model's business: the tool result it reads carries
    # the write, never a note about the fence the human lifted for it.
    tty.drain(200)
    check "[sandbox ask" notin sessionText(root)
    # The re-execution note is bash-only: a file tool ran once.
    check "re-executed" notin sessionText(root)
    tty.expect "\u276f"
    echo "  PASS: write tool :a grants and retries"

  test "model write tool :a flips an exact file ask rule in place":
    let root = newFixture("tool_allow_exact")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    writeFile(root / "run" / ".sandbox",
      nativePolText("deny /\nallow ./\nask ./vault/out.txt\ndeny ./locked\n"))
    writeTurnResponses(root, "vault/out.txt", "granted\n")
    let tty = startAskSession(root, 20_000,
                              responses = root / "run" / "stub_responses.json")
    defer: tty.close()

    tty.expect "\u276f"
    tty.send "save it\n"
    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    tty.answerAsk ":a"
    check waitForFileContent(tty, root / "run" / "vault" / "out.txt", "granted\n")
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "allow ./vault/out.txt", "deny ./locked"])
    tty.expectInHistory "saved"
    tty.expect "\u276f"
    echo "  PASS: write tool :a flips an exact file ask"

  test "model read tool asks; :a grants the read":
    let root = newFixture("tool_read")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    writeFile(root / "run" / "vault" / "ro.txt", "readable\n")
    writeFile(root / "run" / "stub_responses.json", $(%*[
      {"content": "", "tool_calls": [{
        "id": "call_1", "type": "function",
        "function": {"name": "read",
                     "arguments": $(%*{"path": "vault/ro.txt"})}}]},
      {"content": "done"}
    ]))
    let tty = startAskSession(root, 20_000,
                              responses = root / "run" / "stub_responses.json")
    defer: tty.close()

    tty.expect "\u276f"
    tty.send "show it\n"
    tty.expectInHistory np("▤ read ./vault/ro.txt?"), 30_000
    tty.answerAsk ":a"
    check waitForSessionText(tty, root, "readable")
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "read ./vault", "deny ./locked"])
    tty.expectInHistory "done"
    tty.drain(200)
    check "re-executed" notin sessionText(root)
    tty.expect "\u276f"
    echo "  PASS: read tool :a grants read"

  test "model read tool accepts :sandbox readonly @^ at the card":
    let root = newFixture("tool_read_rocmd")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    writeFile(root / "run" / ".sandbox",
      nativePolText("ask /\nallow ./\n"))
    let extDir = root / "ext"
    createDir(extDir)
    writeFile(extDir / "ro.txt", "ext-readable\n")
    writeFile(root / "run" / "stub_responses.json", $(%*[
      {"content": "", "tool_calls": [{
        "id": "call_1", "type": "function",
        "function": {"name": "read",
                     "arguments": $(%*{"path": extDir / "ro.txt"})}}]},
      {"content": "done"}
    ]))
    let tty = startAskSession(root, 20_000,
                              responses = root / "run" / "stub_responses.json")
    defer: tty.close()

    tty.expect "\u276f"
    tty.send "show ext\n"
    tty.expectInHistory "▤ read ", 30_000
    tty.answerAsk ":sandbox readonly @^"
    check waitForSessionText(tty, root, "ext-readable")
    var sawRo = false
    for line in policyLines(root):
      if line.startsWith("readonly ") and line.replace('\\', '/').endsWith("/ext/ro.txt"):
        sawRo = true
    check sawRo
    tty.expectInHistory "done"
    tty.expect "\u276f"
    echo "  PASS: read tool accepts :sandbox readonly @^"

  test "model write tool asks; :d keeps the denial":
    let root = newFixture("tool_deny")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    writeTurnResponses(root, "vault/out.txt", "nope\n")
    let tty = startAskSession(root, 20_000,
                              responses = root / "run" / "stub_responses.json")
    defer: tty.close()

    tty.expect "\u276f"
    tty.send "save it\n"
    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    tty.answerAsk ":d"
    check waitForSessionText(tty, root, "is denied by the policy")
    tty.drain(300)
    check not fileExists(root / "run" / "vault" / "out.txt")
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "ask ./vault", "deny ./locked"])
    tty.expect "\u276f"
    echo "  PASS: write tool :d declines"

  test "model apply_patch asks; :a grants and the add lands":
    let root = newFixture("tool_apply_allow")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    writeApplyPatchResponses(root, "*** Begin Patch\n" &
      "*** Add File: vault/ap.txt\n+granted\n*** End Patch\n")
    let tty = startAskSession(root, 20_000,
                              responses = root / "run" / "stub_responses.json")
    defer: tty.close()

    tty.expect "\u276f"
    tty.send "patch it\n"
    tty.expectInHistory np("▤ allow ./vault/ap.txt?"), 30_000
    tty.answerAsk ":a"
    check waitForFileContent(tty, root / "run" / "vault" / "ap.txt", "granted\n")
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "allow ./vault", "deny ./locked"])
    tty.expectInHistory "saved"
    tty.expect "\u276f"
    echo "  PASS: apply_patch :a grants and the add lands"

  test "model apply_patch mixed ops; :d denies only the ask root":
    let root = newFixture("tool_apply_deny")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    writeApplyPatchResponses(root, "*** Begin Patch\n" &
      "*** Add File: vault/ap_a.txt\n+nope\n" &
      "*** Add File: open_b.txt\n+yes\n*** End Patch\n")
    let tty = startAskSession(root, 20_000,
                              responses = root / "run" / "stub_responses.json")
    defer: tty.close()

    tty.expect "\u276f"
    tty.send "patch it\n"
    tty.expectInHistory np("▤ allow ./vault/ap_a.txt?"), 30_000
    tty.answerAsk ":d"
    check waitForFileContent(tty, root / "run" / "open_b.txt", "yes\n")
    tty.drain(300)
    check not fileExists(root / "run" / "vault" / "ap_a.txt")
    check waitForSessionText(tty, root, np("vault/ap_a.txt"))
    check waitForSessionText(tty, root, "is denied by the policy")
    # A refusal says nothing to the model beyond the fence's own error.
    tty.drain(300)
    check "[sandbox ask" notin sessionText(root)
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "ask ./vault", "deny ./locked"])
    tty.expect "\u276f"
    echo "  PASS: apply_patch :d denies only the ask root"

  test "model apply_patch two ask roots ask sequentially":
    let root = newFixture("tool_apply_multi")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    createDir(root / "run" / "vault2")
    let sf = root / "run" / ".sandbox"
    writeFile(sf, readFile(sf) & nativePolText("ask ./vault2\n"))
    writeApplyPatchResponses(root, "*** Begin Patch\n" &
      "*** Add File: vault/ap1.txt\n+one\n" &
      "*** Add File: vault2/ap2.txt\n+two\n*** End Patch\n")
    let tty = startAskSession(root, 20_000,
                              responses = root / "run" / "stub_responses.json")
    defer: tty.close()

    tty.expect "\u276f"
    tty.send "patch it\n"
    tty.expectInHistory np("▤ allow ./vault/ap1.txt?"), 30_000
    tty.answerAsk ":a"
    tty.expectInHistory np("▤ allow ./vault2/ap2.txt?"), 30_000
    tty.answerAsk ":d"
    check waitForFileContent(tty, root / "run" / "vault" / "ap1.txt", "one\n")
    tty.drain(300)
    check not fileExists(root / "run" / "vault2" / "ap2.txt")
    # The refusal reaches the model as the fence's own error, nothing more.
    check "[sandbox ask" notin sessionText(root)
    check policyLines(root) ==
      nativePolSeq(["deny /", "allow ./", "allow ./vault", "deny ./locked",
        "ask ./vault2"])
    tty.expect "\u276f"
    echo "  PASS: apply_patch two roots ask sequentially"

  test "hard deny never asks":
    if bashSandboxWorks() and landlockBites():
      let root = newFixture("harddeny")
      defer: removeDir(root)
      writeConfiguredProvider(root)
      let tty = startAskSession(root, 20_000)
      defer: tty.close()

      tty.expect "\u276f"
      runShellCmd(tty, "echo x > locked/out.txt")

      const hardDenyText = when defined(macosx): "permitted"
                           else: "Permission denied"
      tty.expectInHistory hardDenyText
      tty.expectNo "▤ allow "
      tty.expectNo "▤ read "
      tty.drain(300)
      check not fileExists(root / "run" / "locked" / "out.txt")
      tty.expect "\u276f"
      echo "  PASS: hard deny asks nothing"

    else:
      skip()

  test "accepting an ask materializes local .3code/sandbox without editing ancestor policy":
    let root = newFixture("tool_anc_materialize")
    defer: removeDir(root)
    removeFile(root / "run" / ".sandbox")
    createDir(root / ".3code")
    let parentPol = root / ".3code" / "sandbox"
    let parentText = "ask /\nallow ./\nask ./run/vault\n"
    writeFile(parentPol, parentText)
    writeConfiguredProvider(root)
    writeTurnResponses(root, "vault/out.txt", "granted\n")
    let tty = startAskSession(root, 20_000,
                              responses = root / "run" / "stub_responses.json")
    defer: tty.close()

    tty.expect "\u276f"
    tty.send "save it\n"
    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    tty.answerAsk ":a"
    check waitForFileContent(tty, root / "run" / "vault" / "out.txt", "granted\n")
    let localPol = root / "run" / ".3code" / "sandbox"
    check fileExists(localPol)
    let localText = readFile(localPol)
    check "ask /" in localText
    check np("allow ./vault") in localText
    check readFile(parentPol) == parentText
    tty.expectInHistory "saved"
    tty.expect "\u276f"
    echo "  PASS: ask accept materializes local .3code/sandbox from ancestor"

  test "mid-session externally created parent .3code/sandbox asks on first file tool call":
    let root = newFixture("tool_anc_mid_session")
    defer: removeDir(root)
    removeFile(root / "run" / ".sandbox")
    createDir(root / ".3code")
    let parentPol = root / ".3code" / "sandbox"
    # Initially allow the whole tree so vault/out.txt is writable at startup.
    writeFile(parentPol, "ask /\nallow ./\n")
    writeConfiguredProvider(root)
    writeTurnResponses(root, "vault/out.txt", "reloaded\n")
    let tty = startAskSession(root, 20_000,
                              responses = root / "run" / "stub_responses.json")
    defer: tty.close()

    tty.expect "\u276f"
    # Tighten the parent policy externally after startup (mtime advance
    # ensures reloadIfChanged detects the rewrite on 1s-granularity filesystems).
    sleep(1100)
    writeFile(parentPol, "ask /\nallow ./\nask ./run/vault\n")
    tty.send "save it\n"
    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    tty.answerAsk ":a"
    check waitForFileContent(tty, root / "run" / "vault" / "out.txt", "reloaded\n")
    tty.expectInHistory "saved"
    tty.expect "\u276f"
    echo "  PASS: mid-session parent policy edit asks on first file tool call"

  test "an answered card leaves the screen at once, with one separator":
    # A retry can raise the next ask within a frame, so the answered
    # card must be gone before the retry paints: a card that stayed up
    # made a fresh question look like the one just answered. The same
    # frame carries the change receipt, whose spacing is the one blank
    # inter-item separator and nothing more - a stranded card row reads
    # as extra newlines after the ask. Scripted: no backend needed.
    let root = newFixture("card_fade")
    defer:
      try: removeDir(root)
      except OSError: discard
    writeConfiguredProvider(root)
    let tty = startAskSession(root, 20_000)
    defer: tty.close()

    tty.expect "\u276f"
    # The retry sleeps, holding the turn open long enough to inspect the
    # frame the answer paints instead of racing the fold at turn end.
    runShellCmd(tty,
      "sh -c \"echo ./vault/out.txt: Permission denied; sleep 3; exit 13\"")

    tty.expectInHistory np("▤ allow ./vault/out.txt?"), 30_000
    check np("▤ allow ./vault/out.txt?") in tty.screenText()
    tty.answerAsk ":a"

    check waitScreenGone(tty, "▤ allow ")
    check "▤ allow " notin tty.screenText()
    # Only the question gets the sandbox icon. The retry is still streaming,
    # so wait for its paint instead of sampling one frame: the receipt
    # commit erases and repaints the viewport in between.
    tty.expectOnScreen "$ sh -c", 10_000
    check "▤ sh -c" notin tty.screenText()
    # The echo (`❯ :a`) commits on the input thread, which clears the card
    # before the controller thread wakes from `waitAskKey`'s 20ms poll to
    # write the policy and commit the receipt. Wait for the receipt
    # before inspecting its spacing.
    tty.expectOnScreen np("+allow ./vault"), 10_000
    # The allow's only visible record is the receipt: no
    # `· allowed <path> - retrying` resolution row is painted.
    check "allowed" notin tty.screenText()
    check "retrying" notin tty.screenText()
    # The answered command echo and the change receipt are transcript
    # items: exactly one blank row between them and the next item.
    check blankRowsBelow(tty, "\u276f :a") == 1
    checkBlankRows(tty, np("+allow ./vault"), 1)
    checkBlankRows(tty, np("-ask ./vault"), 0)
    when not defined(windows):
      # The card's disappearance, icon, and receipt spacing
      # are already verified above. On Windows the sandboxed retry spawns
      # via CreateProcessWithLogonW, which hangs on ~1/3 of runner spawns
      # (see `scripted denial :a flips an exact file ask rule in place`);
      # waiting for the retried command's fold would inherit that runner
      # hang without testing anything additional about card fade.
      tty.expectIdleCaret(60_000)
      tty.drain(300)
      check "▤ sh -c" notin tty.screenText()
    echo "  PASS: answered card leaves the screen"

  test "a skipped optional read is one quiet row":
    # A successful command that probed an ask-covered file it never
    # needed (exit 0, the read uncorroborated by output or command line)
    # gets a scrollback notice, never a card. The row names the path
    # once: no how-to-grant suffix repeating the same path. The read is
    # a real kernel denial, so this leg needs the working fence.
    when (defined(linux) and not defined(android)) or defined(macosx):
      if bashSandboxWorks():
        let root = newFixture("notice")
        defer: removeDir(root)
        writeFile(root / "run" / "vault" / "k.txt", "secret\n")
        writeConfiguredProvider(root)
        let tty = startAskSession(root, 20_000)
        defer: tty.close()

        tty.expect "\u276f"
        # `cd vault && cat k.txt`: the denied file's path is nowhere in
        # the command line, so no tier corroborates the read.
        runShellCmd(tty, "sh -c 'cd vault && cat k.txt 2>/dev/null; exit 0'")

        when defined(macosx):
          # Seatbelt denies the TRAVERSAL probe of the ask-covered
          # directory (the mask makes `cd vault` fail with ENOTDIR), and
          # the shell's own error line names `vault`, so the denial is
          # corroborated here: the card is the designed answer, and only
          # it can settle the question. The quiet notice for an
          # uncorroborated directory probe is pinned in
          # tests/core/test_sandbox_ask.nim.
          tty.expectInHistory "▤ read ./vault?", 30_000
          tty.answerAsk ":d"
          tty.expectInHistory "denied; not retried", 30_000
          echo "  PASS: optional read probe asks on macOS (corroborated cd error)"
        else:
          tty.expectInHistory "\u25a4 skipped ./vault/k.txt", 30_000
          tty.expect "\u276f"
          tty.expectNeverInHistory "▤ read"
          echo "  PASS: optional read notice names the path once"

      else:
        skip()
    else:
      skip()
