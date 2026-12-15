## Shared catalogue and runner for the sandbox ask gate, used by the
## data-gathering sweep (tests/tools/ask_sweep.nim) and the CI lock-in
## (tests/tty/test_ask_matrix.nim).
##
## One case is one model turn: the stub provider emits a single tool
## call aimed at an ask-covered path, the harness answers the card (or
## lets it time out, or types nothing at all), and the runner records
## what actually happened - whether the card appeared, which path it
## named, that the gate added no marker of its own (the one harness note
## is a bash command a grant made run twice), what the policy file looks
## like afterwards, and whether the tool's side effect landed.
## Nothing here asserts: the sweep wants observations, the CI test
## compares them against the case's expectation.
##
## Denials are scripted (`sh -c "echo <denial line>; exit N"`) rather
## than produced by a kernel backend, so every case runs on any host:
## the bash gate scrapes the error line exactly the way it scrapes a
## real EACCES. `needsBackend` marks the cases that want the real fence
## instead; the sweep runs them when the host has one and reports them
## as skipped otherwise.
import std/[json, os, strutils, times]
import threecode/defaults
import tty_expect, stub_helpers

export tty_expect, stub_helpers

const AskDefaultTimeoutMs* = 20_000
  ## Long enough that a paced card never times out while the harness is
  ## still typing, short enough that a wedged gate costs seconds.

const AskRetryNote* = "Note: Command was re-executed after user approval"
  ## The one harness note the gate emits, on a tool result whose bash
  ## command a grant re-executed (mirrors turns.AskRetryNote).

var
  CardWaitMs* = 15_000
  ## How long a case waits for the card before calling it a miss. A var:
  ## the CI test shortens it, the sweep can lengthen it for a slow host.

type
  AskExpect* = object
    card*: string        ## substring the card's allow row must contain;
                         ## "" means no card may appear at all
    answer*: string      ## "", ":a", ":f", ":d" - the submitted answer
    timeoutMs*: int      ## the session's ask timeout (0 = default)
    policy*: seq[string] ## exact policy file lines afterwards ([] = skip)
    file*: string        ## must exist with `content` afterwards
    content*: string
    absent*: string      ## must not exist afterwards
    draft*: string       ## text typed into the editor before the answer
    rushed*: bool        ## answer with no settle: the card's last row and
                         ## the gate arming are microseconds apart, and a
                         ## user who answers the instant they see the
                         ## question is exactly this race
    delayMs*: int        ## wait this long before answering (a user who
                         ## reads the card first)

  AskCase* = object
    name*: string
    group*: string
    note*: string
    policy*: seq[string]  ## policy file lines ([] = the shared baseline)
    call*: JsonNode      ## the tool call the stub model emits
    expect*: AskExpect
    needsBackend*: bool  ## wants a real kernel sandbox, not a scripted line

  AskResult* = object
    name*: string
    group*: string
    ok*: bool
    problems*: seq[string]
    cardSeen*: bool
    cardLine*: string     ## the allow row as painted ("" when no card)
    bannerSeen*: bool    ## whether the run's own command banner survived
                         ## into scrollback: the ask card takes the viewport
                         ## over, so a followed run can lose its banner
    policy*: seq[string]
    noteSeen*: bool       ## the re-execution note reached the model's tool
                         ## result (a bash command a grant re-ran)
    iconSeen*: bool       ## the rendered rerun line belongs to the diff receipt
    iconRow*: string      ## that row's text, verbatim as rendered
    iconGlyphW*: int      ## cells the leading glyph advanced (must be 1)
    hintHits*: seq[string] ## gate strings that should never reach the model
                          ## but did, if any
    ms*: int
    skipped*: bool

func nativeDisplay*(s: string): string =
  ## On Windows, 3code displays and writes policy paths with native `\`.
  when defined(windows):
    s.replace("./", ".\\")
     .replace("vault/", "vault\\")
     .replace("vault2/", "vault2\\")
     .replace("locked/", "locked\\")
  else:
    s

