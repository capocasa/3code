## Shared types and process-level globals.
##
## All types that cross module boundaries live here to avoid import cycles.
## `experimentalEnabled` is a global because every module that validates a
## profile needs it, and threading it through every call site is noise.

import std/[json, options, sets, strutils, tables, times]
when defined(windows):
  # os is needed only by the ConPTY relay window in `exitWith`; locks by
  # the shared test-pipe connection cache
  import std/[os, locks, winlean]
import runtime
import images
import attachments

when defined(windows):
  # One client connection per pipe NAME, shared by every thread that fires
  # the hook (the harness creates exactly one server instance, so a second
  # CreateFile would block forever). Byte-mode pipes serialize concurrent
  # access at the kernel level - the same shared-fd semantics the POSIX
  # hooks were designed around, where multiple threads share one fd.
  var gTestPipes: seq[tuple[name: string; h: Handle]]
  var gTestPipeLock: Lock
  gTestPipeLock.initLock()

  # gcsafe by hand: the globals are only touched under gTestPipeLock, the
  # same discipline the POSIX hooks' shared fd relies on implicitly.
  proc openTestPipe*(name: string; childWrites: bool): Handle {.gcsafe.} =
    ## Connect to a tty-harness IPC pipe by name (Windows ConPTY path).
    ## bInheritHandles=FALSE is the only spawn a pseudoconsole child
    ## survives, so handle values cannot cross it; the harness instead
    ## creates the five IPC pipes as named pipes and passes their names in
    ## the [test] config keys. Runs on the frame, turn-state and
    ## ticker threads concurrently; the shared handle and the lock mirror
    ## the POSIX layout, where all threads share one fd.
    gTestPipeLock.acquire()
    try:
      {.cast(gcsafe).}:
        for cached in gTestPipes:
          if cached.name == name:
            return cached.h
      let access = (if childWrites: GENERIC_WRITE.DWORD
                    else: GENERIC_READ.DWORD)
      let h = createFileW(newWideCString(name), access, 0, nil,
          OPEN_EXISTING.DWORD, 0, 0)
      if h == INVALID_HANDLE_VALUE:
        return Handle(0)
      {.cast(gcsafe).}:
        gTestPipes.add((name: name, h: h))
      h
    finally:
      gTestPipeLock.release()

var experimentalEnabled*: bool = false
  ## Set by `-x`/`--experimental`.
var privateMode*: bool = false
  ## Private mode: incognito for the agent. Default off, session-only
  ## (never persisted), turned on with `-p`/`--private` or `:private on`.
  ## While on, turns only run on providers/models marked private-allowed
  ## (a `[params] allow-private` setting or a known-good entry curated
  ## for a zero-training provider) and the live token bar repaints in the
  ## private color so the mode is visible on every frame.
var debugEnabled*: bool = false
  ## Set by `-D`/`--debug`.
var headlessMode*: bool = false
  ## Set by `--headless`/`--gui`: the process produces no output on any
  ## stream, including `die` diagnostics — the exit code is the report.
  ## Scripts and native GUI frontends want the work, not the paint.
var streamingEnabled*: bool = true
  ## Whether model calls use SSE streaming (`"stream": true`) or a single
  ## request/response. Default on for live output. The non-streaming path is
  ## the reliable fallback when a provider's SSE transport is flaky (empty
  ## 200 replies, ticker dying mid-response — the streamhttp TLS-read race).
  ## Toggled at runtime via `:streaming on/off`, persisted in `[settings]`.
var appAttributionEnabled*: bool = true
  ## When true, OpenRouter model requests carry the app attribution
  ## headers (`HTTP-Referer`, `X-OpenRouter-Title`, categories) so 3code
  ## appears in OpenRouter's rankings and per-app analytics. `[settings]
  ## app_attribution = off` drops them.
var showReasoningEnabled*: bool = false
  ## When true, model reasoning ("thinking") content streams into scrollback
  ## as its own reasoning item instead of being scrubbed across the ticker
  ## row. Default off: reasoning stays out of the transcript. `[settings]
  ## show_reasoning`, read at process start — there is no in-session toggle,
  ## so a change takes effect on the next session (past reasoning appears by
  ## replaying the session log on resume).
const computerUseBuild* = defined(computerUse)
  ## Temporary release kill-switch: computer use only compiles in with
  ## `-d:computerUse`. Without it the config line and `:computer on` are
  ## inert (the var stays false), so packaged builds ship without it.
