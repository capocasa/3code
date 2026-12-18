## Pending-snap selection for bare `3code snap` (lazy workspace creation).
##
## `3code snap` with no name creates no directory and takes no directory
## lock at startup: the workspace is named by the model at the start of
## Turn 1 with a `<snap name="..." title="..." />` control tag. This
## module owns that pending state, the incremental parser that keeps the
## tag out of the display and the transcript while ordinary text passes
## through unchanged, and the name resolution that guards the workspace
## the tag asks for.
##
## The tag is a control channel, not prose: bytes that could still be the
## opener (`<snap`, at most four held bytes) or the tag body are held back
## across chunk boundaries, a well-formed tag is consumed, an unterminated
## candidate is dropped at stream close, and a held opener that never
## became a tag is handed back as the ordinary text it was.
##
## A proposed name is taken only when it is safe (`canonicalSnapName`) and
## free (no entry at that path): the bare path never reopens an existing
## workspace, so an unsafe, occupied or missing name falls back to the
## lowest free auto name. Whatever the reply says, exactly one name is
## committed — the first well-formed tag wins, later ones are dropped.

import std/[os, strutils]
import workspace

const
  SnapTagOpen* = "<snap"
    ## Control-tag opener, matched case-insensitively.
  SnapTagMaxLen* = 512
    ## Longest `<snap ...` candidate: past it the held bytes were ordinary
    ## text, not a control tag.

  PendingSnapInstruction* = """
# Snapshot selection

A snapshot workspace will be created for this session from your first
response. Begin Turn 1 — the very first characters of your reply, before
any prose or tool call — with exactly one control tag:

<snap name="short-name" title="short title" />

The tag is a control channel: it is removed from what the user sees and
from the transcript. `name` is 1-20 characters of lowercase ASCII
letters, digits and hyphens, no leading or trailing hyphen (an unsafe or
already used name is replaced by an automatic one); `title` is a short
description of the work. Emit the tag only in Turn 1, never again."""

# ---------------------------------------------------------------------------
# Incremental `<snap name="..." title="..." />` parsing
# ---------------------------------------------------------------------------

type
  SnapParsePhase* = enum
    sppScan ## ordinary text; looking for a control-tag opener
    sppOpen ## holding a partial opener (a proper prefix of `<snap`)
    sppTag  ## holding a `<snap ...` candidate, waiting for `>`

  SnapTagParser* = object
    ## One reply's incremental filter: the bytes that may still turn out
    ## to be a control tag are suppressed, everything else passes through.
    phase*: SnapParsePhase
    buf*: string   ## suppressed bytes held back for a decision
    quote: char    ## open quote inside the candidate tag, '\0' when none
    name*: string  ## the first well-formed tag's name ("" when none)
    title*: string ## its title ("" when absent or empty)
    tagSeen*: bool ## a well-formed control tag was consumed
    malformed*: bool ## tag-like text appeared and did not parse

proc isSpace(c: char): bool = c in {' ', '\t', '\r', '\n'}

proc parseSnapTagSpec(raw: string): tuple[ok: bool; name, title: string] =
  ## Parse a complete `<snap ... />` tag. `ok` is false for anything that
  ## is not exactly one well-formed tag carrying a non-empty `name`.
  var s = raw.strip(chars = Whitespace)
  if s.len < 3 or s[0] != '<' or s[^1] != '>': return
  s = s[1 ..< s.len - 1].strip(chars = Whitespace)
  if s.endsWith("/"): s = s[0 ..< s.len - 1]
  s = s.strip(chars = Whitespace)
  if s.len == 0: return
  var i = 0
  while i < s.len and not isSpace(s[i]): inc i
  if s[0 ..< i].toLowerAscii != SnapTagOpen[1 .. ^1]: return
  var name = ""
  var title = ""
  while i < s.len:
    while i < s.len and isSpace(s[i]): inc i
    if i >= s.len: break
    let keyStart = i
    while i < s.len and not isSpace(s[i]) and s[i] != '=': inc i
    let key = s[keyStart ..< i].toLowerAscii
    while i < s.len and isSpace(s[i]): inc i
    if i >= s.len or s[i] != '=': return
    inc i
    while i < s.len and isSpace(s[i]): inc i
    if i >= s.len or s[i] notin {'"', '\''}: return
    let openQuote = s[i]
    inc i
    let valueStart = i
    while i < s.len and s[i] != openQuote: inc i
    if i >= s.len: return
    let value = s[valueStart ..< i]
    inc i
    if value.find('\0') >= 0: return
    case key
    of "name": name = value
    of "title": title = value
    else: discard
  if name.len == 0: return
  result.ok = true
  result.name = name
  result.title = title

