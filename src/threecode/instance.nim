## Multi-instance thread runtime, cross-thread bridge, and global sandbox ask queue.
##
## Allows an arbitrary number of in-process 3code agent instances to run in
## their own OS threads while sharing a single terminal/UI output layer.
##
## ORC thread-safety discipline (mirroring `rpc.nim` and `btwthread.nim`):
## - Each instance thread allocates and owns its own Nim GC/ORC state
##   (`Session`, `messages`, `ReadCache`, `SandboxPolicy`, `FlailDetector`).
## - All cross-thread data (events, scrollback snapshots, prompts, status
##   strings, and queued sandbox asks) lives in `allocShared0` buffers inside
##   lock-guarded fixed-capacity slots — Nim ORC refcounts never cross thread
##   boundaries.
## - Per-thread execution context (`currentThreadBridge`, `currentThreadId`,
##   `currentThreadCwd`, etc.) uses `{.threadvar.}` so leaf modules (`util`,
##   `api`, `sandbox`, `actions`, `streamexec`, `display`, `turns`, `goal`)
##   automatically isolate worker threads without breaking single-session main
##   thread paths.

import std/[atomics, locks, os, times]
import types, runtime

const
  MaxInstances* = 256
  InstanceEventCap* = 2048
  InstanceScrollCap* = 512
  InstanceInputCap* = 16
  MaxQueuedAsks* = 128
  DefaultGlobalAskTimeoutMs* = 60_000

type
  SharedStr* = object
    data*: cstring
    len*: int

  InstanceKind* = enum
    ikMain
    ikBurstWorker
    ikAgent

  InstanceState* = enum
    isStarting
    isRunning
    isVerifying
    isApplying
    isWaitingAsk
    isIdle
    isDone
    isBlocked
    isFailed
    isCancelled

  InstanceEventKind* = enum
    iekTranscript   ## committed ANSI transcript block
    iekDelta        ## live assistant text chunk
    iekReasoning    ## live reasoning text chunk
    iekToolBanner   ## running tool banner label
    iekToolLine     ## streaming tool output line
    iekToolClear    ## tool finished; clear volatile viewport
    iekNotice       ## concise harness status notice
    iekError        ## error line
    iekUsage        ## usage receipt update
    iekState        ## instance state transition

  InstanceEvent* = object
    seqNum*: int64
    kind*: InstanceEventKind
    text*: string

  SharedEventSlot = object
    seqNum: int64
    kind: InstanceEventKind
    text: SharedStr

  SharedInputSlot = object
    text: SharedStr
    isCommand: bool

  InstanceBridge* = object
    ## Strictly ORC-free cross-thread bridge for one running 3code instance.
    gate*: Lock
    id*: int
    kind*: InstanceKind
    active*: Atomic[bool]
    state*: Atomic[int]
    interrupted*: Atomic[bool]
    interruptCount*: Atomic[int32]
    retryNow*: Atomic[bool]
    attached*: Atomic[bool]
    waitingAsk*: Atomic[bool]
    promptTokens*: Atomic[int64]
    completionTokens*: Atomic[int64]
    cachedTokens*: Atomic[int64]
    totalTokens*: Atomic[int64]
    contextWindow*: Atomic[int]
    startedAt*: Atomic[int64]
    finishedAt*: Atomic[int64]
    label*: SharedStr
    cwd*: SharedStr
    model*: SharedStr
    statusNote*: SharedStr
    liveBanner*: SharedStr
    # Streaming event ring
    events: array[InstanceEventCap, SharedEventSlot]
    evHead: int
    evCount: int
    evNextSeq: int64
    # Committed scrollback ring (for replay when switching UI to this instance)
    scroll: array[InstanceScrollCap, SharedStr]
    scHead: int
    scCount: int
    # User input inbox (when UI is attached to this instance)
    inputs: array[InstanceInputCap, SharedInputSlot]
    inHead: int
    inCount: int

  InstanceInfo* = object
    ## Value snapshot of an instance for listing (`:agents`) and status chrome.
    id*: int
    kind*: InstanceKind
    active*: bool
    state*: InstanceState
    attached*: bool
    waitingAsk*: bool
    label*: string
    cwd*: string
    model*: string
    statusNote*: string
    liveBanner*: string
    promptTokens*: int64
    completionTokens*: int64
    cachedTokens*: int64
    totalTokens*: int64
    contextWindow*: int
    startedAt*: int64
    finishedAt*: int64

  AskDecisionKind* = enum
    adkPending
    adkAllow
    adkAllowDir
    adkDeny
    adkRule
    adkTimeout
    adkCancelled

  QueuedAskSlot* = object
    ## ORC-free shared-heap slot for one pending sandbox ask from any thread.
    gate*: Lock
    askId*: int
    workerId*: int
    isHost*: bool
    readOnly*: bool
    offerWide*: bool
    port*: uint16
    target*: SharedStr
    shown*: SharedStr
    host*: SharedStr
    wideTarget*: SharedStr
    wideLabel*: SharedStr
    cmd*: SharedStr
    retryNoun*: SharedStr
    rootCwd*: SharedStr
    decided*: Atomic[bool]
    popped*: Atomic[bool]
    decision*: Atomic[int]
    granted*: Atomic[bool]
    ruleText*: SharedStr
    diffRemoved*: SharedStr
    diffAdded*: SharedStr
    resolutionNote*: SharedStr

  QueuedAskSnapshot* = object
    askId*: int
    workerId*: int
    isHost*: bool
    readOnly*: bool
    offerWide*: bool
    port*: uint16
    target*: string
    shown*: string
    host*: string
    wideTarget*: string
    wideLabel*: string
    cmd*: string
    retryNoun*: string
    rootCwd*: string
    queuePos*: int
    queueLen*: int