const cyberneticBuild* = not defined(noCybernetic)
  ## On by default. Nim cannot default a `defined()` to true, so the switch
  ## is inverted: cybernetic mode compiles in unless a build opts out with
  ## `-d:noCybernetic`. A build with that define keeps the mode out of the
  ## command list, the mode registry and the help text, and a plan file in
  ## the store arms nothing.
var computerUseEnabled*: bool = false
  ## Session-scoped: `:computer on` or `[settings] computer = on`
  ## (tests/CLI). Never written back to the config by the toggle —
  ## activation must not become a standing default.
var notifyEnabled*: bool = true
  ## When true, a native desktop notification fires when a turn ends.
  ## Default on. Toggled at runtime via `:notify on/off`, persisted in
  ## `[settings]`; an explicit `off` opts out.
var commandPrefixes*: string = ":"
  ## Every character in this string introduces a command (`[settings]`
  ## `system-command-prefixes`; each non-whitespace character of the
  ## value is one prefix, duplicates collapse, a later line replaces the
  ## set). Default `:` only: slash-prefixed input stays ordinary prompt
  ## text, so paths like `/usr/bin` never risk command interpretation.
  ## Recognition, dispatch and completion all consult this one set via
  ## `util.isCommandPrefix` / `util.colonForm`.
var verifierEnabled*: bool = false
  ## When true, goal mode's end-of-turn satisfaction check runs on the
  ## dedicated verifier model named by `verifierModelSpec` instead of the
  ## session's own model. Default off: the check rides the session model
  ## in a fresh-context side call, which is the only behavior goal mode
  ## had before verifier models existed.
var verifierModelSpec*: string = ""
  ## The selected verification-class model as `provider.model` (e.g.
  ## `openrouter.typesafe/jev-latest`). Kept while disabled so `:verifier
  ## on` restores it. A selected model never appears in ordinary model
  ## lists: decision models cannot run a turn, they only judge one.
var tabTitleEnabled*: bool = true
  ## When true, the terminal tab title carries the `3` brand plus a live
  ## spinner glyph while a turn runs (OSC 0). Default on. Toggled at
  ## runtime via `:tab-title on/off`, persisted in `[settings]`; an
  ## explicit `off` opts out.
var sandboxEnabled*: bool = true
  ## When true, every tool call is confined to the filesystem sandbox
  ## (the single active policy: repo `.sandbox`, else
  ## `~/.config/3code/sandbox`, else the built-in default). When
  ## false, bash runs unconfined and the in-process read/write/patch
  ## checks pass through.
  ## Default on, preserving the historical sandboxed behavior. Toggled
  ## at runtime via `:sandbox on/off`, persisted in `[settings]`.
var conversationId*: string = ""
  ## Stable per-conversation id published by the session layer
  ## (sessionIdFromPath of the `.3log`). Sent as `x-opencode-session` on
  ## OpenCode Zen/Go requests: the gateway routes/shards by that header
  ## and as of 2026-09-06 rejects headerless requests, so it must be stable
  ## across a conversation's turns but unique per conversation. Also the
  ## `prompt_cache_key` on OpenAI Responses bodies and the `session_id`
  ## header on the ChatGPT Codex backend (prompt-cache shard affinity,
  ## gh #58). Empty for one-shot calls (verify/summarize), which then send
  ## a per-call id (or neither, for the cache fields).

var oneShotSessionIdSeed: string
  ## Memoized timestamp seed so same-microsecond one-shot ids still differ
  ## (a trailing counter). Only touched when no conversation is active.

proc oneShotSessionId*(): string =
  ## Fallback `x-opencode-session` value when no conversation is published
  ## (verify wizard, library one-shots): unique per call, opaque.
  let stamp = now().format("yyyyMMdd'T'HHmmss'.'ffffff")
  if oneShotSessionIdSeed == stamp:
    oneShotSessionIdSeed = stamp & "+"
  else:
    oneShotSessionIdSeed = stamp
  "3code-" & oneShotSessionIdSeed

var allowEmptyPromptEnabled*: bool = true
  ## When true, submitting an empty prompt (Enter on an empty line, or a
  ## whitespace-only draft) continues the ongoing session: a model turn
  ## runs on the messages exactly as they stand, appending no user message.
  ## The way to say "keep going" without polluting the transcript. Default
  ## on; `[settings]` `allow-empty-prompt = off` restores the old no-op.

const browserFetchBuild* = defined(browserFetch)
  ## Kill-switch: the headless-Chrome `web_fetch` tier (browse.nim) only
  ## compiles in with `-d:browserFetch`. Without it the config line is
  ## inert (the var stays false) and no browser code is linked at all.