func nativePolicyLine*(line: string): string =
  ## Map portable POSIX policy lines in the catalogue to native Windows
  ## policy syntax (`*:\`, `.\...`) on Windows builds.
  when defined(windows):
    if line == "deny /": return "deny *:\\"
    if line == "ask /": return "ask *:\\"
    nativeDisplay(line)
  else:
    line

proc baselinePolicy*(): seq[string] =
  @["deny /", "allow ./", "ask ./vault", "deny ./locked"]

proc toolCall*(name: string; args: JsonNode): JsonNode =
  %*{"content": "", "tool_calls": [{
    "id": "call_1", "type": "function",
    "function": {"name": name, "arguments": $args}}]}

proc bashCall*(cmd: string): JsonNode = toolCall("bash", %*{"command": cmd})

proc scripted*(line: string; exitCode = 13): string =
  ## A bash command that prints `line` and exits non-zero, reproducing a
  ## sandbox denial without needing the kernel backend.
  "sh -c " & ("echo " & line.quoteShell & "; exit " & $exitCode).quoteShell

proc askCase*(name, group: string; call: JsonNode; expect: AskExpect;
    policy: seq[string] = @[]; note = ""; needsBackend = false): AskCase =
  AskCase(name: name, group: group, note: note, policy: policy, call: call,
          expect: expect, needsBackend: needsBackend)

proc allow*(card: string; policy: seq[string] = @[];
    file = ""; content = ""; answer = ":a"; draft = "";
    rushed = false; delayMs = 0): AskExpect =
  ## The gate itself tells the model nothing: a grant's retried call is its
  ## own result, and only a bash command that RAN TWICE gets the harness
  ## note (the runner infers that from the call being bash).
  AskExpect(card: card, answer: answer, policy: policy,
            file: file, content: content, draft: draft, rushed: rushed,
            delayMs: delayMs)

proc deny*(card: string; policy: seq[string] = @[];
    absent = ""): AskExpect =
  AskExpect(card: card, answer: ":d", policy: policy,
            absent: absent)

proc noAsk*(policy: seq[string] = @[]; absent = ""): AskExpect =
  AskExpect(card: "", policy: policy, absent: absent)

# ---------------------------------------------------------------- fixture

proc newAskFixture*(name: string): tuple[root, run: string] =
  let root = getTempDir() / ("3code_askmatrix_" & name & "_" &
                             $getCurrentProcessId())
  if dirExists(root): removeDir(root)
  let run = root / "run"
  createDir(run / "vault")
  createDir(run / "locked")
  createDir(root / "data")
  createDir(root / "tmp")
  writeFile(run / "vault" / "k.txt", "secret\n")
  writeFile(run / "vault" / "edit.txt", "alpha\nbeta\n")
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
  (root, run)

proc baselinePolicyLines(): seq[string] =
  for line in baselinePolicyText.strip.splitLines:
    let s = line.strip
    if s.len > 0: result.add s

proc writePolicy*(run: string; lines: seq[string]) =
  var full: seq[string]
  var inserted = false
  for line in lines:
    full.add line
    if not inserted and line in ["deny /", "ask /", "deny *:\\", "ask *:\\"]:
      full.add baselinePolicyLines()
      inserted = true
  if not inserted:
    full = baselinePolicyLines() & full
  writeFile(run / ".sandbox", full.join("\n") & "\n")

proc askEnv*(root: string; askTimeoutMs: int): seq[EnvVar] =
  @[ (key: "TERM", val: "xterm-256color"),
     (key: "PATH", val: getEnv("PATH")),
     (key: "HOME", val: root),
     (key: "TMPDIR", val: root / "tmp"),
     (key: "XDG_CONFIG_HOME", val: root / "xdg"),
     (key: "XDG_DATA_HOME", val: root / "data"),
     (key: "test.stub_responses", val: root / "run" / "stub_responses.json"),
     (key: "test.stub_sandbox", val: "1"),
     (key: "settings.ask_timeout_ms", val: $askTimeoutMs) ]

