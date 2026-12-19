discard """
  action: run
"""

import std/unittest
import threecode/[attachments, clipboard]

type
  ScriptedClipboard = ref object
    outcomes: seq[ClipboardOutcome]
    next: int

proc reader(script: ScriptedClipboard): ClipboardReader =
  result = proc(): ClipboardOutcome {.closure, gcsafe, raises: [].} =
    let outcome = script.outcomes[script.next]
    inc script.next
    outcome

suite "clipboard outcome contract":
  test "an injected reader preserves every distinct outcome":
    let outcomes = [
      ClipboardOutcome(kind: ckImage, image: ClipboardImage(
        data: "\x89PNG\x00\xff", mimeType: "image/png")),
      ClipboardOutcome(kind: ckImageFile, file: ClipboardFileReference(
        path: "/tmp/a screenshot.png", uri: "file:///tmp/a%20screenshot.png")),
      ClipboardOutcome(kind: ckText, text: "ordinary paste"),
      ClipboardOutcome(kind: ckText, text: ""),
      ClipboardOutcome(kind: ckEmpty),
      ClipboardOutcome(kind: ckFailure,
        failure: ClipboardFailure(kind: cfUnavailable, message: "no helper")),
      ClipboardOutcome(kind: ckFailure,
        failure: ClipboardFailure(kind: cfTimeout, message: "timed out")),
      ClipboardOutcome(kind: ckFailure,
        failure: ClipboardFailure(kind: cfMalformed, message: "bad payload")),
      ClipboardOutcome(kind: ckFailure,
        failure: ClipboardFailure(kind: cfRejected, message: "read failed")),
    ]
    let script = ScriptedClipboard(outcomes: @outcomes)
    let readScripted = reader(script)

    for expected in outcomes:
      check clipboardReadFrom(readScripted) == expected
    check script.next == outcomes.len

  test "a nil reader is an explicit unavailable result":
    let outcome = clipboardReadFrom(nil)
    check outcome.kind == ckFailure
    check outcome.failure.kind == cfUnavailable

  test "outcome variants cannot mix representations":
    let image = ClipboardOutcome(kind: ckImage,
      image: ClipboardImage(data: "bytes", mimeType: "image/png"))
    check image.image.data == "bytes"
    let text = ClipboardOutcome(kind: ckText, text: "[Image #1]")
    check text.text == "[Image #1]"
    expect FieldDefect:
      discard image.text
    expect FieldDefect:
      discard text.image

  test "empty text, empty clipboard, and failures are not equal":
    check ClipboardOutcome(kind: ckText, text: "") !=
      ClipboardOutcome(kind: ckEmpty)
    check ClipboardOutcome(kind: ckEmpty) != ClipboardOutcome(
      kind: ckFailure, failure: ClipboardFailure(kind: cfUnavailable))
    check ClipboardOutcome(kind: ckFailure,
      failure: ClipboardFailure(kind: cfTimeout)) != ClipboardOutcome(
      kind: ckFailure, failure: ClipboardFailure(kind: cfRejected))

suite "draft attachment identity contract":
  test "identity is stable, nonzero, and independent of display labels":
    var ids = initAttachmentIds()
    let first = ids.allocate()
    let second = ids.allocate()
    check first != second
    check first.int > 0
    check second.int == first.int + 1
    check first == AttachmentId(first.int)
    check $first == $first.int
    check attachmentLabel(1) == "[Image #1]"
    check attachmentLabel(2) == "[Image #2]"

  test "identities are draft-local and never reused within a draft":
    var oldDraft = initAttachmentIds()
    let old = oldDraft.allocate()
    var newDraft = initAttachmentIds()
    let new = newDraft.allocate()
    check old.int == 1
    check new.int == 1
    check old == new # IDs are draft-local; editor state supplies the draft owner.
    check oldDraft.allocate() != old

  test "draft values carry identity and state, not label-derived identity":
    var ids = initAttachmentIds()
    let id = ids.allocate()
    let draft = DraftAttachment(
      id: id, data: "captured bytes", mimeType: "image/png",
      sourceName: "shot.png", state: dasLive)
    check draft.id == id
    check draft.data == "captured bytes"
    check draft.state == dasLive
    check draft.sourceName == "shot.png"
    check attachmentLabel(1) == "[Image #1]"
    check not compiles(block:
      var otherIds = initAttachmentIds()
      otherIds.findByLabel("[Image #1]"))

  test "all lifecycle states are explicit":
    check dasLive != dasSubmitting
    check dasSubmitting != dasSubmitted
    check dasCancelled != dasReleased
    let cancelled = DraftAttachment(state: dasCancelled)
    let released = DraftAttachment(state: dasReleased)
    check cancelled.state == dasCancelled
    check released.state == dasReleased