# ---------- SharedStr helpers ----------

proc freeS*(s: var SharedStr) {.gcsafe.} =
  if s.data != nil:
    deallocShared(s.data)
    s.data = nil
    s.len = 0

proc setS*(s: var SharedStr; v: string) {.gcsafe.} =
  freeS(s)
  if v.len > 0:
    s.data = cast[cstring](allocShared0(v.len + 1))
    copyMem(s.data, unsafeAddr v[0], v.len)
    s.len = v.len

proc getS*(s: SharedStr): string {.gcsafe.} =
  if s.len <= 0 or s.data == nil:
    return ""
  result = newString(s.len)
  copyMem(addr result[0], s.data, s.len)

# ---------- Thread-local execution context ----------

var
  currentThreadBridge {.threadvar.}: ptr InstanceBridge
  currentThreadId {.threadvar.}: int
  currentThreadCwd {.threadvar.}: string
  currentThreadSideCall {.threadvar.}: bool
  currentThreadBashDiagPrefix {.threadvar.}: string
  currentThreadBashRetryNote {.threadvar.}: string
  currentThreadWebBlockedHost {.threadvar.}: tuple[host: string, port: uint16]
  currentThreadEmptyRetryLevel {.threadvar.}: int
  currentThreadEmptyLastTs {.threadvar.}: float
  currentThreadLastReqBytes {.threadvar.}: int

