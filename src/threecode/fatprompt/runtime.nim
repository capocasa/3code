## Live fat-prompt runtime.
##
## This module owns the prompt/footer/editor/spinner side effects used while a
## turn is running. The turn controller calls these helpers directly and also
## registers them as API stream hooks. `api.nim` must not import this module.

import std/[atomics, json, locks, os, strformat, strutils, tables,
  terminal, times, unicode]
when defined(posix):
  import std/posix except SocketHandle
  import posix/termios
when defined(windows):
  import std/winlean
  const
    CTRL_C_EVENT = 0'i32
    CTRL_BREAK_EVENT = 1'i32
  proc getConsoleMode(h: Handle; mode: ptr int32): int32 {.stdcall,
      dynlib: "kernel32", importc: "GetConsoleMode".}
  proc setConsoleMode(h: Handle; mode: int32): int32 {.stdcall,
      dynlib: "kernel32", importc: "SetConsoleMode".}
  proc setConsoleCtrlHandler(handlerRoutine: pointer; add: WinBool):
      WinBool {.stdcall, dynlib: "kernel32",
      importc: "SetConsoleCtrlHandler".}
  proc c_isatty(fd: cint): cint {.header: "<io.h>", importc: "_isatty".}
import ../runtime
import ../types, ../util, ../sandboxcmd, ../compact, ../display, ../minline,
  ../signals, ../terminal as termui, ../session, ../attachments
import ../tabtitle
import ../snapselect
import ../engine as termengine
import rendering
from ../toolstream import StreamMaxLines, initStreamingView, addLine,
  viewportRowsAt, bannerRowCountAt, setAlert
from ../api import ApiStreamHooks, requestTurnInterrupt, requestQuietShutdown,
  setApiStreamHooks, setInterrupted, isInterrupted, streamSilenceExpired,
  clearNetworkQuiet, installInterruptHook, requestRetryNow


when defined(windows):
  proc consoleCtrlHandler(ctrlType: int32): WinBool {.stdcall, gcsafe.} =
    if ctrlType == CTRL_C_EVENT or ctrlType == CTRL_BREAK_EVENT:
      try: requestTurnInterrupt("console-ctrl-handler")
      except CatchableError: discard
      return 1.WinBool
    0.WinBool

var contentStreamedLive*: bool = false
  ## Set by `callModel` when the assistant's text content has been streamed
  ## to stdout chunk-by-chunk during the SSE read; read (and reset) by
  ## `runTurns` so the same content isn't redrawn a second time at the end
  ## of the turn.

var reasoningStreamedLive*: bool = false
  ## The reasoning counterpart: set once the live reasoning stream has
  ## committed rows of this call's reasoning to scrollback, read (and reset)
  ## by `runTurns` so the finished message's `reasoning_content` isn't
  ## committed as a second reasoning item. False on the paths where no live
  ## stream ran (a `streaming = off` call, or a provider that reports its
  ## reasoning only on the finished message), which is where the turn loop
  ## commits the item itself.

var followupStartsAfterReceipt*: bool = false
var receiptTouchesNextResponse*: bool = false

var fatPromptState* = rendering.initFatPromptState()
  ## Explicit state for the normal scrollback transcript's volatile footer.
  ## Rendering still happens in this module, but prompt/bar/ticker data now
  ## has one home instead of separate process-level globals.

template pendingHint*(): untyped = fatPromptState.footer.pendingHint
  ## Carries the latest iteration's accurate usage forward. Two roles:
  ##   1. After each `callModel` iteration, used to repaint the **token
  ##      bar** with accurate values (replacing the live rough ones).
  ##   2. On user submit (next turn), the saved values become the
  ##      **token receipt** — the repaint of the previous bar's row
  ##      in the same cyan tone, leaving the receipt in scroll history
  ##      while a fresh bar (at zeros) takes its place at the new bottom.
  ## See `## Token UI` in `CLAUDE.md` for the full lifecycle.

template currentBarLabel*(): untyped = fatPromptState.footer.barLabel
  ## What's currently shown in the live bar. Updated by every paint
  ## (live during streaming, accurate after `callModel` parses usage,
  ## zero on first turn). Used by `writeTranscriptWithFatPrompt` to repaint the bar
  ## with the same label after a content write hides it.

template currentBarHasGap*(): untyped = fatPromptState.footer.hasGap
  ## Whether there's a one-row blank "gap" between the bar and the
  ## row above it. Set by `endTurn` (typing-ready state — the gap
  ## sits between the last LLM line and the bar, breathing room
  ## while the user reads). Cleared by every bar repaint
  ## (during streaming, the bar slides flush with
  ## content — no gap mid-turn). Read by `emitUserSubmit` so the
  ## receipt repaints the gap row in place — overwriting the blank,
  ## leaving the receipt flush below the LLM content with no
  ## permanent gap in scroll history.

var spinnerFramePainted: Atomic[bool]
var bufferedSubmitTurn: Atomic[bool]
var quietStop: Atomic[bool]
var quietThread: Thread[void]
var quietRunning = false
var lastProviderActivity: Atomic[int]

var commandStatusActive: Atomic[bool]
var emptySubmitQueued: Atomic[bool]
var barTickStart: float
var commandSymbolIndex: Atomic[int]
  ## Currency-symbol rotation index for the bash tool viewport's command
  ## row, advanced by the GUI thread while a bash command runs.
var lastPaintedElapsedS: Atomic[int64]
  ## The elapsed counter (whole seconds) of the frame the GUI thread last
  ## painted, or 0 at the start of an animation era. The input thread's
  ## editor repaints rebuild the live footer frame outside the GUI thread;
  ## reading this keeps their elapsed counter identical to what is on
  ## screen instead of falling back to the frame model's stale `elapsed`
  ## (which painted `0s` for one frame per keystroke).

proc nextCommandSymbol*(): string =
  const symbols = ["$", "€", "£", "¥"]
  symbols[commandSymbolIndex.load(moAcquire) mod symbols.len]

# --- Single GUI animation thread: the sole background painter of
#     `renderFooter`. Replaces the two-thread `spinnerLoop` (80ms) /
#     `barTickLoop` (250ms) design that both repainted the footer region
#     independently. The controller sets `frameModelShared.mode` to pick
#     what to paint and signals the thread (dirty); height-transition
#     paths (`startContent`, `endTurn`) `stopGui` before reading
#     `paintedFooterRows`, so no stale repaint can survive a transition.
var guiStop: Atomic[bool]
var guiPaintedFrames: Atomic[int]
var guiRunning = false
var guiThread: Thread[string]

var apiCancelWatcherStarted = false

# Draft debounce window: after a key press changes the buffer, the save
# waits out this much typing silence (plus the input poll's own tick)
# before writing the sidecar. See the debounce block next to
# `snapshotAndSaveDraft` below.
const DraftDebounceS* = 0.75

proc draftSaveDue*(armed: bool; idleFor: float; text: string): bool =
  ## Decision core of the debounced draft save, kept pure so tests can pin
  ## the contract: armed by a key press that changed the buffer, typing
  ## quiet for at least DraftDebounceS, and the buffer ends at a sentence
  ## boundary (or is empty, which clears a stale sidecar rather than
  ## leaving one behind).
  armed and idleFor >= DraftDebounceS and
    (text.len == 0 or draftAtSentenceEnd(text))

var inputState*: InputState
var inputStateLock*: Lock
initLock(inputStateLock)
var inputTurnActive: Atomic[bool]
var inputEditorReady: Atomic[bool]
var inputIdleLinePending: Atomic[bool]
  ## Set by the persistent prompt's `onSubmit` after an idle Enter;
  ## cleared by `wizardReadLine` once the modal returns. The
  ## persistent prompt's `getCh` parks while this is true (and
  ## `inputModalActive == false`) so the controller has a chance
  ## to drain the event; the wizard's `getCh` deliberately ignores
  ## it. See the wizard protocol header above `wizardRequest`.
var inputEditorHandoff: Atomic[bool]
  ## True while an external editor runs (`runInHandoffTerminal`): it owns
  ## stdin and the screen, so the input thread parks in `getCh` - no poll,
  ## no repaint - and acks with `inputEditorParked` once its last
  ## in-flight keystroke is done, before the editor draws.
var inputEditorParked: Atomic[bool]
var replParkedAtInput*: Atomic[bool]
  ## True only while the main thread is parked in the input wait. The
  ## rebreak window's content source (`transcriptTailRows`) reads the live
  ## session messages from render threads, which is safe exactly then: no
  ## message appends are in flight. Flipped inside the terminal write lock
  ## (`markReplParked`) so a window paint either finished before a submit
  ## path's first append or starts after the flag says busy — the same
  ## lock serializes both.

var journalAnchorMessagesLen*: int = 0
  ## The messages-array length as of the last turn-loop boundary, the
  ## anchor runtime-internal journal records (`noteNonMessageTail`) use
  ## when they cannot see the messages themselves. Slightly stale anchors
  ## only misplace a notice within the window's tail, never lose it.

proc markReplParked*(parked: bool) =
  debugOut "markReplParked " & $parked
  termui.withTerminalWriteLock:
    replParkedAtInput.store(parked, moRelease)

proc turnActive*(): bool {.gcsafe.} =
  ## True while a turn holds the prompt. Command handlers ask this to
  ## tell a mid-turn run (their side effects must wait for the rest)
  ## from one at the idle prompt.
  inputTurnActive.load(moAcquire)

var inputModalActive*: Atomic[bool]
  ## Held for the lifetime of a modal wizard, including the gaps
  ## between `wizardReadLine` calls while the wizard's caller does
  ## post-processing (verify round-trip, status lines, ledger
  ## writes). The input thread's editor hooks consult this flag and
  ## skip their work while it is set, so the wizard owns the
  ## terminal without racing the hook bodies. A torn read of a
  ## closure field (one word zero, the other the prior value) is a
  ## SIGSEGV when the input thread calls the torn closure, so all
  ## hook bodies must check this flag instead of relying on the
  ## modal to nil the field.
  ##
  ## Successful submits keep the flag held: the wizard's caller may
  ## still be writing to stdout (the verifier line and
  ## `added <name>` status both land after the last prompt submits).
  ## The controller calls `wizardFinish` once the entire sequence,
  ## including caller post-writes, has flushed. Cancel and EOF
  ## release it inline because there is nothing left to race and the
  ## cancel handler's in-place `fullRedraw` already anchors the
  ## prompt.

# --- Modal wizard RPC. The controller (main thread) blocks in
#     `wizardReadLine` while the input thread runs a one-shot
#     `readLineWith` for the wizard prompt. The input thread is the
#     only owner of stdin and the termios raw mode, so routing the
#     wizard through it eliminates the dual-`posix.read` race that
#     caused flaky cancel + SIGSEGV on `:provider edit`/`:provider add`.
#
#     ## Protocol (one round-trip)
#
#     1. Main thread (caller of `wizardReadLine`): fills
#        `wizardRequest` under `wizardRequestLock`, then sets
#        `wizardRequestPosted = true`. The lock is for the request
#        struct only — the posted/response flags are atomic and
#        lock-free.
#     2. Input thread (running `inputThreadProc`): the persistent
#        `readLineWith`'s `getCh` sees `wizardRequestPosted == true`
#        and returns the `wizardSentinel` (-2). `readLineWith`
#        raises `WizardSwitched`; the outer loop's `except
#        minline.WizardSwitched` branch clears the editor and
#        `continue`s to the top.
#     3. Input thread (top of outer loop): sees
#        `wizardRequestPosted == true`, clears the flag, sets
#        `inputModalActive = true` (gates the hook bodies so the
#        wizard owns the terminal), reads the request, sets
#        `deferSubmit = false` + `submitIcon = ""` (the wizard's
#        values; the persistent prompt is parked, so no save
#        needed), and runs a one-shot `minline.readLineWith` with
#        the same `getCh` / `writeProc` / `hasPendingInput`
#        closures the persistent prompt uses.
#     4. The wizard's `readLineWith` returns (Enter → submit,
#        Ctrl-C / ESC → `InputCancelled`, Ctrl-D on empty →
#        `EOFError`). The input thread's `except` branches build a
#        `WizardReadResponse`, `finally` restores
#        `deferSubmit`/`submitIcon`, the unified publish path
#        stores the response and sets `wizardResponsePosted = true`.
#        On cancel / EOF the flag also clears `inputModalActive`
#        immediately; on a successful submit the flag stays held
#        until the controller calls `wizardFinish`, so the input
#        thread does not race the wizard caller's post-processing
#        (verify round-trip, status lines, ledger writes) by
#        repainting the persistent prompt on the row the wizard
#        just left. The input thread `continue`s back to the outer
#        loop, where it parks in `inputModalActive` (or exits to
#        the persistent `readLineWith` when the controller finally
#        releases the flag).
#     5. Main thread: wakes up, reads the response under the lock,
#        resets the editor fields, clears `inputIdleLinePending`,
#        and either returns the line or raises `InputCancelled` /
#        `EOFError`. The successful-submit path leaves
#        `inputModalActive` held; the controller must call
#        `wizardFinish` after the wizard's caller has fully
#        processed the response and flushed its terminal output, so
#        the input thread can repaint the persistent prompt on a
#        fresh row.
#
#     ## Why not a condvar
#
#     We match the existing `releaseIdleSubmittedInput` /
#     `consumeQueuedInput` idiom: an atomic flag + 5ms `sleep`
#     poll. The wizard prompts are interactive (user typing speed)
#     so 5ms latency is invisible. A condvar would shave the
#     wakeup latency but would not simplify the code (we'd still
#     need the lock for the request/response structs, and the
#     persistent prompt's `getCh` already needs the
#     `wizardRequestPosted` flag for its own yield check).
#
#     ## Call sites covered
#
#     All production modal prompts go through `wizardReadLine` via
#     `ui.readRequired` / `ui.readOptional`. The standalone
#     `minline.readLine` is test-only (sets its own termios raw
#     mode, no input thread). `api.conn.readLine` is the HTTP read,
#     not a UI prompt. No production code uses `editor.readLine`
#     directly. Audited 2026-01; no exceptions found.
var wizardRequest: WizardReadRequest
var wizardResponse: WizardReadResponse
var wizardRequestPosted: Atomic[bool]
  ## Set by `wizardReadLine` (main thread) when a wizard prompt is
  ## pending. The input thread's `getCh` returns the wizard sentinel
  ## when this is true, so the persistent `readLineWith` yields. The
  ## input thread clears this when it picks the request up at the
  ## top of its outer loop.
var wizardResponsePosted: Atomic[bool]
  ## Set by the input thread when it has published a response; cleared
  ## by `wizardReadLine` after it consumes the response. The
  ## handshake is: main thread sets request, input thread clears
  ## request + sets response, main thread clears response.
var wizardRequestLock: Lock
initLock(wizardRequestLock)

var inputThread: Thread[void]
var inputThreadRunning* = false

# --- Sandbox ask gate.
#
# When a sandboxed bash command is denied on an `ask` rule, the
# controller (main thread) arms this gate and paints the question into
# the tool viewport (runBashWithViewport). Typing is never diverted:
# the editor stays live, and an answer arrives as a submitted command
# (`:a` / `:f` / `:d`, the card's typed spellings, or any other sandbox
# rule command) or as the card's own answer keys (Ctrl-G allow the path,
# Ctrl-O allow its directory, Esc deny), which post the decision here
# directly - no command is typed or echoed, and the editor's draft is
# left exactly as it was. The command hook parses a submitted line once
# (sandboxcmd) while the gate is armed and posts the parsed operation;
# the WAITING OWNER applies it - the input thread never writes policy -
# so the card, the rule write, the receipt and the retry all come from
# one place. Silence until the timeout (default 60s, override with the
# [settings] ask_timeout_ms config key) counts as deny, with the
# deadline ticking down on the card the whole while. A press is not
# silence: every byte the terminal emits (`askByteTick`) restarts the
# full countdown, so a movement key, an unrelated chord or plain typing
# keeps the card open exactly like an answer the editor could use.
#
# Every arm carries a generation. A press or a typed line stamps its
# submission with the generation it saw, and the wait accepts only a
# submission stamped with its own: an expired countdown or a card
# replaced under the user's fingers can never turn a stale decision into
# a grant on the next request. Nothing is armed by a card that is gone.
type
  AskSubmitKind* = enum
    askNone     ## nothing posted
    askAnswer   ## a bare decision (the card's keys, `:a` / `:f` / `:d`)
    askRule     ## a policy operation to apply while the question stands
    askCancel   ## a generation-stamped cancel (a remote `cancel` answer)
  AskSubmit* = object
    kind*: AskSubmitKind
    gen*: int
    answer*: SandboxAnswer
    cmd*: SandboxCmd
    via*: string
    ## One submission, carrying the parsed operation rather than a
    ## decision char: `:sandbox readonly P` typed at the card is the same
    ## operation an idle prompt would run, and the waiting owner applies
    ## it under the policy rules it is responsible for. `via` names where
    ## the submission came from (`"remote"`, else terminal) so the
    ## published resolution reports the side the question was answered on.

  AskDescriptor* = object
    ## What an armed card asks about: the operation, the exact target asked
    ## about and the grant scopes a decision may write, so a remote
    ## frontend can describe and validate the ask without parsing the
    ## rendered card. `scope` is what `allow` grants, `wideScope` what
    ## `allow-dir` grants (offered only when `wideOffered`).
    prompt*: string
    operation*: string
    target*: string
    scope*: string
    wideScope*: string
    wideOffered*: bool
    readOnly*: bool
    expiresMs*: int

  AskResolution* = object
    ## What the armed card resolved to, reported once by the waiting owner
    ## after the gate accepts at most one submission.
    gen*: int
    outcome*: string   ## `answered` | `cancelled` | `expired`
    answer*: string    ## canonical token when answered: `allow` | `allow-dir` |
                       ## `deny` | `cancel` | `policy`
    by*: string        ## `terminal` | `remote`

var
  askGatePending: Atomic[bool]
  askGateArmGen: Atomic[int]
  askGateCancelled: Atomic[bool]
  askSubmitLock: Lock
  askSubmitSlot: AskSubmit
  askByteTick: Atomic[int]
    ## Bumped once per terminal byte the input thread takes off stdin.
    ## The armed ask gate watches it: a key the editor ignores still
    ## proves the user is there, so any press restarts the countdown.
  askGateDeadline: Atomic[int64]
    ## Unix milliseconds the armed card's countdown runs out at (0 when no
    ## card waits). Any terminal byte pushes it forward, so a remote
    ## frontend can report the ask's real remaining lifetime.
initLock(askSubmitLock)

const DefaultAskTimeoutMs = 60_000

proc askTimeoutMs*(): int =
  ## The ask-gate wait cap, overridable with `[settings] ask_timeout_ms`
  ## (and for tests and trials).
  let v = runtime.num("ask_timeout_ms", 0)
  if v > 0: v else: DefaultAskTimeoutMs

proc noteAskByte*() {.gcsafe.} =
  ## Input thread: one terminal byte arrived. Called for every byte off
  ## stdin - printable, control chord or escape-sequence part - because
  ## the ask gate's rule is "any sign of a user", not "any key the
  ## editor bound". A relaxed increment: the gate re-reads it every
  ## 20ms poll and only compares it for change.
  {.cast(gcsafe).}:
    discard askByteTick.fetchAdd(1, moRelaxed)

proc askGateAvailable*(): bool =
  ## Whether an ask can be answered in this session: the input thread
  ## must be the active stdin reader on a real tty (a console handle on
  ## Windows, which is what ConPTY, Windows Terminal and legacy conhost
  ## all present; mintty pipes report not-a-tty and never ask, like any
  ## other headless session). Headless sessions (no input thread, piped
  ## stdin) never ask; the denial stands as-is.
  when defined(posix):
    inputThreadRunning and isatty(STDIN_FILENO) == 1
  elif defined(windows):
    inputThreadRunning and c_isatty(0.cint) != 0
  else:
    false

var
  mirrorContentDelta*: proc(chunk: string) {.closure, gcsafe.}
  mirrorReasoningDelta*: proc(text: string) {.closure, gcsafe.}
  mirrorRetryNotice*: proc(msg: string) {.closure, gcsafe.}
  mirrorFinalUsage*: proc(usage: Usage; window, elapsed: int) {.closure, gcsafe.}
  mirrorAskArmed*: proc(gen: int; desc: AskDescriptor) {.closure, gcsafe.}
  mirrorAskResolved*: proc(res: AskResolution) {.closure, gcsafe.}