proc typeText*(s: TtySession; text: string) =
  for ch in text:
    s.send($ch)
    s.drain(10)

proc submitAnswer*(s: TtySession; answer: string; settleMs = 80) =
  ## The pre-send drain keeps the submit from outrunning the gate
  ## arming: the card's last row paints microseconds before the ask
  ## arms, and an early submit queues behind the turn instead of
  ## answering it. `settleMs = 0` reproduces the user who answers the
  ## instant the question appears, which is the race worth measuring.
  if settleMs > 0: s.drain(settleMs)
  s.typeText answer
  s.send "\n"
  s.drain(30)

proc policyLines*(run: string): seq[string] =
  let f = run / ".sandbox"
  if not fileExists(f): return @[]
  let base = baselinePolicyLines()
  let all = readFile(f).strip.splitLines
  for line in all:
    if line notin base:
      result.add line

proc sessionLogText*(root: string): string =
  result = ""
  for f in walkFiles(root / "data" / "3code" / "sessions" / "*.3log"):
    try: result.add readFile(f)
    except CatchableError: discard

proc hasAskCardText(s: string): bool =
  "▤ allow " in s or "▤ readonly " in s

proc cardAllowRow*(history, raw: string): string =
  ## The card's allow/readonly row, verbatim, so the report can show which
  ## path the question actually named. The row usually lands in scrollback;
  ## a card that only ever painted (asked and answered between two
  ## history commits) is still in the raw byte log.
  for line in (history & "\n" & raw).splitLines:
    if hasAskCardText(line):
      return line.strip

proc waitFor*(tty: TtySession; root: string; needle: string;
    timeoutMs: int; sessions = true): bool =
  ## Wait for `needle` in the scrollback or the saved session log. Pumps
  ## the frame-ack handshake while waiting: a wait that never drained
  ## would stall the child.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    tty.drain(0)
    if needle in tty.historyText() or needle in tty.cleanRaw():
      return true
    if sessions and needle in sessionLogText(root):
      return true
    sleep(20)
  false

proc waitCard*(tty: TtySession; root: string; timeoutMs = CardWaitMs): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    tty.drain(0)
    if hasAskCardText(tty.historyText()) or hasAskCardText(tty.cleanRaw()):
      return true
    sleep(20)
  false

proc waitPromptIdle*(tty: TtySession; timeoutMs = 8_000): bool =
  ## A quiet prompt row: the turn ended. Used to settle no-ask cases
  ## before declaring that no card was painted.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  var quiet = 0
  while epochTime() < deadline:
    tty.drain(0)
    if tty.historyText().strip.endsWith("❯"): inc quiet
    else: quiet = 0
    if quiet >= 8: return true
    sleep(25)
  false

proc noteRowOf*(tty: TtySession; want: string):
    tuple[row: string, glyphW: int] =
  ## One blank row separates the rerun line from the last diff row.
  ## Check the icon width on the first row of the same receipt.
  for frame in tty.frames:
    for r in 2 ..< frame.rows.len:
      if frame.rows[r] != want or frame.rows[r - 1].strip.len != 0: continue
      var first = r - 2
      while first > 0 and frame.rows[first].startsWith("  "):
        dec first
      if frame.rows[first].startsWith("▤ +") or frame.rows[first].startsWith("▤ -"):
        let cells = frame.visual.cells[first]
        return (frame.rows[r], if cells.len > 0: cells[0].width else: 0)
  ("", 0)