var browserFetchEnabled*: bool = false
  ## `[settings]` `browserfetch = on` (a `-d:browserFetch` build only):
  ## when a plain `web_fetch` returns a page whose text is next to nothing
  ## after tag stripping (a JS shell), redo the fetch in the shared
  ## headless browser and return the rendered text (browse.nim). Default
  ## off: it keeps a machine-wide headless Chrome on 127.0.0.1:9223
  ## running, so only opt in.

var patientRetryEnabled*: bool = true
  ## Patient retry. When true, retryable API failures (429, 5xx, network
  ## errors) keep retrying on one shared exponential curve capped at 2048s,
  ## for up to ~64 tries (~36h), so a long-running session rides out a
  ## usage-window limit or a network dropout (the train ride) without
  ## dropping to the prompt. When false, failures surface after the initial
  ## ramp-up (~1min) instead of entering the long patient hold. Default on.
  ## Toggled at runtime via `:retry on/off`, persisted in `[settings]` as
  ## `patient_retry`.
var sandboxWallWarn*: bool = true
  ## When true, a policy with host rules on Windows without the wall
  ## setup (`3code setup`) prints a one-time warning that
  ## bash runs unfenced. Default on; `[settings] sandbox_wall_warn =
  ## off` silences it.
var providerWhitelist*: seq[string] = @[]
  ## `[settings] limitproviders`: the provider names allowed to run
  ## turns in this session, comma-separated. Empty (the default) means
  ## no restriction. Resolved through the settings cascade (user
  ## config, then the nearest directory store's `.3code/config`), so a
  ## repository or parent directory can narrow the choice; provider
  ## management verbs (`:provider add|edit|rm`, the CLI) always see the
  ## full list.
var userAgentTemplate* = ""
  ## `[settings] user_agent`: the User-Agent template sent on every model
  ## request. Empty keeps the compiled default; see `modelUserAgent`
  ## (prompts.nim) for the variables and their values.
var agentNameSetting* = ""
  ## `[settings] name`: the `$name` variable every template expands, and
  ## the fallback display title. Empty keeps the compiled default `3code`.
var titleSetting* = ""
  ## `[settings] title`: the `$title` variable, the app's display name;
  ## `openrouter_title` inherits it. Empty keeps the compiled default
  ## `$name`.
var appIdentifierSetting* = ""
  ## `[settings] identifier`: the OpenRouter app's URL (`HTTP-Referer`),
  ## which is the app's unique identifier in rankings and analytics.
  ## Empty keeps the compiled default.
var openrouterTitleSetting* = ""
  ## `[settings] openrouter_title`: the OpenRouter display name
  ## (`X-OpenRouter-Title` / `X-Title`), expanded as a template. Empty
  ## keeps the compiled default `$title`.
var openrouterCategoriesSetting* = ""
  ## `[settings] openrouter_categories`: the OpenRouter marketplace
  ## categories (`X-OpenRouter-Categories`), comma-separated, expanded as
  ## a template. Empty keeps the compiled default `cli-agent`.

type
  ColorMode* = enum
    cmAuto,   ## detect from the terminal (OSC 11 background query)
    cmDark,   ## force dark palette
    cmLight   ## force light/bright-background palette

var colorMode*: ColorMode = cmDark
  ## Resolved active colour mode (always `cmDark` or `cmLight` after
  ## startup; `cmAuto` is only ever a request, resolved to one of the
  ## two before any colored output). Set in `threecode.main` from the
  ## `[settings] mode` config key (default `auto`) then detection.
  ## Drives the white-family palette resolved in `util.applyPalette`.

var colorModePref*: ColorMode = cmAuto
  ## The raw `[settings] mode` request. `cmAuto` means detect; `cmDark`/
  ## `cmLight` force a palette. Read during config parse, honored in
  ## `main` before palette application.

const
  ExitUsage* = 2
  ExitConfig* = 3
  ExitApi* = 5
  DefaultBashTimeout* = 120   ## seconds; used when the model omits `timeout`
  MaxBashTimeout* = 600       ## seconds; hard ceiling regardless of model request

var maxTimeoutSetting* = 0
  ## `[settings] max_timeout` in seconds; 0 keeps the compiled default.
  ## When set it raises both the ceiling (what a `timeout` request is
  ## clamped to) and the default (what a run gets when the model passes
  ## no `timeout`), so known-long work survives without the model
  ## cooperating.