proc armAskGate*(desc = AskDescriptor()): bool =
  ## Arm the ask gate: an answer now arrives as a submission from the
  ## command hook or an answer key, and none of it reaches the editor
  ## draft. Split from the blocking wait so a caller can arm BEFORE
  ## rendering its question: under the paced tty harness the card lines
  ## become visible several ack rounds before the blocking wait starts,
  ## and a `:a` typed the moment the question shows must post to THIS
  ## ask, never queue behind the turn. False when the gate is unavailable
  ## (headless); the caller still renders its question and treats the
  ## wait as a timeout, like the unavailable path always did.
  if not askGateAvailable(): return false
  # A leftover from a card that is gone: cleared before the new arm, so a
  # submission can never outlive the question it was meant for.
  {.cast(gcsafe).}:
    acquire(askSubmitLock)
    askSubmitSlot = AskSubmit(kind: askNone)
    release(askSubmitLock)
  askGateCancelled.store(false, moRelease)
  askGateDeadline.store(
    if desc.expiresMs > 0: int64((epochTime() + desc.expiresMs.float / 1000.0) * 1000.0)
    else: 0'i64, moRelease)
  let g = askGateArmGen.fetchAdd(1, moRelease) + 1
  askGatePending.store(true, moRelease)
  if mirrorAskArmed != nil:
    mirrorAskArmed(g, desc)
  true

func acceptsAnswer*(answered: bool; answerGen, waitGen: int;
                    cancelled: bool): bool =
  ## Whether a posted decision belongs to the wait that is still open.
  ## The generation is what keeps one press to one prompt: a decision
  ## stamped with another card's generation is a press that landed on a
  ## card already gone, and honouring it would grant a request the press
  ## was never about.
  answered and answerGen == waitGen and not cancelled

proc postAskSubmit*(sub: AskSubmit) =
  ## Input-thread side: hand one parsed operation to the waiting owner.
  ## The slot is a lock-protected single entry: an answer for a card the
  ## user already answered, or for a card that expired, is dropped
  ## rather than left to satisfy the next question (the generation on
  ## the submission is checked by the wait that consumes it). The first
  ## submission posted to an armed card wins: a second answer for the same
  ## card (a duplicate, or the terminal and a remote frontend racing) is
  ## dropped here instead of overwriting the decision already waiting, so
  ## exactly one answer is ever applied.
  if sub.kind == askNone: return
  {.cast(gcsafe).}:
    acquire(askSubmitLock)
    if askSubmitSlot.kind == askNone:
      askSubmitSlot = sub
    release(askSubmitLock)

proc postAskAnswer*(answer: SandboxAnswer; gen = -1; via = "") =
  ## Input-thread side: deliver a key decision to the waiting controller.
  ## The generation is stamped BEFORE the armed check by the caller, so a
  ## press meant for a card that is gone can never answer the next one.
  postAskSubmit(AskSubmit(kind: askAnswer, answer: answer,
    gen: if gen >= 0: gen else: askGateArmGen.load(moAcquire), via: via))

proc postAskRule*(cmd: SandboxCmd; gen = -1) =
  ## Input-thread side: deliver a policy operation typed at the card. The
  ## waiting owner applies it (never the input callback): only it knows
  ## which ask the answer belongs to and how the turn continues.
  postAskSubmit(AskSubmit(kind: askRule, cmd: cmd,
    gen: if gen >= 0: gen else: askGateArmGen.load(moAcquire)))

proc takeAskSubmit*(): AskSubmit =
  ## Consume the posted submission, if any. Atomic at the protocol level:
  ## one consumer (the waiting owner) clears the slot before copying, so
  ## a late duplicate can never be applied twice.
  result = AskSubmit(kind: askNone)
  {.cast(gcsafe).}:
    acquire(askSubmitLock)
    if askSubmitSlot.kind != askNone:
      result = askSubmitSlot
      askSubmitSlot = AskSubmit(kind: askNone)
    release(askSubmitLock)

type
  AskWaitOutcome* = enum
    awTimeout    ## the countdown ran out (or never started, headless):
                 ## the caller denies
    awCancelled  ## Ctrl-C: the caller changes no rule and returns
    awHandled    ## the submission handler decided the question

proc waitAsk*(timeoutMs = -1;
              onSecond: proc(remainS: int) = nil;
              onSubmission: proc(sub: AskSubmit): bool = nil): AskWaitOutcome =
  ## Block for the answer of an armed gate, delivering every submission to
  ## `onSubmission` as it arrives. The handler returns true to keep the
  ## question open (a failed or no-op policy edit) - in which case the
  ## countdown resumes with exactly the time that was left when the
  ## submission landed, so an operation that took a while (an external
  ## editor) costs the user none of their deadline - and false when the
  ## question is decided or ended. `onSecond` fires whenever the whole
  ## seconds left on the deadline change (starting with the full budget),
  ## so the card can repaint its countdown. Any terminal byte - a
  ## movement key, an unrelated chord, plain typing - buys the full
  ## budget back (`noteAskByte`), so the card only expires on real
  ## silence. An interrupt ends the wait at once: the input thread
  ## raises it from Ctrl-C, and a gate that kept sleeping left
  ## "interrupted by user" unpainted until the countdown expired.
  let cap = if timeoutMs > 0: timeoutMs else: askTimeoutMs()
  let myGen = if askGatePending.load(moAcquire): askGateArmGen.load(moAcquire)
              else: 0
  var deadline = epochTime() + cap.float / 1000.0
  var shownS = -1
  var outcome = awTimeout
  var seenTick = askByteTick.load(moAcquire)
  askGateDeadline.store(int64(deadline * 1000.0), moRelease)
  var answerToken = ""
  var answerBy = ""
  while true:
    let now = epochTime()
    let tick = askByteTick.load(moAcquire)
    if tick != seenTick:
      # A press restarts the whole countdown and the card repaints it
      # from the top. Checked ahead of the deadline so a key landing on
      # the last millisecond still counts.
      seenTick = tick
      deadline = now + cap.float / 1000.0
      askGateDeadline.store(int64(deadline * 1000.0), moRelease)
      shownS = -1
    var sub = takeAskSubmit()
    if sub.kind != askNone:
      if sub.gen == myGen:
        if sub.kind == askCancel:
          # A cancel names the card it was meant for, so it can never end
          # the wait for a question that came after it.
          outcome = awCancelled
          answerToken = "cancel"
          answerBy = sub.via
          break
        let leftMs = max(0, int((deadline - now) * 1000.0))
        let keep = if onSubmission != nil: onSubmission(sub) else: false
        if not keep:
          outcome = awHandled
          answerToken =
            case sub.kind
            of askAnswer:
              case sub.answer
              of saAllow: "allow"
              of saAllowDir: "allow-dir"
              of saDeny: "deny"
            of askRule: "policy"
            else: ""
          answerBy = sub.via
          break
        # Paused while the handler worked: the user loses none of the
        # deadline to an operation they asked for mid-question.
        deadline = epochTime() + leftMs.float / 1000.0
        shownS = -1
    elif askGateCancelled.load(moAcquire) or isInterrupted():
      outcome = awCancelled
      break
    elif not inputThreadRunning:
      break
    elif now >= deadline:
      break
    let remainS = max(0, int((deadline - now) * 1000.0 + 999.0) div 1000)
    if remainS != shownS:
      shownS = remainS
      if onSecond != nil: onSecond(remainS)
    sleep(20)
  askGatePending.store(false, moRelease)
  askGateDeadline.store(0'i64, moRelease)
  # An explicit decision wins over a stale interrupt flag; a cancel with
  # no decision reports itself so the caller changes no sandbox rule.
  if outcome == awTimeout and askGateCancelled.load(moAcquire):
    outcome = awCancelled
  if mirrorAskResolved != nil and myGen > 0:
    var res = AskResolution(gen: myGen,
      by: (if answerBy.len > 0: answerBy else: "terminal"))
    case outcome
    of awHandled: res.outcome = "answered"
    of awCancelled: res.outcome = "cancelled"
    of awTimeout: res.outcome = "expired"
    res.answer = answerToken
    mirrorAskResolved(res)
  outcome

proc waitAskKey*(timeoutMs = -1; onSecond: proc(remainS: int) = nil): char =
  ## The plain answer API: block for the answer of an armed gate and
  ## return 'a' (allow), 'A' (allow the directory) or 'd' (deny); 'c'
  ## when the user cancelled the turn or the ask; '\0' when the wait
  ## timed out - which also denies at the call site. A policy operation
  ## posted at the card has no char to report here; the caller that
  ## offers those uses `waitAsk` instead.
  var chosen = '\0'
  let outcome = waitAsk(timeoutMs, onSecond,
    proc(sub: AskSubmit): bool =
      if sub.kind != askAnswer: return false
      chosen =
        case sub.answer
        of saAllow: 'a'
        of saAllowDir: 'A'
        of saDeny: 'd'
      false)
  if outcome == awCancelled: return 'c'
  chosen

proc requestAskKey*(timeoutMs = -1; onSecond: proc(remainS: int) = nil): char =
  ## Arm the ask gate and block for its answer. Returns 'a' or 'd';
  ## '\0' when the gate is unavailable (headless) or the wait timed out.
  if not armAskGate(): return '\0'
  waitAskKey(timeoutMs, onSecond)

proc isAskAnswerLine*(text: string): bool =
  ## Whether the buffer text is itself a bare ask-gate answer (`:a`,
  ## `:f`, `:d`, their long spellings, the `:sandbox allow|deny`
  ## forms). Such a line was just sent as the decision, so it must
  ## never come back as a prefill or land in the draft sidecar - a
  ## stashed copy would preload it into the next prompt in this session
  ## and into a new session's startup. One parser decides what an answer
  ## is (`sandboxcmd`), so a newly accepted alias cannot answer the card
  ## yet ride the draft.
  isAskAnswer(text)

proc askGateArmed*(): bool =
  ## Whether an ask is waiting for an answer right now. The command
  ## hook consults this to hand a typed answer or policy operation to the
  ## waiting owner (posting the parsed operation) instead of queueing it
  ## behind the blocked turn. The answer keys gate on it too, one card
  ## generation at a time.
  askGatePending.load(moAcquire)

func askKeyActs*(armed: bool): bool =
  ## HARD RULE (3CODE.md): the sandbox ask answer keys (Ctrl-G, Ctrl-O
  ## and their digit/chord aliases) act only while an ask is ongoing.
  ## With no ask waiting the press is a no-op: it must never submit the
  ## same-named system command (`:allow`/`:allow-dir`/`:deny`) into the
  ## prompt, queue or command hook. Pure so the rule is testable
  ## without a live gate.
  armed

func askKeyStandsDown*(primary, countdownShown: bool): bool =
  ## Whether an ask answer key must stand down. A retry countdown and a
  ## permission card can be on screen at once, and Ctrl-G is both the
  ## ask's "allow" and the countdown's "retry now": the allow key
  ## yields to the retry rather than letting one press silently become a
  ## grant the user did not mean, and the written commands (`:a`/`:f`/`:d`)
  ## answer the card. Pure so the rule is testable without a live gate.
  primary and countdownShown

proc askGateGeneration*(): int =
  ## The generation stamped on the ask that owns the keyboard right now.
  ## A key press reads it before checking that a card is displayed and
  ## hands it back with its answer, so a decision taken for one card can
  ## never satisfy another.
  askGateArmGen.load(moAcquire)

proc askGateDeadlineMs*(): int64 =
  ## Unix milliseconds the armed card's countdown runs out at (0 when the
  ## wait ended or no card was armed). The waiting owner keeps it current as
  ## terminal bytes extend the countdown.
  askGateDeadline.load(moAcquire)

proc postAskCancel*(gen = -1; via = "") =
  ## Input-thread side: Ctrl-C while the card waits. Wake the gate
  ## without an answer so it changes no rule and the turn can paint its
  ## interrupt at once instead of waiting out the countdown. A cancel that
  ## names its card (`gen`) travels as a generation-checked submission, so
  ## a cancel meant for a card that is gone can never end the next one.
  if gen >= 0:
    postAskSubmit(AskSubmit(kind: askCancel, gen: gen, via: via))
  else:
    askGateCancelled.store(true, moRelease)

func structuralTailByte(b: int): bool =
  ## Structural tail bytes of CSI / OSC replies that can land before the
  ## first prompt: `ESC [ A` (arrow), `ESC [ 6 n` (DSR), `ESC ] 11 ;
  ## rgb:..BEL` (a late OSC 11 background reply). The OSC charset adds
  ## `]`, the `rgb:` label, the `/` separators, hex letters, and the BEL
  ## terminator. Both startup drains consume whole sequences (after
  ## dropping the ESC) so they never surface as ghost characters in the
  ## fresh prompt.
  b in {'['.ord, 'O'.ord, ']'.ord} or b in {'0'.ord..'9'.ord} or
    b in {'a'.ord..'f'.ord, 'A'.ord..'F'.ord} or
    b in {';'.ord, '?'.ord, '~'.ord, ':'.ord, '/'.ord, 7.ord} or
    b in {'H'.ord, 'R'.ord, 'c'.ord, 'Z'.ord, 'r'.ord, 'g'.ord, 'b'.ord}

# The input thread owns the only code path that puts stdin into raw mode
# for sustained periods (the cancel watcher is transient). Its saved
# termios snapshot is kept here as module-level state so cleanup can
# restore stdin from any thread on exit, regardless of whether the input
# thread has unwound. `inputOrigTermiosValid` gates the restore.
when defined(posix):
  var inputOrigTermios: Termios
  var inputOrigTermiosValid = false
when defined(windows):
  var inputOrigConsoleMode: int32 = 0
  var inputOrigConsoleModeValid = false

proc restoreInputTermios*() {.noconv.} =
  ## Restore stdin's termios to the snapshot the input thread captured
  ## before putting it in raw mode. Safe to call from any thread and
  ## idempotent; a no-op when no snapshot exists.
  when defined(posix):
    if inputOrigTermiosValid:
      discard tcSetAttr(STDIN_FILENO.cint, TCSADRAIN, addr inputOrigTermios)
      inputOrigTermiosValid = false
  when defined(windows):
    if inputOrigConsoleModeValid:
      let h = getStdHandle(STD_INPUT_HANDLE)
      discard setConsoleMode(h, inputOrigConsoleMode)
      inputOrigConsoleModeValid = false
var inputEditor*: ptr minline.LineEditor
var inputProfile*: ptr Profile
var inputSession*: ptr Session
var inputMessages*: ptr JsonNode
var activeCommandHook*: proc(cmd: string) {.gcsafe.}

# Shared mutable animation state. All footers are built from the unified
# `frameModelShared` (under `frameModelLock`); the legacy per-field spin
# vars are gone. `testSpinnerRequested`/`testSpinnerPainted` are the tty
# test harness's deterministic-frame handshake: the GUI thread blocks until
# a request arrives, paints one frame, then stores the ack.
var
  testSpinnerRequested: Atomic[int]
  testSpinnerPainted: Atomic[int]
  viewportPaintRequested: Atomic[int]
  viewportPainted: Atomic[int]
  testTickerControlStarted: Atomic[bool]
  testTickerControlThread: Thread[void]

var
  frameModelLock: Lock
  frameModelShared: FrameModel
  liveExpanded: Atomic[bool]
  ## Ctrl+8 (`expand-shell`) expansion of the running live shell
  ## viewport. Dies with the call: `clearAnimViewport` clears it at the
  ## fold.
frameModelLock.initLock()

proc setFrameModel*(m: FrameModel) {.gcsafe.} =
  {.cast(gcsafe).}:
    acquire frameModelLock
    frameModelShared = m
    release frameModelLock

func freshString(s: string): string =
  ## Payload-fresh copy: the result owns a newly allocated payload, so its
  ## refcount cell is only ever inc/dec'd by the copying thread. A plain
  ## assignment aliases the source's cell, and destroying that copy outside
  ## the lock races the controller's next write to it (ORC's cell RMW is not
  ## thread-safe; Termux hardened_malloc aborts on the corruption).
  if s.len == 0:
    return ""
  result = newString(s.len)
  copyMem(addr result[0], unsafeAddr s[0], s.len)

func freshFrame(f: FooterFrame): FooterFrame =
  ## Same payload-fresh discipline for a built frame (see `freshString`).
  result.kind = f.kind
  result.elapsed = f.elapsed
  result.clearRows = f.clearRows
  result.ticker = freshString(f.ticker)
  result.label = freshString(f.label)
  result.spinner = freshString(f.spinner)
  result.retryWait.active = f.retryWait.active
  result.retryWait.remainingS = f.retryWait.remainingS
  result.retryWait.label = freshString(f.retryWait.label)

proc getFrameModel*(): FrameModel {.gcsafe.} =
  ## Payload-fresh copy of the shared model, built under `frameModelLock`.
  ## Reader threads (the GUI tick, the input thread's editor redraw) can
  ## hold it, derive frames from it, and destroy it freely: no refcount cell
  ## shared with the controller is ever touched outside the lock, and the
  ## lock is never held across a terminal render (the gui-join deadlock,
  ## test_gui_join_freeze).
  {.cast(gcsafe).}:
    acquire frameModelLock
    try:
      result.mode = frameModelShared.mode
      result.elapsed = frameModelShared.elapsed
      result.clearRows = frameModelShared.clearRows
      result.spinner = freshString(frameModelShared.spinner)
      result.label = freshString(frameModelShared.label)
      result.ticker = freshString(frameModelShared.ticker)
      result.retryWait.active = frameModelShared.retryWait.active
      result.retryWait.remainingS = frameModelShared.retryWait.remainingS
      result.retryWait.label = freshString(frameModelShared.retryWait.label)
      result.viewport.active = frameModelShared.viewport.active
      result.viewport.exitCode = frameModelShared.viewport.exitCode
      result.viewport.idx = frameModelShared.viewport.idx
      result.viewport.maxLines = frameModelShared.viewport.maxLines
      result.viewport.banner = freshString(frameModelShared.viewport.banner)
      result.viewport.lines =
        newSeq[string](frameModelShared.viewport.lines.len)
      for i in 0 ..< frameModelShared.viewport.lines.len:
        result.viewport.lines[i] =
          freshString(frameModelShared.viewport.lines[i])
      result.viewport.committed = frameModelShared.viewport.committed
      result.viewport.icon = freshString(frameModelShared.viewport.icon)
      result.viewport.alert = frameModelShared.viewport.alert
    finally:
      release frameModelLock

func liveSpinnerGlyph*(m: FrameModel; rotating: string): string =
  ## The bar's activity glyph. Braille rotation means an in-flight API
  ## request; a retry backoff is a wait between requests, so it shows the
  ## hourglass while the notice row counts down. Every spinner-frame
  ## builder (gui tick, input-thread editor redraw) derives the glyph
  ## through this so a keystroke mid-backoff cannot flash braille.
  if m.retryWait.active: "⧗"
  elif rotating.len > 0: rotating
  else: "○"

proc setAnimMode*(mode: AnimationMode) {.gcsafe.} =
  {.cast(gcsafe).}:
    acquire frameModelLock
    frameModelShared.mode = mode
    release frameModelLock

proc setAnimLabel*(label: string) {.gcsafe.} =
  {.cast(gcsafe).}:
    acquire frameModelLock
    frameModelShared.label = label
    release frameModelLock

proc setAnimTicker*(ticker: string) {.gcsafe.} =
  {.cast(gcsafe).}:
    acquire frameModelLock
    frameModelShared.ticker = ticker
    release frameModelLock

proc setAnimSpinner*(spinner: string; elapsed: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    acquire frameModelLock
    frameModelShared.spinner = spinner
    frameModelShared.elapsed = elapsed
    release frameModelLock

proc setAnimRetryWait*(label: string; remainingS: int) {.gcsafe.} =
  ## Enter/update the retry-backoff countdown shown on the notice row
  ## above the bar (the bar itself keeps token info and the turn timer).
  {.cast(gcsafe).}:
    acquire frameModelLock
    frameModelShared.retryWait = RetryWaitState(active: true,
      label: label, remainingS: max(0, remainingS))
    release frameModelLock

proc setAnimRetryRemaining*(remainingS: int) {.gcsafe.} =
  ## Tick the countdown down without touching the notice label.
  {.cast(gcsafe).}:
    acquire frameModelLock
    frameModelShared.retryWait.remainingS = max(0, remainingS)
    release frameModelLock

proc clearAnimRetryWait*() {.gcsafe.} =
  {.cast(gcsafe).}:
    acquire frameModelLock
    frameModelShared.retryWait = RetryWaitState()
    release frameModelLock

proc retryCountdownShown*(): bool {.gcsafe.} =
  ## Whether the retry-backoff countdown is on the notice row right now.
  ## The retry key acts only while it shows: an expired countdown must
  ## not cut a later backoff short.
  {.cast(gcsafe).}:
    acquire frameModelLock
    result = frameModelShared.retryWait.active
    release frameModelLock

proc setAnimViewport*(banner: string; lines: openArray[string];
                      exitCode = -1; idx = 0;
                      maxLines = StreamMaxLines) {.gcsafe.} =
  ## Push a snapshot of the bash tool viewport's raw inputs into the shared
  ## model. During `amBarTick` the GUI thread owns the viewport+footer
  ## composite: it re-derives the wrapped rows from this snapshot at the
  ## live terminal width each tick (so a resize re-wraps instead of
  ## replaying stale pre-wrap rows), applies the rotating command symbol,
  ## and paints the whole composite via `renderToolViewport`. The
  ## controller calls this instead of rendering the viewport directly,
  ## removing the two-writer race on `engine.toolViewportRows`.
  {.cast(gcsafe).}:
    acquire frameModelLock
    frameModelShared.viewport = ViewportSnapshot(
      active: true, banner: banner, lines: @lines,
      exitCode: exitCode, idx: idx, maxLines: maxLines)
    release frameModelLock

proc clearAnimViewport*() {.gcsafe.} =
  ## Mark the viewport snapshot inactive (no live bash tool viewport).
  ## A pending expansion dies with the call: the next one starts capped.
  liveExpanded.store(false, moRelease)
  {.cast(gcsafe).}:
    acquire frameModelLock
    frameModelShared.viewport = ViewportSnapshot(active: false)
    release frameModelLock

proc pushAnimViewport*(banner: string; lines: openArray[string];
                       exitCode: int; idx, maxLines: int;
                       flowedDelta = 0; icon = ""; alert = false) {.gcsafe.} =
  ## `setAnimViewport` with live-follow bookkeeping: `committed` counts
  ## buffer lines already flowed to scrollback, so a later flush (or
  ## re-follow) never re-commits them. The turn thread passes
  ## `flowedDelta` for each line it committed; a new call (idx change)
  ## resets the count. `icon` overrides the command-row symbol for this
  ## snapshot (the ask card's sandbox symbol); empty keeps the rotating
  ## $ ticker. `alert` marks the sandbox ask card: the engine paints
  ## the banner and the key-combo lines bright white while it is up. All committed-mutations happen under this
  ## lock, serialized with `startFollowRunning`'s flush grab.
  {.cast(gcsafe).}:
    acquire frameModelLock
    var committed = frameModelShared.viewport.committed + flowedDelta
    if frameModelShared.viewport.idx != idx:
      committed = min(flowedDelta, lines.len)
    else:
      committed = min(committed, lines.len)
    frameModelShared.viewport = ViewportSnapshot(
      active: true, banner: freshString(banner), lines: @lines,
      exitCode: exitCode, idx: idx, maxLines: maxLines,
      committed: committed, icon: icon, alert: alert)
    release frameModelLock

proc currentFrameFromModel*(): FooterFrame {.gcsafe.} =
  ## Build the live `FooterFrame` from the unified `frameModelShared`.
  ## The animation threads and the input thread's editor redraw both use
  ## this so they can never observe a torn spinner-vs-barTick state.
  let m = getFrameModel()
  {.cast(gcsafe).}:
    case m.mode
    of amSpinner:
      # `m` is payload-fresh (getFrameModel), so the frame built from it
      # may share `m`'s cells: both are owned by the calling thread.
      result = spinnerFooterFrame(
        liveSpinnerGlyph(m, m.spinner),
        m.label, m.ticker, lastPaintedElapsedS.load(moAcquire).int,
        m.retryWait)
    of amBarTick:
      result = tokenBarFrame(
        barTickLabel(m.label, lastPaintedElapsedS.load(moAcquire).int),
        m.ticker)
    of amIdle:
      # `fatPromptState` is controller-written (`emitFatPromptEvent` applies
      # under `frameModelLock`), so serialize against that and hand back a
      # payload-fresh frame: this arm runs on the input thread's editor
      # redraw path, where destroying shared cells would race the apply.
      acquire frameModelLock
      try:
        block:
          let shared = footerFrame(fatPromptState)
          result = freshFrame(shared)
      finally:
        release frameModelLock

proc testFrameMode(): bool =
  ## Deterministic test mode gates the free-running gui thread behind a
  ## frame-request handshake so the tty harness captures stable frames.
  ## The `[test] gui_live = on` key opts back out: the frame event channel
  ## stays up (so the harness still synchronizes on commits) but the gui
  ## thread runs its real 80ms cadence. Race-hunting tests (submit/stream
  ## repaint interleaves) need the live thread; the handshake disables the
  ## very concurrency they exercise.
  runtime.get("frame_fd").len > 0 and not runtime.on("gui_live")

proc requestTestSpinnerFrame() =
  if not testFrameMode() or not guiRunning:
    return
  let requested = testSpinnerRequested.fetchAdd(1, moRelease) + 1
  while guiRunning and testSpinnerPainted.load(moAcquire) < requested:
    sleep 1

proc requestViewportPaint*() =
  ## In test mode, request one viewport composite paint from the GUI thread
  ## and block until it acknowledges. `runBashWithViewport.renderView` uses
  ## this to guarantee the pushed viewport rows are on screen before it
  ## emits a frame event, so the tty harness captures each streamed line as
  ## a discrete frame (no stale frame committed before the paint). A no-op
  ## outside test mode — the GUI thread's 80ms cadence paints the rows.
  if not testFrameMode() or not guiRunning:
    return
  let requested = viewportPaintRequested.fetchAdd(1, moRelease) + 1
  while guiRunning and viewportPainted.load(moAcquire) < requested:
    sleep 1

proc testTickerControlLoop() {.thread.} =
  when defined(posix):
    let fdText = runtime.get("ticker_fd")
    let ackText = runtime.get("ticker_ack_fd")
    if fdText.len == 0:
      return
    let fd = try: cint(parseInt(fdText)) except CatchableError: return
    let ackFd =
      if ackText.len > 0:
        try: cint(parseInt(ackText)) except CatchableError: cint(-1)
      else:
        cint(-1)
    while true:
      var ch: array[1, char]
      let n = posix.read(fd, addr ch[0], 1)
      if n <= 0:
        break
      if ch[0] == 't':
        requestTestSpinnerFrame()
      if ackFd >= 0:
        var ack = 'a'
        discard posix.write(ackFd, addr ack, 1)
  elif defined(windows):
    # Same command loop on named pipes; see turns.nim's frame hook. A
    # blocking readFile breaks out when the harness closes the command
    # pipe (ERROR_BROKEN_PIPE), like the POSIX EOF break.
    let hText = runtime.get("ticker_fd")
    let ackText = runtime.get("ticker_ack_fd")
    if hText.len == 0:
      return
    let h = openTestPipe(hText, childWrites = false)
    let ackH =
      if ackText.len > 0:
        try: openTestPipe(ackText, childWrites = true) except CatchableError: Handle(0)
      else:
        Handle(0)
    while true:
      var ch: array[1, char]
      var got: int32 = 0
      let ok = readFile(h, addr ch[0], 1, addr got, nil)
      if ok == 0 or got <= 0:
        break
      if ch[0] == 't':
        requestTestSpinnerFrame()
      if ackH.int != 0:
        var ack = 'a'
        var written: int32 = 0
        discard writeFile(ackH, addr ack, 1, addr written, nil)

proc ensureTestTickerControlStarted() =
  if not testFrameMode():
    return
  if testTickerControlStarted.exchange(true, moAcquire):
    return
  createThread(testTickerControlThread, testTickerControlLoop)

proc emitFatPromptEvent*(ev: FatPromptEvent) =
  ## Single state transition entry point for the volatile footer model.
  ## Terminal bytes are still rendered by the helpers below, but all
  ## production state changes flow through this event reducer. The apply
  ## holds `frameModelLock` because `currentFrameFromModel`'s amIdle arm
  ## reads this state cross-thread (input-thread editor redraws); an
  ## unlocked string swap here would race its copy's refcount cells.
  {.cast(gcsafe).}:
    acquire frameModelLock
    fatPromptState.apply ev
    release frameModelLock

type LiveMarkdownStream* = object
  ## Incremental renderer for assistant content during provider streaming.
  ## It buffers input until markdown line/block boundaries, renders through
  ## the same MarkdownState used by replay, and keeps the token footer sliding
  ## below whatever rendered bytes are emitted.
  baseLabel: string
  started: bool
  md: MarkdownState
  pendingLine: string
  utf8Pending: string
  streamT0: float
  liveBarAtCursor: bool
  liveBarBelow: bool
  liveLineEmitted: bool
  liveCol: int
  partialActive: bool
  partialStartCol: int
  ## Trailing-newline coalescing. A bare `\n` with an empty pending
  ## line marks a paragraph break; we defer committing it as a blank
  ## row until a non-empty line follows. Trailing breaks (stream ends
  ## before another line arrives) are dropped at `finishContent`, so the
  ## live stream never commits blank rows the receipt/separator would
  ## then have to delete. Interior breaks are flushed the moment real
  ## content resumes. This mirrors `splitLines` + `trimTranscriptTail`
  ## in the batch path.
  pendingBlank: bool
  ## True once this reply committed a content line. Continuation lines
  ## flush against the row above (no separator blank): the transcript
  ## item separator is the paragraph row, and a model line break is not
  ## a paragraph break. The batch/replay path renders the same reply
  ## that way; the live path must not diverge (double-spaced scroll).
  committedLine: bool

var apiLiveStream: LiveMarkdownStream

proc setSpinLabel(s: string) {.gcsafe.} =
  setAnimLabel(s)

proc setSpinTicker(s: string) {.gcsafe.} =
  setAnimTicker(s)
  {.cast(gcsafe).}:
    if s.len == 0:
      emitFatPromptEvent clearTickerEvent()
    else:
      emitFatPromptEvent setTickerEvent(s)

proc setSpinFrame(frame: string; elapsed: int) {.gcsafe.} =
  setAnimSpinner(frame, elapsed)

proc currentSpinnerFooterFrame(): FooterFrame {.gcsafe.} =
  let m = getFrameModel()
  spinnerFooterFrame(
    liveSpinnerGlyph(m, m.spinner),
    m.label, m.ticker, lastPaintedElapsedS.load(moAcquire).int,
    m.retryWait)

proc currentTermW(): int =
  ## Best-effort terminal column count for width-aware fat-prompt geometry.
  ## Returns 0 when there is no terminal to ask (test harnesses, redirected
  ## runs) so emitters fall back to their single-row default instead of
  ## guessing.
  try: termui.terminalWidth() except CatchableError: 0

proc liveEditorFooterAnchored*(): bool =
  ## True when we can pin the live turn editor to absolute terminal rows.
  ## This is the production/PTY path. Pipe-backed unit tests and redirected
  ## output keep the older relative cursor contract because there is no real
  ## terminal floor to anchor to.
  inputThreadRunning and inputEditor != nil and termui.terminalHeight() > 0 and
    termui.stdoutIsTty()

proc freshInputEvent(ev: InputEvent): InputEvent =
  ## Deep-copy every payload byte while the queue lock excludes destruction
  ## on the other thread. Plain ORC assignments would share refcount cells.
  result.kind = ev.kind
  result.text = freshString(ev.text)
  result.displayText = freshString(if ev.displayText.len > 0 or
    ev.attachments.len == 0: ev.displayText else: ev.text)
  result.echoRows = ev.echoRows
  result.echoed = ev.echoed
  for attachment in ev.attachments:
    result.attachments.add SubmittedAttachment(
      id: attachment.id,
      offset: attachment.offset,
      data: freshString(attachment.data),
      mimeType: freshString(attachment.mimeType),
      sourceName: freshString(attachment.sourceName))

proc pushInputEvent*(ev: InputEvent) =
  ## Called by the input thread to queue a completed line/command/interrupt.
  ## The queue gets a private deep copy; the caller retains its own payload.
  var owned = freshInputEvent(ev)
  acquire inputStateLock
  try:
    inputState.eventQueue.add move(owned)
  finally:
    release inputStateLock

proc queueEmptySubmit*() =
  ## `:retry`'s whole payload: the empty `ieLine` Enter on an empty buffer
  ## queues at the idle prompt. Whichever controller path drains it —
  ## `readInput` at idle, the post-turn drain mid-conversation — runs a
  ## turn that sends the current conversation state as a request, and
  ## every drain site already treats an empty `ieLine` exactly that way.
  ## Safe from any thread (the queue is lock-guarded); in embeddings
  ## with no controller draining the queue the event simply sits there,
  ## the old idle no-op.
  pushInputEvent(InputEvent(kind: ieLine, text: ""))
  emptySubmitQueued.store(true, moRelease)

proc takeQueuedEmptySubmit*(): bool =
  ## A bare `:retry`'s queued empty submit, taken by a controller that runs
  ## the turn itself instead of draining the input queue (the non-interactive
  ## embedding's `AgentSession.commandStatus`, which owns the history). True
  ## once per queued submit; the queued `ieLine` goes with it so the turn
  ## loop's queued-input check never sees a stray empty line.
  result = emptySubmitQueued.exchange(false, moAcquire)
  if not result: return
  acquire inputStateLock
  try:
    for i in 0 ..< inputState.eventQueue.len:
      if inputState.eventQueue[i].kind == ieLine and
          inputState.eventQueue[i].text.len == 0:
        inputState.eventQueue.delete(i)
        break
  finally:
    release inputStateLock

proc pollInputEvent*(): InputEvent =
  ## Called by the controller to drain the next queued event. Returns
  ## `ieNone` when the queue is empty. Does NOT unpark the input thread:
  ## the consuming controller path must clear the editor first, then call
  ## ``releaseIdleSubmittedInput`` (idle) or ``beginTurn`` (turn). Unparking
  ## here races the editor clear and lets the next keystrokes merge into
  ## stale editor text.
  acquire inputStateLock
  try:
    if inputState.eventQueue.len > 0:
      # The producer made a private queue copy. Move that sole ownership to
      # the controller instead of incrementing/destroying its ORC cells here.
      result = move(inputState.eventQueue[0])
      inputState.eventQueue.delete(0)
      if result.kind == ieLine and result.text.len == 0:
        emptySubmitQueued.store(false, moRelease)
    else:
      result = InputEvent(kind: ieNone)
  finally:
    release inputStateLock

proc hasQueuedAutosend*(): bool =
  ## True when the queue holds anything the drain will act on once the turn
  ## yields — a queued prompt (ieLine) or a command deferred to the next
  ## opportunity (an echoed ieCommand). The turn loop consults this to stop
  ## before a model-initiated follow-up call so queued items run first. An
  ## ieCommand that was never echoed already ran inline on the input thread
  ## (safe/unknown commands do, the moment they were typed), so it waits for
  ## nothing and must not stop the turn — the drain skips those same events.
  acquire inputStateLock
  try:
    for i in 0 ..< inputState.eventQueue.len:
      let ev = addr inputState.eventQueue[i]
      if ev[].kind == ieLine: return true
      if ev[].kind == ieCommand and ev[].echoed: return true
  finally:
    release inputStateLock

proc consumeQueuedInput*(line: var string;
                         attachments: var seq[SubmittedAttachment];
                         echoRows: var int; cmdWasQuit: var bool;
                         wasInterrupt: var bool;
                         displayText: var string): bool =
  ## Drain the next line, command, interrupt, or quit event from the queue.
  ## Returns true when a line or command was consumed. ``wasInterrupt`` is
  ## set when an idle Ctrl-C / ESC was handled entirely by the input thread
  ## (the editor already repainted the empty prompt in place), so the caller
  ## must skip the empty-line walk-back.
  let ev = pollInputEvent()
  case ev.kind
  of ieLine:
    line = ev.text
    displayText = ev.displayText
    attachments = ev.attachments
    echoRows = ev.echoRows
    return true
  of ieCommand:
    line = ev.text
    displayText = ev.displayText
    attachments = ev.attachments
    echoRows = ev.echoRows
    return true
  of ieQuit:
    cmdWasQuit = true
  of ieInterrupt:
    wasInterrupt = true
  of ieNone:
    discard

proc dropQueuedCommand*(text: string) =
  ## Remove the newest un-echoed queue entry for `text`. `onSubmit` pushes
  ## every mid-turn command as ieCommand before the command hook runs it;
  ## for commands the hook executes inline (safe-immediate), the queued
  ## copy is a duplicate: the post-turn drain would run it a second time,
  ## and its mere presence makes `hasQueuedAutosend` end the turn early
  ## (before the model's follow-up call). Called on the input thread,
  ## right after the hook handled the command.
  acquire inputStateLock
  try:
    for i in countdown(inputState.eventQueue.high, 0):
      let ev = addr inputState.eventQueue[i]
      if ev[].kind == ieCommand and not ev[].echoed and ev[].text == text:
        inputState.eventQueue.delete(i)
        return
  finally:
    release inputStateLock

proc setActiveCommandHook*(hook: proc(cmd: string) {.gcsafe.}) =
  activeCommandHook = hook

proc releaseIdleSubmittedInput*() =
  ## Clear the persistent-prompt idle-submit flag. Called by
  ## `wizardReadLine` after a modal returns; the protocol comment
  ## above `wizardRequest` explains why the input thread is the
  ## single owner of this flag's lifecycle.
  inputIdleLinePending.store(false, moRelease)

proc lockedIdleFooterFrame(): FooterFrame {.gcsafe.} =
  ## Payload-fresh snapshot of `fatPromptState`'s idle footer frame under
  ## `frameModelLock` so cross-thread readers never observe a half-freed
  ## `NimStringV2` payload while `emitFatPromptEvent` mutates it.
  {.cast(gcsafe).}:
    acquire frameModelLock
    try:
      let shared = footerFrame(fatPromptState)
      result = freshFrame(shared)
    finally:
      release frameModelLock

proc liveFatPromptFrame(): FooterFrame =
  ## The footer frame the persistent prompt's editor redraws paint around:
  ## the animating spinner/bar-tick frame while the GUI thread owns the
  ## footer, the idle state frame otherwise. Single source so the erase
  ## path (beginEditorRedraw) and the diff path (diffEditorFrame) can never
  ## disagree about what sits above the editor.
  currentFrameFromModel()

var lastResumeSeen {.threadvar.}: int
  ## Resume generation last painted against. When the process comes back
  ## from a background suspend the shell has scrolled or overwritten the
  ## volatile block out of band; the diff model is stale even though no
  ## editor state changed, so the next paint must rewrite every row.

proc diffEditorPaint(ed: var minline.LineEditor) =
  ## The editor's `painter` while the persistent prompt is live: one
  ## keystroke frame through the engine's row-diffing volatile painter,
  ## replacing beginEditorRedraw's per-keystroke erase-and-repaint.
  if inputModalActive.load(moAcquire):
    # A modal wizard owns the editor and paints its field prompts flush at
    # the cursor with no fat-prompt chrome: a standalone erase-and-repaint,
    # exactly what fullRedraw does without a painter installed.
    let bytes = ed.redrawBytes(synchronized = true)
    ed.prevRowSpans = ed.renderRowSpans()
    ed.write bytes
    ed.redrawWrappedExternally = false
    return
  if not liveEditorFooterAnchored():
    return
  let resume = backgroundResumeCount()
  if resume != lastResumeSeen:
    lastResumeSeen = resume
    termengine.invalidatePaintModel()
  termengine.diffEditorFrame(ed, liveFatPromptFrame())
  inputEditorReady.store(true, moRelease)

proc reserveEditorFooterForRedraw(ed: var minline.LineEditor) =
  ## Called by the editor before every redraw while a turn is active.
  ## The reserved footer height follows the editor's live rendered height
  ## (wraps, multiline input, history navigation, submit suffix). Cursor
  ## out: top row of the editor area. The subsequent editor redraw is the
  ## only code allowed to paint those rows.
  if inputModalActive.load(moAcquire):
    return
  if not liveEditorFooterAnchored():
    return
  termengine.beginEditorRedraw(ed, inputEditorReady.load(moAcquire),
                               liveFatPromptFrame())

var foregroundRedrawWrapped {.threadvar.}: bool
var foregroundRedrawEditor {.threadvar.}: ptr minline.LineEditor

proc beginForegroundEditorRedraw*(ed: var minline.LineEditor) =
  ## Foreground readline must redraw through the same footer wrapper as the
  ## buffered editor whenever a token bar is visible; otherwise standalone
  ## editor redraws can leave a stale partial prompt above a later bar repaint.
  foregroundRedrawWrapped = false
  if currentBarLabel.len == 0:
    return
  termengine.beginEditorRedraw(ed, true, footerFrame(fatPromptState))
  foregroundRedrawWrapped = true
  foregroundRedrawEditor = addr ed

proc finishForegroundEditorRedraw*() =
  if foregroundRedrawWrapped:
    foregroundRedrawWrapped = false
    if foregroundRedrawEditor != nil:
      termengine.finishEditorRedraw(foregroundRedrawEditor[])
      foregroundRedrawEditor = nil
    else:
      termui.finishEditorRedraw()

# ---------- Bar+prompt state helpers ----------

proc setBarPromptState*(label: string) =
  ## Update the logical bar label without painting immediately. Used when a
  ## completed response still needs to be committed to scrollback first; the
  ## subsequent transcript append repaints the footer with this final label.
  emitFatPromptEvent setBarEvent(label)

proc resetEditorRowModel*(ed: ptr minline.LineEditor) =
  ## Clear the live editor's text and row geometry so it presents as a single
  ## empty row. The submit path calls this inside the terminal-write lock,
  ## atomically with the transcript append, so background repainters cannot
  ## observe a stale multi-row editor after a prompt is committed as scrollback.
  if ed == nil: return
  ed[].clearEditorDraft()
  ed[].renderSuffix = ""
  ed[].renderSuffixCursor = false
  # The deferred-submit marker is gone, so its caret suppression must go
  # too: a leftover `pendingCaret` on an empty editor paints a prompt row
  # with no caret cell at all (the physical cursor stays hidden).
  ed[].pendingCaret = false
  ed[].renderRow = 0
  ed[].echoRows = 0
  ed[].prevRowSpans = @[]

proc restoreRefusedSubmission*(ed: ptr minline.LineEditor; text: string;
    attachments: seq[SubmittedAttachment]; displayText: string): bool =
  ## Put a refused, already-echoed submission back into the editable prompt
  ## as one editor operation. Runs on the controller (the post-turn drain),
  ## mirroring `resetEditorRowModel`: the editor belongs to the input thread,
  ## but its fields are shared and the terminal write lock is what makes the
  ## hand-off atomic.
  if ed == nil: return false
  withTerminalWriteLock:
    result = ed[].restoreSubmissionAttachments(text, attachments, displayText)
    if result:
      # The refused prompt is the whole draft again (the echo cleared the
      # buffer), so the caret belongs at its end, not at the prepend join.
      ed[].line.position =
        ed[].nearestAttachmentBoundary(ed[].line.text.len)
      ed[].selAnchor = -1
      ed[].renderSuffix = ""
      ed[].renderSuffixCursor = false
      ed[].pendingCaret = false
      ed[].renderRow = 0
      ed[].echoRows = 0
      ed[].prevRowSpans = @[]

proc echoedQueueTexts(): seq[string] =
  ## Texts of the queue events that have a queue-time echo, in FIFO order.
  ## These are the prompts/commands the engine paints pinned at the bottom;
  ## the list is rebuilt from the event queue under its lock so the pinned
  ## set can never drift from what the drain will actually run.
  acquire inputStateLock
  try:
    for i in 0 ..< inputState.eventQueue.len:
      let ev = addr inputState.eventQueue[i]
      if ev[].kind in {ieLine, ieCommand} and ev[].echoed:
        result.add freshString(if ev[].displayText.len > 0:
          ev[].displayText else: ev[].text)
  finally:
    release inputStateLock

proc commitTranscriptBytes*(transcriptBytes: string; restoreEditor = true;
                            beforeRepaint: proc() = nil;
                            reserveFooter = true;
                            flushWithPrevious = false;
                            clearEditor = false;
                            extraWalkRows = 0) =
  ## Commit transcript output while preserving the volatile footer.
  ## The controller owns the transcript bytes and item spacing. This proc owns
  ## the terminal mechanics: clear the volatile footer, append the bytes as
  ## scrollback, then repaint whatever footer state remains. ``beforeRepaint``
  ## runs after transcript bytes are known but before repaint bytes are
  ## computed, so a controller can convert a live bar into a receipt and clear
  ## it without fatprompt reintroducing stale chrome. ``clearEditor`` (command
  ## submits, which repaint an empty prompt) drops the editor model inside
  ## the commit, AFTER its walk-up consumed the pre-submit geometry.
  ## Empty bytes mean "consume the chrome, commit nothing".
  var barLabelSnap = ""
  acquire frameModelLock
  try:
    barLabelSnap = freshString(currentBarLabel)
  finally:
    release frameModelLock
  debugOut &"writeTranscriptWithFatPrompt enter barLabel={barLabelSnap.len}"
  let oldFooter = lockedIdleFooterFrame()
  if receiptTouchesNextResponse and transcriptBytes.hasNonNewlineBytes:
    receiptTouchesNextResponse = false
  if beforeRepaint != nil:
    beforeRepaint()
  let newFooter = lockedIdleFooterFrame()
  # The submit path (restoreEditor=false) commits the prompt as scrollback and
  # then drops the editor chrome. Reset the editor's row model inside the same
  # terminal-write critical section as the transcript append: without this,
  # there is a window between appendTranscript (which reads the editor's
  # pre-submit row model) and the controller's later reset where a background
  # repainter (spinner/bar-tick) can observe a stale multi-row editor and
  # over-walk its clear into the just-committed scrollback rows.
  withTerminalWriteLock:
    if not restoreEditor and inputEditor != nil:
      termengine.appendTranscript(
        transcriptBytes,
        liveEditorFooterAnchored(),
        inputThreadRunning,
        inputEditor,
        oldFooter,
        newFooter,
        extraWalkRows,
        restoreEditor,
        reserveFooter,
        flushWithPrevious)
      resetEditorRowModel(inputEditor)
    else:
      termengine.appendTranscript(
        transcriptBytes,
        liveEditorFooterAnchored(),
        inputThreadRunning,
        inputEditor,
        oldFooter,
        newFooter,
        extraWalkRows,
        restoreEditor,
        reserveFooter,
        flushWithPrevious,
        clearEditor)
  if reserveFooter and transcriptBytes.hasNonNewlineBytes:
    var labelNow = ""
    acquire frameModelLock
    try:
      labelNow = freshString(currentBarLabel)
    finally:
      release frameModelLock
    if labelNow.len > 0:
      emitFatPromptEvent setBarEvent(labelNow, hasGap = true)
  debugOut "writeTranscriptWithFatPrompt exit"

# --- Live follow (`:show N` on the running call) --------------------------
#
# While a bash tool streams, `:show N` can flush the capped viewport's held
# lines into scrollback and follow the rest live:
# every new line commits as it arrives, the viewport paints banner-only.
# The snapshot keeps mirroring the full line buffer (the paint side drops
# the rows), so `:unshow` instantly restores the capped tail and a re-follow
# never re-commits what already flowed (`committed` counts them).
var
  followIdx: Atomic[int]
  followFlushPending: Atomic[bool]
  followTouchedIdx: Atomic[int]

proc runningToolViewportIdx*(): int {.gcsafe.} =
  ## Tool idx of the streaming viewport, 0 when none is running.
  {.cast(gcsafe).}:
    acquire frameModelLock
    result = if frameModelShared.viewport.active:
               frameModelShared.viewport.idx else: 0
    release frameModelLock

proc followActiveFor*(idx: int): bool {.gcsafe.} =
  followIdx.load(moAcquire) == idx

proc followTouchedFor*(idx: int): bool {.gcsafe.} =
  ## True when follow was ever active for this idx: the final fold must
  ## not re-commit the body (it is already in scrollback, flowed).
  followTouchedIdx.load(moAcquire) == idx

proc commitFollowLine*(idx: int; line: string) {.gcsafe.} =
  ## One flowed line. Waits out an in-flight flush first so scrollback
  ## order holds: the flush holds lines N+1.. while it commits 1..N.
  if followIdx.load(moAcquire) != idx: return
  while followFlushPending.load(moAcquire): sleep 1
  {.cast(gcsafe).}:
    commitTranscriptBytes(toolFollowLineBytes(line))

proc startFollowRunning*(): tuple[idx: int, ok: bool, note: string] {.gcsafe.} =
  ## Flush the running viewport's held (uncommitted) lines into scrollback
  ## and follow the rest live. Input-thread context (the `:show` command
  ## hook).
  {.cast(gcsafe).}:
    followFlushPending.store(true, moRelease)
    var held: seq[string] = @[]
    var idx = 0
    acquire frameModelLock
    var snap = frameModelShared.viewport
    if snap.active and snap.idx > 0 and
        followIdx.load(moAcquire) == snap.idx:
      # Already following this call: nothing held, nothing to do.
      idx = snap.idx
    elif snap.active and snap.idx > 0:
      idx = snap.idx
      let fromIdx = min(snap.committed, snap.lines.len)
      for l in snap.lines[fromIdx ..< snap.lines.len]:
        held.add freshString(l)
      var kept: seq[string] = newSeq[string](snap.lines.len)
      for i in 0 ..< snap.lines.len:
        kept[i] = freshString(snap.lines[i])
      let banner = freshString(snap.banner)
      let commitMark = snap.lines.len
      # Drop this thread's refs inside the lock: the local copy dies at
      # scope end, and a dec outside the lock races the controller's push
      # (the freshString discipline).
      snap.lines = @[]
      snap.banner = ""
      frameModelShared.viewport = ViewportSnapshot(
        active: true, banner: banner,
        lines: kept, exitCode: snap.exitCode, idx: snap.idx,
        maxLines: snap.maxLines, committed: commitMark, icon: snap.icon,
        alert: snap.alert)
      followIdx.store(idx, moRelease)
      followTouchedIdx.store(idx, moRelease)
    release frameModelLock
    if idx > 0 and held.len > 0:
      {.cast(gcsafe).}:
        commitTranscriptBytes(toolFollowFlushBytes(held))
    followFlushPending.store(false, moRelease)
    if idx == 0:
      return (0, false, "no tool call is streaming")
    (idx, true, "")

proc stopFollowRunning*(): int {.gcsafe.} =
  ## Stop following; the capped viewport repaints from its mirrored buffer
  ## on the next GUI tick. Returns the idx that was followed, 0 if none.
  {.cast(gcsafe).}:
    acquire frameModelLock
    result = followIdx.load(moAcquire)
    if result > 0:
      followIdx.store(0, moRelease)
    release frameModelLock

proc followFinish*(idx: int) {.gcsafe.} =
  ## End-of-call bookkeeping at the transcript fold: the call is done, so a
  ## lingering follow state must not accept a late `:show` (the snapshot
  ## stays active between fold and turn end otherwise).
  {.cast(gcsafe).}:
    if followIdx.load(moAcquire) == idx:
      discard stopFollowRunning()
      clearAnimViewport()
      requestViewportPaint()

# --- Tail block expansion (Ctrl-O on a finished bash view) ----------------
#
# An expanded block is display state, not transcript content: the tool idx
# is remembered so every rebreak repaint (the Ctrl-O one, a later resize)
# renders that block with all its lines instead of the capped fold. The
# request itself rides an atomic because the key handler runs on the input
# thread while the rebreak renderer reads the live messages, which only
# the parked controller may touch.
var
  expandedToolIdxState: Atomic[int]
  tailExpandRequested: Atomic[bool]

proc noteExpandedToolIdx*(idx: int) {.gcsafe.} =
  expandedToolIdxState.store(idx, moRelease)

proc expandedToolIdxNow*(): int {.gcsafe.} =
  expandedToolIdxState.load(moAcquire)

proc requestTailExpand*() {.gcsafe.} =
  ## Input-thread context (`show-last` at the idle prompt): hand the expand
  ## to the controller, which owns the transcript and the rebreak render.
  tailExpandRequested.store(true, moRelease)

proc consumeTailExpandRequest*(): bool {.gcsafe.} =
  ## Controller context (`readInput`'s poll loop): one-shot take of the
  ## pending expand request.
  if not tailExpandRequested.load(moAcquire): return false
  tailExpandRequested.store(false, moRelease)
  true

var tailRebreakOwned: Atomic[bool]
  ## Set while the controller itself runs the forced rebreak repaint
  ## (`expandTailBlock`): the rebreak provider may read the live messages
  ## then too, though the main thread is mid-turn and not parked at the
  ## prompt.

proc beginOwnedTailRebreak*() {.gcsafe.} =
  tailRebreakOwned.store(true, moRelease)

proc endOwnedTailRebreak*() {.gcsafe.} =
  tailRebreakOwned.store(false, moRelease)

proc tailRowsReadable*(): bool {.gcsafe.} =
  ## Whether the rebreak provider may read the live session messages: only
  ## the thread owning them can say yes, either parked in the input wait or
  ## inside its own forced repaint.
  replParkedAtInput.load(moAcquire) or tailRebreakOwned.load(moAcquire)

proc expandedViewportMaxLines(): int {.gcsafe.} =
  ## The expanded live shell viewport's output-line cap: a bit less than
  ## the terminal height, leaving room for the banner, the ticker row and
  ## the editor below. 0 (keep the capped tail) when the terminal is
  ## unavailable or too small to expand into.
  {.cast(gcsafe).}:
    let h = try: termui.terminalHeight() except CatchableError: 0
    if h <= 0: return 0
    result = h - 5
    if result < StreamMaxLines: result = 0

proc effectiveViewportMaxLines(capped: int): int {.gcsafe.} =
  ## The output-line cap the running viewport paints with: `capped` (the
  ## snapshot's cap), or the near-full-terminal tail while the Ctrl+8
  ## expansion is on. Following paints banner-only, so the expansion
  ## never shows there.
  {.cast(gcsafe).}:
    result = capped
    if liveExpanded.load(moAcquire):
      let h = expandedViewportMaxLines()
      if h > capped: result = h

proc toggleLiveShellExpand*() {.gcsafe.} =
  ## Ctrl+8 (`expand-shell`): the mouseless expand of the ongoing live
  ## shell. Following (`:show`) collapses first; otherwise the running
  ## viewport toggles between its capped tail and the near-full-terminal
  ## tail.
  {.cast(gcsafe).}:
    if followIdx.load(moAcquire) > 0:
      discard stopFollowRunning()
      return
    if runningToolViewportIdx() <= 0: return
    liveExpanded.store(not liveExpanded.load(moAcquire), moRelease)

proc commitQueuedEcho*(text: string) =
  ## Echo a mid-turn queued prompt or command as an hourglass item pinned
  ## at the bottom of the volatile block, and clear the editor for the next
  ## line. Runs on the input thread inside the keystroke's terminal-write
  ## lock. Stamps the just-pushed tail event as echoed FIRST (the pinned
  ## set is derived from the stamped events), then sets the desired set and
  ## runs a chrome-consuming commit: the walk-up erases only the OLD painted
  ## rows while the repaint emits the queue including the new item, so the
  ## echo appears glued above the bar.
  let rows = queuedEchoPlainRows(text, currentTermW()).len
  withTerminalWriteLock:
    acquire inputStateLock
    try:
      if inputState.eventQueue.len > 0:
        inputState.eventQueue[inputState.eventQueue.high].echoed = true
        inputState.eventQueue[inputState.eventQueue.high].echoRows = rows
    finally:
      release inputStateLock
    termengine.setPinnedEchoItems(echoedQueueTexts())
    commitTranscriptBytes("", restoreEditor = true, reserveFooter = true,
                          clearEditor = true)

proc commitQueuedEchoSend*(text: string) =
  ## Drain-send transition for a queued prompt/command whose queue-time
  ## echo is pinned on screen: commit the echo as real scrollback (it
  ## lands exactly where its pinned rows sat, so nothing moves) in the same
  ## critical section that drops it from the pinned set. The event was
  ## already polled off the queue, so the remaining echoed events are the
  ## pinned remainder; the walk-up counts the OLD painted rows, erases the
  ## whole run, and the repaint re-emits only the remainder below the
  ## committed echo.
  withTerminalWriteLock:
    termengine.setPinnedEchoItems(echoedQueueTexts())
    commitTranscriptBytes(formatQueuedPromptItem(text),
                          restoreEditor = true, reserveFooter = true)

proc dropQueuedEcho*() =
  ## Drain-send transition for a queued command whose announcement lives
  ## elsewhere (a mode arm's `⚑` kickoff item shows the goal text, so the
  ## echoed command line would only repeat it): drop the echo from the
  ## pinned set and consume its painted rows, committing nothing. The
  ## event was already polled off the queue.
  withTerminalWriteLock:
    termengine.setPinnedEchoItems(echoedQueueTexts())
    commitTranscriptBytes("", restoreEditor = true, reserveFooter = true)

proc popQueuedEchoTail*(ed: ptr minline.LineEditor): bool =
  ## Backspace at the buffer's left edge (empty buffer, or caret at
  ## position 0 of a draft) with an unsent queued item above: remove the
  ## newest item from the event queue, drop its hourglass rows from the
  ## pinned block, and prepend its text to the editor buffer with the
  ## caret at the join - exactly like deleting a newline between two lines
  ## of a file. Returns false when there is nothing to pop (the tail is
  ## not an unsent echo, or the queue holds only idle-submitted lines that
  ## were never echoed).
  ##
  ## Holds the terminal write lock across the whole pop (the keystroke
  ## already holds it; reentrant here) with the event-queue lock nested
  ## inside: the drain on the controller thread pops queue heads and
  ## commits under the terminal lock only, so this ordering makes a pop
  ## racing the turn-end drain impossible - the two can never interleave
  ## between the queue mutation and the repaint it must match.
  withTerminalWriteLock:
    var event: InputEvent
    acquire inputStateLock
    try:
      if inputState.eventQueue.len == 0:
        return false
      let last = addr inputState.eventQueue[inputState.eventQueue.high]
      if last[].kind notin {ieLine, ieCommand} or not last[].echoed:
        return false
      # Move the queue's sole payload into this critical section. If editor
      # restoration fails, move the same event back without copying ORC cells.
      event = move(last[])
      if event.attachments.len > 0 and
          not ed[].restoreSubmissionAttachments(event.text, event.attachments,
                                                event.displayText):
        last[] = move(event)
        return false
      inputState.eventQueue.delete(inputState.eventQueue.high)
    finally:
      release inputStateLock
    if event.attachments.len == 0:
      let candidate = ed[].replaceCandidate(0, 0, event.text)
      ed[].commitCandidate(candidate)
      ed[].line.position = event.text.len
    termengine.setPinnedEchoItems(echoedQueueTexts())
    termengine.renderFooter(liveFatPromptFrame(), inputThreadRunning,
                            ed, currentTermW())
  true

proc guiLoop(unused: string) {.thread.} =
  ## The single background painter of `renderFooter`. Replaces the two-
  ## thread `spinnerLoop` (80ms) / `barTickLoop` (250ms) design: both
  ## repainted the same footer region on their own schedules with no
  ## coordination, leaving `paintedFooterRows` stale across the
  ## controller's height transitions. With one writer, the transition
  ## paths (`startContent`, `endTurn`) `stopGui` before reading
  ## `paintedFooterRows`, so no stale repaint can survive.
  ##
  ## Cadence: 80ms in normal mode (covers spinner glyph rotation and the
  ## bar-tick's whole-second counter — 250ms vs 80ms makes no visible
  ## difference since the counter shows whole seconds). In test frame
  ## mode, blocks on the `testSpinnerRequested`/`testSpinnerPainted`
  ## handshake so the tty harness can capture deterministic frames.
  const frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
  let start = epochTime()
  var i = 0
  var observedTestTick = testSpinnerPainted.load(moAcquire)
  var observedViewportTick = viewportPainted.load(moAcquire)
  while not guiStop.load(moRelaxed):
    let elapsed =
      if testFrameMode():
        # Wait for either a spinner frame request or a viewport paint
        # request. Both are controller-driven deterministic paint triggers
        # (the spinner via advanceTicker, the viewport via the
        # renderView() → requestViewportPaint handshake).
        while not guiStop.load(moRelaxed):
          if testSpinnerRequested.load(moAcquire) > observedTestTick: break
          if viewportPaintRequested.load(moAcquire) > observedViewportTick: break
          sleep 1
        if guiStop.load(moRelaxed): break
        observedTestTick = testSpinnerRequested.load(moAcquire)
        observedViewportTick = viewportPaintRequested.load(moAcquire)
        0.0
      else:
        epochTime() - start
    let m = getFrameModel()
    var paintedViewport = false
    try:
      case m.mode
      of amSpinner:
        # Braille rotation is strictly the in-flight-request indicator.
        # During a retry backoff the request is over; the bar shows the
        # hourglass while the notice counts down on the ticker row.
        let glyph = liveSpinnerGlyph(m, frames[i mod frames.len])
        # Build the frame from the snapshot copy instead of writing the
        # glyph back via setSpinFrame + currentFrameFromModel: each of
        # those is a separate frameModelLock critical section, and
        # `stopGui`'s join (from consumeQueuedInput -> stopSpinner,
        # holding inputStateLock) can land between them while the render
        # below blocks on the terminal write lock the join path needs:
        # caller waits for join, this thread waits for the lock. The tick
        # reads the model exactly once (the getFrameModel above) and never
        # re-enters frameModelLock, so the join always makes progress.
        lastPaintedElapsedS.store(elapsed.int, moRelease)
        let frame = spinnerFooterFrame(glyph, m.label, m.ticker,
                                       elapsed.int, m.retryWait)
        # When assistant content is streaming, the controller has painted
        # volatile partial rows into the engine. A bare `renderFooter` would
        # erase them (`\x1b[J`) and repaint only the footer, clobbering the
        # streaming partial. Instead paint the tracked live rows + the
        # animated footer as one composite (the same shape
        # `renderLiveContent` produces), so the spinner keeps rotating
        # without destroying the partial.
        if termengine.liveContentRowCount() > 0:
          termengine.repaintLiveContent(frame,
                                        inputThreadRunning, inputEditor,
                                        currentTermW())
        else:
          termengine.renderFooter(frame,
                                  inputThreadRunning, inputEditor,
                                  currentTermW())
        # Same tick, same glyph: the tab title mirrors the footer's spinner
        # so a backgrounded or cramped tab still reads as working.
        tabtitle.paintTabTitleWorking(glyph)
        spinnerFramePainted.store(true, moRelaxed)
      of amBarTick:
        let secs = (epochTime() - barTickStart).int
        lastPaintedElapsedS.store(secs, moRelease)
        let frame = tokenBarFrame(barTickLabel(m.label, secs))
        let snap = m.viewport
        if snap.active:
          # Re-derive the wrapped rows from the snapshot at the live
          # terminal width each tick. Pre-wrap rows frozen at an old width
          # stacked fragments into scrollback after a resize (the erase
          # walk-up lagged the rows the terminal actually held); re-wrapping
          # here keeps the painted rows and the engine's erase bookkeeping in
          # sync with the current geometry.
          let termW = currentTermW()
          var view = initStreamingView(
            effectiveViewportMaxLines(snap.maxLines), snap.idx, snap.banner)
          view.exitCode = snap.exitCode
          # Apply the rotating command symbol (starts at `$`, index 0) for
          # the live "currency ticker" effect during bash execution. The
          # viewport repaints every 80ms; advance the index only every 4th
          # frame (~320ms/symbol) so it reads as a slow ticker, not a blur.
          # In test mode the index never advances so every captured frame
          # shows `$`, matching the golden fixtures. Skip once exitCode > 0:
          # `commandIcon` bakes the terminal `Ø` then. A snapshot icon
          # override outranks the ticker.
          if snap.icon.len > 0:
            view.symbol = snap.icon
          elif commandStatusActive.load(moRelaxed) and snap.exitCode <= 0:
            if not testFrameMode() and i mod 4 == 0:
              discard commandSymbolIndex.fetchAdd(1, moRelease)
            view.symbol = nextCommandSymbol()
          for line in snap.lines:
            addLine(view, line)
          if followIdx.load(moAcquire) == snap.idx:
            # Live follow paints banner-only: the output lines are flowing
            # into scrollback as they arrive, so rows here would duplicate
            # them. The snapshot still mirrors the full buffer for a later
            # `:unshow` (instant capped-tail restore) and re-follow.
            let symbol = view.symbol
            view = initStreamingView(
              effectiveViewportMaxLines(snap.maxLines), snap.idx, snap.banner)
            view.exitCode = snap.exitCode
            view.symbol = symbol
          view.setAlert(snap.alert)
          let bannerRows = bannerRowCountAt(view, termW)
          let rows = viewportRowsAt(view, termW)
          termengine.renderToolViewport(rows, frame,
                                        inputThreadRunning, inputEditor,
                                        termW, bannerRows, snap.alert)
        else:
          # Snapshot inactive (follow cleared it, fold consumed it): the
          # request still gets its ack, or `requestViewportPaint` waits
          # forever (the T4-fold hang: followFinish clears then requests).
          termengine.renderFooter(frame, inputThreadRunning, inputEditor,
                                  currentTermW())
          paintedViewport = true
        # A running tool is still work: keep the tab spinning (the currency
        # ticker lives only on the viewport row; braille reads better in a
        # tab).
        tabtitle.paintTabTitleWorking(frames[i mod frames.len])
        paintedViewport = true
      of amIdle:
        discard  # nothing to animate; the controller paints idle frames
      discard guiPaintedFrames.fetchAdd(1, moRelease)
      if testFrameMode():
        testSpinnerPainted.store(observedTestTick, moRelease)
        if paintedViewport:
          viewportPainted.store(observedViewportTick, moRelease)
    except CatchableError: discard
    if not testFrameMode():
      sleep 80
    inc i
  try:
    if not inputThreadRunning:
      # The ticker is always one row (clamped to width on render), so the
      # spinner footer is gap(1) + bar. Walk up one row to the gap and
      # erase down. Computing a wrapping row count from the raw ticker text
      # over-erased into committed scrollback — the render path already
      # overwrites the ticker in place, so no compensating removal is owed.
      termengine.syncWrite(spinnerCleanupBytes(1))
  except CatchableError: discard

proc liveLabel*(base: string, slurped: int): string =
  ## Spinner label whose token slots match the per-call summary's shape:
  ## icon hugs value. ↑/↻ read as `0` until
  ## the final usage event closes the response; the spinner thread
  ## renders this in fgCyan + styleBright.
  var parts: seq[string]
  if base.len > 0: parts.add base
  let up = tokenSlot("↑", 0)
  if up.len > 0: parts.add up
  let cached = tokenSlot("↻", 0)
  if cached.len > 0: parts.add cached
  let down = tokenSlot("↓", slurped div 4)
  if down.len > 0: parts.add down
  if parts.len == 2 and parts[1].startsWith("↓"):
    parts.join(" ")
  else:
    parts.join("  ")

proc paintInitialPrompt*(p: Profile) =
  ## Welcome-time paint when starting fresh. The first prompt is
  ## intentionally prompt-only: the token bar stays hidden until the
  ## first response brings real usage to display.
  ##
  ## Leaves `currentBarLabel = ""` — the signal `readInput`,
  ## `emitUserSubmit`, and the slash-command repaint use to detect
  ## prompt-only mode. Paints through the engine's frame model when the
  ## live editor is anchored so `paintedFooterRows` tracks the prompt row;
  ## the pre-input-thread path (no editor yet) falls back to a raw paint,
  ## cleared later by the walk-up's erase.
  discard p
  emitFatPromptEvent clearBarEvent()
  if liveEditorFooterAnchored():
    termengine.renderFooter(footerFrame(fatPromptState),
                             inputThreadRunning, inputEditor,
                             currentTermW())
  else:
    # Raw gap + prompt. Register the reserved gap row so the first later
    # walk-up (spinner/bar paint, submit erase) does not under-count and
    # overwrite the line above the prompt.
    termengine.syncWrite("\n" & promptOnlyResetBytes())
    termengine.noteFooterPainted(1)


proc paintResumedBarPrompt*(label: string) =
  ## Startup paint for --resume with prior usage: bar + idle prompt in the
  ## typing-ready shape `endTurn` leaves behind, carrying the resumed
  ## session's last usage. The caller (threecode.nim) has already primed
  ## `pendingHint` and the bar label in the frame model; this proc only
  ## paints. The input thread is not running yet, so unlike
  ## `paintBarPrompt` there is no anchored editor to repaint through the
  ## engine: paint the raw bytes and register their height so the first
  ## editor redraw's walk-up (renderRow + paintedFooterRows from the prompt
  ## row `barPromptStartupBytes` parks on) erases exactly this chrome and
  ## repaints in place instead of stacking a duplicate bar row per
  ## keystroke.
  if liveEditorFooterAnchored():
    termengine.renderFooter(footerFrame(fatPromptState),
                             inputThreadRunning, inputEditor,
                             currentTermW())
  else:
    termengine.syncWrite(barPromptStartupBytes(label, currentTermW()))
    termengine.noteFooterPainted(
      footerRowsAboveEditor(fatPromptState, currentTermW()))

# --- Bar tick: repaints the token bar with an incrementing elapsed counter
#     during tool execution. Bash tool viewports can also attach a compact
#     command-status row below the live output.

proc ensureGuiStarted() =
  ## Start the single GUI animation thread if it isn't running. Idempotent.
  ## The thread paints whatever `frameModelShared.mode` says; the controller
  ## switches modes via `startSpinner`/`startBarTick` without touching the
  ## thread itself. Headless (library) sessions never paint: the thread
  ## stays down and all rendering calls are engine-gated no-ops.
  if guiRunning: return
  if not termengine.engineOutputEnabled: return
  ensureTestTickerControlStarted()
  guiStop.store(false, moRelaxed)
  guiPaintedFrames.store(0, moRelaxed)
  testSpinnerRequested.store(0, moRelease)
  testSpinnerPainted.store(0, moRelease)
  viewportPaintRequested.store(0, moRelease)
  viewportPainted.store(0, moRelease)
  createThread(guiThread, guiLoop, "")
  guiRunning = true

proc guiPaintCount*(): int =
  ## Frames the gui thread has painted since it started. Tests wait on
  ## this instead of sleeping a fixed interval for the thread to enter
  ## its render loop: under parallel-suite load a fixed sleep can expire
  ## before the thread was ever scheduled, so the test would assert on
  ## a thread that never painted anything.
  guiPaintedFrames.load(moAcquire)

proc stopGui() =
  ## Signal the GUI thread to stop and join it. Joins with the terminal
  ## write lock dropped — the thread needs the lock to finish its current
  ## render frame and observe `guiStop`; joining while we hold the lock
  ## is a guaranteed deadlock.
  if not guiRunning: return
  guiStop.store(true, moRelaxed)
  termui.withTerminalLockDroppedForJoin:
    joinThread(guiThread)
  guiRunning = false

proc startBarTick*(base: string): bool =
  ## Returns true if this call started a new tick, false if one was
  ## already running (idempotent). Lets `withBarTick` know whether it
  ## owns the tick and must stop it on scope exit.
  debugOut "startBarTick"
  if getFrameModel().mode == amBarTick: return false
  lastPaintedElapsedS.store(0, moRelease)
  setAnimLabel(base)
  setAnimMode(amBarTick)
  barTickStart = epochTime()
  ensureGuiStarted()
  return true

template withBarTick*(label: string; body: untyped) =
  ## RAII-style bar tick: starts the tick before `body`, stops it after,
  ## on any exit (normal, exception, return). Like withFile: the stop
  ## can't be forgotten because it's inherent to the scope. Returns true
  ## if a tick was started by this call (so callers can gate side effects
  ## like `prefixBoundary`).
  let barTickStarted = startBarTick(label)
  try:
    body
  finally:
    if barTickStarted:
      discard stopBarTick()

proc stopBarTick*(): int =
  ## Stops the bar tick, stops the GUI thread, and returns elapsed seconds.
  debugOut "stopBarTick"
  let m = getFrameModel()
  if m.mode != amBarTick: return 0
  let elapsed = (epochTime() - barTickStart).int
  clearAnimViewport()
  stopGui()
  commandStatusActive.store(false, moRelaxed)
  setAnimMode(amIdle)
  return elapsed

# --- Prompt draft debounce ----------------------------------------------
#
# There is no flusher thread and no interval save. The save is armed by an
# actual key press — the editor's `onMutate`, which fires as each key changes
# the buffer, sets the armed flag — and fired by the input thread's own
# no-key-waiting path (the POSIX poll timeout, the Windows readiness loop),
# which is reached only when typing has paused. `maybeSaveDraft` (defined
# inside inputThreadProc, where the debounce state lives) additionally gates
# on the buffer ending at a sentence boundary, so a disk write happens only
# after a sentence completes AND typing goes briefly quiet. cleanup() still
# calls flushDraftNow() for a final synchronous save on the way out.

proc snapshotAndSaveDraft() =
  ## Take a consistent (session path, editor text) snapshot and persist it as
  ## a draft. Called from the synchronous final flush in cleanup (possibly
  ## from a signal handler on any thread); the debounced mid-typing save runs
  ## on the input thread itself via `maybeSaveDraft`.
  ## The editor's buffer belongs to the terminal write lock (the input thread
  ## mutates `line.text` under it via preMutate/postMutate, and the GUI thread
  ## reads it there in renderFooter); reading it under inputStateLock alone
  ## raced the shared string payload's refcount cell and corrupted the heap
  ## (the guiLoop repaintLiveContent SIGSEGV in eqStrings on glibc;
  ## hardened_malloc aborts on Android). The payload-fresh copy means the
  ## saving thread never touches a cell the input thread owns, not even at
  ## `text`'s destroy or at saveDraft's by-value copy. tryAcquire keeps a
  ## flush triggered from a signal handler (cleanup) non-blocking: the
  ## snapshot is skipped and the lock holder's own save (or the next
  ## cleanup pass) covers it when either lock is held.
  var sessionPtr: ptr Session = nil
  var text = ""
  if tryAcquire(inputStateLock):
    try:
      sessionPtr = inputSession
    finally:
      release inputStateLock
  if tryAcquire(termui.terminalLock):
    try:
      if inputEditor != nil:
        text = freshString(inputEditor[].submissionText())
    finally:
      release termui.terminalLock
  if sessionPtr != nil and sessionPtr[].savePath != "":
    saveDraft(sessionPtr[], text)

proc flushDraftNow*() =
  ## Persist the current draft synchronously. Called from cleanup as the last
  ## reliable save before teardown. No-op when no session path exists yet;
  ## otherwise writes unconditionally — we are shutting down, so a redundant
  ## write is cheap insurance against losing the in-flight prompt.
  {.cast(gcsafe).}:
    try: snapshotAndSaveDraft()
    except CatchableError: discard

proc setCommandStatusActive*(active: bool) =
  commandSymbolIndex.store(0, moRelease)
  commandStatusActive.store(active, moRelaxed)

proc commandStatusActiveNow*(): bool {.gcsafe.} =
  ## True while an idle `:!` shell command holds the controller (no turn
  ## is running, but the prompt must still treat cancel and `:show` as
  ## live-command keys, exactly as a model bash call does).
  commandStatusActive.load(moAcquire)

proc promptHasDraft*(): bool {.gcsafe.} =
  ## Whether the persistent prompt currently holds typed text. Read under
  ## the terminal write lock: the input thread mutates the buffer there.
  ## An idle command's commit consults it so a draft typed while the
  ## command ran is not wiped by the editor-model reset.
  result = false
  acquire termui.terminalLock
  try:
    if inputEditor != nil:
      result = inputEditor[].line.text.len > 0
  finally:
    release termui.terminalLock

proc startSpinner*(label: string) =
  debugOut "startSpinner"
  if not guiRunning:
    # Fresh animation era: the GUI thread (re)starts with a zeroed clock,
    # so any frame painted before its first tick must read zero too.
    lastPaintedElapsedS.store(0, moRelease)
  if label.len > 0: setSpinLabel(label)
  setSpinFrame("⠋", 0)
  setAnimMode(amSpinner)
  spinnerFramePainted.store(false, moRelaxed)
  ensureGuiStarted()
  # Paint one immediate frame so the spinner appears instantly (matches the
  # old startSpinner which rendered before createThread) — but only when no
  # live gui thread is painting. With the thread up, an immediate
  # controller-side renderFooter makes TWO writers contend for
  # terminalWriteLock at every spinner restart (each retry notice commits,
  # then startSpinner repaints while the gui thread re-acquires for its next
  # 80ms tick). That convoy starved retry-notice commits for whole backoff
  # cycles in the wild (session 20260907T112800: notices 15/16 never painted,
  # 17 did) and is the documented freeze family in
  # test_submit_race_real_stream's OSX skip note. The gui thread paints the
  # first spinner frame within one tick, so nothing is lost. Test-frame mode
  # keeps the immediate paint: there the gui thread paints only on request,
  # so the controller render is what puts the spinner on screen for the
  # harness's golden frames.
  if not guiRunning or testFrameMode():
    termengine.renderFooter(currentFrameFromModel(),
                            inputThreadRunning, inputEditor,
                            currentTermW())
  spinnerFramePainted.store(true, moRelaxed)

proc stopSpinner*(clearLiveFooter = true) =
  debugOut "stopSpinner"
  clearAnimRetryWait()
  if not guiRunning:
    setAnimMode(amIdle)
    return
  stopGui()
  setAnimMode(amIdle)
  if clearLiveFooter and inputThreadRunning and inputEditor != nil and
      spinnerFramePainted.load(moRelaxed):
    # The spinner footer is gap+bar (2 rows) with the ticker row
    # permanently reserved — plus the live retry notice's padding rows
    # when a backoff was on screen. Clear every painted chrome row or the
    # extras strand above the prompt.
    termengine.renderFooter(
      clearFooterFrame(max(2, termengine.paintedFooterRowCount())),
      inputThreadRunning,
      inputEditor,
      currentTermW())

proc nowMs(): int =
  int(epochTime() * 1000.0)

proc markProviderActivity*() =
  lastProviderActivity.store(nowMs(), moRelaxed)

proc quietWatchLoop() {.thread.} =
  var lastFiredMs = 0
  while not quietStop.load(moRelaxed):
    let idleMs = nowMs() - lastProviderActivity.load(moRelaxed)
    # Effective allowance, not QuietTooLongMs. 0 (unlimited) never fires;
    # the short sleep below still lets stopQuietWatch join.
    if streamSilenceExpired(idleMs):
      # No data for the full window: the provider has gone silent. Wake the
      # blocking recv and mark the connection dead. Deliberately does NOT
      # call `requestTurnInterrupt` — that would set `interruptedFlag` and
      # cause `callModel` to retry the error as "interrupted by user during
      # backoff", masking the real timeout. Instead the stream loop checks
      # `isNetworkQuiet()` directly and surfaces a dedicated error.
      # Re-fires periodically (via shutdown) in case a stale `SSL_read`
      # returned buffered data on the first wake and the main thread
      # re-entered a blocking read.
      let now = nowMs()
      if now - lastFiredMs > 10_000:  # Don't hammer shutdown every 500ms
        lastFiredMs = now
        requestQuietShutdown()
    # Sleep in short increments so the loop notices `quietStop` promptly and
    # `stopQuietWatch`'s joinThread returns without a long stall. A single
    # long nanosleep can leave the thread unscheduled past the join window
    # under heavy GC pressure from concurrent streaming allocations.
    var slept = 0
    while slept < 500 and not quietStop.load(moRelaxed):
      sleep 50
      slept += 50

proc startQuietWatch() =
  if quietRunning: return
  markProviderActivity()
  clearNetworkQuiet()
  quietStop.store(false, moRelaxed)
  createThread(quietThread, quietWatchLoop)
  quietRunning = true

proc stopQuietWatch() =
  if not quietRunning: return
  quietStop.store(true, moRelaxed)
  joinThread(quietThread)
  quietRunning = false

proc initLiveMarkdownStream*(baseLabel: string): LiveMarkdownStream =
  LiveMarkdownStream(baseLabel: baseLabel, md: initMarkdownState(),
    streamT0: epochTime(), liveCol: 2)

proc currentLabel(s: LiveMarkdownStream, slurpedNow: int): string =
  liveLabel(s.baseLabel, slurpedNow)

proc utf8LenAt(s: string, i: int): int =
  let b = s[i].uint8
  if (b and 0x80'u8) == 0'u8: 1
  elif (b and 0xE0'u8) == 0xC0'u8: 2
  elif (b and 0xF0'u8) == 0xE0'u8: 3
  elif (b and 0xF8'u8) == 0xF0'u8: 4
  else: 1

proc captureMd(s: var LiveMarkdownStream, line: string,
               finish = false): string =
  let path = tempDir() / "3code_live_md_" & $getCurrentProcessId()
  let f = open(path, fmWrite)
  defer:
    try: removeFile(path) except OSError: discard
  if finish:
    discard finishMd(s.md, f)
  else:
    discard handleMdLine(s.md, line, f)
  f.flushFile
  close(f)
  result = readFile(path)

proc startLiveContent(started: var bool) =
  ## Tear the volatile footer chrome down for the first live row of a
  ## streamed item and restart the spinner so it keeps twirling through the
  ## streaming phase. Shared by the reply stream and the reasoning stream:
  ## reasoning opens a live stream before any reply content does, and both
  ## must enter from the same painted-footer state or the second start walks
  ## up the wrong geometry.
  if started: return
  let hadSpinnerFrame = spinnerFramePainted.load(moRelaxed)
  let oldFooter =
    if hadSpinnerFrame:
      currentSpinnerFooterFrame()
    else:
      footerFrame(fatPromptState)
  setSpinTicker("")
  let hadBufferedSubmit = bufferedSubmitTurn.load(moRelaxed)
  bufferedSubmitTurn.store(false, moRelaxed)
  stopSpinner(clearLiveFooter = false)
  # Quiesce the GUI thread across the footer teardown + content start so it
  # can't repaint the footer between prepareAssistantContentStart (which
  # erases the footer area) and the first `renderLiveContent` (which anchors
  # the partial + new footer). A stray repaint in that window leaves a gap
  # row in scrollback. With one thread, this is the race closure: only the
  # GUI thread paints `renderFooter`, and it is stopped here, so
  # `prepareAssistantContentStart`'s `walkUp` reads a `paintedFooterRows`
  # no background thread can mutate.
  discard stopBarTick()
  termengine.prepareAssistantContentStart(
    inputThreadRunning,
    inputEditor,
    oldFooter,
    hadBufferedSubmit,
    flush = false)
  started = true
  # Restart the spinner so it keeps twirling through the streaming phase.
  # The guiLoop's amSpinner paint path paints the tracked live-content rows
  # + the animated footer as one composite (repaintLiveContent), so it can
  # no longer clobber the streaming partial the controller wrote. This
  # closes the mid-stream-stall gap: a provider that pauses between chunks
  # still shows a rotating spinner, instead of a frozen static bar.
  startSpinner("")

proc startContent(s: var LiveMarkdownStream, slurpedNow: int) =
  startLiveContent(s.started)

proc suppressLiveAssistantStream(): bool =
  ## Streaming assistant text writes to the scrollback area while the live
  ## editor occupies the fat-prompt rows below. Both are serialized by the
  ## terminal write lock, and the caret is hidden for the whole turn, so the
  ## only real conflict would be an editor redraw landing on a content row.
  ## The redraw path (`reserveEditorFooterForRedraw` + `renderFooter`) paints
  ## only the reserved footer rows, never the scrollback, so streaming is safe
  ## alongside a live editor. Returning false unconditionally lets every
  ## provider's content flow to the screen as it arrives instead of being
  ## held back and dumped at end of turn.
  false

proc trailingPartialMarker(line: string): int =
  ## Start index of a trailing `[checkpoint N` still mid-stream, or -1.
  ## Unlike `stripCheckpointMarkers` (which only matches complete markers),
  ## a marker whose bytes have only partly arrived must already count as
  ## invisible: painting it puts harness bookkeeping on screen for one
  ## chunk, then erases it at commit - the visible flash this helper exists
  ## to prevent. A suffix hides while it can still grow into a marker: a
  ## prefix of `CheckpointOpen` (down to a bare `[`), or `CheckpointOpen`
  ## followed by only digits (closing ']' not arrived yet). Prose like
  ## "[checkpoints]" stops matching the digit run, so it never hides.
  ## `CheckpointOpen` is display's exported constant so this rule and the
  ## commit-side `cutPartialTrailingMarker` cannot drift apart again.
  const Open = CheckpointOpen
  var i = line.len
  while i > 0:
    dec i
    if line[i] != '[': continue
    let tail = line[i .. ^1]
    if tail.len < Open.len:
      if Open.startsWith(tail): return i
    elif tail.startsWith(Open):
      var j = i + Open.len
      while j < line.len and line[j] in {'0'..'9'}: inc j
      if j >= line.len: return i
  -1

proc pendingVisibleText(s: LiveMarkdownStream): string =
  ## What of the pending line would actually paint: complete markers
  ## stripped (as at commit) plus a still-streaming trailing marker held
  ## back. Shared by the partial painter and the commit so a line can
  ## never flash on screen and then vanish, or vice versa.
  result = stripCheckpointMarkers(s.pendingLine)
  let cut = trailingPartialMarker(result)
  if cut >= 0:
    result.setLen(cut)

proc partialContentRows(s: LiveMarkdownStream): seq[string] =
  ## The volatile row(s) for the in-progress line: the bullet on the first
  ## emitted line, then the inline-markdown-rendered pending text wrapped to
  ## the terminal width. These rows are live chrome (erased/rewritten each
  ## chunk) until a newline commits them to real scrollback. A line that
  ## carries only checkpoint bookkeeping paints nothing (no bare bullet
  ## row); see `commitPendingLine`.
  let termW = max(1, try: termui.terminalWidth() except CatchableError: 80)
  let bodyW = max(1, termW - 2)
  let vis = s.pendingVisibleText()
  if vis.strip.len == 0:
    # Marker-only (harness tag or model echo): nothing to paint, not even
    # a bare bullet row.
    return
  let styled = assistantTextBytes(applyInlineMd(vis))
  if s.md.firstEmit:
    let chunks = wrapAnsi(styled, bodyW)
    if chunks.len == 0:
      result.add "\u25CF "
    else:
      for k, chunk in chunks:
        if k == 0:
          result.add AssistantTextStyle & "\u25CF " & Reset & chunk
        else:
          result.add "  " & chunk
  else:
    let chunks = wrapAnsi(styled, bodyW)
    if chunks.len == 0:
      result.add "  "
    else:
      for chunk in chunks:
        result.add "  " & chunk

proc renderPendingPartial(s: var LiveMarkdownStream, slurpedNow: int) =
  ## Paint the accumulating `pendingLine` as volatile live content so text
  ## flows as fast as chunks arrive, instead of being held back until a
  ## newline. The partial rows are erased and rewritten each chunk (they are
  ## live chrome, not scrollback); at a newline `commitPendingLine` sends the
  ## line through the block-level markdown renderer to real scrollback, so
  ## fences/tables/word-wrap match replay exactly. A line with no visible
  ## text (checkpoint bookkeeping still streaming in) bails before
  ## `startContent`: painting empty rows and tearing down the footer for
  ## them would leave the engine's gap bookkeeping desynced from the
  ## physical screen.
  if s.pendingVisibleText().strip.len == 0: return
  s.startContent(slurpedNow)
  emitFatPromptEvent setBarEvent(s.currentLabel(slurpedNow))
  # Use currentFrameFromModel() (not footerFrame(fatPromptState)) so the
  # footer the controller paints matches the one the guiLoop's amSpinner
  # path repaints every 80ms. During streaming the model is in amSpinner
  # mode; footerFrame(fatPromptState) would produce a static token-bar frame
  # (no glyph), which flickers against the guiLoop's animated spinner frame.
  termengine.renderLiveContent(s.partialContentRows(),
    currentFrameFromModel(), inputThreadRunning, inputEditor,
    currentTermW())
  s.partialActive = true

proc noteLiveProse(rendered: string) =
  ## Record a streamed reply row in the rebreak journal at the messages
  ## length it is valid at: the reply message takes that slot when the
  ## stream ends, which retires the record so the message renders those
  ## rows instead of a duplicate.
  if inputMessages != nil:
    termengine.noteLiveProseTail(rendered, inputMessages[].len)

proc commitBlankLine(s: var LiveMarkdownStream) =
  ## Commit one blank paragraph-break row to real scrollback. The row
  ## itself is painted by the next line's item separator; dropping
  ## `committedLine` here is what arms it.
  s.committedLine = false
  let blank = assistantTextBytes("")
  commitTranscriptBytes(blank)
  noteLiveProse(blank)
  termengine.clearLiveContent()
  s.partialActive = false

proc commitPendingLine(s: var LiveMarkdownStream, slurpedNow: int) =
  ## Commit the accumulated `pendingLine` to real scrollback through the
  ## block-level markdown renderer. `appendTranscript` walks up past the
  ## volatile partial (still tracked in the engine) to erase it, writes the
  ## committed render, and re-anchors the footer; then the partial tracking
  ## is cleared so the next line starts fresh. A deferred paragraph break
  ## (`pendingBlank`) is flushed first so interior blank rows land in order.
  if s.pendingBlank:
    s.pendingBlank = false
    s.commitBlankLine()
  # What actually paints is what commits: complete markers stripped and a
  # still-streaming trailing marker held back, exactly as the partial
  # painter did (or the bytes would appear at commit that never showed
  # mid-stream, or the reverse).
  let stripped = s.pendingVisibleText()
  if stripped.strip.len == 0:
    # Marker-only line (harness tag or model echo): nothing to paint.
    # The line ends here, so the accumulated text is discarded; keeping
    # it in pendingLine would glue it to the next line's prose. The
    # markdown state is untouched, so `firstEmit` still holds and the
    # first visible line keeps its bullet.
    s.pendingLine = ""
    return
  let isFirstLine = s.md.firstEmit
  let body = s.captureMd(stripped)
  s.pendingLine = ""
  let rendered =
    if isFirstLine and body.len > 0:
      assistantTextBytes(AssistantTextStyle & "\u25CF " & Reset & body)
    else:
      assistantTextBytes(body)
  # A line can commit straight to scrollback without the volatile partial
  # painter ever having run (every chunk boundary fell on invisible
  # marker text). Content IS streaming to the screen, so `started` must
  # flip here: the api hook relays it as contentStarted, and a false
  # would make the turn loop commit the whole reply again at end of turn
  # (duplicating the streamed prose under a fresh bullet).
  s.startContent(slurpedNow)
  commitTranscriptBytes(rendered, flushWithPrevious = s.committedLine)
  noteLiveProse(rendered)
  s.committedLine = true
  termengine.clearLiveContent()
  s.partialActive = false

proc feedContent*(s: var LiveMarkdownStream, chunk: string, slurpedNow: int) =
  if chunk.len == 0: return
  if suppressLiveAssistantStream(): return
  termui.withTerminalWriteLock:
    # Drop leading blank lines before the first real content so model
    # padding never renders as blank rows above the answer. Once content
    # has started, blank lines are paragraph breaks handled by the
    # `pendingBlank` coalescing below (interior breaks commit, trailing
    # breaks are dropped at `finishContent`).
    var chunk = chunk
    # Only the reply's leading padding is dropped: `started` flips on the
    # first visible paint/commit. The markdown state's `firstEmit` is not
    # that signal - a reply that opens with a fenced block (or any other
    # buffered construct) leaves it true while the block streams, so keying
    # the strip on it ate every newline of the block, glued the lines into
    # one, and committed nothing (the glued text parsed as an unclosed
    # fence): the streamed body flashed as live content and then vanished,
    # leaving only the token receipt.
    if not s.started:
      while chunk.len > 0 and (chunk[0] == '\n' or chunk[0] == '\r'):
        chunk.delete 0 .. 0
    var data = s.utf8Pending & chunk
    s.utf8Pending = ""
    var i = 0
    while i < data.len:
      if data[i] == '\n':
        if s.pendingLine.len == 0 and not s.md.firstEmit:
          # Bare newline with no accumulated text: a paragraph break.
          # Defer it as `pendingBlank` rather than committing at once,
          # so a trailing run of newlines never commits blank rows that
          # the receipt/separator would then have to delete. The break
          # is flushed by the next `commitPendingLine` (real content) or
          # dropped at `finishContent`.
          s.pendingBlank = true
        else:
          s.commitPendingLine(slurpedNow)
        inc i
      else:
        let charLen = utf8LenAt(data, i)
        if i + charLen > data.len:
          s.utf8Pending = data[i .. ^1]
          break
        s.pendingLine.add data[i ..< i + charLen]
        i += charLen
    if s.pendingLine.len > 0:
      s.renderPendingPartial(slurpedNow)
    stdout.flushFile()

proc finishContent*(s: var LiveMarkdownStream, slurpedNow: int) =
  if suppressLiveAssistantStream(): return
  if s.utf8Pending.len > 0:
    s.pendingLine.add s.utf8Pending
    s.utf8Pending = ""
  if s.pendingLine.len > 0:
    s.commitPendingLine(slurpedNow)
  # Drop a deferred trailing paragraph break: it was only meaningful if
  # more content followed. Keeping it would commit a blank row the
  # receipt/separator would have to compensate for.
  s.pendingBlank = false
  discard s.captureMd("", finish = true)
  if s.partialActive:
    termengine.clearLiveContent()
    s.partialActive = false

type LiveReasoningStream* = object
  ## Incremental renderer for the model's reasoning ("thinking") while the
  ## `show_reasoning` setting is on: a scrollback item streamed the way a
  ## reply is, instead of the default ticker scrub. Reasoning is scratch
  ## prose that routinely carries unbalanced fences and tables, so - unlike
  ## `LiveMarkdownStream` - it gets no markdown walk: each source line is
  ## wrapped plain and committed in the muted tier under `ReasoningIcon`.
  ## The commit shape is the one `renderReasoningBytes` reproduces, so a
  ## resumed replay of the session log's `reasoning` record is byte-identical
  ## to how it streamed live.
  baseLabel: string
  started: bool
  ## Bytes of the accumulated text already folded in. The provider hook hands
  ## over the WHOLE accumulated reasoning on every delta (`api.nim` appends
  ## before firing), so the new tail is the suffix past this.
  seenLen: int
  ## The source line still growing. It paints as volatile chrome until a line
  ## break commits it, the same split `feedContent` keeps between its
  ## `pendingLine` and the scrollback commit.
  line: string
  utf8Pending: string
  ## A `\r` ended the previous line: swallow the `\n` of a `\r\n` pair so it
  ## cannot read as an extra blank line. `splitLines` treats the pair as one
  ## break, and the replay walk must see the same lines.
  skipLf: bool
  ## Interior blank source lines coalesce here and flush as the item's
  ## separator on the next committed line; trailing ones are dropped at
  ## `finishReasoning`.
  pendingBlank: bool
  ## True when the previous commit owns the row above, so this line joins it
  ## flush (a line break inside one item is not a paragraph break). Clearing
  ## it arms the separator a deferred blank asked for.
  committedLine: bool
  ## True once any row of this item reached scrollback.
  committedAny: bool
  partialActive: bool

var apiReasoningStream: LiveReasoningStream
  ## The live reasoning item for the call in flight: reset by `apiBeforeCall`,
  ## fed the accumulated text by `apiReasoningDelta`, closed by
  ## `finishReasoning` when the reasoning ends or the call returns.

proc initLiveReasoningStream*(baseLabel: string): LiveReasoningStream =
  LiveReasoningStream(baseLabel: baseLabel)

proc reasoningBodyW(): int =
  ## The wrap budget `renderReasoningBytes` uses. Deliberately the same
  ## expression rather than `currentTermW`: a width probe that fails must fall
  ## back identically on both surfaces or the live rows and the replayed rows
  ## wrap differently.
  let termW = try: termui.terminalWidth() except CatchableError: 80
  max(20, termW - 2)

proc reasoningRows(s: LiveReasoningStream; line: string): seq[string] =
  ## The rows one source line renders as: wrapped plain at the item's budget,
  ## the marker on the item's very first row and the two-space continuation
  ## indent on every later one, each muted. Mirrors the row walk in
  ## `renderReasoningBytes` row for row, which is what makes the commit and
  ## the replay agree.
  var firstRow = not s.committedAny
  for chunk in wrapAnsi(line, reasoningBodyW()):
    let prefix = if firstRow: ReasoningIcon & " " else: "  "
    firstRow = false
    result.add GreyFg & prefix & chunk & Reset

proc commitReasoningLine(s: var LiveReasoningStream) =
  ## Commit the completed `line` to real scrollback. A deferred paragraph
  ## break is realized by joining this line to a fresh separator
  ## (`committedLine` cleared) rather than by committing a blank row of its
  ## own: the row the engine writes between two items is empty and unstyled,
  ## which is exactly the blank row `renderReasoningBytes` emits.
  if s.pendingBlank:
    s.pendingBlank = false
    s.committedLine = false
  let line = s.line
  s.line = ""
  let rendered = s.reasoningRows(line).join("\r\n")
  # A line can commit without the volatile partial ever having painted (every
  # chunk boundary fell on a line break). The item HAS started streaming, so
  # the footer teardown has to happen here too.
  startLiveContent(s.started)
  commitTranscriptBytes(rendered, flushWithPrevious = s.committedLine)
  s.committedLine = true
  s.committedAny = true
  reasoningStreamedLive = true
  termengine.clearLiveContent()
  s.partialActive = false

proc renderReasoningPartial(s: var LiveReasoningStream, slurpedNow: int) =
  ## Paint the growing line as volatile live content so reasoning flows as
  ## fast as its deltas arrive. These are the rows `commitReasoningLine` will
  ## write (same wrap, same marker, same style), so nothing shifts when the
  ## line break lands. A line with no visible text bails before
  ## `startLiveContent`: tearing the footer down for rows that would paint
  ## nothing leaves the engine's gap bookkeeping desynced from the screen.
  if s.line.strip.len == 0: return
  startLiveContent(s.started)
  emitFatPromptEvent setBarEvent(liveLabel(s.baseLabel, slurpedNow))
  termengine.renderLiveContent(s.reasoningRows(s.line),
    currentFrameFromModel(), inputThreadRunning, inputEditor,
    currentTermW())
  s.partialActive = true

proc feedReasoning*(s: var LiveReasoningStream, reasoning: string;
                    slurpedNow: int) =
  ## Fold newly arrived reasoning into the live scrollback item. Complete
  ## source lines commit; the line still growing stays volatile chrome, the
  ## same way `feedContent` streams a reply.
  if reasoning.len <= s.seenLen: return
  let delta = reasoning[s.seenLen .. ^1]
  s.seenLen = reasoning.len
  termui.withTerminalWriteLock:
    var data = s.utf8Pending & delta
    s.utf8Pending = ""
    var i = 0
    while i < data.len:
      let ch = data[i]
      if s.skipLf:
        s.skipLf = false
        if ch == '\n':
          inc i
          continue
      if ch == '\n' or ch == '\r':
        if s.line.strip.len == 0:
          # A blank source line is a paragraph break once the item has rows
          # of its own; before that it is leading padding and falls.
          if s.committedAny: s.pendingBlank = true
          s.line = ""
        else:
          s.commitReasoningLine()
        s.skipLf = ch == '\r'
        inc i
      else:
        let charLen = utf8LenAt(data, i)
        if i + charLen > data.len:
          # Multi-byte character split across deltas: hold the tail until the
          # next delta completes it, so a truncated sequence never reaches the
          # wrapper.
          s.utf8Pending = data[i .. ^1]
          break
        s.line.add data[i ..< i + charLen]
        i += charLen
    if s.line.len > 0:
      s.renderReasoningPartial(slurpedNow)
    stdout.flushFile()

proc finishReasoning*(s: var LiveReasoningStream) =
  ## Close the live reasoning item: the model started its reply or the call
  ## returned, so the line still growing commits as the item's last row. A
  ## deferred paragraph break is dropped - it only meant anything if more
  ## reasoning followed, and committing it would leave a blank row the next
  ## item's separator would then double.
  if s.utf8Pending.len > 0:
    s.line.add s.utf8Pending
    s.utf8Pending = ""
  if s.line.len > 0:
    if s.line.strip.len == 0:
      s.line = ""
    else:
      s.commitReasoningLine()
  s.pendingBlank = false
  if s.partialActive:
    termengine.clearLiveContent()
    s.partialActive = false

when defined(posix):
  var
    cancelWatcherStop: Atomic[bool]
    cancelWatcherThread: Thread[void]
    cancelWatcherActive: bool
    cancelOrigTermios: Termios
    cancelOrigTermiosValid: bool

  proc restoreCancelTermios*() {.noconv, gcsafe.} =
    if cancelOrigTermiosValid:
      discard tcSetAttr(0.cint, TCSANOW, addr cancelOrigTermios)
      cancelOrigTermiosValid = false

  proc cancelWatcherLoop() {.thread, nimcall.} =
    while not cancelWatcherStop.load(moRelaxed):
      var pfd: TPollfd
      pfd.fd = 0.cint
      pfd.events = POLLIN
      let r = poll(addr pfd, 1.Tnfds, 100.cint)
      if r > 0 and (pfd.revents and POLLIN) != 0:
        var buf: array[64, char]
        let n = posix.read(0.cint, addr buf[0], buf.len)
        if n > 0:
          {.cast(gcsafe).}:
            if stashTypedBytes(addr buf, n.int, cancelWatchSnapshot):
              requestTurnInterrupt("api-cancel-watcher")
              restoreCancelTermios()
              return

  proc drainCancelInput() =
    if isatty(0.cint) == 0: return
    while true:
      var pfd: TPollfd
      pfd.fd = 0.cint
      pfd.events = POLLIN
      let r = poll(addr pfd, 1.Tnfds, 0.cint)
      if r <= 0 or (pfd.revents and POLLIN) == 0:
        break
      var buf: array[64, char]
      let n = posix.read(0.cint, addr buf[0], buf.len)
      if n <= 0:
        break
      {.cast(gcsafe).}:
        discard stashTypedBytes(addr buf, n.int, cancelWatchSnapshot)

  proc startCancelWatcher() =
    if cancelWatcherActive: return
    if isatty(0.cint) == 0: return
    var t: Termios
    if tcGetAttr(0.cint, addr t) != 0: return
    cancelOrigTermios = t
    cancelOrigTermiosValid = true
    t.c_lflag = t.c_lflag and not Cflag(ICANON or ECHO or ISIG)
    t.c_cc[VMIN] = 0.char
    t.c_cc[VTIME] = 0.char
    if tcSetAttr(0.cint, TCSANOW, addr t) != 0:
      cancelOrigTermiosValid = false
      return
    cancelWatcherStop.store(false, moRelaxed)
    createThread(cancelWatcherThread, cancelWatcherLoop)
    cancelWatcherActive = true

  proc stopCancelWatcher() =
    if not cancelWatcherActive: return
    cancelWatcherStop.store(true, moRelaxed)
    joinThread(cancelWatcherThread)
    cancelWatcherActive = false
    drainCancelInput()
    if cancelOrigTermiosValid:
      restoreCancelTermios()
else:
  proc startCancelWatcher() = discard
  proc stopCancelWatcher() = discard
  proc restoreCancelTermios*() {.noconv.} = discard

proc installWizardVerifyCancel*(jobDone: proc(): bool {.closure.};
                                cancelJob: proc() {.closure.}): bool =
  ## Watch stdin for Ctrl-C / ESC while a wizard runs a background job
  ## (provider verification). Between a wizard's `wizardReadLine` calls
  ## the input thread is parked on the wizard protocol, so without this
  ## watcher a blocking network probe swallows cancel keys (and echoes
  ## them into the next prompt). Mirrors `startCancelWatcher`: raw
  ## stdin, poll for 0x03/0x1b, cancel via `cancelJob`, drain + restore
  ## on the way out. Returns true when cancelled.
  when defined(posix):
    if isatty(0.cint) != 0:
      var orig, raw: Termios
      if tcGetAttr(0.cint, addr raw) == 0:
        orig = raw
        raw.c_lflag = raw.c_lflag and not Cflag(ICANON or ECHO or ISIG)
        raw.c_cc[VMIN] = 0.char
        raw.c_cc[VTIME] = 0.char
        if tcSetAttr(0.cint, TCSANOW, addr raw) == 0:
          defer:
            drainCancelInput()
            discard tcSetAttr(0.cint, TCSANOW, addr orig)
          while not jobDone():
            var pfd: TPollfd
            pfd.fd = 0.cint
            pfd.events = POLLIN
            let r = poll(addr pfd, 1.Tnfds, 50.cint)
            if r > 0 and (pfd.revents and POLLIN) != 0:
              var buf: array[64, char]
              let n = posix.read(0.cint, addr buf[0], buf.len)
              if n > 0:
                {.cast(gcsafe).}:
                  if stashTypedBytes(addr buf, n.int, cancelWatchSnapshot):
                    cancelJob()
                    return true
          return false
proc apiBeforeCall*(lastPromptTokens, window: int): string =
  let baseLabel = contextLabel(lastPromptTokens, window)
  result = baseLabel
  snapselect.resetPendingSnapDisplay()
  apiLiveStream = initLiveMarkdownStream(baseLabel)
  apiReasoningStream = initLiveReasoningStream(baseLabel)
  contentStreamedLive = false
  reasoningStreamedLive = false
  # A turn can end without `finishContent` clearing the volatile live-content
  # rows (interrupt before any content, a thrown error). Reset the engine's
  # tracker so a leftover from the previous turn can't corrupt this turn's
  # walk-up.
  termengine.clearLiveContent()
  setSpinTicker("")
  let startsAfterReceipt = followupStartsAfterReceipt
  followupStartsAfterReceipt = false
  termui.withTerminalWriteLock:
    if not startsAfterReceipt and not liveEditorFooterAnchored():
      stdout.write "\n"
      stdout.flushFile
  setSpinLabel(liveLabel(baseLabel, 0))
  startSpinner("")
  startQuietWatch()
  apiCancelWatcherStarted = inputEditor == nil
  if apiCancelWatcherStarted:
    startCancelWatcher()

proc apiAfterCall*() =
  # A tool-only turn (or an interrupted one) ends with the reasoning item still
  # open: close it here so its last growing line reaches scrollback before the
  # receipt paints over the volatile rows.
  apiReasoningStream.finishReasoning()
  stopQuietWatch()
  if apiCancelWatcherStarted:
    stopCancelWatcher()
    apiCancelWatcherStarted = false

proc apiSetStatusLabel*(label: string) =
  setSpinLabel(label)

proc apiProgress*(baseLabel: string; slurped: int) =
  setSpinLabel(liveLabel(baseLabel, slurped))

proc apiProviderActivity*() =
  markProviderActivity()

proc apiReasoningDelta*(reasoning, baseLabel: string; slurped: int;
                        contentStarted: bool) =
  if mirrorReasoningDelta != nil and reasoning.len > 0 and not contentStarted:
    mirrorReasoningDelta(reasoning)
  if showReasoningEnabled:
    # Reasoning is a scrollback item of its own, streamed the way a reply is.
    # That replaces the ticker scrub outright: the ticker row is never written
    # from reasoning in this mode (it stays reserved for retry countdowns and
    # live notices). The reply starting closes the item so its own stream owns
    # the volatile live-content rows next.
    if contentStarted:
      apiReasoningStream.finishReasoning()
    else:
      apiReasoningStream.feedReasoning(reasoning, slurped)
    requestTestSpinnerFrame()
    return
  let termW = try: termui.terminalWidth() except CatchableError: 80
  let budget = max(20, termW - 6)
  let tail =
    if reasoning.len > budget: reasoning[reasoning.len - budget .. ^1]
    else: reasoning
  var flat = newStringOfCap(tail.len)
  for ch in tail:
    flat.add(if ch == '\n' or ch == '\r': ' ' else: ch)
  setSpinTicker("  … " & flat)
  requestTestSpinnerFrame()

proc apiContentDelta*(chunk, baseLabel: string; slurped: int): bool =
  # Bare `3code snap`, Turn 1: the pending-snap control tag is held back
  # (across chunk boundaries) and never reaches the screen.
  let visible = snapselect.filterPendingSnapDelta(chunk)
  if mirrorContentDelta != nil and visible.len > 0:
    mirrorContentDelta(visible)
  # The reply beginning ends the reasoning item: `renderLiveContent` replaces
  # the engine's live rows wholesale, so an uncommitted reasoning line would
  # vanish under the first reply chunk.
  apiReasoningStream.finishReasoning()
  apiLiveStream.feedContent(visible, slurped)
  requestTestSpinnerFrame()
  apiLiveStream.started

proc apiContentFinished*(fullContent, baseLabel: string; slurped: int): bool =
  # Text the Turn-1 filter was still holding (a partial opener that turned
  # out to be ordinary text) shows now, before the reply is closed.
  let tail = snapselect.flushPendingSnapStream()
  if tail.len > 0:
    apiLiveStream.feedContent(tail, slurped)
  apiReasoningStream.finishReasoning()
  apiLiveStream.finishContent(slurped)
  if apiLiveStream.started:
    contentStreamedLive = true
  contentStreamedLive

proc apiTrimTrailingContent*(fullContent, baseLabel: string; slurped: int) =
  ## Append-only: the scrollback is never edited after commit. Earlier
  ## code deleted trailing blank rows that the live stream had already
  ## committed (`eraseRowsAbove`) to compensate for the model emitting
  ## `\n\n` at the end of its reply. That violated the append-only
  ## scrollback contract. Trailing blank lines are now suppressed at
  ## the source in `feedContent`/`finishContent`, so there is nothing
  ## to retract here.
  discard

proc apiAfterLiveContent*(baseLabel: string; slurped: int) =
  if apiLiveStream.liveBarBelow:
    termengine.syncWrite(moveToBarBelowBytes())
  setSpinLabel(liveLabel(baseLabel, slurped))
  startSpinner("")

proc apiFinalUsage*(usage: Usage; window, elapsed: int;
                    assistantContent: string; streamedLive: bool) =
  if mirrorFinalUsage != nil:
    mirrorFinalUsage(usage, window, elapsed)
  let label = tokenLineLabel(usage, window, elapsed)
  let hadTicker = fatPromptState.footer.ticker.len > 0
  setSpinTicker("")
  if streamedLive or assistantContent.strip.len == 0:
    emitFatPromptEvent clearTickerEvent()
    emitFatPromptEvent setBarEvent(label)
    if liveEditorFooterAnchored():
      termengine.renderFooter(footerFrame(fatPromptState),
                              inputThreadRunning, inputEditor,
                              currentTermW())
    else:
      let clearTicker =
        if hadTicker: "\r\x1b[1A\x1b[2K\r\n"
        else: ""
      termengine.syncWrite(clearTicker &
        barFooterBytes(label, currentTermW()))
  else:
    if hadTicker:
      emitFatPromptEvent clearTickerEvent()
    setBarPromptState(label)
  # Resting-label bookkeeping must survive the pendingHint this turn's
  # own receipt commit clears: usage-less turn ends repaint the bar from
  # it, so the idle bar keeps the latest numbers instead of vanishing.
  emitFatPromptEvent setPendingHintEvent(usage, window, elapsed)
  emitFatPromptEvent setRestingLabelEvent(contextLabel(usage.promptTokens,
                                                        window))
  if window > 0 and usage.promptTokens.float > 0.7 * window.float and
     usage.promptTokens.float <= SummarizeThresholdFrac * window.float:
    let notice = GreyFg &
      &"  · context at {humanTokens(usage.promptTokens)}/{humanTokens(window)} — auto-summarization will fire near {humanTokens(int(SummarizeThresholdFrac * window.float))}; :summarize to act now" &
      Reset & "\r\n"
    termengine.noteNonMessageTail(notice, journalAnchorMessagesLen)
    commitTranscriptBytes(notice, true)

proc commitTurnEndNotice*(bytes: string) =
  ## Commit a turn-end harness line (no-usage elapsed, interrupt, fatal
  ## error, empty-reply exhaustion, flail abort) as the turn's final
  ## scrollback item, then rest the bar at the last-known context label.
  ## These turn ends never arm `pendingHint`, so the volatile live-stream
  ## label they leave on the bar is un-convertible: the next submit would
  ## erase it and paint no receipt in its place. Repainting the standard
  ## resting bar (same shape a successful turn leaves) inside
  ## `beforeRepaint` swaps that stale label for the latest real numbers;
  ## the next submit then consumes it exactly like any resting bar. A
  ## session with no usage yet has no resting label; that stays prompt-only.
  ## Journaled: turn-end lines live in scrollback only, so the rebreak
  ## window must replay their rows from the journal rather than the
  ## session messages.
  termengine.noteNonMessageTail(bytes, journalAnchorMessagesLen)
  commitTranscriptBytes(bytes, restoreEditor = true,
    beforeRepaint = proc() =
      if fatPromptState.footer.restingLabel.len > 0:
        emitFatPromptEvent setBarEvent(fatPromptState.footer.restingLabel)
      else:
        emitFatPromptEvent clearBarEvent())

proc apiNoUsage*(elapsed: int) =
  commitTurnEndNotice(&"  · {elapsed}s\r\n")

proc apiRetryNotice*(msg: string) =
  if mirrorRetryNotice != nil and msg.len > 0:
    mirrorRetryNotice(msg)
  ## Retry notices no longer commit to scrollback: the message is printed
  ## once on the live notice row (the ticker row above the token bar) and
  ## dynamically replaced with the latest message. The `retryWait` hook
  ## that follows every notice carries the same text plus the countdown
  ## and drives that row. Kept as a hook so headless frontends still
  ## receive the notice event.
  discard msg

proc installApiStreamHooks*() =
  setApiStreamHooks(ApiStreamHooks(
    beforeCall: apiBeforeCall,
    afterCall: apiAfterCall,
    progress: apiProgress,
    setStatusLabel: apiSetStatusLabel,
    startSpinner: startSpinner,
    stopSpinner: proc() = stopSpinner(clearLiveFooter = false),
    providerActivity: apiProviderActivity,
    reasoningDelta: apiReasoningDelta,
    contentDelta: apiContentDelta,
    contentFinished: apiContentFinished,
    trimTrailingContent: apiTrimTrailingContent,
    afterLiveContent: apiAfterLiveContent,
    finalUsage: apiFinalUsage,
    noUsage: apiNoUsage,
    retryNotice: apiRetryNotice,
    retryWait: proc(label: string; remainingS: int) =
      setAnimRetryWait(label, remainingS),
    retryWaitTick: proc(remainingS: int) =
      setAnimRetryRemaining(remainingS),
    retryWaitClear: proc() =
      clearAnimRetryWait()))

# ---------- Headless (library) stream hooks ----------
#
# A library session drives `runTurns` with no terminal: engine output is
# gated off (termengine.engineOutputEnabled = false) and these hooks replace
# the terminal rendering with plain callbacks. Lifecycle rendering still
# flows through `commitTranscriptBytes`, which termengine forwards to
# `headlessTranscriptHook` when output is disabled, so tool results and
# notices reach the embedder through one channel.

type
  HeadlessStreamHooks* = object
    ## Callbacks a library frontend provides. All optional; nil means the
    ## event is dropped. `contentFinished` returns the full assistant text
    ## of the model call; `finalUsage` carries per-call token usage.
    contentDelta*: proc(chunk: string) {.closure.}
    reasoningDelta*: proc(text: string) {.closure.}
    contentFinished*: proc(fullContent: string) {.closure.}
    finalUsage*: proc(usage: Usage; elapsed: int) {.closure.}
    retryNotice*: proc(msg: string) {.closure.}

var headlessStreamHooks*: HeadlessStreamHooks

proc installApiHeadlessHooks*(hooks: HeadlessStreamHooks) =
  ## Swap the terminal-bound api stream hooks for headless callbacks.
  ## Pair with `termengine.engineOutputEnabled = false`. Restoring the
  ## terminal path is `installApiStreamHooks()` + re-enabling output.
  headlessStreamHooks = hooks
  setApiStreamHooks(ApiStreamHooks(
    beforeCall: proc(lastPromptTokens, window: int): string =
      contextLabel(lastPromptTokens, window),
    afterCall: nil,
    progress: nil,
    setStatusLabel: nil,
    startSpinner: nil,
    stopSpinner: nil,
    providerActivity: markProviderActivity,
    reasoningDelta: proc(reasoning, baseLabel: string; slurped: int;
                         contentStarted: bool) =
      (if headlessStreamHooks.reasoningDelta != nil:
        headlessStreamHooks.reasoningDelta(reasoning)),
    contentDelta: proc(chunk, baseLabel: string; slurped: int): bool =
      let visible =
        if headlessStreamHooks.contentDelta != nil:
          snapselect.filterPendingSnapDelta(chunk)
        else: chunk
      if visible.len > 0 and headlessStreamHooks.contentDelta != nil:
        headlessStreamHooks.contentDelta(visible)
      true,
    contentFinished: proc(fullContent, baseLabel: string;
                          slurped: int): bool =
      let tail = snapselect.flushPendingSnapStream()
      if tail.len > 0 and headlessStreamHooks.contentDelta != nil:
        headlessStreamHooks.contentDelta(tail)
      if headlessStreamHooks.contentFinished != nil:
        headlessStreamHooks.contentFinished(fullContent)
      # Report "not streamed live" so runTurns commits the final text
      # through the transcript hook (the terminal path returns true here
      # only when its live renderer already painted every byte; a nil
      # contentDelta consumer would otherwise lose the reply entirely).
      headlessStreamHooks.contentDelta != nil,
    trimTrailingContent: nil,
    afterLiveContent: nil,
    finalUsage: proc(usage: Usage; window, elapsed: int;
                     assistantContent: string; streamedLive: bool) =
      (if headlessStreamHooks.finalUsage != nil:
        headlessStreamHooks.finalUsage(usage, elapsed)),
    noUsage: nil,
    retryNotice: proc(msg: string) =
      (if headlessStreamHooks.retryNotice != nil:
        headlessStreamHooks.retryNotice(msg))))
var onInputThread {.threadvar.}: bool
  ## True on the persistent prompt's own thread: a handoff started there
  ## (Alt+E, a mid-turn `:goal edit`) needs no park - that thread is the
  ## one running the editor, so it is not polling stdin itself.

when defined(posix):
  proc exitWithoutFlush(code: cint) {.importc: "_exit", header: "<unistd.h>".}

  proc runTerminalClient(command: string; stdoutFd: cint): int =
    ## Run `command` as the terminal's foreground client, with stdout handed
    ## back to `stdoutFd`: by now the parent's stdout is the handoff buffer
    ## (`termui.beginHandoffOutput`), so the child must be given the terminal
    ## instead of inheriting it. Returns the shell's exit status, 128 + the
    ## signal when something killed it - the shape `execShellCmd` reports,
    ## which the editor paths print as "editor exited with status N".
    ## Only async-signal-safe calls run between fork and exec.
    let pid = fork()
    if pid == 0:
      discard dup2(stdoutFd, STDOUT_FILENO)
      discard execl("/bin/sh", "sh", "-c", command.cstring, nil)
      exitWithoutFlush(127)
    var status: cint
    while waitpid(pid, status, 0) < 0:
      if errno != EINTR:
        return -1
    if WIFEXITED(status): WEXITSTATUS(status)
    elif WIFSIGNALED(status): 128 + WTERMSIG(status)
    else: -1

proc runInHandoffTerminal*(command: string): int {.gcsafe.} =
  ## Run `command` (an $VISUAL/$EDITOR invocation) as the terminal's only
  ## client and return its exit status. While it runs the input thread is
  ## parked (it would otherwise poll the same stdin and repaint over the
  ## editor), stdin is back in cooked mode with bracketed paste and the
  ## kitty keyboard protocol off (the editor wants plain keys: a protocol
  ## it does not know arrives as stray escapes and commands), the cursor
  ## is shown, and SIGINT is ignored: Ctrl-C in the editor goes to the
  ## whole foreground process group, and the interrupt hook would
  ## otherwise cancel the running turn or quit at the prompt afterwards.
  ## The screen goes with the terminal: `termui.beginHandoffOutput` points
  ## stdout at a buffer, so a turn streaming behind the editor paints into
  ## it instead of over the editor's screen, and the buffer is replayed the
  ## moment the editor exits.
  inputEditorHandoff.store(true, moRelease)
  setControlCHook(proc() {.noconv.} = discard)
  try:
    if not onInputThread and inputThreadRunning:
      # Give an in-flight keystroke (echo, repaint) time to finish before
      # the editor draws; bounded, since a thread that already exited
      # would never ack.
      inputEditorParked.store(false, moRelease)
      let deadline = epochTime() + 1.0
      while not inputEditorParked.load(moAcquire) and epochTime() < deadline:
        sleep(2)
    when defined(posix):
      # Suspend raw mode so the editor sees a cooked terminal: snapshot the
      # current (raw) mode, restore the cooked original, run the editor,
      # then re-apply the raw snapshot. The cooked snapshot itself must
      # survive: it is what exit cleanup restores, and overwriting it with
      # the raw mode here left the shell in no-echo mode after :q.
      var raw: Termios
      let haveRaw = tcGetAttr(STDIN_FILENO.cint, addr raw) == 0
      let hadCookedSnapshot = inputOrigTermiosValid
      restoreInputTermios()
      # The editor owns the screen from here: the modes go off first, then
      # stdout is pointed at the handoff buffer so no render thread can
      # paint over the editor, and the frames painted meanwhile are
      # replayed in order once the editor is gone.
      var handoff = termui.beginHandoffOutput(
        "\x1b[?2004l\x1b[?25h" & minline.kittyKeyboardOff)
      termui.withTerminalLockDroppedForJoin:
        result =
          if handoff.active: runTerminalClient(command, handoff.savedFd)
          else: execShellCmd(command)
      termui.finishHandoffOutput(handoff,
        "\x1b[?2004h\x1b[?25l" & minline.kittyKeyboardOn)
      # TCSANOW, not TCSADRAIN: the drain waits for the child's output to
      # reach the pty, and on macOS the replay write above can still be
      # in flight in the line discipline when this runs, so the raw
      # restore lands seconds late (the prompt sits cooked while idle).
      # The snapshot was taken from this same terminal, so applying it
      # now cannot discard input that has not arrived yet.
      if haveRaw: discard tcSetAttr(STDIN_FILENO.cint, TCSANOW, addr raw)
      inputOrigTermiosValid = hadCookedSnapshot
      recordRawMode()
    else:
      let h = getStdHandle(STD_INPUT_HANDLE)
      var rawMode: int32 = 0
      discard getConsoleMode(h, addr rawMode)
      let hadCookedSnapshot = inputOrigConsoleModeValid
      restoreInputTermios()
      var handoff = termui.beginHandoffOutput(
        if stdout.isatty: "\x1b[?2004l" else: "")
      termui.withTerminalLockDroppedForJoin:
        result = execShellCmd(command)
      termui.finishHandoffOutput(handoff,
        if stdout.isatty: "\x1b[?2004h" else: "")
      discard setConsoleMode(h, minline.consoleRawInputMode(rawMode))
      inputOrigConsoleModeValid = hadCookedSnapshot
  finally:
    installInterruptHook()
    inputEditorParked.store(false, moRelease)
    inputEditorHandoff.store(false, moRelease)

proc editBufferInExternalEditor(ed: var minline.LineEditor) =
  ## Alt+E / Ctrl+X Ctrl+E: copy the prompt buffer to a temp file, hand the
  ## terminal back to $VISUAL/$EDITOR, then replace the buffer with the
  ## edited text. The editor string is passed through the shell unquoted,
  ## like git: `VISUAL="code -w"` must reach the shell as flags.
  let tmpFile = tempDir() / ("3code_edit_" & $getCurrentProcessId())
  writeFile(tmpFile, ed.line.text)
  defer: removeFile(tmpFile)
  when defined(posix):
    discard chmod(tmpFile.cstring, 0o600)
  discard runInHandoffTerminal(termui.editorCommand(tmpFile))
  let edited = try: readFile(tmpFile) except CatchableError: ""
  var text = edited
  if text.endsWith("\n"):
    text.setLen(text.len - 1)
  if text != ed.line.text:
    if ed.attachments.len > 0:
      ed.write "\a"  # external text cannot preserve attachment identity
    else:
      ed.changeLine(text)
  minline.fullRedraw(ed)

proc clearDraftSidecar() =
  ## The buffer's line was just sent, so the draft sidecar that shadows it
  ## goes too: left on disk, a submitted line that ended at a sentence end
  ## (a `:goal ...` arm) restores into the next launch's prompt as if it
  ## were still an unsent draft. Both scopes go: which one a sidecar was
  ## written under depends on whether the `.3log` had committed content at
  ## that moment, and the send itself (the first turn's save, a `:clear`)
  ## flips that scope while the submit is still in flight. Input-thread
  ## context; a contended or missing session skips (the submit's own
  ## commit path is unaffected).
  {.cast(gcsafe).}:
    var sessionPtr: ptr Session = nil
    if tryAcquire(inputStateLock):
      try:
        sessionPtr = inputSession
      finally:
        release inputStateLock
    if sessionPtr == nil: return
    try: clearDraft(sessionPtr[])
    except CatchableError: discard

proc submissionEvent*(ed: var minline.LineEditor, echoRows = 0): InputEvent {.gcsafe.} =
  ## One submission contract for idle, queued, and defensive direct paths.
  ## Attachments make the buffer a prompt even when its caption starts with
  ## ':'; commands never carry image payloads.
  {.cast(gcsafe).}:
    let displayText = freshString(ed.line.text)
    if ed.attachments.len > 0 or not startsWithCommandPrefix(displayText):
      let submitted = ed.submissionDraft()
      InputEvent(kind: ieLine, text: submitted.text,
        displayText: displayText, attachments: submitted.attachments,
        echoRows: echoRows)
    else:
      InputEvent(kind: ieLine, text: displayText, displayText: displayText,
        echoRows: echoRows)

proc submitIdleLine(ed: var minline.LineEditor) {.gcsafe.} =
  ## Hand the editor's line to the controller as an idle submit, exactly
  ## as Enter does: recorded in history, pushed as a line event with its
  ## row count, the input thread parked until the controller drains it.
  ## Input-thread context (the editor's own submit hook, `show-last`).
  {.cast(gcsafe).}:
    # Capture text and fresh image bytes before any command cleanup or the
    # controller clears the editor. Labels remain in the echo; delivery, history
    # and the draft sidecar all use the stripped text. In particular, an
    # attachment-bearing ':q' caption
    # must not lose its image before submissionEvent classifies it.
    var event = submissionEvent(ed)
    let line = ed.line.text
    let historyText = ed.submissionText()
    let rows = minline.totalRows(line, ed.promptW,
                                 ed.contPromptW, max(2, ed.width))
    ed.line.position = line.len
    # Park the input thread so keystrokes don't append to the uncleared
    # editor before the controller drains this event.
    inputIdleLinePending.store(true, moRelease)
    # A command can block on the sandbox ask gate (an idle `:!`), and the
    # answer is a submitted `:a`/`:d`: the buffer must be empty the
    # moment typing resumes, or the answer lands appended to the command
    # text and never matches. Drop only the text: the row model stays for
    # the controller's echo commit walk-up over the rows the terminal
    # still shows.
    if event.attachments.len == 0 and startsWithCommandPrefix(line):
      ed.discardLiveAttachments()
      ed.line.text = ""
      ed.line.position = 0
      # A command is never a draft. The typed command's sidecar has to go
      # with the text: a `:goal ...` arm typed past a sentence end left it
      # on disk, and the next launch in this directory restored the arm as
      # the prompt, the goal statement showing up again.
      clearDraftSidecar()
    # The entry is recorded the moment the line leaves the buffer, from the
    # text captured above: on disk before the request goes out, so a request
    # that fails or times out still leaves it recallable after a restart.
    ed.historyAddEntry(historyText)
    # Publish last: the controller can release the park immediately.
    event.echoRows = rows
    pushInputEvent(event)

proc showLastKey(ed: var minline.LineEditor) {.gcsafe.} =
  ## Ctrl-O / Ctrl+6: `:show` as a key, the newest bash view expanded.
  ## A running call keeps the toggle the follow hint names: the press runs
  ## `:show` inline (follow the call live), and a press while that follow
  ## is already on collapses it back (`:unshow`). Otherwise - at the idle
  ## prompt, and mid-turn while no call runs (the turn streams its reply,
  ## or waits out a retry) - the newest finished bash block expands in
  ## place, through the controller (`expandTailBlock`): the block already
  ## on screen grows to every line, no echo, no second block. A draft in
  ## the editor goes to history first (Up recalls it): the commit clears
  ## the editor either way, and a stashed prefill would only resurface at
  ## the next prompt reset.
  {.cast(gcsafe).}:
    if ed.line.text.len > 0:
      ed.historyAdd()
      ed.clearLine()
      # Repaint the emptied rows now: the commit that follows walks up
      # over what the terminal shows, and a multi-row draft still shows.
      minline.fullRedraw(ed)
    if (inputTurnActive.load(moAcquire) or
        commandStatusActive.load(moAcquire)) and
        runningToolViewportIdx() > 0:
      if activeCommandHook != nil:
        activeCommandHook(
          if followIdx.load(moAcquire) > 0: ":unshow" else: ":show")
      return
    # Idle, or a turn that runs no call right now: the controller owns the
    # transcript and the rebreak renderer (the renderer reads the live
    # messages, which only the thread holding them may touch), so the key
    # hands the press over. A turn still streaming takes it at its next
    # in-turn beat (`deliverFinishedBtw`).
    requestTailExpand()

proc inputThreadProc() {.thread.} =
  ## Runs readline for the UI lifetime. Completed text is queued for the
  ## controller; during active turns the same editor keeps accepting buffered
  ## input for autosend.
  {.cast(gcsafe).}:
    if inputEditor == nil:
      return
    let edPtr = inputEditor
    onInputThread = true
    # Draft debounce state, owned by this thread (only it mutates the
    # buffer). `onMutate` arms a save as each key press changes the text;
    # the no-key-waiting paths in `getCh` below fire it once typing has
    # been quiet past DraftDebounceS and the buffer ends at a sentence
    # boundary (or is empty, which clears a stale sidecar).
    var draftArmed = false
    var draftLastKeyAt = 0.0
    proc maybeSaveDraft() =
      # Tick from the no-key-waiting paths in `getCh` below: fire the armed
      # save when the pause outlasts the debounce and the buffer ends at a
      # sentence boundary (or is empty, clearing a stale sidecar). A nil or
      # lock-contended session leaves it armed for the next tick.
      if not draftArmed: return
      let text = freshString(edPtr[].submissionText())
      if not draftSaveDue(draftArmed, epochTime() - draftLastKeyAt, text): return
      var sessionPtr: ptr Session = nil
      if tryAcquire(inputStateLock):
        try:
          sessionPtr = inputSession
        finally:
          release inputStateLock
      if sessionPtr == nil: return
      draftArmed = false
      try:
        saveDraft(sessionPtr[], text)
      except CatchableError:
        discard
    proc inputRunning(): bool =
      acquire inputStateLock
      try:
        result = not inputState.shutdown
      finally:
        release inputStateLock
    when defined(posix):
      let fd = STDIN_FILENO.cint
      var pendingInput: seq[int]
      var stdinEof = false
      var startupDrainDone = false
      proc fillPending(waitMs: cint): bool =
        if pendingInput.len > 0:
          return true
        # Bytes the cancel watcher read while the turn held stdin come
        # back here first, in arrival order.
        let stashed = takeStashedByte()
        if stashed >= 0:
          pendingInput.add stashed
          noteAskByte()
          return true
        if stdinEof:
          return false
        var pfd: Tpollfd
        pfd.fd = STDIN_FILENO
        pfd.events = POLLIN
        let r = poll(addr pfd, 1.Tnfds, waitMs)
        # A closed write-end of a pipe (e.g. the stdin pipe `execCmdEx`
        # hands a spawned `3code`) reports POLLHUP without POLLIN on some
        # kernels, so checking POLLIN alone skips the read and busy-loops.
        # Treat any readiness (POLLIN, POLLHUP, POLLERR) as "try to read";
        # read() itself disambiguates data from EOF (0) vs error (-1).
        if r <= 0 or (pfd.revents and (POLLIN or POLLHUP or POLLERR)) == 0:
          return false
        var ch: char
        let n = posix.read(fd, addr ch, 1)
        if n == 1:
          pendingInput.add ch.ord.int
          noteAskByte()
        elif n == 0:
          # poll() reports a closed/EOF fd (e.g. `/dev/null` stdin, a
          # daemonized process, or a closed PTY) as perpetually readable,
          # so without this latch `getCh` busy-loops on poll→read(0)
          # forever and never returns the -1 that signals EOF. Latch it:
          # stdin is at EOF for the process lifetime, so every later
          # `getCh` returns -1 and `readLineWith` raises EOFError.
          stdinEof = true
        result = pendingInput.len > 0

      let getCh: minline.GetChProc = proc(): int =
        while inputRunning():
          # An external editor owns stdin and the screen (runInHandoffTerminal):
          # stay parked - no poll, no repaint - until it exits, and say so
          # once, so the handoff knows the last in-flight keystroke is done
          # before the editor draws. Otherwise this thread would take the
          # editor's keys and paint the prompt over its screen.
          if inputEditorHandoff.load(moAcquire):
            inputEditorParked.store(true, moRelease)
            sleep(5)
            continue
          # Yield to a modal wizard if one is pending AND the wizard
          # hasn't actually started yet (i.e. the persistent prompt
          # is the active reader). The wizard's own readLineWith
          # sets `inputModalActive` and then runs under the same
          # `getCh` closure; we must NOT return the sentinel from
          # that inner call, or the wizard would cancel itself
          # before the user typed a thing.
          # Yield the persistent prompt while a wizard is pending.
          # The wizard branch at the top of the outer loop will run
          # its readLineWith; once it has picked the request up,
          # `wizardRequestPosted` is cleared and `inputModalActive`
          # is set, so the wizard's own getCh calls stop returning
          # the sentinel and the user can type into the wizard.
          if wizardRequestPosted.load(moAcquire):
            return minline.wizardSentinel
          # Drop escape sequences queued before the first readline
          # settled (an arrow pressed while the app was booting, or a
          # late terminal reply fragment). Without this drain a buffered
          # `ESC [ A` surfaces as historyPrevious and paints the last
          # history entry into the fresh prompt. The drain ends at the
          # first printable byte (real typed input is kept) or after
          # 500ms, so a user who intentionally holds an arrow at boot
          # still gets history recall once the prompt is live.
          if not startupDrainDone:
            let drainDeadline = epochTime() + 0.5
            var inSeq = false
            while epochTime() < drainDeadline:
              if pendingInput.len == 0:
                discard fillPending(25.cint)
              if pendingInput.len == 0: break
              if pendingInput[0] == 27:
                # Drop ESC; structural tail bytes are consumed below,
                # but only inside a sequence: the charset is hex-heavy
                # (OSC 11 `rgb:` replies), so an ungated drop eats a
                # typed `f` that opens the drain window.
                pendingInput.delete(0)
                inSeq = true
                continue
              if inSeq and structuralTailByte(pendingInput[0]):
                pendingInput.delete(0)
                continue
              break
            startupDrainDone = true
          # Park the persistent prompt (not the wizard) on a stale
          # idle-submit; see the protocol header for the lifecycle.
          if inputIdleLinePending.load(moAcquire) and
             not inputModalActive.load(moAcquire):
            sleep(5)
            continue
          if pendingInput.len > 0 or fillPending(200.cint):
            draftLastKeyAt = epochTime()
            result = pendingInput[0]
            pendingInput.delete(0)
            return
          # fillPending returned false: no key for a poll window, i.e. a
          # pause in typing. Tick the draft debounce — the armed save fires
          # here once the pause outlasts DraftDebounceS and the buffer ends
          # at a sentence boundary. Then, if stdin hit EOF, surface it as
          # -1 so readLineWith raises EOFError; otherwise it was just a
          # poll timeout / SIGWINCH, so keep looping.
          maybeSaveDraft()
          discard edPtr[].expireEditorNotice()
          if stdinEof:
            return -1
          # SIGWINCH is caught with SA_RESTART, so poll() is restarted
          # rather than returning EINTR. Detect the resize via the shared
          # flag on each poll cycle and surface it as IOError so readLineWith
          # redraws the editor and footer at the new geometry.
          if consumeResizePending():
            markResizePending()
            raise newException(IOError, "terminal resized")
          # SIGCONT is blocked, so a resume from an external suspend
          # (kill -TSTP from elsewhere, then fg) leaves it queued. Drain
          # it every cycle both to repaint (the shell scrolled the block
          # away while we were stopped) and to keep the stale signal from
          # satisfying a later Ctrl-Z sigwait before the stop happens.
          if drainPendingResume():
            markResizePending()
            raise newException(IOError, "terminal resumed")
          if errno == EINTR:
            continue
        -1
      let hasPendingInput: minline.HasPendingInputProc = proc(): bool =
        # Peek-aware: report a pending tail when the next buffered byte is
        # a valid escape-sequence continuation. Printable letters count as
        # tails (Alt-chord halves, e.g. ESC f = Alt+F); a bare Escape has
        # no tail within the EscapeTailPollMs window, so it cancels.
        # `handleEscape` dispatches bound Alt chords and cancels+putbacks
        # unbound ones, so ESC-then-typing still interrupts cleanly.
        if pendingInput.len == 0:
          discard fillPending(minline.EscapeTailPollMs.cint)
        pendingInput.len > 0 and minline.isEscapeTailByte(pendingInput[0])
    else:
      var startupDrainDone = false
      var drainedChar = -1
      let getCh: minline.GetChProc = proc(): int =
        while inputRunning():
          if wizardRequestPosted.load(moAcquire):
            return minline.wizardSentinel
          # Drop keys queued before the first readline settled (an arrow
          # pressed while the app was booting); see the posix branch above
          # for the full rationale. An ESC-prefixed sequence drains
          # through the same structural-tail charset the posix drain
          # uses, so `ESC [ 1 ; 2 D` never leaks a ghost `[1;2D`. The
          # charset is hex-heavy (OSC 11 `rgb:` replies), so structural
          # bytes are only dropped *inside* a sequence that began with
          # ESC: a typed `f` opening the window is real typing, not a
          # tail, and must survive. `consoleVtByteReady`, not
          # `_kbhit`: the VT reader owns the queue, and `_kbhit` counts
          # charless records (key-ups) that never become bytes, which
          # would park the drain in a blocking read.
          if not startupDrainDone:
            let drainDeadline = epochTime() + 0.5
            var inSeq = false
            while epochTime() < drainDeadline and
                minline.consoleVtByteReady():
              let first = getchr().int
              noteAskByte()
              if first in minline.ESCAPES:
                inSeq = true
                continue
              if inSeq and structuralTailByte(first):
                continue
              inSeq = false
              drainedChar = first
              break
            startupDrainDone = true
          if inputIdleLinePending.load(moAcquire) and
             not inputModalActive.load(moAcquire):
            sleep(5)
            continue
          if drainedChar != -1:
            draftLastKeyAt = epochTime()
            result = drainedChar
            drainedChar = -1
            return result
          if minline.consoleKeyRecords():
            # Readiness loop instead of a blocking getchr so pauses in
            # typing keep ticking the draft debounce, mirroring the POSIX
            # poll timeout above. `consoleVtByteReady` is the honest
            # "getchr returns a byte right now" probe; `_kbhit` counts
            # charless records (key-ups), which a blocking read would
            # park on forever.
            # Re-check the wizard sentinel inside the loop: the main
            # thread posts a wizard request right after this readLineWith
            # submitted the `:provider edit` line, and this loop is where
            # the thread parks when no key follows. Without the check the
            # sentinel is only tested once, at loop entry, and the wizard
            # branch never runs - the caller parks forever (ConPTY, every
            # modal prompt, no further keystroke needed to trigger it).
            # The POSIX poll timeout re-enters this check every 200ms for
            # free; this loop must do it explicitly.
            while inputRunning():
              if wizardRequestPosted.load(moAcquire):
                return minline.wizardSentinel
              if minline.consoleVtByteReady():
                draftLastKeyAt = epochTime()
                let b = getchr().int
                if b >= 0: noteAskByte()
                return b
              maybeSaveDraft()
              discard edPtr[].expireEditorNotice()
              sleep(50)
            return -1
          # Piped stdin: no readiness probe to poll. Tick the debounce
          # just before parking in the blocking read — the buffer has been
          # untouched since the pause began, so a settled, sentence-complete
          # draft saves here; a fast typist is still inside the window.
          # A wizard request posted before this point still lands; one
          # posted mid-read waits for the next byte off the pipe.
          if wizardRequestPosted.load(moAcquire):
            return minline.wizardSentinel
          maybeSaveDraft()
          draftLastKeyAt = epochTime()
          let b = getchr().int
          if b >= 0: noteAskByte()
          return b
        -1
      let hasPendingInput: minline.HasPendingInputProc = nil

    let writeProc: minline.WriteProc = proc(s: string) =
      termengine.writeRaw(s)

    # Dedicated writer for the modal wizard branch. The
    # implementation is identical to `writeProc`; the seam exists
    # so a future terminal recorder (or footer-suppression) can
    # pattern-match on which closure is installed without having to
    # thread `inputModalActive` through every layer of
    # `termengine`. The wizard's own `bracketed-paste` enable /
    # disable (`\x1b[?2004h` / `\x1b[?2004l`) and the
    # `redrawBytes(...)` frame flow through this writer, not the
    # persistent prompt's `writeProc`.
    let wizardWriteProc: minline.WriteProc = proc(s: string) =
      termengine.writeRaw(s)

    edPtr[].onMutate = proc(ed: var minline.LineEditor) =
      # A key press changed the buffer: arm the debounced draft save. No I/O
      # here — the input thread stays fast; the save fires from `getCh` once
      # typing pauses past DraftDebounceS and a sentence has completed.
      draftArmed = true
    edPtr[].onBackspaceAtJoin = proc(ed: var minline.LineEditor): bool =
      # Backspace at the buffer's left edge with a queued item above joins
      # the two, exactly like deleting a newline between two lines of a
      # file: the newest queued item comes back into the editor (prepended
      # to any draft, caret at the join) and its hourglass rows leave the
      # screen.
      popQueuedEchoTail(edPtr)
    edPtr[].onSubmit = proc(ed: var minline.LineEditor) =
      let modal = inputModalActive.load(moAcquire)
      # An idle :! also occupies the controller. Parking on another
      # submit would prevent the input thread answering its ask card.
      let turnActive = inputTurnActive.load(moAcquire) or
                       commandStatusActive.load(moAcquire)
      let hasText = ed.line.text.len > 0
      let hasAttachments = ed.attachments.len > 0
      if (turnActive or askGateArmed()) and hasText and
          ed.attachments.len == 0 and not modal and
          startsWithCommandPrefix(ed.line.text):
        let cmd = ed.line.text
        # System commands are prompt-log content like any typed line:
        # record the text now, before the command hook's commit clears
        # the editor out from under readLineWith's own historyAdd (which
        # then sees an empty buffer and skips). `:retry` and friends stay
        # recallable via Up / Ctrl+R.
        ed.historyAdd()
        pushInputEvent(InputEvent(kind: ieCommand, text: cmd))
        # The line is sent, so its draft sidecar is not one: a queued
        # `:goal ...` arm typed past a sentence end would otherwise come
        # back prefilled at the next launch.
        clearDraftSidecar()
        # Leave the editor's row model intact: whichever way the hook goes
        # (run inline now, or queue for the drain via commitQueuedEcho),
        # its commit walks up over the rows the terminal is still showing,
        # then clears the model inside itself (clearEditor). Clearing here
        # first makes a multi-row command under-walk its erase and strand
        # the top rows (and the bar) above the committed output.
        if activeCommandHook != nil:
          activeCommandHook(cmd)
        else:
          ed.clearEditorDraft()
          ed.renderSuffix = ""
          ed.renderSuffixCursor = false
          ed.renderRow = 0
          ed.echoRows = 0
        return
      if (hasText or hasAttachments) and not modal:
        # A modal wizard owns the editor; bytes the input thread steals
        # from the wizard's readline must not surface as controller
        # events or the controller will treat them as the next prompt.
        if turnActive:
          # Queued send: the line is echoed into scrollback immediately as
          # an hourglass prompt item and the editor clears for the next
          # line, so several prompts can queue up while the turn runs.
          # The submit happens at the next turn boundary; backspace on the
          # empty editor pops the newest queued line back in (file-line
          # join semantics). History lands here because the echo commit
          # clears the buffer before readLineWith's own historyAdd runs.
          ed.historyAdd()
          pushInputEvent(submissionEvent(ed))
          commitQueuedEcho(ed.line.text)
        else:
          submitIdleLine(ed)
      elif not hasText and not hasAttachments and not modal and not turnActive and
          allowEmptyPromptEnabled:
        # Empty Enter at the idle prompt: an empty submit, queued and parked
        # exactly like a text submit so the controller can continue the
        # ongoing session on it. The controller decides whether a turn runs
        # (it needs an ongoing conversation); its empty-line path releases
        # the park when it doesn't, so the thread never wedges.
        inputIdleLinePending.store(true, moRelease)
        pushInputEvent(InputEvent(kind: ieLine, text: ""))
      ed.renderSuffix = ""
      ed.renderSuffixCursor = false
    # Ctrl-G (`retry` in DefaultShortcuts): the countdown's own key. It
    # cuts the backoff short and retries at once, and acts only while a
    # retry countdown is on screen: with no wait showing the press is a
    # no-op (an expired countdown can never cut a later backoff short,
    # and it never queues the `:retry` empty submit). The sandbox ask's
    # `allow` shares Ctrl-G; while a countdown shows that answer stands
    # down (`askKeyStandsDown`), so one press is never both a grant and a
    # retry. A modal wizard owns the keys, so the press is inert there.
    let retryKey: minline.KeyCallback = proc(ed: var minline.LineEditor) =
      {.cast(gcsafe).}:
        if inputModalActive.load(moAcquire): return
        if not retryCountdownShown(): return
        requestRetryNow()
    minline.CommandProcs["retry"] = retryKey
    # Ctrl+8 (`expand-shell` in DefaultShortcuts, Ctrl5 bound too,
    # [shortcuts]): expand/collapse the ongoing live shell viewport.
    # Inert while a modal wizard owns the keys.
    let expandShellKey: minline.KeyCallback = proc(ed: var minline.LineEditor) =
      {.cast(gcsafe).}:
        if inputModalActive.load(moAcquire): return
        toggleLiveShellExpand()
    minline.CommandProcs["expand-shell"] = expandShellKey
    # Ctrl+6 and Ctrl-O (`show-last` in DefaultShortcuts, rebindable via
    # [shortcuts]): `:show` as a key, the latest tool call expanded inline.
    # The sandbox ask's `allow-dir` shares Ctrl-O, so while a card waits
    # that answer keeps the press and this key stands down - the mirror of
    # Ctrl-G, where the countdown keeps it and `allow` stands down. Inert
    # while a modal wizard owns the keys.
    minline.CommandProcs["show-last"] = proc(ed: var minline.LineEditor) =
      {.cast(gcsafe).}:
        if inputModalActive.load(moAcquire): return
        if askGateArmed(): return
        showLastKey(ed)
    # Ctrl-G allows the requested path, Ctrl-O its directory, Esc denies
    # the request (`allow`, `allow-dir`, `deny` in DefaultShortcuts;
    # Ctrl-1/2/4 and the CtrlX>N chords stay bound as digit aliases, all
    # rebindable via [shortcuts]).
    # HARD RULE (3CODE.md): these keys act only while an ask is ongoing
    # (`askKeyActs`). While a card waits, a press counts only for that
    # card: it is stamped with the gate's generation before the armed
    # check, so a decision meant for a card that is gone can never grant
    # on the next one. The press runs the same code the typed system
    # command (":a"/":allow", ":f"/":allow-dir", ":d"/":deny") would
    # run - `postAskAnswer` to the waiting gate, generation-checked -
    # but it must NEVER execute the system command itself: no
    # ieCommand, no activeCommandHook, no typed/queued/echoed command,
    # no prompt fill. The waiting turn applies the rule and paints the
    # receipt; the sandbox event is the visible answer. The editor is
    # not touched at all: the draft, its cursor and its selection stay
    # exactly where they were. With no ask ongoing the press does
    # nothing at all - every bound key (Ctrl-G, Ctrl-O, Esc-adjacent
    # digit aliases) included. One exception: while a retry countdown
    # also shows, the primary allow key stands down (`askKeyStandsDown`)
    # so Ctrl-G cannot silently become a grant; the written commands
    # answer the card.
    let askAnswerKey = proc(ans: SandboxAnswer;
                            primary = false): minline.KeyCallback =
      result = proc(ed: var minline.LineEditor) =
        {.cast(gcsafe).}:
          if inputModalActive.load(moAcquire): return
          let gen = askGateGeneration()
          if not askKeyActs(askGateArmed()): return
          if askKeyStandsDown(primary, retryCountdownShown()): return
          if isAskAnswerLine(ed.line.text):
            # The buffer held the answer itself: that text WAS the
            # answer the user meant to send, so it leaves with the
            # press - no history entry, no prefill stash, and the
            # draft sidecar is cleared so a debounced save cannot
            # preload it later. Any other draft stays where it is.
            ed.clearLine()
            draftArmed = false
            clearDraftSidecar()
          postAskAnswer(ans, gen)
    minline.CommandProcs["allow"] = askAnswerKey(saAllow, primary = true)
    minline.CommandProcs["allow-dir"] = askAnswerKey(saAllowDir)
    minline.CommandProcs["deny"] = askAnswerKey(saDeny, primary = true)
    # The editor's Esc handling asks whether a sandbox ask owns the keys
    # right now (`minline.runEscCommands`): a forwarder to this module's
    # gate, so the answer keys and Esc share one definition of "an ask is
    # waiting" (the generation stamped on the wait scopes each press).
    minline.askPendingHook = proc(): bool =
      {.cast(gcsafe).}:
        askGateArmed()
    edPtr[].preRedraw = proc(ed: var minline.LineEditor) =
      reserveEditorFooterForRedraw(ed)
    edPtr[].painter = proc(ed: var minline.LineEditor) =
      diffEditorPaint(ed)
    edPtr[].postRedraw = proc(ed: var minline.LineEditor) =
      if inputModalActive.load(moAcquire):
        # The modal wizard owns the terminal during its prompts; the
        # input thread must not paint the footer or signal editor-ready,
        # or it will overwrite the wizard's UI.
        return
      termengine.finishEditorRedraw(ed)
      inputEditorReady.store(true, moRelease)
    # Hold the terminal write lock across editor mutation + redraw so the
    # background render threads (spinner/barTick) that read the same editor
    # state under this lock can never observe a half-mutated or freed buffer.
    edPtr[].preMutate = proc(ed: var minline.LineEditor) =
      termui.acquireTerminalWrite()
    edPtr[].postMutate = proc(ed: var minline.LineEditor) =
      termui.releaseTerminalWrite()
    edPtr[].editInEditor = proc(ed: var minline.LineEditor) =
      if inputModalActive.load(moAcquire): return
      editBufferInExternalEditor(ed)
    when defined(posix):
      if isatty(fd) != 0 and fd.tcGetAttr(addr inputOrigTermios) == 0:
        inputOrigTermiosValid = true
        # Capture the cooked mode once, before entering raw mode, so Ctrl-Z
        # can hand the terminal back to the shell in a readable state.
        recordCookedMode()
        var rawMode = inputOrigTermios
        rawMode.c_iflag = rawMode.c_iflag and not Cflag(BRKINT or ICRNL or
          INPCK or ISTRIP or IXON)
        rawMode.c_cflag = (rawMode.c_cflag and not Cflag(CSIZE or PARENB)) or CS8
        rawMode.c_lflag = rawMode.c_lflag and not Cflag(ECHO or ICANON or
          IEXTEN or ISIG)
        rawMode.c_cc[VMIN] = 1.char
        rawMode.c_cc[VTIME] = 0.char
        discard fd.tcSetAttr(TCSANOW, addr rawMode)
        # Feed the process-wide suspend/resume snapshot so Ctrl-Z can restore
        # this exact mode on resume. The runtime keeps its own copy
        # (inputOrigTermios) for exit cleanup; this one is for SIGTSTP.
        recordRawMode()
        # Enable bracketed paste for the process lifetime. `readLineWith`
        # used to enable/disable around every read; the toggle was
        # idempotent noise, and a per-read disable let the host shell
        # briefly see a paste before the next read re-enabled. The
        # disable on process exit is handled by `minline.restoreTerminal`
        # (registered as an exit proc), so the host shell is left in
        # its original state on clean exit. Hosts that don't support
        # bracketed paste (older `xterm`, some `screen` configs)
        # ignore the sequence silently.
        termui.writeRaw("\x1b[?2004h" & minline.kittyKeyboardOn)

    when defined(windows):
      # Raw input: clear line/echo so the key records carry every keystroke
      # unedited and unechoed, and clear `ENABLE_PROCESSED_INPUT` too. With
      # processed input on, conhost turns 0x03 into a CTRL_C_EVENT; in a
      # real console that fires `consoleCtrlHandler` below, but under
      # ConPTY (ssh sessions, the tty harness) the event mechanism is inert
      # and conhost silently eats the byte - Ctrl-C appears dead. With it
      # off, 0x03 arrives as a plain key and takes the editor's ctrl+c
      # binding, the same interrupt path on every surface. The handler
      # stays installed for Ctrl-Break / window close in real consoles.
      # Restore on exit via `restoreInputTermios`.
      let h = getStdHandle(STD_INPUT_HANDLE)
      var mode: int32 = 0
      if getConsoleMode(h, addr mode) != 0:
        inputOrigConsoleMode = mode
        inputOrigConsoleModeValid = true
        # Keys are read as INPUT_RECORDs and translated to the VT grammar
        # in-process (`minline.consoleKeyVtBytes`), so the console must NOT
        # be in VT input mode: under ENABLE_VIRTUAL_TERMINAL_INPUT conhost
        # re-encodes every key into a VT byte sequence and a chord with no
        # legacy encoding has nothing to encode into, so it is dropped
        # outright - Ctrl+1/2/4 (the sandbox ask answers) and Ctrl+Space
        # never reached the app, and Ctrl+3 folded to a bare ESC that
        # cancelled the prompt. The record read keeps the virtual key
        # and the control-key state, which is what the translator needs.
        discard setConsoleMode(h, minline.consoleRawInputMode(mode))
      # Route Ctrl-C / Ctrl-Break (real console) straight to the turn-
      # interrupt path via the console control handler.
      discard setConsoleCtrlHandler(
        cast[pointer](consoleCtrlHandler), 1.WinBool)
      # Bracketed paste for the process lifetime, as the posix branch does
      # above. A real console in record mode filters the markers out
      # (microsoft/terminal#18094), so there the translator recognizes a
      # pasted line break itself; a host that hands stdin over as a byte
      # stream (an MSYS2/cygwin pty, a piped session) has no translation
      # step and needs the terminal's own `ESC [ 200 ~ ... 201 ~` wrapper
      # to keep a paste in one draft.
      if stdout.isatty:
        termui.writeRaw("\x1b[?2004h")

    # One cursor-visibility change per session: the physical cursor stays
    # hidden from here until exit/suspend/external-editor handoff, and the
    # caret is drawn inside the editor rows. Per-paint `?25l`/`?25h`
    # toggling is what flickered the caret on Windows (every 80ms GUI tick)
    # and on every keystroke elsewhere.
    termui.writeRaw("\x1b[?25l")
    edPtr[].deferSubmit = true
    edPtr[].submitIcon = DeferredSubmitMarker
    while inputRunning():
      if wizardRequestPosted.load(moAcquire):
        # A modal wizard is parked on the main thread waiting for a
        # response. Run a one-shot `readLineWith` for it, then publish
        # the result. The persistent prompt's `readLineWith` raised
        # `WizardSwitched` to land us here; its editor state was
        # already cleared by its own defer and the cancel/submit
        # handlers, so we only need to repaint the wizard's prompt.
        # Clear `wizardRequestPosted` up front so the persistent
        # loop's `getCh` no longer parks us on the sentinel during
        # the wizard's own readLineWith; the main thread's caller
        # The persistent prompt's getCh sees `wizardRequestPosted`
        # stay false from here on (we just cleared it above) and
        # stops returning the sentinel, so the persistent prompt is
        # ready to repaint as soon as the wizard's readLineWith
        # returns.
        wizardRequestPosted.store(false, moRelease)
        inputModalActive.store(true, moRelease)
        var req: WizardReadRequest
        var resp = WizardReadResponse(kind: wrSubmitted, text: "")
        acquire wizardRequestLock
        try:
          # Payload-fresh copy: `req`'s destroy must not touch cells the
          # main thread's next `wizardRequest` write also dec-refs (the
          # ORC+locks discipline used everywhere else in this module).
          req = WizardReadRequest(
            prompt: freshString(wizardRequest.prompt),
            hidechars: wizardRequest.hidechars,
            noHistory: wizardRequest.noHistory)
        finally:
          release wizardRequestLock
        # Park deferSubmit so the wizard's Enter submits directly
        # (the wizard owns the response, not the queue). The
        # persistent prompt is the only other writer of these two
        # fields, and it is parked while `inputModalActive == true`,
        # so a `try/finally` around the wizard's readLineWith is
        # enough to bracket the field change — no per-call save
        # needed.
        edPtr[].deferSubmit = false
        edPtr[].submitIcon = ""
        # Flag the editor as wizard-owned so ctrl+c/ctrl+d/esc behave as
        # the provider wizard wants (clear line vs abort; ctrl+d ignored).
        edPtr[].wizardMode = true
        let attachmentsWereEnabled = edPtr[].attachmentsEnabled
        edPtr[].attachmentsEnabled = false
        # The wizard runs on the main prompt's editor, whose Up/Down
        # history navigation is global state. Reset the nav view so
        # arrow keys never leak prompt history into wizard fields
        # (api keys, urls, model names). Wizard submissions themselves
        # already skip `historyAdd` via `noHistory`.
        edPtr[].historyResetNav()
        # The width proc keeps the editor's wrap row count honest: the
        # painter that normally refreshes `ed.width` returns early while a
        # modal owns the editor, and a first-run wizard runs before any
        # render tick exists. A wizard prompt wider than the row
        # (`models [...]`) then measured its wraps at the editor's 80-col
        # default, so each keystroke walked up too few rows and stacked a
        # stale copy of the prompt below the live one.
        try:
          let text = minline.readLineWith(edPtr[],
                                          req.prompt,
                                          getCh, wizardWriteProc,
                                          hidechars = req.hidechars,
                                          noHistory = req.noHistory,
                                          getWidth = currentTermW,
                                          hasPendingInput = hasPendingInput)
          resp = WizardReadResponse(kind: wrSubmitted, text: text)
        except minline.WizardSwitched:
          # The wizard's own `getCh` should never see the sentinel
          # because the main thread blocks on the previous response
          # before publishing the next request. If it ever does,
          # treat it as a cancellation so the parked caller unblocks
          # instead of hanging forever.
          resp = WizardReadResponse(kind: wrCancelled, text: "")
        except minline.InputCancelled:
          # Repaint the persistent prompt so the next iteration of
          # the outer loop starts from a clean state. `fullRedraw`
          # runs here (with the wizard's empty `submitIcon`); the
          # deferred-submit marker is irrelevant for an empty line
          # and the persistent prompt's next readLineWith repaints
          # with the restored marker via the `finally` below.
          edPtr[].clearEditorDraft()
          edPtr[].renderSuffix = ""
          edPtr[].renderSuffixCursor = false
          edPtr[].echoRows = 0
          edPtr[].write = writeProc
          minline.fullRedraw(edPtr[])
          resp = WizardReadResponse(kind: wrCancelled, text: "")
        except EOFError:
          resp = WizardReadResponse(kind: wrEof, text: "")
        except CatchableError:
          resp = WizardReadResponse(kind: wrEof, text: "")
        finally:
          edPtr[].deferSubmit = true
          edPtr[].submitIcon = DeferredSubmitMarker
          edPtr[].wizardMode = false
          edPtr[].attachmentsEnabled = attachmentsWereEnabled
          # The wizard paints its field prompts flush at the cursor with
          # no reserved gap row, so the persistent prompt's gap count
          # (noteFooterPainted(1) from startup / command commits) is a
          # lie while the wizard owns the terminal: a transcript commit
          # that trusts it walks up one row too many and erases the
          # wizard's last status line (`verifying... ok`). Restore the
          # persistent prompt string as well so a mid-hold repaint can
          # never flash the stale field prompt.
          #
          # The write lock: every editor field write outside readLineWith's
          # preMutate..postMutate window races the gui tick's locked walk of
          # the same fields (editorSig borrows `prompt`, renderRowSpans
          # re-walks it); an unlocked reassign also decs the old prompt
          # payload's ORC cell while the gui thread holds an uncounted
          # borrow, freeing it mid-walk. Same class at every reset site
          # below (the repaintLiveContent SIGSEGV in visualCols).
          termui.withTerminalWriteLock:
            edPtr[].prompt = EditorPromptBytes
            edPtr[].promptW = visualCols(EditorPromptBytes)
          termengine.noteNoFooter()
        acquire wizardRequestLock
        try:
          wizardResponse = resp
          wizardResponsePosted.store(true, moRelease)
        finally:
          release wizardRequestLock
        # Hold the wizard branch open until the controller releases
        # `inputModalActive` (`wizardFinish`) OR the wizard posts a
        # follow-up prompt. Falling through to the persistent prompt
        # immediately would let it paint `❯ ` at the cursor row the
        # wizard just left; the caller's verify round-trip and
        # post-writes then race that paint, garbling frames and
        # leaving the main prompt overlapping the verifier line. A
        # fresh `wizardRequestPosted` means the same wizard issued
        # another `wizardReadLine` and we should pick it up; the
        # release means the wizard is truly done and the persistent
        # prompt is safe to repaint.
        while inputModalActive.load(moAcquire) and
              not wizardRequestPosted.load(moAcquire) and
              inputThreadRunning:
          sleep 5
        continue
      try:
        let text = minline.readLineWith(edPtr[],
                                        EditorPromptBytes,
                                        getCh, writeProc,
                                        getWidth = currentTermW,
                                        hasPendingInput = hasPendingInput)
        # onSubmit already pushed the event and called activeCommandHook.
        # This path fires only when deferSubmit is false (idle Enter),
        # which never happens in practice; still handle it defensively.
        if text.len == 0 and edPtr[].attachments.len == 0:
          continue
        pushInputEvent(submissionEvent(edPtr[], edPtr[].echoRows))
        # Submit reset: see the wizard-completion lock comment above.
        termui.withTerminalWriteLock:
          edPtr[].clearEditorDraft()
          edPtr[].renderSuffix = ""
          edPtr[].renderSuffixCursor = false
          edPtr[].renderRow = 0
          edPtr[].echoRows = 0
      except minline.WizardSwitched:
        # `getCh` returned the wizard sentinel because a modal
        # wizard is waiting. Drop any text the user typed in the
        # persistent prompt before the wizard arrived and loop
        # back to the top of the outer loop, where the wizard
        # branch runs the wizard's `readLineWith` and publishes
        # the result. The editor's defer + cancel/submit handlers
        # have already cleaned up the persistent readLineWith's
        # own state; we only clear our outer-loop residue.
        # Wizard-switch reset: see the wizard-completion lock comment above.
        termui.withTerminalWriteLock:
          edPtr[].clearEditorDraft()
          edPtr[].renderSuffix = ""
          edPtr[].renderSuffixCursor = false
          edPtr[].renderRow = 0
          edPtr[].echoRows = 0
        continue
      except minline.InputCancelled:
        # A cancel key while an ask card waits is also the card's
        # cancel: wake the gate now, without an answer, so it stops
        # waiting for a decision nobody is going to give.
        if askGateArmed(): postAskCancel()
        elif commandStatusActive.load(moAcquire) and not turnActive():
          requestTurnInterrupt("idle-shell-cancel")
          # An idle `:!` cancel keeps the draft like a turn cancel does:
          # the next readLineWith's resetForRead would otherwise wipe it.
          termui.withTerminalWriteLock:
            if edPtr[].line.text.len > 0 or edPtr[].attachments.len > 0:
              edPtr[].stashPrefill()
            edPtr[].renderSuffix = ""
            edPtr[].renderSuffixCursor = false
            edPtr[].renderRow = 0
          continue
        if inputTurnActive.load(moAcquire):
          requestTurnInterrupt("input-thread-cancel")
          # Preserve any text the user typed into the buffered editor so the
          # prompt that comes back after the cancel lands with the same text
          # (and cursor position) the user had before pressing Ctrl-C. The
          # outer loop's next readLineWith calls resetForRead, which would
          # otherwise wipe the line; stashing it in prefillText keeps it
          # alive across that reset. Without this, every keystroke the user
          # made during the spinner / retry backoff is silently dropped —
          # the visual cursor lands on an empty `❯ ` and the user has to
          # retype the whole follow-up.
          # Cancel reset: see the wizard-completion lock comment above.
          termui.withTerminalWriteLock:
            if edPtr[].line.text.len > 0 or edPtr[].attachments.len > 0:
              edPtr[].stashPrefill()
            edPtr[].renderSuffix = ""
            edPtr[].renderSuffixCursor = false
            edPtr[].renderRow = 0
          continue
        # At idle: clear the draft in place and signal an interrupt. The
        # editor's renderRow still tracks the cursor's visual row from the
        # last typing repaint, so fullRedraw walks up to the draft's top row,
        # erases to end (clearing every wrapped row), and repaints an empty
        # prompt there. The cursor lands on that single row, so the next
        # readLineWith's resetForRead + fullRedraw (renderRow = 0) repaints at
        # the same spot. Do NOT fake an empty ieLine: the controller would
        # then run an empty-submit footer repaint whose walk-up assumes
        # the cursor sits at the bottom of the just-cleared region; after
        # this in-place repaint the cursor is at the top, so the walk-up
        # would erase real scrollback above the prompt. Push ieInterrupt
        # so the controller drains and continues with no walk-back of its
        # own.
        # Idle-cancel reset + in-place fullRedraw: see the wizard-completion
        # lock comment above. fullRedraw also rewrites prevRowSpans, whose
        # payload the gui tick's diff painter may be walking under this same
        # lock right now; unlocked it reassigns the seq mid-walk.
        termui.withTerminalWriteLock:
          edPtr[].clearEditorDraft()
          edPtr[].renderSuffix = ""
          edPtr[].renderSuffixCursor = false
          edPtr[].echoRows = 0
          # readLineWith's defer nilled ed.write when it raised, so restore it
        # for this in-place repaint. renderRow still tracks the cursor's
        # visual row from the last typing repaint, so fullRedraw walks up to
        # the draft's top row, erases to end (clearing every wrapped row),
        # and repaints an empty prompt there.
          edPtr[].write = writeProc
          minline.fullRedraw(edPtr[])
        # Leave ed.write set; the next readLineWith restores it and
        # nilling here would race with a concurrent fullRedraw in the
        # other thread.
        pushInputEvent(InputEvent(kind: ieInterrupt))
        continue
      except EOFError:
        # EOFError means the user asked to quit (Ctrl-D on an empty
        # line, or real stdin EOF). It never interrupts a turn; that is
        # Ctrl-C / ESC's job.
        # A pending idle line means the controller hasn't consumed the
        # submit yet; getCh returned -1 for backpressure, not because
        # stdin closed. Don't push ieQuit: wait for the controller.
        if not inputTurnActive.load(moAcquire) and
           inputIdleLinePending.load(moAcquire):
          continue
        # An armed ask card is the exception: the card IS the question the
        # turn is blocked on, so Ctrl-D there is a quit, not a keystroke in
        # a turn the user is only watching. Cancel the ask so the countdown
        # ends now rather than expiring under the user, and interrupt the
        # turn so the queued quit is drained at the turn's own end - the
        # same pair a `:q` typed mid-turn pushes (`ckQuit`).
        if askGateArmed():
          postAskCancel()
          pushInputEvent(InputEvent(kind: ieQuit))
          if inputTurnActive.load(moAcquire):
            requestTurnInterrupt("quit-at-ask-card")
          break
        # Ctrl-D while a turn is running is inert, like Ctrl-D on a
        # non-empty line. Queueing ieQuit here made the quit fire the
        # moment the turn ended (Ctrl-C interrupt, stream done), exiting
        # the REPL with code 0 as if the user had quit: the premature-exit
        # bug class (test_quit_signals' 1-in-10 flake). A user who really
        # wants out mid-turn presses Ctrl-C first, then Ctrl-D at the
        # repainted prompt.
        if inputTurnActive.load(moAcquire):
          continue
        # Clear the idle-park flag so the quit path doesn't wait on a
        # parked getCh that will never be released.
        inputIdleLinePending.store(false, moRelease)
        pushInputEvent(InputEvent(kind: ieQuit))
        break
      except CatchableError:
        # A transient error (pty write backpressure, etc.) must not kill the
        # input thread: a dead thread leaves the prompt painted but frozen
        # — caret never moves, keystrokes silently dropped. Reset the editor
        # state and retry the loop while we are still running.
        # Transient-error retry reset: see the wizard-completion lock comment
        # above. The sleep stays outside the lock (retry backoff, not state).
        termui.withTerminalWriteLock:
          edPtr[].clearEditorDraft()
          edPtr[].renderSuffix = ""
          edPtr[].renderSuffixCursor = false
          edPtr[].renderRow = 0
          edPtr[].deferSubmit = false
        sleep 10
        continue

    restoreInputTermios()
    # Shutdown reset: same lock discipline; the gui thread may still be
    # mid-tick between the thread's exit signal and the controller's stopGui.
    termui.withTerminalWriteLock:
      edPtr[].renderSuffix = ""
      edPtr[].renderSuffixCursor = false
      edPtr[].deferSubmit = false
    edPtr[].onMutate = nil
    edPtr[].onSubmit = nil
    edPtr[].onBackspaceAtJoin = nil
    edPtr[].preRedraw = nil
    edPtr[].postRedraw = nil
    edPtr[].painter = nil
    edPtr[].editInEditor = nil
    edPtr[].getCh = nil
    edPtr[].write = nil
    edPtr[].getWidth = nil
    edPtr[].hasPendingInput = nil

proc ensureInputThreadStarted*() =
  if inputEditor != nil and not inputThreadRunning:
    # From here on every external editor ($VISUAL/$EDITOR: Alt+E, `:goal
    # edit`, `:sandbox edit`, `:cmd N edit`) runs through the handoff, so
    # this thread never competes with it for stdin.
    termui.externalEditorHook = runInHandoffTerminal
    acquire inputStateLock
    try:
      inputState.shutdown = false
    finally:
      release inputStateLock
    inputEditorReady.store(false, moRelease)
    createThread(inputThread, inputThreadProc)
    inputThreadRunning = true
    let deadline = epochTime() + 0.5
    while not inputEditorReady.load(moAcquire) and epochTime() < deadline:
      sleep 5
    inputEditorReady.store(true, moRelease)

proc wizardReadLine*(editor: var minline.LineEditor, prompt: string,
                     hidechars = false, noHistory = true): string =
  ## Run a wizard prompt on the input thread. The main thread parks
  ## here until the user submits, cancels, or EOFs. The input thread
  ## is the only reader of stdin, so there is no race with the
  ## persistent prompt.
  ##
  ## Returns the submitted line. Raises `minline.InputCancelled` on
  ## ESC / Ctrl-C and `IOError` on EOF. Callers that want a stripped
  ## line should call `.strip` on the result (matches the old
  ## `editor.readLine` contract).
  ##
  ## On successful submit the modal-active flag stays held: the
  ## wizard may issue follow-up prompts or do post-processing
  ## (verify round-trip, ledger write) that races the input thread.
  ## The controller must call `wizardFinish` after the entire wizard
  ## sequence — including all caller post-writes — has flushed to
  ## the terminal, so the persistent prompt paints on a fresh row
  ## instead of sharing a row with the wizard's last message. Cancel
  ## and EOF clear the flag inline because there is nothing left to
  ## race and the cancel handler's own `fullRedraw` already anchors
  ## the prompt.
  # Post the request BEFORE starting the input thread. If the thread
  # starts first, its persistent `getCh` may consume real input or hit
  # EOF and exit the persistent readLineWith before the wizard sentinel
  # is visible — leaving this caller parked forever waiting for a
  # response that never comes. With the request posted up front, the
  # thread's first `getCh` sees `wizardRequestPosted` and returns the
  # sentinel, so the wizard branch runs instead of the persistent prompt.
  acquire wizardRequestLock
  try:
    wizardRequest = WizardReadRequest(prompt: prompt, hidechars: hidechars,
                                      noHistory: noHistory)
    wizardRequestPosted.store(true, moRelease)
    # The input thread's persistent `getCh` returns the wizard
    # sentinel while `wizardRequestPosted` is true. That sentinel
    # propagates up the persistent `readLineWith` as `WizardSwitched`,
    # which the input thread's outer loop catches to run the wizard
    # branch. Once the wizard branch has picked the request up, it
    # clears `wizardRequestPosted` and sets `inputModalActive`; the
    # persistent getCh no longer returns the sentinel, and the
    # wizard's own getCh can read user input normally.
  finally:
    release wizardRequestLock
  ensureInputThreadStarted()
  while not wizardResponsePosted.load(moAcquire):
    if not inputThreadRunning:
      raise newException(IOError, "input thread stopped")
    sleep 5
  acquire wizardRequestLock
  try:
    # Payload-fresh copy: `result` outlives the lock, and a later wizard
    # step's `wizardResponse` write on the input thread would otherwise
    # race this string's destroy on the main thread.
    result = freshString(wizardResponse.text)
    let kind = wizardResponse.kind
    wizardResponsePosted.store(false, moRelease)
    # Clear the editor's draft so the persistent prompt repaints
    # cleanly on its next readLineWith.
    editor.clearEditorDraft()
    editor.renderSuffix = ""
    editor.renderSuffixCursor = false
    editor.renderRow = 0
    editor.echoRows = 0
    # The persistent prompt's `onSubmit` set this flag before the
    # wizard took over. The wizard's `getCh` deliberately ignored
    # it while `inputModalActive == true`; now that the modal is
    # done and the persistent prompt's `getCh` is about to run
    # again, the park would deadlock the next keystroke. Clear it
    # here so the input thread is the single owner of the modal
    # lifecycle (the main loop's `cdModal` branch used to do this).
    inputIdleLinePending.store(false, moRelease)
    case kind
    of wrSubmitted: discard
    of wrCancelled:
      # Cancel has no follow-up writes; clear the flag now so the
      # input thread can re-enter the persistent prompt and the
      # cancel handler's in-place `fullRedraw` lands cleanly.
      inputModalActive.store(false, moRelease)
      raise newException(minline.InputCancelled, "")
    of wrEof:
      inputModalActive.store(false, moRelease)
      raise newException(EOFError, "")
  finally:
    release wizardRequestLock

proc wizardFinish*() =
  ## Release the modal-active hold that `wizardReadLine` keeps across
  ## successful submits. The controller calls this once after the
  ## wizard's caller has done all post-processing and flushed its
  ## terminal output: at that point the input thread can re-enter the
  ## persistent `readLineWith` and paint `❯` and a space on a fresh row below
  ## the wizard's last message.
  ##
  ## Without this gate the input thread would exit the wizard branch
  ## the moment `wizardResponsePosted` was set, repaint the persistent
  ## prompt at the row the wizard last occupied, and then run a tight
  ## race against the wizard's caller writing its verifier output —
  ## leaving `❯ ` and `verifying... ok` on the same line.
  stdout.flushFile
  inputModalActive.store(false, moRelease)
  # A cdModal command may bail out on a usage error before any wizard
  # prompt runs (e.g. `:provider add foo`). Its submit already parked
  # the input thread on `inputIdleLinePending`; with no `wizardReadLine`
  # to clear it, the thread stays parked and the prompt freezes. Every
  # cdModal exit routes through `wizardFinish`, so clear it here.
  inputIdleLinePending.store(false, moRelease)

proc emitTestTurnStateEvent*(idle: bool) =
  ## Turn-state signal for the tty harness, sent over the frame-event
  ## channel: 'i' when no turn is running, 'b' when one begins. The harness
  ## cannot infer idleness from the screen: the caret stays visible on the
  ## prompt row during a running turn too (so buffered typing is visible),
  ## so a cursor-visibility check passes mid-turn and a following Ctrl-D is
  ## swallowed as inert. POSIX only (the frame channel is POSIX-gated), and
  ## no-op unless the harness armed it. Blocks on the harness ack like
  ## `emitTestFrameEvent`, so the state is ordered before later output.
  when defined(posix):
    let fdText = runtime.get("frame_fd")
    if fdText.len > 0:
      try:
        let fd = cint(parseInt(fdText))
        var ch = if idle: 'i' else: 'b'
        discard posix.write(fd, addr ch, 1)
        let ackText = runtime.get("frame_ack_fd")
        if ackText.len > 0:
          let ackFd = cint(parseInt(ackText))
          var ack: array[1, char]
          discard posix.read(ackFd, addr ack[0], 1)
      except CatchableError:
        discard
  elif defined(windows):
    # Same handshake on named pipes; see turns.nim's twin.
    let hText = runtime.get("frame_fd")
    if hText.len > 0:
      try:
        let h = openTestPipe(hText, childWrites = true)
        var ch = if idle: 'i' else: 'b'
        var written: int32 = 0
        discard writeFile(h, addr ch, 1, addr written, nil)
        let ackText = runtime.get("frame_ack_fd")
        if ackText.len > 0:
          let ackH = openTestPipe(ackText, childWrites = false)
          var ack: array[1, char]
          var got: int32 = 0
          discard readFile(ackH, addr ack[0], 1, addr got, nil)
      except CatchableError:
        discard

proc beginTurn*() =
  ## Mark the prompt as turn-running. The physical caret stays hidden for
  ## the whole session (hidden once at input-thread startup; the caret is
  ## drawn inside the editor rows), so the turn boundary no longer touches
  ## cursor visibility.
  ## Headless (library) sessions skip the input thread: there is no tty to
  ## read from or paint on.
  if termengine.engineOutputEnabled:
    ensureInputThreadStarted()
  emitFatPromptEvent setPromptModeEvent(pmTurnRunning)
  acquire inputStateLock
  try:
    inputState.turnActive = true
  finally:
    release inputStateLock
  inputTurnActive.store(true, moRelease)
  inputIdleLinePending.store(false, moRelease)
  emitTestTurnStateEvent(idle = false)

proc stopTurnInputForFinalRender*() =
  ## Mark the persistent input thread as idle before final assistant text is
  ## committed. The thread itself remains alive so idle and active prompt input
  ## keep the same editor path.
  if inputThreadRunning:
    acquire inputStateLock
    try:
      inputState.turnActive = false
    finally:
      release inputStateLock
    inputTurnActive.store(false, moRelease)
  emitTestTurnStateEvent(idle = true)

proc endTurn*(repaintPrompt = true) =
  ## Transition to typing-ready state: clear the bar at its current
  ## row, advance one row to leave a blank "gap" between the last
  ## content row and the bar, and repaint bar+prompt (the caret stays a
  ## drawn cell; the physical cursor stays hidden all session). The gap is
  ## one-shot — `emitUserSubmit` overwrites it with the receipt at
  ## next submit, so it never persists in scroll history.
  # Defensive: nothing should be animating between turns. If a tool
  # path leaked the GUI thread (e.g. an uncaught exception past the
  # per-tool stopBarTick), the thread would otherwise keep painting the
  # bottom row with a ticking seconds counter forever. Idempotent — these
  # are no-ops when the thread isn't running. With one thread, both calls
  # stop it: stopBarTick stops + sets amIdle, then stopSpinner is a no-op.
  discard stopBarTick()
  stopSpinner()
  let hadInputThread = inputThreadRunning
  let oldFooter = footerFrame(fatPromptState)
  stopTurnInputForFinalRender()
  let hadTicker = fatPromptState.footer.ticker.len > 0
  if hadTicker:
    emitFatPromptEvent clearTickerEvent()
  let hadBar = currentBarLabel.len > 0
  var bytes = ""
  var label = ""
  if hadBar:
    label = currentBarLabel
    # Every committed scrollback item owns its trailing \r\n\r\n separator,
    # so the gap between the last content row and the bar is already in
    # scrollback. Never add a second volatile gap row here.
    bytes = endTurnBytes(label, repaintPrompt, currentTermW(), gapAlready = true)
  else:
    bytes = endTurnBytes("", repaintPrompt)
  termengine.endTurn(
    hadInputThread,
    inputEditor,
    oldFooter,
    bytes)
  if not repaintPrompt and inputEditor != nil:
    # The no-prompt bytes end with an erase below the bar row, so the
    # editor rows are gone from the screen even though the buffer text
    # (a half-typed draft, not the queued items) must survive in the
    # model. Park the caret row at 0 so the next walk-up (the drain's
    # chrome-consuming commit) starts at the cursor the screen really
    # holds instead of over-walking into committed scrollback.
    withTerminalWriteLock:
      inputEditor[].renderRow = 0
  if currentBarLabel.len > 0:
    if repaintPrompt:
      emitFatPromptEvent setBarEvent(label, hasGap = true)
    else:
      emitFatPromptEvent clearBarEvent()
  if repaintPrompt:
    emitFatPromptEvent setPromptModeEvent(pmIdle)
  tabtitle.settleTabTitle(true)

proc endTurnAfterTranscriptAppend*(failed = false) =
  ## Complete a turn after the controller has already appended the final
  ## assistant transcript item and repainted the live footer. Do not walk
  ## upward or repaint prompt chrome here; this proc only finalizes terminal
  ## mode/state so no transient prompt-only or duplicate-token frame appears.
  ## `failed = true` marks a turn that ended on an error notice, so the tab
  ## title settles on ✗ instead of ✓.
  discard stopBarTick()
  stopSpinner()
  # The turn is over, so the input thread must route keys as idle again.
  # Callers that take this path (fatal ApiError, empty-reply exhausted,
  # flail abort) set turnEnded and skip the deferred endTurn that normally
  # performs this reset; without it inputTurnActive stays true and every
  # later Ctrl-D at the empty prompt is misrouted to the inert mid-turn
  # branch, making the prompt impossible to quit via the keyboard.
  stopTurnInputForFinalRender()
  let hadTicker = fatPromptState.footer.ticker.len > 0
  if hadTicker:
    emitFatPromptEvent clearTickerEvent()
  let label = currentBarLabel
  if label.len > 0:
    emitFatPromptEvent setBarEvent(label, hasGap = true)
  emitFatPromptEvent setPromptModeEvent(pmIdle)
  tabtitle.settleTabTitle(not failed)

proc clearSubmittedFooterState() =
  ## Convert the live submit-time chrome (pending receipt hint, bar,
  ## ticker) into its cleared state inside a transcript commit's
  ## `beforeRepaint`, so the repaint can never reintroduce stale chrome.
  emitFatPromptEvent clearPendingHintEvent()
  emitFatPromptEvent clearBarEvent()
  emitFatPromptEvent clearTickerEvent()

proc commitPendingSubmitReceipt*() =
  ## The receipt half of the user-submit transition: a pending receipt
  ## (armed by the previous turn's usage, or by --resume whose replay
  ## suppresses the last receipt into the live bar) commits in its own
  ## item, flush with the transcript above it - the same shape
  ## `commitPendingReceiptAfterStream` paints when usage arrives after a
  ## streamed answer. Shared by `emitUserSubmit` and the empty-prompt
  ## continuation, which commits the receipt but echoes no `❯` item.
  if pendingHint.active:
    let label = tokenLineLabel(pendingHint.usage, pendingHint.window,
                               pendingHint.elapsed)
    let receipt = receiptBytes(label)
    if receipt.len > 0:
      commitTranscriptBytes(
        receipt,
        restoreEditor = true,
        beforeRepaint = clearSubmittedFooterState,
        flushWithPrevious = true)

proc emitUserSubmit*(line: string) =
  ## Append the submitted prompt as transcript and clear the volatile editor
  ## area. The editor text itself is data; the on-screen prompt is chrome.
  ## The pending receipt commits FIRST (see `commitPendingSubmitReceipt`)
  ## so the echo below keeps the standard one-blank separator every other
  ## committed item has; bundling receipt and echo into one item joined them
  ## flush and dropped that separator: the first submit after --resume
  ## removed the line above the prompt.
  commitPendingSubmitReceipt()
  # The inter-item separator is owned by `appendTranscript` (one blank row
  # prepended before every item after the first). Items carry bare content.
  receiptTouchesNextResponse = true
  commitTranscriptBytes(
    formatUserPromptItem(line),
    restoreEditor = false,
    beforeRepaint = clearSubmittedFooterState,
    reserveFooter = false)