proc waitEffectsSettled(tty: TtySession; root, run: string; exp: AskExpect;
    maxMs = 900) =
  ## Wait for the follow-up "done" turn and any expected file write to land,
  ## returning immediately once settled instead of paying a fixed 900ms sleep
  ## on every case.
  let deadline = epochTime() + maxMs.float / 1000.0
  while epochTime() < deadline:
    tty.drain(0)
    let doneSeen = "done" in tty.historyText() or "done" in tty.cleanRaw() or
                   "done" in sessionLogText(root)
    let fileReady = exp.file.len == 0 or (
      fileExists(run / exp.file) and
      (exp.content.len == 0 or readFile(run / exp.file) == exp.content))
    if doneSeen and fileReady:
      tty.drain(30)
      return
    sleep(20)
  tty.drain(0)

proc runAskCase*(c: AskCase; verbose = true): AskResult =
  ## Drive one case end to end and record what happened. Never raises
  ## on a behavioural miss: the observation is the product. A harness
  ## failure (no prompt, no session log) still fails the run loudly.
  let (root, run) = newAskFixture(c.name)
  defer: removeDir(root)
  let rawPolicy = if c.policy.len > 0: c.policy else: baselinePolicy()
  var initPolicy: seq[string]
  for line in rawPolicy:
    initPolicy.add nativePolicyLine(line)
  writePolicy(run, initPolicy)
  let wantCard = nativeDisplay(c.expect.card)
  var wantPolicy: seq[string]
  for line in c.expect.policy:
    wantPolicy.add nativePolicyLine(line)
  let timeoutMs = if c.expect.timeoutMs > 0: c.expect.timeoutMs
                  else: AskDefaultTimeoutMs
  writeFile(run / "stub_responses.json", $(%*[c.call, {"content": "done"}]))

  let env = askEnv(root, timeoutMs)
  let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"], cwd = run,
                          env = env, keepHistory = true)
  defer: tty.close()

  result = AskResult(name: c.name, group: c.group, ok: true)
  let t0 = epochTime()
  tty.expect "❯"
  tty.drain(20)
  tty.typeText "go"
  tty.send "\n"

  if wantCard.len > 0:
    result.cardSeen = waitCard(tty, root)
    if result.cardSeen:
      result.cardLine = cardAllowRow(tty.historyText(), tty.cleanRaw())
      result.bannerSeen = "$ " in tty.historyText()
    else:
      result.problems.add "card never appeared (wanted " & wantCard & ")"
  else:
    # No card expected: wait for the turn to finish (the stub's closing
    # content is the last thing it paints), then a short drain so a
    # late card would still be caught.
    discard waitFor(tty, root, "done", CardWaitMs)
    tty.drain(150)
    result.cardSeen = hasAskCardText(tty.historyText()) or
                      hasAskCardText(tty.cleanRaw())
    if result.cardSeen:
      result.cardLine = cardAllowRow(tty.historyText(), tty.cleanRaw())
      result.problems.add "asked when it should not have: " & result.cardLine

  if wantCard.len > 0 and result.cardSeen and wantCard notin result.cardLine:
    result.problems.add "card named '" & result.cardLine & "', wanted '" &
      wantCard & "'"

  if c.expect.draft.len > 0:
    tty.typeText c.expect.draft
    tty.drain(150)
  if c.expect.delayMs > 0:
    sleep(c.expect.delayMs)
  if c.expect.answer.len > 0 and result.cardSeen:
    submitAnswer(tty, c.expect.answer,
                 if c.expect.rushed: 0 else: 80)

  # A timeout is an answer too: settle on the turn's end before reading
  # the policy the timeout wrote.
  if c.expect.answer.len > 0 or c.expect.timeoutMs > 0:
    discard waitPromptIdle(tty)
    waitEffectsSettled(tty, root, run, c.expect)
  # The gate tells the model nothing about its own decision. Every string
  # the gate used to put in a tool result (and the card's own rows) must
  # stay out of the session: a denial reaches the model as the fence's
  # error, a grant as the retried call's result.
  let log = sessionLogText(root)
  const gateHints = ["[sandbox ask", "policy update failed",
    "; not retried", "▤ allow ", "▤ readonly ", "no in "]
  for hint in gateHints:
    if hint in log:
      result.hintHits.add hint
      result.problems.add "a gate hint reached the model: " & hint
  let reRan = c.expect.answer in [":a", ":f"] and result.cardSeen and
    c.call{"tool_calls"}.len > 0 and
    c.call{"tool_calls"}[0]{"function"}{"name"}.getStr("") == "bash"
  if reRan and AskRetryNote notin log:
    result.problems.add "missing the re-execution note: " & AskRetryNote
  elif not reRan and AskRetryNote in log:
    result.problems.add "the re-execution note appeared without a re-run"
  result.noteSeen = AskRetryNote in log
  const iconNote = "  command rerun"
  tty.drain(100)
  let nr = noteRowOf(tty, iconNote)
  result.iconRow = nr.row
  result.iconGlyphW = nr.glyphW
  result.iconSeen = nr.row.len > 0
  if reRan and not result.iconSeen:
    result.problems.add "missing the sandbox-icon note row: " & iconNote
  elif reRan and nr.glyphW != 1:
    result.problems.add "the sandbox icon advanced " & $nr.glyphW & " cells"
  elif not reRan and result.iconSeen:
    result.problems.add "the sandbox-icon note row appeared without a re-run"
  # The policy write lands with the answer, which can still be painting
  # when the last wait returned: give the file a moment to reach the
  # expected shape instead of reading it mid-write.
  result.policy = policyLines(run)
  if wantPolicy.len > 0 and result.policy != wantPolicy:
    let policyDeadline = epochTime() + 3.0
    while epochTime() < policyDeadline and result.policy != wantPolicy:
      tty.drain(0)
      sleep(20)
      result.policy = policyLines(run)
    if result.policy != wantPolicy:
      result.problems.add "policy is " & $result.policy & ", wanted " &
        $wantPolicy

  if c.expect.file.len > 0:
    let p = run / c.expect.file
    if not fileExists(p):
      result.problems.add "file missing: " & c.expect.file
    elif c.expect.content.len > 0 and readFile(p) != c.expect.content:
      result.problems.add "file " & c.expect.file & " holds " &
        readFile(p).repr & ", wanted " & c.expect.content.repr
  if c.expect.absent.len > 0 and fileExists(run / c.expect.absent):
    result.problems.add "file should not exist: " & c.expect.absent

  result.ms = int((epochTime() - t0) * 1000)
  result.ok = result.problems.len == 0
  if verbose:
    echo (if result.ok: "  ok   " else: "  GAP  "), c.name,
         "  [", result.ms, "ms]", (if c.note.len > 0: "  # " & c.note else: "")
    for p in result.problems: echo "        - ", p
    if result.cardLine.len > 0:
      echo "        card: ", result.cardLine, "  (command banner ",
           (if result.bannerSeen: "kept)" else: "dropped by the card)")