var forceTimeoutSetting* = 0
  ## `[settings] force_timeout` in seconds; 0 lets the model's `timeout`
  ## requests govern. When set, every bash run gets exactly this cap.

var networkQuietTimeoutSetting* = -1
  ## `[settings] network-quiet-timeout` in seconds. Tri-state:
  ## -1 unset (streaming silence default is 300s via the effective
  ## allowance, not by redefining `QuietTooLongMs`; non-streaming keeps
  ## its own ceiling), 0 unlimited (no generation-silence expiry),
  ## >0 that many seconds on both paths. 0 is not the default and must
  ## be persisted. A configured value wins over the compile-time defines.

var bannerLinesSetting* = 1
  ## `[settings] banner_lines`: how many lines of a multiline bash command
  ## the tool banner shows. 1 (the default) keeps the first line only, with
  ## a linked `+N lines` tail when more remain; higher values show more of
  ## the command inline.

proc maxBashTimeoutSecs*(): int =
  ## The current ceiling a `timeout` request is clamped to. Precedence:
  ## `[settings] max_timeout` > `MaxBashTimeout`. Read at call time so
  ## the ceiling can change without a rebuild.
  if maxTimeoutSetting > 0: maxTimeoutSetting else: MaxBashTimeout

proc defaultBashTimeoutSecs*(): int =
  ## The cap a bash run gets when the model passes no `timeout`:
  ## `max_timeout` when set, else the compiled `DefaultBashTimeout`.
  if maxTimeoutSetting > 0: maxTimeoutSetting else: DefaultBashTimeout

proc bashTimeoutSecs*(req: int): int =
  ## Resolve the run cap (seconds) from a model-requested value.
  ## `force_timeout`, when set, replaces the model's request entirely;
  ## otherwise missing/zero/negative → default, and any value above the
  ## ceiling is clamped to it.
  if forceTimeoutSetting > 0: return forceTimeoutSetting
  let v = if req > 0: req else: defaultBashTimeoutSecs()
  let cap = maxBashTimeoutSecs()
  if v > cap: cap else: v

proc advertisedBashTimeouts*(): tuple[defaultSecs, ceilingSecs: int] =
  ## The (default, ceiling) pair the model-facing prompt should advertise.
  ## `force_timeout` flattens both to its value: every run gets exactly
  ## that cap regardless of what the model passes, so advertising a wider
  ## range would be a lie.
  if forceTimeoutSetting > 0:
    (forceTimeoutSetting, forceTimeoutSetting)
  else:
    (defaultBashTimeoutSecs(), maxBashTimeoutSecs())

const
  ClearDividerLine* = "════════════════════════════════════════"
    ## Visual separator committed for an in-session context clear (`:clear`,
    ## cybernetic phase/task resets) and replayed on resume.