proc closeCandidate(p: var SnapTagParser) =
  let spec = parseSnapTagSpec(p.buf)
  if spec.ok:
    if not p.tagSeen:
      p.name = spec.name
      p.title = spec.title
      p.tagSeen = true
  else:
    p.malformed = true
  p.buf.setLen 0
  p.quote = '\0'
  p.phase = sppScan

proc feed*(p: var SnapTagParser; chunk: string): string =
  ## Consume one reply chunk; returns the text that may be shown and
  ## stored. A control tag, and any tail that could still be its opener,
  ## is held back across chunk boundaries.
  var i = 0
  while i < chunk.len:
    case p.phase
    of sppTag:
      let c = chunk[i]
      inc i
      p.buf.add c
      if p.buf.len == SnapTagOpen.len + 1 and
          c notin {' ', '\t', '\r', '\n', '/', '>'}:
        # `<snapshot>` and friends: the word continues past the opener, so
        # this was ordinary text.
        result.add p.buf
        p.buf.setLen 0
        p.quote = '\0'
        p.phase = sppScan
        continue
      if c == '"' or c == '\'':
        if p.quote == '\0': p.quote = c
        elif p.quote == c: p.quote = '\0'
      if c == '>' and p.quote == '\0':
        closeCandidate(p)
      elif p.buf.len > SnapTagOpen.len + SnapTagMaxLen:
        # Too long to be a control tag: what was held was ordinary text.
        p.malformed = true
        result.add p.buf
        p.buf.setLen 0
        p.quote = '\0'
        p.phase = sppScan
    of sppOpen:
      let c = chunk[i]
      inc i
      p.buf.add c
      let low = p.buf.toLowerAscii
      if low.len == SnapTagOpen.len and low == SnapTagOpen:
        p.phase = sppTag
      elif SnapTagOpen.startsWith(low):
        discard
      else:
        result.add p.buf
        p.buf.setLen 0
        p.phase = sppScan
    of sppScan:
      let lt = chunk.find('<', i)
      if lt < 0:
        result.add chunk[i .. ^1]
        return
      result.add chunk[i ..< lt]
      let avail = chunk.len - lt
      let probe = min(SnapTagOpen.len, avail)
      var matched = 0
      while matched < probe and
            chunk[lt + matched].toLowerAscii == SnapTagOpen[matched]:
        inc matched
      if matched == SnapTagOpen.len:
        p.buf = chunk[lt ..< lt + SnapTagOpen.len]
        p.phase = sppTag
        i = lt + SnapTagOpen.len
      elif matched == avail:
        # The chunk ends inside a possible opener: hold it for the next
        # chunk rather than leaking a fragment to the display.
        p.buf = chunk[lt ..< lt + matched]
        p.phase = sppOpen
        i = lt + matched
      else:
        result.add chunk[lt ..< lt + matched + 1]
        i = lt + matched + 1

proc finish*(p: var SnapTagParser): string =
  ## Stream close: a held opener that never became a tag was ordinary
  ## text and is handed back; an unterminated `<snap ...` candidate is a
  ## malformed control tag and is dropped.
  case p.phase
  of sppOpen: result = p.buf
  of sppTag: p.malformed = true
  of sppScan: discard
  p.buf.setLen 0
  p.quote = '\0'
  p.phase = sppScan

proc parseSnapReply*(content: string): tuple[visible: string; name, title: string;
                                            tagSeen, malformed: bool] =
  ## Parse a complete reply: the text to show and store (control tags
  ## removed) and the first well-formed tag's name and title.
  var p = SnapTagParser()
  result.visible = p.feed(content)
  result.visible.add p.finish()
  result.name = p.name
  result.title = p.title
  result.tagSeen = p.tagSeen
  result.malformed = p.malformed

# ---------------------------------------------------------------------------
# Name resolution
# ---------------------------------------------------------------------------

type
  SnapNameChoice* = object
    ## The workspace name resolved for a proposed (or absent) tag name.
    ok*: bool
    name*: string      ## the name to create ("" when `ok` is false)
    explicit*: bool    ## the model named it (not the auto fallback)
    rejected*: string  ## why a proposed name was refused ("" when it was used)

  PendingSnapSelection* = object
    ## Result of applying a Turn-1 reply to the pending snap.
    visible*: string   ## the reply with control tags removed
    tagSeen*: bool
    malformed*: bool
    title*: string
    choice*: SnapNameChoice