# --------------------------------------------------------------- catalogue

proc askCases*(): seq[AskCase] =
  ## The catalogue: every shape the gate has to get right, grouped by
  ## the tool that produced it. Bash rows exercise the error-line
  ## scraper (the flaky half: it reads a child's stderr and guesses the
  ## denied path); file-tool rows exercise the pre-emptive question,
  ## which knows the path exactly. Negative controls pin the cases that
  ## must NOT ask, so a scraper that grows hungrier shows up as a red
  ## row rather than a silent extra prompt.
  let v = "./vault/out.txt"

  # --- bash: the denial line shapes a child actually prints.
  result.add askCase("bash-touch", "bash",
    bashCall(scripted("touch: cannot touch '" & v & "': Permission denied", 1)),
    allow(v,
          policy = @["deny /", "allow ./", "allow ./vault", "deny ./locked"]),
    note = "single-quoted target before the phrase")
  result.add askCase("bash-tee", "bash",
    bashCall(scripted("tee: " & v & ": Permission denied", 1)),
    allow(v,
          policy = @["deny /", "allow ./", "allow ./vault", "deny ./locked"]),
    note = "unquoted target before the phrase")
  result.add askCase("bash-sh-create", "bash",
    bashCall(scripted("sh: 1: cannot create " & v & ": Permission denied", 2)),
    allow(v,
          policy = @["deny /", "allow ./", "allow ./vault", "deny ./locked"]),
    note = "path sits AFTER the phrase (fallback token scan)")
  result.add askCase("bash-eperm", "bash",
    bashCall(scripted("mv: " & v & ": Operation not permitted", 1)),
    allow(v,
          policy = @["deny /", "allow ./", "allow ./vault", "deny ./locked"]),
    note = "EPERM wording")
  result.add askCase("bash-windows", "bash",
    bashCall(scripted(v & ": Access is denied.", 5)),
    deny(v,
         policy = @["deny /", "allow ./", "ask ./vault", "deny ./locked"]),
    note = "cmd.exe wording, answered with a deny")
  result.add askCase("bash-wrapper-prefix", "bash",
    bashCall(scripted("/tmp/x/cmd.sh: line 4: " & v & ": Permission denied", 1)),
    allow(v,
          policy = @["deny /", "allow ./", "allow ./vault", "deny ./locked"]),
    note = "reporter prefix names another path first")
  result.add askCase("bash-spaces", "bash",
    bashCall(scripted("touch: cannot touch './vault/a b.txt': Permission denied", 1)),
    allow("./vault/a b.txt",
          policy = @["deny /", "allow ./", "allow ./vault", "deny ./locked"]),
    note = "quoted path with a space")
  result.add askCase("bash-absolute", "bash",
    bashCall(scripted("/nope/vault/out.txt: Permission denied", 1)),
    noAsk(), note = "absolute path outside the project is not ask-covered")
  result.add askCase("bash-multiline", "bash",
    bashCall("sh -c " & ("echo noise; echo more noise; echo " & v &
      ": Permission denied >&2; exit 1").quoteShell),
    allow(v,
          policy = @["deny /", "allow ./", "allow ./vault", "deny ./locked"]),
    note = "denial is the third line, on stderr")
  result.add askCase("bash-stderr-only", "bash",
    bashCall("sh -c " & ("echo " & v & ": Permission denied >&2; exit 1").quoteShell),
    allow(v,
          policy = @["deny /", "allow ./", "allow ./vault", "deny ./locked"]),
    note = "denial on stderr, nothing on stdout")

  # --- bash: the answer variants.
  result.add askCase("bash-folder", "bash",
    bashCall(scripted("touch: cannot touch '" & v & "': Permission denied", 1)),
    allow(v, answer = ":f",
          policy = @["deny /", "allow ./", "allow ./vault", "deny ./locked"]),
    note = ":f grants the directory component")
  result.add askCase("bash-deny", "bash",
    bashCall(scripted("touch: cannot touch '" & v & "': Permission denied", 1)),
    deny(v,
         policy = @["deny /", "allow ./", "ask ./vault", "deny ./locked"]),
    note = ":d persists an explicit deny")
  result.add askCase("bash-timeout", "bash",
    bashCall(scripted("touch: cannot touch '" & v & "': Permission denied", 1)),
    AskExpect(card: v, answer: "", timeoutMs: 3_000,
              policy: @["deny /", "allow ./", "ask ./vault", "deny ./locked"]),
    note = "silence denies and writes no rule")
  result.add askCase("bash-draft-answer", "bash",
    bashCall(scripted("touch: cannot touch '" & v & "': Permission denied", 1)),
    allow(v, draft = "half a thought\x15",
          policy = @["deny /", "allow ./", "allow ./vault", "deny ./locked"]),
    note = "answer submitted after clearing a draft in the editor")

  # --- the timing axis: the card's last row and the gate arming are
  # microseconds apart, so the answer can outrun the question. These two
  # are where "asking is flaky" actually lives, and a paced harness
  # hides it - hence a rushed and a late answer, both of which must land.
  result.add askCase("bash-answer-rushed", "timing",
    bashCall(scripted("touch: cannot touch '" & v & "': Permission denied", 1)),
    allow(v, rushed = true,
          policy = @["deny /", "allow ./", "allow ./vault", "deny ./locked"]),
    note = "answer submitted the instant the card appears")
  result.add askCase("bash-answer-late", "timing",
    bashCall(scripted("touch: cannot touch '" & v & "': Permission denied", 1)),
    allow(v, delayMs = 1500,
          policy = @["deny /", "allow ./", "allow ./vault", "deny ./locked"]),
    note = "answer after reading the card")
  result.add askCase("write-answer-rushed", "timing",
    toolCall("write", %*{"path": "./vault/w2.txt", "body": "hi\n"}),
    allow("./vault/w2.txt", rushed = true,
          file = "vault/w2.txt", content = "hi\n"),
    note = "rushed answer on a pre-emptive file question")

  # --- bash: shapes that must not ask at all.
  result.add askCase("bash-exit0-denial", "bash",
    bashCall(scripted(v & ": Permission denied", 0)),
    allow(v,
          policy = @["deny /", "allow ./", "allow ./vault", "deny ./locked"]),
    note = "the gate reads the denial SHAPE, not the exit status")
  result.add askCase("bash-failure-no-denial", "bash",
    bashCall(scripted("make: *** No rule to make target", 2)),
    noAsk(), note = "plain failure, no denial phrase")
  result.add askCase("bash-hard-deny", "bash",
    bashCall(scripted("touch: cannot touch './locked/x.txt': Permission denied", 1)),
    noAsk(), note = "hard deny never asks")
  result.add askCase("bash-no-path", "bash",
    bashCall(scripted("Permission denied", 1)),
    noAsk(), note = "denial with no path token")
  when defined(posix):
    # A denial line names what the command failed on: a hard-denied
    # target there must not be swapped for another statement's mutation
    # target, which is what offered `/dev/null` (and then `/dev`) for a
    # failing `touch ~/.local/bin/app` in a `cp x /dev/null; touch ...`
    # command.
    result.add askCase("bash-named-denial-outranks-mutation", "bash",
      bashCall("cp /dev/null /dev/null; " & scripted(
        "touch: cannot touch './bin/app': Permission denied", 1)),
      noAsk(),
      policy = @["ask /", "allow ./", "readonly ./bin"],
      note = "named hard deny is not replaced by another statement's target")
  result.add askCase("bash-plain-success", "bash",
    bashCall("echo hello"),
    noAsk(), note = "clean exit")

  # --- read: the pre-emptive question, path known exactly.
  result.add askCase("read-allow", "read",
    toolCall("read", %*{"path": "./vault/k.txt"}),
    allow("readonly ./vault/k.txt",
          policy = @["deny /", "allow ./", "readonly ./vault", "deny ./locked"]),
    note = "read asks readonly before it reads")
  result.add askCase("read-deny", "read",
    toolCall("read", %*{"path": "./vault/k.txt"}),
    deny("readonly ./vault/k.txt",
         policy = @["deny /", "allow ./", "ask ./vault", "deny ./locked"]),
    note = "declined read keeps the denial")

  # --- write.
  result.add askCase("write-allow", "write",
    toolCall("write", %*{"path": "./vault/w.txt", "body": "hello\n"}),
    allow("./vault/w.txt",
          file = "vault/w.txt", content = "hello\n"),
    note = "granted write lands the file")
  result.add askCase("write-deny", "write",
    toolCall("write", %*{"path": "./vault/w.txt", "body": "hello\n"}),
    deny("./vault/w.txt",
         policy = @["deny /", "allow ./", "ask ./vault", "deny ./locked"],
         absent = "vault/w.txt"),
    note = "declined write leaves nothing behind")
  result.add askCase("write-folder", "write",
    toolCall("write", %*{"path": "./vault/w.txt", "body": "hello\n"}),
    allow("./vault/w.txt", answer = ":f",
          file = "vault/w.txt", content = "hello\n"),
    note = ":f on a file ask grants its directory")

  # --- patch (edit) and apply_patch.
  result.add askCase("patch-allow", "patch",
    toolCall("edit", %*{"path": "./vault/edit.txt",
                        "edits": [{"search": "beta", "replace": "gamma"}]}),
    allow("./vault/edit.txt",
          file = "vault/edit.txt", content = "alpha\ngamma\n"),
    note = "granted edit applies")
  result.add askCase("patch-deny", "patch",
    toolCall("edit", %*{"path": "./vault/edit.txt",
                        "edits": [{"search": "beta", "replace": "gamma"}]}),
    deny("./vault/edit.txt",
         policy = @["deny /", "allow ./", "ask ./vault", "deny ./locked"]),
    note = "declined edit leaves the file alone")

  result.add askCase("apply-allow", "apply_patch",
    toolCall("apply_patch", %*{"input":
      "*** Begin Patch\n*** Add File: vault/ap.txt\n+one\n*** End Patch\n"}),
    allow("./vault/ap.txt",
          file = "vault/ap.txt", content = "one\n"),
    note = "apply_patch asks per ask root before any op")
  result.add askCase("apply-deny", "apply_patch",
    toolCall("apply_patch", %*{"input":
      "*** Begin Patch\n*** Add File: vault/ap.txt\n+one\n*** End Patch\n"}),
    deny("./vault/ap.txt",
         policy = @["deny /", "allow ./", "ask ./vault", "deny ./locked"],
         absent = "vault/ap.txt"),
    note = "declined patch writes nothing")
  result.add askCase("apply-unparseable", "apply_patch",
    toolCall("apply_patch", %*{"input": "not a patch at all\n"}),
    noAsk(), note = "an unparseable patch falls through to its plain error")
  result.add askCase("apply-hard-deny", "apply_patch",
    toolCall("apply_patch", %*{"input":
      "*** Begin Patch\n*** Add File: locked/ap.txt\n+one\n*** End Patch\n"}),
    noAsk(), note = "hard deny never asks")

  # --- a grant must not reorder the rules around it: an ask directory
  # with a nested hard deny underneath. Allowing one file lifts the ask
  # rule in place, so the nested deny stays the last word for its own
  # path; a grant that re-appends at the end would outrank it.
  result.add askCase("grant-keeps-nested-deny", "bash",
    bashCall(scripted("touch: cannot touch '" & v & "': Permission denied", 1)),
    allow(v,
          policy = @["deny /", "allow ./", "allow ./vault",
                     "deny ./vault/secret.txt"]),
    policy = @["deny /", "allow ./", "ask ./vault", "deny ./vault/secret.txt"],
    note = ":a must not outrank a deny nested under the ask rule")

  # --- the real fence, when the host has one: the shapes a kernel
  # EACCES actually produces, which no scripted line can stand in for.
  # No policy assertion on the kernel rows: their question is whether a
  # real EACCES line is scraped and answered at all, and the line order
  # of the grant is the placement gap the scripted rows already pin.
  result.add askCase("kernel-redirect", "bash",
    bashCall("echo granted > vault/out.txt"),
    allow(v,
          file = "vault/out.txt", content = "granted\n"),
    needsBackend = true, note = "real EACCES from a redirect under a mount mask")
  result.add askCase("kernel-touch", "bash",
    bashCall("touch vault/out2.txt"),
    allow("./vault/out2.txt",
          file = "vault/out2.txt", content = ""),
    needsBackend = true, note = "real EACCES from touch")