type
  PlanItem* = object
    ## One item in a model-emitted `update_plan` / `todo` list.
    text*: string
    status*: string
  GoalVerdictKind* = enum
    gvkNone      ## output carried no contract line; never counts as satisfied
    gvkSatisfied
    gvkFeedback
    gvkCancelled ## the user ended the mode (`:goal!`/`:goal abort`); never a model verdict
    gvkBlocked   ## a prerequisite outside the agent's control is missing
    gvkAbort     ## cybernetic task verifier: situation so blocked further work is pointless
  GoalVerdict* = object
    kind*: GoalVerdictKind
    feedback*: string  ## the text after "VERDICT: FEEDBACK:"
  GoalStep* = object
    ## One visible verifier step. The toolless verifier produces exactly
    ## one: its reply minus the verdict line, whose verdict rides the
    ## step so scrollback can show it as an icon instead of the contract
    ## text. A `gvkCancelled` step is harness-written instead (the
    ## `:goal!` exit) and doubles as the goal's retirement record.
    ## Everything the check says is scrollback material - the
    ## check must never look silent. Defined here (not goal.nim) so the
    ## session codec can persist steps without importing the mode logic.
    prose*: string  ## the verifier's reply without its verdict line
    verdict*: GoalVerdictKind  ## gvkNone for informational notes
  GoalStepRecord* = object
    ## A verifier step plus its scrollback position: the step renders
    ## after the first `after` messages of the conversation. Persisted
    ## as a `goal_check` record at exactly that spot in the .3log, so a
    ## resumed session replays the verdict rows a live session painted
    ## between the turn's last reply and the harness continuation.
    after*: int
    step*: GoalStep
  BtwAsideRecord* = object
    ## One `:btw` scrollback piece - a `?` question echo or a `!` answer -
    ## plus its position: rendered after the first `after` messages of the
    ## conversation. Persisted as `btw_q`/`btw_a` records at exactly that
    ## spot in the .3log so a resumed session replays the asides a live
    ## session painted. An aside never enters the wire conversation: the
    ## live add and the replay are both scrollback-only.
    after*: int
    isQuestion*: bool
    text*: string
    usage*: Usage
  ActionKind* = enum akBash, akRead, akWrite, akPatch, akApplyPatch, akPlan, akWebSearch, akWebFetch, akScreenshot, akClear, akDMail, akPlugin, akError
  Action* = object
    ## The parsed, tool-agnostic representation of a single model tool call.
    ## `runAction` in actions.nim consumes this and produces the tool result.
    kind*: ActionKind
    path*: string
    body*: string
    stdin*: string  ## bash-only: piped to the command's stdin
    timeoutSecs*: int  ## bash-only: model-requested run cap in seconds; 0 = default
    edits*: seq[(string, string)]
    plan*: seq[PlanItem]
    offset*: int
    limit*: int
  ThinkBackMode* = enum
    tbNone         ## strip reasoning_content from all replayed assistant messages
    tbCurrentTurn  ## keep reasoning within the active tool loop, strip at the
                   ## last user turn boundary
    tbAllTurns     ## keep reasoning_content on every replayed assistant message

  ModelParams* = object
    ## Per-provider overrides for the known-good model parameters
    ## (`KnownGoodCombos` in prompts.nim). Read from a
    ## `[params]` config section; every field is an Option so
    ## `none` cleanly means "not configured" and the known-good table
    ## value (or its absence) applies.
    temperature*: Option[float]
    maxTokens*: Option[int]
    thinkBack*: Option[ThinkBackMode]
    contextWindow*: Option[int]
    allowPrivate*: Option[bool]  ## policy flag, never a wire param: true
                                ## trusts this (provider, model) with
                                ## private-mode data. `none` means "not
                                ## configured", deferring to the known-good
                                ## table's curated flag.
    vision*: Option[bool]       ## capability flag, never a wire param:
                                ## `some(true)` says this (provider, model)
                                ## accepts image content even when the
                                ## known-good table says otherwise (and
                                ## `some(false)` revokes a curated combo).
                                ## `none` defers to the table's flag.

  Profile* = object
    ## `model` is the full wire value sent in the API `model` field
    ## (e.g. "openai/gpt-oss-120b"). Display code shortens it with
    ## `shortModel(model)` (everything after the last `/`). `family`
    ## is the configured name: prompt-file lookup keys on it, and a
    ## known name also selects the (prompt, tools) tuple. Any other
    ## name behaves as `other` (see `behaviorFamily`). `version` and
    ## `variant` (e.g. "3", "480b") are informational tags from
    ## KnownGoodCombos and do not select a wire format on their own.
    name*, url*, key*, model*: string
    family*, version*, variant*: string
    vision*: bool  ## resolved at profile-build time from the known-good
                   ## table's vision flag with `[params] vision` override;
                   ## gates every image source (attach, read-on-image).
    reasoning*: string  ## reasoning/thinking effort level: "low", "medium",
                        ## "high", or "" when the model has no such knob.
                        ## Mapped to a wire field in `callModel` per family
                        ## (gpt-oss: `reasoning_effort`; glm: `thinking.type`).
    tier*: string       ## service tier for the current model (sailresearch:
                        ## asap/balanced/flex on `service_tier`; fireworks:
                        ## standard/priority/spot plus the fast id lane; kimi
                        ## hosts and friends: highspeed/ultraspeed id lanes),
                        ## or "" when the model has no tier knob. Mapped on
                        ## the wire by `applyTier` and the model-id swap in
                        ## `tierWireModel`.
    params*: ModelParams  ## [params] overrides for this (provider,
                          ## model), resolved at profile-build time.
                          ## Lookups that consult the known-good table
                          ## (generation defaults, think-back, context
                          ## window) patch these over the table values.
  Usage* = object
    promptTokens*, completionTokens*, totalTokens*, cachedTokens*: int
    reasoningTokens*: int  # tokens consumed by internal reasoning
                            # (completion_tokens_details.reasoning_tokens).
                            # High + empty content = budget starved.
  ToolRecord* = object
    banner*: string
    command*: string  ## bash-only: the full command text (`:cmd` shows it;
                      ## the banner carries only its preview)
    output*: string
    code*: int
    kind*: ActionKind
    plan*: seq[PlanItem]
  SessionChange* = tuple[before, after: string]
    ## One path's net session delta: the original content at first touch
    ## and the latest content after the last mutation.
  ManifestSig* = tuple[mtime: Time, size: int, inode: int64]
    ## The tree manifest's detection signature. The inode makes a rename
    ## one moved entry instead of a delete+create pair.
  ReadCache* = ref object
    state*: Table[string, (Time, int)]
    images*: seq[ImageInfo]  ## image reads this tool batch; the turn loop
                            ## drains it into a follow-up user message
    changes*: OrderedTable[string, SessionChange]
      ## The session change log: first touch stores the original, later
      ## touches overwrite only the latest, so check time renders the net
      ## diff per mutated path. Rides the read cache because it is the
      ## one session-scoped ref already plumbed to every action executor;
      ## a nil cache (skill runs, some tests) simply records nothing.
    manifest*: Table[string, ManifestSig]
      ## The goal-mode tree manifest: the detection signature per path at
      ## the last observation (arm or fold). The before-bytes live in the
      ## snapshot store on disk (`snap.nim`), not in memory: arming copies
      ## the walked set under `.3code/goal/baseline/` and the fold reads
      ## originals back from there.
    manifestRoot*: string
    manifestPolicy*: string
      ## The resolved selection policy that produced `manifest`, in
      ## `ignore.policyText` form. Re-parsed by every later walk so
      ## capture, fold and diff/apply select the same paths even after
      ## `.3code/snap`, the alternate ignore file or the global defaults
      ## change mid-session.
    manifestArmed*: bool  ## false outside a harness mode: no walk, no fold
    manifestTime*: Time  ## arming moment; a newer mode file re-arms
    snapshotRefused*: bool
      ## The tree was over the arm limits: goal mode runs without a
      ## snapshot until disarm. A latch, not a re-check: the walk itself
      ## is the expensive part on exactly the trees that refuse.
    renamedFrom*: Table[string, string]
      ## Change-log paths that are renames: new path -> the arm-time path
      ## the inode moved from, so the render says "renamed" instead of a
      ## delete+create pair.
    shellTouched*: HashSet[string]
      ## Change-log paths with no before-bytes: mutated before arm, or
      ## over the store caps. The render says so instead of fabricating a
      ## before-state — the documented marker floor.
  ClearedSegment* = object
    ## One pre-clear conversation segment archived inside the same session so
    ## `.3log` stays one file across context clears and resume replays the full
    ## scrollback with clear dividers while keeping wire `messages` clean.
    messages*: JsonNode
    toolLog*: seq[ToolRecord]
    goalSteps*: seq[GoalStepRecord]
    btwAsides*: seq[BtwAsideRecord]
    hideDivider*: bool  ## true for `akClear`, whose tool banner already painted the divider
  PromptState* = object
    ## Cache proof for the constructed system prompt: `identity` is the
    ## `profileIdentity` stamp of the profile that built it, `skills` the
    ## discovered skills catalog substituted into it (the dynamic part
    ## persisted in the session file so resume can rebuild the exact
    ## bytes).
    system*: JsonNode
    identity*, skills*: string
  Session* = object
    promptState*: PromptState
    usage*: Usage
    lastPromptTokens*: int
    toolLog*: seq[ToolRecord]
    lastPrompt*: string  ## raw previous user input (`@>`), persisted so
                          ## the splice answers on the far side of a resume
    lastBtwQ*: string    ## last `:btw` question (`@?`); in-memory only
    lastBtwA*: string    ## last `:btw` answer (`@?`); in-memory only
    lastReply*: string   ## `@.` memory carried across a `:clear`, which
                          ## wipes the conversation the token reads
    lastCmd*: string     ## `@!` memory carried across a `:clear`
    lastBashOut*: string ## `@$` memory carried across a `:clear`
    savePath*: string
    profileName*: string
    created*: string
    cwd*: string
    name*: string  ## user-facing label (`:rename`), rides the session
                   ## record's body; "" when unnamed
    plan*: seq[PlanItem]
    readCache*: ReadCache
    goalNotified*: bool  ## the mode's work is NOT owed right now. Set when
                         ## a kickoff stanza reaches the model (or the user
                         ## cancels at the end-call boundary); cleared when a
                         ## verdict step lands in scrollback - the agent
                         ## reported back, so the work is owed again.
                         ## Persisted (session record `goal_notified`): a
                         ## launch with an open goal starts work immediately
                         ## unless this is set, and a cancelled turn is also
                         ## left alone (`workOwedOnLaunch`)
    goalSteps*: seq[GoalStepRecord]  ## verifier steps the session painted,
                                     ## anchored to their message position:
                                     ## replayed on resume so the goal verify
                                     ## survives loading scrollback from disk.
                                     ## Cleared with the conversation (:clear,
                                     ## compaction) like the tool log
    btwAsides*: seq[BtwAsideRecord]  ## `:btw` asides the session painted,
                                     ## anchored like the goal steps:
                                     ## replayed on resume so the asides
                                     ## survive loading scrollback from
                                     ## disk. Never part of the context.
    clearedSegments*: seq[ClearedSegment]  ## pre-clear segments kept in the
                                           ## same `.3log` session for full
                                           ## scrollback replay on resume;
                                           ## never sent on the wire.
    modeSnapshot*: string  ## the armed mode's file bytes at this turn's
                           ## start: the update-discipline and delta
                           ## baseline (transient; a resumed session starts
                           ## from no snapshot, delta unknown one turn)
    changeCountStart*: int  ## the change log's entry count at this turn's
                            ## start: content-aware work-happened baseline
    computerActivated*: bool
      ## Runtime-only marker that the computer-use activation note entered
      ## the conversation this run. Never persisted: resume starts with
      ## the tool off until `:computer` (or an explicit config/flag) again.
  ApiError* = object of CatchableError
    ## Base for all model/API failures. `callModel`'s retry loop and the
    ## turn loop catch this so every failure mode is handled uniformly.
  HttpError* = object of ApiError
    ## The server returned a response carrying an HTTP status code (any
    ## non-success code: 4xx client errors, 5xx server errors, etc.). The
    ## `code` field exposes it for programmatic handling; `msg` already
    ## carries the formatted detail including the status and provider
    ## prefix (`N from <provider>: ...`).
    code*: int
  NetworkHealthError* = object of ApiError
    ## Transport-level failure with no HTTP response: the network-quiet
    ## watchdog fired (the provider sent nothing for `QuietTooLongMs` and
    ## the cached socket was shut down), or the connect/read failed with a
    ## bare transport error. `callModel`'s retry loop catches it and treats
    ## it as a retryable server error, identical to a 5xx.
  ParseIssue* = object
    ## A syntax problem the text-mode parser surfaced on a fenced block
    ## (unterminated fence, orphan code-fence, malformed SEARCH/REPLACE).
    ## `line` is 1-indexed into the assistant reply.
    line*: int
    msg*: string
  InputEventKind* = enum
    ieNone
    ieLine       ## user submitted a prompt line (idle or buffered during turn)
    ieCommand    ## user submitted a colon :command during turn
    ieInterrupt  ## ESC / Ctrl-C pressed during turn
    ieQuit       ## Ctrl-D on empty line; exit the REPL

  InputEvent* = object
    kind*: InputEventKind
    text*: string
    displayText*: string
      ## Original editor text for transcript echo/history. Never model input.
    attachments*: seq[SubmittedAttachment]
      ## Payload-fresh captured images in prompt order. Offsets refer to the
      ## original label-bearing editor text.
    echoRows*: int
    echoed*: bool ## mid-turn queue-time echo already committed (hourglass item); the drain must not echo again

  InputState* = object
    ## Shared between the main thread and the buffered prompt thread during
    ## model/tool turns.
    turnActive*: bool
    shutdown*: bool
    eventQueue*: seq[InputEvent]

  WizardReadRequest* = object
    ## Main thread → input thread: run one `readLineWith` for the modal
    ## wizard with this prompt, return the result. The input thread is
    ## the only place that owns stdin and the termios raw mode, so the
    ## wizard plugs in here instead of running its own `editor.readLine`
    ## on the main thread (which would race the input thread's
    ## `posix.read` on the same fd and corrupt the editor's hook
    ## closures).
    prompt*: string
    hidechars*: bool
    noHistory*: bool

  WizardReadResultKind* = enum
    wrSubmitted  ## user pressed Enter; `text` holds the line
    wrCancelled  ## ESC / Ctrl-C; main thread raises InputCancelled
    wrEof        ## stdin closed; main thread raises EOFError

  WizardReadResponse* = object
    kind*: WizardReadResultKind
    text*: string