proc bindThreadInstance*(bridge: ptr InstanceBridge; cwd: string) {.gcsafe.} =
  ## Bind the calling OS thread to an isolated instance context.
  currentThreadBridge = bridge
  currentThreadId = if bridge != nil: bridge[].id else: 0
  currentThreadCwd = cwd
  currentThreadSideCall = false
  currentThreadBashDiagPrefix = ""
  currentThreadBashRetryNote = ""
  currentThreadWebBlockedHost = ("", 0'u16)
  currentThreadEmptyRetryLevel = 0
  currentThreadEmptyLastTs = 0.0
  currentThreadLastReqBytes = 0

proc unbindThreadInstance*() {.gcsafe.} =
  currentThreadBridge = nil
  currentThreadId = 0
  currentThreadCwd = ""
  currentThreadSideCall = false
  currentThreadBashDiagPrefix = ""
  currentThreadBashRetryNote = ""
  currentThreadWebBlockedHost = ("", 0'u16)

proc inWorkerThread*(): bool {.inline, gcsafe.} =
  currentThreadBridge != nil and currentThreadId > 0

proc currentInstanceId*(): int {.inline, gcsafe.} =
  currentThreadId

proc currentInstanceBridge*(): ptr InstanceBridge {.inline, gcsafe.} =
  currentThreadBridge

proc currentInstanceCwd*(): string {.inline, gcsafe.} =
  currentThreadCwd

proc setCurrentInstanceCwd*(cwd: string) {.inline, gcsafe.} =
  currentThreadCwd = cwd
  if currentThreadBridge != nil:
    withLock currentThreadBridge[].gate:
      setS(currentThreadBridge[].cwd, cwd)

proc currentInstanceSideCall*(): bool {.inline, gcsafe.} =
  currentThreadSideCall

proc setCurrentInstanceSideCall*(v: bool) {.inline, gcsafe.} =
  currentThreadSideCall = v

proc currentInstanceBashDiagPrefix*(): string {.inline, gcsafe.} =
  currentThreadBashDiagPrefix

proc setCurrentInstanceBashDiagPrefix*(s: string) {.inline, gcsafe.} =
  currentThreadBashDiagPrefix = s

proc currentInstanceBashRetryNote*(): string {.inline, gcsafe.} =
  currentThreadBashRetryNote

proc setCurrentInstanceBashRetryNote*(s: string) {.inline, gcsafe.} =
  currentThreadBashRetryNote = s

proc currentInstanceWebBlockedHost*(): tuple[host: string, port: uint16] {.inline, gcsafe.} =
  currentThreadWebBlockedHost

proc setCurrentInstanceWebBlockedHost*(v: tuple[host: string, port: uint16]) {.inline, gcsafe.} =
  currentThreadWebBlockedHost = v

proc currentInstanceEmptyRetryLevel*(): int {.inline, gcsafe.} =
  currentThreadEmptyRetryLevel

proc setCurrentInstanceEmptyRetryLevel*(v: int) {.inline, gcsafe.} =
  currentThreadEmptyRetryLevel = v

proc currentInstanceEmptyLastTs*(): float {.inline, gcsafe.} =
  currentThreadEmptyLastTs

proc setCurrentInstanceEmptyLastTs*(v: float) {.inline, gcsafe.} =
  currentThreadEmptyLastTs = v

proc currentInstanceLastReqBytes*(): int {.inline, gcsafe.} =
  currentThreadLastReqBytes

proc setCurrentInstanceLastReqBytes*(v: int) {.inline, gcsafe.} =
  currentThreadLastReqBytes = v

proc currentInstanceInterruptedPtr*(): ptr Atomic[bool] {.inline, gcsafe.} =
  if inWorkerThread(): addr currentThreadBridge[].interrupted else: nil

proc isCurrentInstanceInterrupted*(): bool {.inline, gcsafe.} =
  if inWorkerThread(): currentThreadBridge[].interrupted.load(moAcquire) else: false

proc currentInstanceInterruptsSeen*(): int32 {.inline, gcsafe.} =
  if inWorkerThread(): currentThreadBridge[].interruptCount.load(moAcquire) else: 0'i32

proc setCurrentInstanceInterrupted*(v: bool) {.inline, gcsafe.} =
  if inWorkerThread():
    currentThreadBridge[].interrupted.store(v, moRelease)
    if v:
      discard currentThreadBridge[].interruptCount.fetchAdd(1, moAcquire)

proc requestCurrentInstanceRetryNow*() {.inline, gcsafe.} =
  if inWorkerThread():
    currentThreadBridge[].retryNow.store(true, moRelease)

proc takeCurrentInstanceRetryNow*(): bool {.inline, gcsafe.} =
  if inWorkerThread():
    currentThreadBridge[].retryNow.exchange(false, moAcquire)
  else:
    false

# ---------- InstanceBridge operations ----------

proc initBridge(b: ptr InstanceBridge; id: int; kind: InstanceKind;
                label, cwd, model: string) {.gcsafe.} =
  initLock(b[].gate)
  b[].id = id
  b[].kind = kind
  b[].active.store(true, moRelease)
  b[].state.store(ord(isStarting), moRelease)
  b[].interrupted.store(false, moRelease)
  b[].interruptCount.store(0, moRelease)
  b[].retryNow.store(false, moRelease)
  b[].attached.store(id == 0, moRelease)
  b[].waitingAsk.store(false, moRelease)
  b[].promptTokens.store(0, moRelease)
  b[].completionTokens.store(0, moRelease)
  b[].cachedTokens.store(0, moRelease)
  b[].totalTokens.store(0, moRelease)
  b[].contextWindow.store(0, moRelease)
  b[].startedAt.store(toUnix(getTime()), moRelease)
  b[].finishedAt.store(0, moRelease)
  withLock b[].gate:
    setS(b[].label, label)
    setS(b[].cwd, cwd)
    setS(b[].model, model)

proc destroyBridge(b: ptr InstanceBridge) {.gcsafe.} =
  if b == nil: return
  withLock b[].gate:
    freeS(b[].label)
    freeS(b[].cwd)
    freeS(b[].model)
    freeS(b[].statusNote)
    freeS(b[].liveBanner)
    for i in 0 ..< InstanceEventCap:
      freeS(b[].events[i].text)
    for i in 0 ..< InstanceScrollCap:
      freeS(b[].scroll[i])
    for i in 0 ..< InstanceInputCap:
      freeS(b[].inputs[i].text)
  deinitLock(b[].gate)
  deallocShared(b)

proc bridgeSetState*(b: ptr InstanceBridge; st: InstanceState;
                     note = "") {.gcsafe.} =
  if b == nil: return
  b[].state.store(ord(st), moRelease)
  if st in {isDone, isBlocked, isFailed, isCancelled}:
    b[].finishedAt.store(toUnix(getTime()), moRelease)
  if note.len > 0:
    withLock b[].gate:
      setS(b[].statusNote, note)

proc bridgeSetLiveBanner*(b: ptr InstanceBridge; banner: string) {.gcsafe.} =
  if b == nil: return
  withLock b[].gate:
    setS(b[].liveBanner, banner)

proc bridgeUpdateUsage*(b: ptr InstanceBridge; u: Usage; window: int) {.gcsafe.} =
  if b == nil: return
  b[].promptTokens.store(u.promptTokens.int64, moRelease)
  b[].completionTokens.store(u.completionTokens.int64, moRelease)
  b[].cachedTokens.store(u.cachedTokens.int64, moRelease)
  b[].totalTokens.store(u.totalTokens.int64, moRelease)
  if window > 0:
    b[].contextWindow.store(window, moRelease)

proc bridgePushEvent*(b: ptr InstanceBridge; kind: InstanceEventKind;
                      text: string) {.gcsafe.} =
  if b == nil: return
  withLock b[].gate:
    inc b[].evNextSeq
    let idx =
      if b[].evCount < InstanceEventCap:
        let pos = (b[].evHead + b[].evCount) mod InstanceEventCap
        inc b[].evCount
        pos
      else:
        let pos = b[].evHead
        b[].evHead = (b[].evHead + 1) mod InstanceEventCap
        pos
    b[].events[idx].seqNum = b[].evNextSeq
    b[].events[idx].kind = kind
    setS(b[].events[idx].text, text)
    if kind == iekTranscript and text.len > 0:
      let sIdx =
        if b[].scCount < InstanceScrollCap:
          let pos = (b[].scHead + b[].scCount) mod InstanceScrollCap
          inc b[].scCount
          pos
        else:
          let pos = b[].scHead
          b[].scHead = (b[].scHead + 1) mod InstanceScrollCap
          pos
      setS(b[].scroll[sIdx], text)

proc bridgeLatestSeq*(b: ptr InstanceBridge): int64 {.gcsafe.} =
  if b == nil: return 0
  withLock b[].gate:
    result = b[].evNextSeq

proc bridgeDrainEvents*(b: ptr InstanceBridge; afterSeq: var int64): seq[InstanceEvent] {.gcsafe.} =
  if b == nil: return @[]
  withLock b[].gate:
    for offset in 0 ..< b[].evCount:
      let idx = (b[].evHead + offset) mod InstanceEventCap
      let sn = b[].events[idx].seqNum
      if sn > afterSeq:
        result.add InstanceEvent(
          seqNum: sn,
          kind: b[].events[idx].kind,
          text: getS(b[].events[idx].text))
        afterSeq = sn

proc bridgeScrollback*(b: ptr InstanceBridge): seq[string] {.gcsafe.} =
  if b == nil: return @[]
  withLock b[].gate:
    result = newSeqOfCap[string](b[].scCount)
    for offset in 0 ..< b[].scCount:
      let idx = (b[].scHead + offset) mod InstanceScrollCap
      result.add getS(b[].scroll[idx])

proc bridgePushInput*(b: ptr InstanceBridge; text: string;
                      isCommand = false): bool {.gcsafe.} =
  if b == nil: return false
  withLock b[].gate:
    if b[].inCount >= InstanceInputCap:
      return false
    let pos = (b[].inHead + b[].inCount) mod InstanceInputCap
    setS(b[].inputs[pos].text, text)
    b[].inputs[pos].isCommand = isCommand
    inc b[].inCount
    result = true

proc bridgePopInput*(b: ptr InstanceBridge; text: var string;
                     isCommand: var bool): bool {.gcsafe.} =
  if b == nil: return false
  withLock b[].gate:
    if b[].inCount <= 0:
      return false
    let pos = b[].inHead
    text = getS(b[].inputs[pos].text)
    isCommand = b[].inputs[pos].isCommand
    freeS(b[].inputs[pos].text)
    b[].inHead = (b[].inHead + 1) mod InstanceInputCap
    dec b[].inCount
    result = true

proc bridgeSnapshot*(b: ptr InstanceBridge): InstanceInfo {.gcsafe.} =
  if b == nil: return
  result.id = b[].id
  result.kind = b[].kind
  result.active = b[].active.load(moAcquire)
  let rawSt = b[].state.load(moAcquire)
  result.state =
    if rawSt >= ord(low(InstanceState)) and rawSt <= ord(high(InstanceState)):
      InstanceState(rawSt)
    else: isIdle
  result.attached = b[].attached.load(moAcquire)
  result.waitingAsk = b[].waitingAsk.load(moAcquire)
  result.promptTokens = b[].promptTokens.load(moAcquire)
  result.completionTokens = b[].completionTokens.load(moAcquire)
  result.cachedTokens = b[].cachedTokens.load(moAcquire)
  result.totalTokens = b[].totalTokens.load(moAcquire)
  result.contextWindow = b[].contextWindow.load(moAcquire)
  result.startedAt = b[].startedAt.load(moAcquire)
  result.finishedAt = b[].finishedAt.load(moAcquire)
  withLock b[].gate:
    result.label = getS(b[].label)
    result.cwd = getS(b[].cwd)
    result.model = getS(b[].model)
    result.statusNote = getS(b[].statusNote)
    result.liveBanner = getS(b[].liveBanner)

# ---------- Global Instance Registry ----------

var
  regLock: Lock
  regSlots: array[MaxInstances, ptr InstanceBridge]
  regCount = 0
  regNextWorkerId: Atomic[int]
  regAttachedId: Atomic[int]

initLock(regLock)

proc allocateWorkerId*(): int {.gcsafe.} =
  ## Strictly increasing numeric worker ID starting at 1.
  {.cast(gcsafe).}:
    regNextWorkerId.fetchAdd(1, moAcquire) + 1

proc resetWorkerIdCounter*() {.gcsafe.} =
  ## Reset worker ID numbering (used in tests or fresh process setups).
  {.cast(gcsafe).}:
    regNextWorkerId.store(0, moRelease)

proc registerInstance*(kind: InstanceKind; label, cwd, model: string;
                       explicitId = -1): ptr InstanceBridge {.gcsafe.} =
  let id =
    if explicitId >= 0: explicitId
    elif kind == ikMain: 0
    else: allocateWorkerId()
  let b = cast[ptr InstanceBridge](allocShared0(sizeof(InstanceBridge)))
  initBridge(b, id, kind, label, cwd, model)
  {.cast(gcsafe).}:
    withLock regLock:
      # Replace existing slot with the same id (e.g. re-registering main 0)
      for i in 0 ..< regCount:
        if regSlots[i] != nil and regSlots[i][].id == id:
          let old = regSlots[i]
          regSlots[i] = b
          destroyBridge(old)
          return b
      if regCount < MaxInstances:
        regSlots[regCount] = b
        inc regCount
      else:
        # Evict oldest inactive worker slot if full
        var evicted = false
        for i in 0 ..< regCount:
          if regSlots[i] != nil and regSlots[i][].id != 0 and
              not regSlots[i][].active.load(moAcquire):
            destroyBridge(regSlots[i])
            regSlots[i] = b
            evicted = true
            break
        if not evicted:
          destroyBridge(b)
          return nil
  b

proc ensureMainInstance*(cwd, model: string): ptr InstanceBridge {.gcsafe.} =
  {.cast(gcsafe).}:
    withLock regLock:
      for i in 0 ..< regCount:
        if regSlots[i] != nil and regSlots[i][].id == 0:
          let b = regSlots[i]
          withLock b[].gate:
            setS(b[].cwd, cwd)
            setS(b[].model, model)
          return b
  registerInstance(ikMain, "main", cwd, model, explicitId = 0)

proc findInstance*(id: int): ptr InstanceBridge {.gcsafe.} =
  {.cast(gcsafe).}:
    withLock regLock:
      for i in 0 ..< regCount:
        if regSlots[i] != nil and regSlots[i][].id == id:
          return regSlots[i]
  nil

proc listInstances*(): seq[InstanceInfo] {.gcsafe.} =
  {.cast(gcsafe).}:
    withLock regLock:
      for i in 0 ..< regCount:
        if regSlots[i] != nil:
          result.add bridgeSnapshot(regSlots[i])

proc attachedInstanceId*(): int {.gcsafe.} =
  {.cast(gcsafe).}:
    regAttachedId.load(moAcquire)

proc setAttachedInstance*(id: int): bool {.gcsafe.} =
  {.cast(gcsafe).}:
    withLock regLock:
      var found = false
      for i in 0 ..< regCount:
        if regSlots[i] != nil and regSlots[i][].id == id:
          found = true
          break
      if not found:
        return false
      for i in 0 ..< regCount:
        if regSlots[i] != nil:
          regSlots[i][].attached.store(regSlots[i][].id == id, moRelease)
      regAttachedId.store(id, moRelease)
      return true

proc requestInstanceInterrupt*(id: int) {.gcsafe.} =
  let b = findInstance(id)
  if b != nil:
    b[].interrupted.store(true, moRelease)
    discard b[].interruptCount.fetchAdd(1, moAcquire)

proc interruptAllWorkers*() {.gcsafe.} =
  {.cast(gcsafe).}:
    withLock regLock:
      for i in 0 ..< regCount:
        let b = regSlots[i]
        if b != nil and b[].id > 0:
          b[].interrupted.store(true, moRelease)
          discard b[].interruptCount.fetchAdd(1, moAcquire)

proc activeWorkerCount*(): int {.gcsafe.} =
  {.cast(gcsafe).}:
    withLock regLock:
      for i in 0 ..< regCount:
        let b = regSlots[i]
        if b != nil and b[].id > 0 and b[].active.load(moAcquire):
          inc result

proc clearFinishedWorkers*() {.gcsafe.} =
  ## Free finished worker bridges while keeping main (0) and any live workers.
  {.cast(gcsafe).}:
    withLock regLock:
      var writeIdx = 0
      let curAtt = regAttachedId.load(moAcquire)
      for i in 0 ..< regCount:
        let b = regSlots[i]
        if b != nil and b[].id > 0 and not b[].active.load(moAcquire):
          if b[].id == curAtt:
            regAttachedId.store(0, moRelease)
          destroyBridge(b)
          regSlots[i] = nil
        else:
          regSlots[writeIdx] = b
          if writeIdx != i: regSlots[i] = nil
          inc writeIdx
      regCount = writeIdx

proc stateLabel*(st: InstanceState): string =
  case st
  of isStarting: "starting"
  of isRunning: "running"
  of isVerifying: "verifying"
  of isApplying: "merging"
  of isWaitingAsk: "waiting_ask"
  of isIdle: "idle"
  of isDone: "done"
  of isBlocked: "blocked"
  of isFailed: "failed"
  of isCancelled: "cancelled"

# ---------- Global Multiplexed Sandbox Ask Queue ----------
#
# Any backgrounded worker hitting a sandbox `ask` rule enqueues here.
# One shared deadline governs the entire queue:
# - Resets to 60s (or `ask_timeout_ms`) whenever a new ask is queued
# - Resets to 60s on any keyboard byte or whenever an ask is answered (incl. RPC)
# - If the deadline expires, ALL queued asks are denied simultaneously.

var
  askQueueLock: Lock
  askQueueSlots: array[MaxQueuedAsks, ptr QueuedAskSlot]
  askQueueHead = 0
  askQueueCount = 0
  askNextId: Atomic[int]
  askQueueVersion: Atomic[int]
  askSharedDeadline: float = 0.0
  askQueueNotifyHook*: proc(workerId: int; shown: string; queueLen: int) {.gcsafe.} = nil

initLock(askQueueLock)

proc globalAskTimeoutMs*(): int {.gcsafe.} =
  let v = runtime.num("ask_timeout_ms", 0)
  if v > 0: v else: DefaultGlobalAskTimeoutMs

proc freeAskSlot*(slot: ptr QueuedAskSlot) {.gcsafe.} =
  if slot == nil: return
  withLock slot[].gate:
    freeS(slot[].target)
    freeS(slot[].shown)
    freeS(slot[].host)
    freeS(slot[].wideTarget)
    freeS(slot[].wideLabel)
    freeS(slot[].cmd)
    freeS(slot[].retryNoun)
    freeS(slot[].rootCwd)
    freeS(slot[].ruleText)
    freeS(slot[].diffRemoved)
    freeS(slot[].diffAdded)
    freeS(slot[].resolutionNote)
  deinitLock(slot[].gate)
  deallocShared(slot)

proc formatAskHeader*(workerId, queuePos, queueLen: int;
                      icon, askVerb, shown: string): string =
  ## Format the sandbox ask question header:
  ## - Single ask from main: `<icon> allow ~/foo?`
  ## - Single ask from worker 2: `<icon> [#2] allow ~/foo?`
  ## - Queued asks (1 of 3) from worker 2: `<icon> [#2] (1 of 3) allow ~/foo?`
  ## - Queued asks (1 of 3) from main: `<icon> (1 of 3) allow ~/foo?`
  result = icon & " "
  if workerId > 0:
    result.add "[#" & $workerId & "] "
  if queueLen > 1:
    result.add "(" & $queuePos & " of " & $queueLen & ") "
  result.add askVerb & " " & shown & "?"

proc globalAskQueueLen*(): int {.gcsafe.} =
  {.cast(gcsafe).}:
    withLock askQueueLock:
      result = askQueueCount

proc globalAskQueueVersion*(): int {.gcsafe.} =
  {.cast(gcsafe).}:
    askQueueVersion.load(moAcquire)

proc resetGlobalAskTimer*(timeoutMs = -1) {.gcsafe.} =
  ## Reset the single shared deadline to full budget (default 60s).
  let cap = if timeoutMs > 0: timeoutMs else: globalAskTimeoutMs()
  {.cast(gcsafe).}:
    withLock askQueueLock:
      if askQueueCount > 0:
        askSharedDeadline = epochTime() + cap.float / 1000.0
    discard askQueueVersion.fetchAdd(1, moRelease)

proc enqueueGlobalAsk*(workerId: int; isHost, readOnly, offerWide: bool;
                       port: uint16; target, shown, host, wideTarget,
                       wideLabel, cmd, retryNoun, rootCwd: string;
                       timeoutMs = -1): ptr QueuedAskSlot {.gcsafe.} =
  ## Queue a sandbox ask from any thread and reset the shared timer to 60s.
  let slot = cast[ptr QueuedAskSlot](allocShared0(sizeof(QueuedAskSlot)))
  initLock(slot[].gate)
  slot[].askId = askNextId.fetchAdd(1, moAcquire) + 1
  slot[].workerId = workerId
  slot[].isHost = isHost
  slot[].readOnly = readOnly
  slot[].offerWide = offerWide
  slot[].port = port
  slot[].decided.store(false, moRelease)
  slot[].popped.store(false, moRelease)
  slot[].decision.store(ord(adkPending), moRelease)
  slot[].granted.store(false, moRelease)
  withLock slot[].gate:
    setS(slot[].target, target)
    setS(slot[].shown, shown)
    setS(slot[].host, host)
    setS(slot[].wideTarget, wideTarget)
    setS(slot[].wideLabel, wideLabel)
    setS(slot[].cmd, cmd)
    setS(slot[].retryNoun, retryNoun)
    setS(slot[].rootCwd, rootCwd)

  let cap = if timeoutMs > 0: timeoutMs else: globalAskTimeoutMs()
  var qLen = 0
  var enqueued = false
  {.cast(gcsafe).}:
    withLock askQueueLock:
      if askQueueCount < MaxQueuedAsks:
        let pos = (askQueueHead + askQueueCount) mod MaxQueuedAsks
        askQueueSlots[pos] = slot
        inc askQueueCount
        qLen = askQueueCount
        # Every new ask resets the single shared deadline to 60s.
        askSharedDeadline = epochTime() + cap.float / 1000.0
        enqueued = true
    if enqueued:
      discard askQueueVersion.fetchAdd(1, moRelease)
  if not enqueued:
    slot[].decision.store(ord(adkDeny), moRelease)
    slot[].popped.store(true, moRelease)
    slot[].decided.store(true, moRelease)
    return slot

  let br = findInstance(workerId)
  if br != nil:
    br[].waitingAsk.store(true, moRelease)
    bridgeSetState(br, isWaitingAsk)

  {.cast(gcsafe).}:
    if askQueueNotifyHook != nil:
      askQueueNotifyHook(workerId, shown, qLen)
  slot

proc peekGlobalAsk*(): tuple[has: bool, snap: QueuedAskSnapshot,
                             remainS: int, expired: bool] {.gcsafe.} =
  {.cast(gcsafe).}:
    withLock askQueueLock:
      if askQueueCount <= 0:
        return (false, QueuedAskSnapshot(), 0, false)
      let slot = askQueueSlots[askQueueHead]
      if slot == nil:
        return (false, QueuedAskSnapshot(), 0, false)
      let now = epochTime()
      let left = askSharedDeadline - now
      let exp = left <= 0.0
      let remS = max(0, int(left * 1000.0 + 999.0) div 1000)
      var snap = QueuedAskSnapshot(
        askId: slot[].askId,
        workerId: slot[].workerId,
        isHost: slot[].isHost,
        readOnly: slot[].readOnly,
        offerWide: slot[].offerWide,
        port: slot[].port,
        queuePos: 1,
        queueLen: askQueueCount)
      withLock slot[].gate:
        snap.target = getS(slot[].target)
        snap.shown = getS(slot[].shown)
        snap.host = getS(slot[].host)
        snap.wideTarget = getS(slot[].wideTarget)
        snap.wideLabel = getS(slot[].wideLabel)
        snap.cmd = getS(slot[].cmd)
        snap.retryNoun = getS(slot[].retryNoun)
        snap.rootCwd = getS(slot[].rootCwd)
      return (true, snap, remS, exp)

proc resolveHeadGlobalAsk*(askId: int; decision: AskDecisionKind;
                           granted: bool;
                           diffRemoved = ""; diffAdded = "";
                           resolutionNote = "";
                           timeoutMs = -1): bool {.gcsafe.} =
  ## Pop and resolve the head ask if its ID matches, and reset the shared
  ## timer to 60s for any remaining queued asks (belt & suspenders for RPC).
  let cap = if timeoutMs > 0: timeoutMs else: globalAskTimeoutMs()
  var slot: ptr QueuedAskSlot = nil
  {.cast(gcsafe).}:
    withLock askQueueLock:
      if askQueueCount <= 0:
        return false
      let head = askQueueSlots[askQueueHead]
      if head == nil or head[].askId != askId:
        return false
      slot = head
      askQueueSlots[askQueueHead] = nil
      askQueueHead = (askQueueHead + 1) mod MaxQueuedAsks
      dec askQueueCount
      if askQueueCount > 0:
        # Answering resets the shared timer to 60s for remaining asks.
        askSharedDeadline = epochTime() + cap.float / 1000.0
      else:
        askSharedDeadline = 0.0
    discard askQueueVersion.fetchAdd(1, moRelease)
  if slot == nil:
    return false
  withLock slot[].gate:
    setS(slot[].diffRemoved, diffRemoved)
    setS(slot[].diffAdded, diffAdded)
    setS(slot[].resolutionNote, resolutionNote)
  slot[].granted.store(granted, moRelease)
  slot[].decision.store(ord(decision), moRelease)
  slot[].popped.store(true, moRelease)
  slot[].decided.store(true, moRelease)
  let br = findInstance(slot[].workerId)
  if br != nil:
    br[].waitingAsk.store(false, moRelease)
    if br[].state.load(moAcquire) == ord(isWaitingAsk):
      bridgeSetState(br, isRunning)
  true

proc expireAllGlobalAsks*(): int {.gcsafe.} =
  ## Shared timer expired: deny ALL queued asks at once.
  var expiredSlots: seq[ptr QueuedAskSlot]
  {.cast(gcsafe).}:
    withLock askQueueLock:
      while askQueueCount > 0:
        let slot = askQueueSlots[askQueueHead]
        askQueueSlots[askQueueHead] = nil
        askQueueHead = (askQueueHead + 1) mod MaxQueuedAsks
        dec askQueueCount
        if slot != nil:
          expiredSlots.add slot
      askSharedDeadline = 0.0
    if expiredSlots.len > 0:
      discard askQueueVersion.fetchAdd(1, moRelease)
  for slot in expiredSlots:
    slot[].granted.store(false, moRelease)
    slot[].decision.store(ord(adkTimeout), moRelease)
    slot[].popped.store(true, moRelease)
    slot[].decided.store(true, moRelease)
    let br = findInstance(slot[].workerId)
    if br != nil:
      br[].waitingAsk.store(false, moRelease)
      if br[].state.load(moAcquire) == ord(isWaitingAsk):
        bridgeSetState(br, isRunning)
  expiredSlots.len

proc cancelGlobalAskById*(askId: int): bool {.gcsafe.} =
  ## Remove and cancel a specific queued ask (e.g. when its worker is cancelled).
  var found: ptr QueuedAskSlot = nil
  {.cast(gcsafe).}:
    withLock askQueueLock:
      for offset in 0 ..< askQueueCount:
        let idx = (askQueueHead + offset) mod MaxQueuedAsks
        if askQueueSlots[idx] != nil and askQueueSlots[idx][].askId == askId:
          found = askQueueSlots[idx]
          # Shift subsequent entries left to preserve FIFO order
          for k in offset ..< askQueueCount - 1:
            let dst = (askQueueHead + k) mod MaxQueuedAsks
            let src = (askQueueHead + k + 1) mod MaxQueuedAsks
            askQueueSlots[dst] = askQueueSlots[src]
          let tail = (askQueueHead + askQueueCount - 1) mod MaxQueuedAsks
          askQueueSlots[tail] = nil
          dec askQueueCount
          if askQueueCount == 0:
            askSharedDeadline = 0.0
          break
    if found != nil:
      discard askQueueVersion.fetchAdd(1, moRelease)
  if found == nil:
    return false
  found[].granted.store(false, moRelease)
  found[].decision.store(ord(adkCancelled), moRelease)
  found[].popped.store(true, moRelease)
  found[].decided.store(true, moRelease)
  let br = findInstance(found[].workerId)
  if br != nil:
    br[].waitingAsk.store(false, moRelease)
  true

proc cancelAllGlobalAsks*(): int {.gcsafe.} =
  ## Cancel every queued ask (e.g. when aborting the entire burst run).
  var cancelled: seq[ptr QueuedAskSlot]
  {.cast(gcsafe).}:
    withLock askQueueLock:
      while askQueueCount > 0:
        let slot = askQueueSlots[askQueueHead]
        askQueueSlots[askQueueHead] = nil
        askQueueHead = (askQueueHead + 1) mod MaxQueuedAsks
        dec askQueueCount
        if slot != nil:
          cancelled.add slot
      askSharedDeadline = 0.0
    if cancelled.len > 0:
      discard askQueueVersion.fetchAdd(1, moRelease)
  for slot in cancelled:
    slot[].granted.store(false, moRelease)
    slot[].decision.store(ord(adkCancelled), moRelease)
    slot[].popped.store(true, moRelease)
    slot[].decided.store(true, moRelease)
    let br = findInstance(slot[].workerId)
    if br != nil:
      br[].waitingAsk.store(false, moRelease)
  cancelled.len

proc waitGlobalAskSlot*(slot: ptr QueuedAskSlot;
                        isCancelled: proc(): bool {.gcsafe.} = nil):
    tuple[decision: AskDecisionKind, granted: bool,
          diffRemoved, diffAdded, resolutionNote: string] {.gcsafe.} =
  ## Worker-thread side: wait until the UI resolves, expires, or cancels `slot`.
  ## Safely frees `slot` once it is popped from the queue.
  while not slot[].decided.load(moAcquire):
    if isCancelled != nil and isCancelled():
      discard cancelGlobalAskById(slot[].askId)
      if slot[].decided.load(moAcquire): break
    sleep(20)
  let rawDec = slot[].decision.load(moAcquire)
  result.decision =
    if rawDec >= ord(low(AskDecisionKind)) and rawDec <= ord(high(AskDecisionKind)):
      AskDecisionKind(rawDec)
    else: adkDeny
  result.granted = slot[].granted.load(moAcquire)
  withLock slot[].gate:
    result.diffRemoved = getS(slot[].diffRemoved)
    result.diffAdded = getS(slot[].diffAdded)
    result.resolutionNote = getS(slot[].resolutionNote)
  # Wait briefly until UI has finished popping if needed, then free.
  while not slot[].popped.load(moAcquire):
    sleep(5)
  freeAskSlot(slot)