proc chooseSnapName*(parent, proposed: string): SnapNameChoice =
  ## Resolve a proposed name to the workspace to create under `parent`: a
  ## safe name no entry occupies is taken as-is, while an unsafe
  ## (`canonicalSnapName`) or occupied name is refused and the lowest free
  ## auto name takes over. The bare path never reopens an existing
  ## workspace, so an occupied name is a refusal, not a continuation.
  if proposed.len > 0:
    try:
      let e = namedSnapEntry(parent, proposed)
      if e.kind == sekCreate:
        return SnapNameChoice(ok: true, name: e.name, explicit: true)
      result.rejected = "snap '" & e.name & "' already exists"
    except ValueError as ex:
      result.rejected = ex.msg
  try:
    let e = newSnapEntry(parent)
    result.ok = true
    result.name = e.name
    result.explicit = false
  except ValueError as ex:
    result.ok = false
    if result.rejected.len == 0: result.rejected = ex.msg

# ---------------------------------------------------------------------------
# Pending-snap state (one bare `3code snap` per process)
# ---------------------------------------------------------------------------

var
  pendingArmed = false      ## bare `3code snap` started this session
  pendingActive = true      ## Turn 1 still has to name the workspace
  pendingParent = ""
  pendingHonour = true
  pendingAlternate = ""
  pendingTitle = ""
  pendingName = ""
  pendingPath = ""
  displayParser = SnapTagParser()

proc beginPendingSnap*(root: string; honourGitignore = true;
                       alternateIgnoreFile = "") =
  ## Arm bare `3code snap`: nothing is created until Turn 1 names the
  ## workspace. `root` must be the absolute parent tree root.
  pendingArmed = true
  pendingActive = true
  pendingParent = absoluteRoot(root)
  pendingHonour = honourGitignore
  pendingAlternate = alternateIgnoreFile
  pendingTitle = ""
  pendingName = ""
  pendingPath = ""
  displayParser = SnapTagParser()

proc pendingSnapArmed*(): bool =
  ## True for the whole session of a bare `3code snap`, before and after
  ## the workspace was selected.
  pendingArmed

proc pendingSnapActive*(): bool =
  ## True while a Turn-1 reply still has to name the workspace.
  pendingArmed and pendingActive

proc pendingSnapParent*(): string = pendingParent
proc pendingSnapHonourGitignore*(): bool = pendingHonour
proc pendingSnapAlternateIgnoreFile*(): string = pendingAlternate
proc pendingSnapName*(): string = pendingName
proc pendingSnapTitle*(): string = pendingTitle
proc pendingSnapPath*(): string = pendingPath

proc pendingSnapInstruction*(): string =
  ## The system-prompt instruction asking for the control tag: only while
  ## the workspace is still unnamed (Turn 1).
  if pendingSnapActive(): PendingSnapInstruction else: ""

proc resetPendingSnapDisplay*() =
  ## A model call is beginning: its deltas are a fresh reply.
  displayParser = SnapTagParser()

proc filterPendingSnapDelta*(chunk: string): string =
  ## Display filter for reply deltas: the control tag — and any fragment
  ## of its opener at a chunk boundary — never reaches the screen.
  if not pendingSnapActive(): return chunk
  displayParser.feed(chunk)

proc flushPendingSnapStream*(): string =
  ## Stream end: text the filter still held back (a held opener that was
  ## ordinary text) is handed over for display, and the filter resets.
  if not pendingSnapActive(): return ""
  result = displayParser.finish()
  displayParser = SnapTagParser()

proc applyPendingSnapReply*(content: string): PendingSnapSelection =
  ## Turn 1 of a pending snap: strip the control tag from the reply and
  ## resolve the workspace name it asks for. The caller creates and enters
  ## that workspace, then calls `markPendingSnapEntered` (or
  ## `abortPendingSnap` when creation fails).
  if not pendingSnapActive():
    # Only Turn 1 of a pending snap carries the control tag: a later reply
    # is ordinary text, tag-shaped or not.
    return PendingSnapSelection(visible: content)
  let parsed = parseSnapReply(content)
  result.visible = parsed.visible
  result.tagSeen = parsed.tagSeen
  result.malformed = parsed.malformed
  result.title = parsed.title
  result.choice = chooseSnapName(pendingParent, parsed.name)

proc markPendingSnapEntered*(name, title, path: string) =
  ## The workspace exists and this process runs in it: no further Turn-1
  ## parsing and no further control-tag instruction.
  pendingArmed = true
  pendingActive = false
  pendingName = name
  pendingTitle = title
  pendingPath = path
  displayParser = SnapTagParser()

proc abortPendingSnap*() =
  ## Creation failed: the session stays in the parent and behaves as an
  ## ordinary one from here on.
  pendingArmed = false
  pendingActive = false
  displayParser = SnapTagParser()