const
  InterruptedByUserMsg* = "interrupted by user"
  NetworkQuietPrefix* = "network quiet for"
    # Marker prefix the transport writes into `StreamOutcome.errMsg` when the
    # network-quiet watchdog fires. `callModel` checks this to raise a
    # `NetworkHealthError` and route it through the server-retry path.
  EmptyReplyMsg* = "empty reply - no content, no tool calls"
    # Canonical message the transport writes into `StreamOutcome.errMsg` when
    # a 200 OK arrives with no content, no tool_calls, and no finish_reason:
    # a transport anomaly, not a budget-starved empty turn. `callModel`'s
    # retry loop promotes any 200 OK that produced no assistant message to a
    # `NetworkHealthError` so it backs off and resends, instead of surfacing
    # a dead-end `HttpError (code 200)` on the first attempt. This constant
    # is the string the transport sites write; `isEmptyReplyMsg` identifies
    # it for display and tests.

proc providerOf*(p: Profile): string =
  ## Lower-case provider name from `Profile.name` ("nvidia.openai/gpt-oss-120b"
  ## -> "nvidia"). "" when no dot. Lives in types (not api) so both api
  ## and compact can dispatch on it without an import cycle.
  let dot = p.name.find('.')
  if dot < 0: "" else: p.name[0 ..< dot].toLowerAscii

proc responsesApi*(p: Profile): bool =
  ## True when this profile speaks the OpenAI Responses API (/responses
  ## instead of /chat/completions). First-party openai, plus `chatgpt`
  ## (the ChatGPT-subscription twin that posts to the Codex backend);
  ## anthropic may join the same dispatch later.
  let prov = providerOf(p)
  prov == "openai" or prov == "chatgpt"

func proModeWire*(model: string): string =
  ## Base model when `model` is a GPT-5.6/6 `-pro` selection, "" when
  ## it is not. Those pro tiers are `reasoning.mode` on first-party
  ## /responses, not model ids; the pre-5.6 Pro ids (`gpt-5.5-pro` and
  ## older) are real models and pass through untouched. Lives in types
  ## (not api) for the same reason as `responsesApi`: api and compact
  ## both translate model ids on the wire without an import cycle.
  if model.endsWith("-pro") and
      (model.startsWith("gpt-5.6") or model.startsWith("gpt-6")):
    result = model[0 .. ^5]

proc isInterruptedMsg*(msg: string): bool =
  ## Matches the bare `InterruptedByUserMsg` and variants that append
  ## context (e.g. "... during retry backoff"). Every raise of this class
  ## must route through the turn loop's `onTurnInterrupted` path so the
  ## turn-state reset (`inputTurnActive`) always runs; a suffix must not
  ## reclassify it as a generic error.
  msg == InterruptedByUserMsg or msg.startsWith(InterruptedByUserMsg & " ")

proc isNetworkQuietMsg*(msg: string): bool =
  msg.startsWith(NetworkQuietPrefix)

proc isEmptyReplyMsg*(msg: string): bool =
  msg == EmptyReplyMsg

func parseThinkBackMode*(s: string): ThinkBackMode =
  ## Config spelling of `ThinkBackMode`: `none`, `turn`, `all`, the
  ## exact set `validateConfig` admits. Unknown values return tbNone;
  ## config load rejects them before this sees them in practice.
  case s.strip.toLowerAscii
  of "none": tbNone
  of "turn": tbCurrentTurn
  of "all": tbAllTurns
  else: tbNone

func formatThinkBack*(m: ThinkBackMode): string =
  case m
  of tbNone: "none"
  of tbCurrentTurn: "turn"
  of tbAllTurns: "all"

proc die*(msg: string, code = 1) {.noreturn.} =
  # Leading newline: mid-turn deaths (unknown family, etc.) fire while the
  # cursor sits at the end of the just-submitted prompt line, which has no
  # trailing newline. Without this, the error appends to the prompt on the
  # same row. At startup the cursor is at col 0, so the extra line is inert.
  # Headless runs say nothing on any path; the exit code is the report.
  if not headlessMode:
    stderr.write "\n3code: " & msg & "\n"
    stderr.flushFile
  when defined(windows):
    # Under the ConPTY tty harness the pseudoconsole host relays the child's
    # output asynchronously. A child that writes and exits immediately races
    # that relay and the final write is dropped (reproduced with a bare
    # `fputs+return`: captured when it sleeps ~20ms first, lost otherwise).
    # Give the relay a bounded window so the harness sees the diagnostic.
    # Only under the test harness; a real console keeps the host alive.
    if runtime.get("frame_fd").len > 0:
      sleep(200)
  quit code
