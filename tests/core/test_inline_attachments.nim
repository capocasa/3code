import std/[deques, options, os, strutils, tables, unittest, times]
import threecode/[attachments, attachmentstorage, clipboard, minline, pastedpaths]
import threecode/fatprompt
import threecode/types
import minline_testutils
import ttty
import ttty/grid

suite "minline editor: inline attachment drafts":
  proc visualEditor(d: Driver): LineEditor =
    result = initEditor()
    result.prompt = "> "
    result.contPrompt = "  "
    result.width = d.width
    result.write = proc(s: string) = d.terminal.write(s)
    result.getWidth = proc(): int = d.width
    result.attachmentsEnabled = true
    result.fullRedraw()

  proc captured(ed: var LineEditor, sourceName: string): DraftAttachment =
    let result = ed.attachmentStore.captureImage(
      readFile("testdata/images/tiny.png"), sourceName)
    check result.ok
    result.attachment

  test "attachment insertion into an empty prompt renders one stable label":
    let d = newDriver()
    var ed = visualEditor(d)
    let value = captured(ed, "/private/drafts/secret-source.png")
    check ed.insertAttachment(value)
    check ed.line.text == "[Image #1]"
    check ed.line.position == "[Image #1]".len
    check ed.attachments.len == 1
    check ed.attachments[0].attachment.id == value.id
    check ed.attachments[0].attachment.data == value.data
    check ed.attachments[0].start == 0
    check ed.attachments[0].stop == "[Image #1]".len
    check rowText(d.grid, 0).strip == "> [Image #1]"
    check "/private/drafts/secret-source.png" notin rowText(d.grid, 0)

  test "attachment insertion into populated prompts preserves text and position":
    let d = newDriver()
    var ed = visualEditor(d)
    ed.insertText("Before ")
    let value = captured(ed, "clipboard")
    check ed.insertAttachment(value)
    ed.insertText(" after")
    check ed.line.text == "Before [Image #1] after"
    check ed.line.position == ed.line.text.len
    check ed.attachments.len == 1
    check ed.attachments[0].start == "Before ".len
    check ed.attachments[0].stop == "Before [Image #1]".len
    check rowText(d.grid, 0).strip == "> Before [Image #1] after"

    ed.line.position = "Before ".len
    let middle = captured(ed, "middle")
    check ed.insertAttachment(middle)
    check ed.line.text == "Before [Image #1][Image #2] after"
    check ed.attachments.len == 2
    check ed.attachments[0].attachment.id == middle.id
    check ed.attachments[1].attachment.id == value.id
    check rowText(d.grid, 0).strip == "> Before [Image #1][Image #2] after"

  test "attachment insertion replaces only the selected text":
    let d = newDriver()
    var ed = visualEditor(d)
    ed.insertText("keep old tail")
    ed.selAnchor = "keep ".len
    ed.line.position = "keep old".len
    let value = captured(ed, "replacement")
    check ed.insertAttachment(value)
    check ed.line.text == "keep [Image #1] tail"
    check ed.line.position == "keep [Image #1]".len
    check ed.selAnchor == -1
    check ed.attachments.len == 1
    check ed.attachments[0].attachment.id == value.id
    check rowText(d.grid, 0).strip == "> keep [Image #1] tail"

  test "consecutive attachments retain distinct identities and insertion order":
    let d = newDriver()
    var ed = visualEditor(d)
    let first = captured(ed, "first")
    let second = captured(ed, "second")
    check ed.insertAttachment(first)
    check ed.insertAttachment(second)
    check ed.line.text == "[Image #1][Image #2]"
    check ed.attachments.len == 2
    check ed.attachments[0].attachment.id == first.id
    check ed.attachments[1].attachment.id == second.id
    check first.id != second.id
    check ed.attachments[0].stop == ed.attachments[1].start
    check rowText(d.grid, 0).strip == "> [Image #1][Image #2]"

  test "repeated redraws are byte-stable and never duplicate attachments":
    let d = newDriver()
    var ed = visualEditor(d)
    ed.insertText("Compare ")
    check ed.insertAttachment(captured(ed, "/tmp/hidden-a.png"))
    ed.insertText(" with ")
    check ed.insertAttachment(captured(ed, "/tmp/hidden-b.png"))
    let expectedText = ed.line.text
    let expectedRows = ed.renderRowSpans()
    for _ in 0 ..< 4:
      ed.fullRedraw()
      check ed.line.text == expectedText
      check ed.renderRowSpans() == expectedRows
      check ed.attachments.len == 2
    check rowText(d.grid, 0).strip == "> Compare [Image #1] with [Image #2]"
    check "hidden-a.png" notin rowText(d.grid, 0)
    check "hidden-b.png" notin rowText(d.grid, 0)

  test "reverse text selection is replaced at its visual start":
    let d = newDriver()
    var ed = visualEditor(d)
    ed.insertText("keep old tail")
    ed.selAnchor = "keep old".len
    ed.line.position = "keep ".len
    let value = captured(ed, "reverse")
    check ed.insertAttachment(value)
    check ed.line.text == "keep [Image #1] tail"
    check ed.line.position == "keep [Image #1]".len
    check ed.selAnchor == -1

  test "disabled and hidden prompts reject attachments without phantom labels":
    for hidden in [false, true]:
      let d = newDriver()
      var ed = visualEditor(d)
      ed.attachmentsEnabled = false
      ed.hidechars = hidden
      let before = ed.line.text
      let value = captured(ed, "disabled")
      check not ed.insertAttachment(value)
      check ed.line.text == before
      check ed.attachments.len == 0
      check rowText(d.grid, 0).strip == ">"

  test "positional relabeling preserves identity across the two-digit boundary":
    let d = newDriver(width = 500)
    var ed = visualEditor(d)
    var identities: seq[AttachmentId]
    for _ in 0 ..< 9:
      let value = captured(ed, "numbered")
      identities.add value.id
      check ed.insertAttachment(value)
    ed.line.position = 0
    let first = captured(ed, "first")
    check ed.insertAttachment(first)
    check ed.attachments.len == 10
    check ed.attachments[0].attachment.id == first.id
    for index in 1 ..< ed.attachments.len:
      check ed.attachments[index].attachment.id == identities[index - 1]
      let span = ed.attachments[index]
      check ed.line.text[span.start ..< span.stop] == attachmentLabel(index + 1)
    check ed.line.text.contains("[Image #10]")

  test "literal lookalike labels remain text and never gain identity":
    let d = newDriver()
    var ed = visualEditor(d)
    ed.insertText("literal [Image #1]")
    check ed.attachments.len == 0
    check ed.line.text == "literal [Image #1]"
    check rowText(d.grid, 0).strip == "> literal [Image #1]"

    let value = captured(ed, "real")
    check ed.insertAttachment(value)
    check ed.line.text == "literal [Image #1][Image #1]"
    check ed.attachments.len == 1
    check ed.attachments[0].attachment.id == value.id
    check ed.attachments[0].start == "literal [Image #1]".len
    check ed.attachments[0].stop == ed.line.text.len
    check rowText(d.grid, 0).strip == "> literal [Image #1][Image #1]"

    ed.insertText(" and literal [Image #2]")
    ed.line.position = "literal [Image #1]".len
    let inserted = captured(ed, "before-real")
    check ed.insertAttachment(inserted)
    check ed.attachments.len == 2
    check ed.attachments[0].attachment.id == inserted.id
    check ed.attachments[1].attachment.id == value.id
    check ed.line.text == "literal [Image #1][Image #1][Image #2] and literal [Image #2]"
    check ed.line.text[ed.attachments[0].start ..< ed.attachments[0].stop] == "[Image #1]"
    check ed.line.text[ed.attachments[1].start ..< ed.attachments[1].stop] == "[Image #2]"

suite "minline editor: atomic attachment editing":
  proc visualEditor(d: Driver): LineEditor =
    result = initEditor()
    result.prompt = "> "
    result.contPrompt = "  "
    result.width = d.width
    result.write = proc(s: string) = d.terminal.write(s)
    result.getWidth = proc(): int = d.width
    result.attachmentsEnabled = true
    result.fullRedraw()

  proc captured(ed: var LineEditor, sourceName: string): DraftAttachment =
    let result = ed.attachmentStore.captureImage(
      readFile("testdata/images/tiny.png"), sourceName)
    check result.ok
    result.attachment

  proc releaseRecoverable(ed: var LineEditor) =
    ed.clearRecoverable()
    ed.historyFlush()

  proc checkSpans(ed: LineEditor) =
    check ed.attachments.len > 0
    for index, span in ed.attachments:
      check span.start >= 0
      check span.stop > span.start
      check span.stop <= ed.line.text.len
      check ed.line.text[span.start ..< span.stop] == attachmentLabel(index + 1)
      check ed.attachmentStore.snapshot(span.attachment.id).found
      if index > 0:
        check ed.attachments[index - 1].stop <= span.start

  test "left and right cross consecutive attachments as whole units":
    let d = newDriver()
    var ed = visualEditor(d)
    ed.insertText("a")
    let first = captured(ed, "first")
    let second = captured(ed, "second")
    check ed.insertAttachment(first)
    check ed.insertAttachment(second)
    ed.insertText("b")
    let firstStart = 1
    let secondStart = firstStart + attachmentLabel(1).len
    let afterSecond = secondStart + attachmentLabel(2).len
    check ed.line.position == afterSecond + 1

    ed.back()
    check ed.line.position == afterSecond
    ed.back()
    check ed.line.position == secondStart
    ed.back()
    check ed.line.position == firstStart
    ed.back()
    check ed.line.position == 0
    ed.forward()
    check ed.line.position == firstStart
    ed.forward()
    check ed.line.position == secondStart
    ed.forward()
    check ed.line.position == afterSecond
    ed.forward()
    check ed.line.position == afterSecond + 1
    check ed.attachments[0].attachment.id == first.id
    check ed.attachments[1].attachment.id == second.id
    checkSpans(ed)

  test "word motion and word selection treat an attachment as one word":
    let d = newDriver()
    var ed = visualEditor(d)
    ed.insertText("alpha ")
    let value = captured(ed, "word")
    check ed.insertAttachment(value)
    ed.insertText(" omega")
    let start = "alpha ".len
    let stop = start + attachmentLabel(1).len

    ed.wordLeft()
    check ed.line.position == stop + 1
    ed.wordLeft()
    check ed.line.position == start
    ed.wordLeft()
    check ed.line.position == 0
    ed.line.position = 0
    ed.wordRight()
    check ed.line.position == start
    ed.wordRight()
    check ed.line.position == stop + 1
    ed.wordRight()
    check ed.line.position == ed.line.text.len
    ed.wordRight()
    check ed.line.position == ed.line.text.len

    ed.line.position = stop
    ed.selectWordLeft()
    check ed.selAnchor == stop
    check ed.line.position == start
    check ed.selectionText() == attachmentLabel(1)
    ed.selAnchor = -1
    ed.line.position = start
    ed.selectRight()
    check ed.selAnchor == start
    check ed.line.position == stop
    check ed.selectionText() == attachmentLabel(1)
    ed.selectLeft()
    check ed.selAnchor == -1
    check ed.line.position == start
    checkSpans(ed)

  test "word motion crosses adjacent attachments without merging them":
    let d = newDriver()
    var ed = visualEditor(d)
    let first = captured(ed, "adjacent-word-a")
    let second = captured(ed, "adjacent-word-b")
    check ed.insertAttachment(first)
    check ed.insertAttachment(second)
    let firstStop = ed.attachments[0].stop
    let secondStop = ed.attachments[1].stop
    ed.line.position = 0
    ed.wordRight()
    check ed.line.position == firstStop
    ed.wordRight()
    check ed.line.position == secondStop
    ed.wordLeft()
    check ed.line.position == ed.attachments[1].start
    ed.wordLeft()
    check ed.line.position == 0
    check ed.attachments[0].attachment.id == first.id
    check ed.attachments[1].attachment.id == second.id
    checkSpans(ed)

  test "backspace and forward delete remove exactly one whole attachment":
    for backward in [true, false]:
      let d = newDriver()
      var ed = visualEditor(d)
      ed.insertText("a ")
      let value = captured(ed, "delete")
      check ed.insertAttachment(value)
      ed.insertText(" b")
      let start = "a ".len
      let stop = start + attachmentLabel(1).len
      ed.line.position = if backward: stop else: start
      if backward: ed.deletePrevious() else: ed.deleteNext()
      check ed.line.text == "a  b"
      check ed.line.position == start
      check ed.attachments.len == 0
      check ed.attachmentStore.len == 1  # the undo snapshot still owns it
      ed.undo()
      check ed.line.text == "a " & attachmentLabel(1) & " b"
      check ed.attachments.len == 1
      check ed.attachments[0].attachment.id == value.id
      check ed.attachments[0].attachment.data == value.data
      check ed.attachmentStore.len == 1
      checkSpans(ed)
      ed.clearLine()
      ed.releaseRecoverable()
      check ed.attachmentStore.len == 0

  test "selection cut, undo, and redo preserve identity and release finally":
    let d = newDriver()
    var ed = visualEditor(d)
    let value = captured(ed, "cut")
    check ed.insertAttachment(value)
    let stop = ed.line.position
    ed.selectLeft()
    check ed.line.position == 0
    check ed.selAnchor == stop
    check ed.selectionText() == attachmentLabel(1)
    ed.cutSelection()
    check ed.line.text == ""
    check ed.attachments.len == 0
    check ed.lastKill == attachmentLabel(1)
    check ed.attachmentStore.len == 1

    ed.undo()
    check ed.line.text == attachmentLabel(1)
    check ed.attachments.len == 1
    check ed.attachments[0].attachment.id == value.id
    check ed.attachmentStore.len == 1
    ed.redo()
    check ed.line.text == ""
    check ed.attachments.len == 0
    check ed.attachmentStore.len == 1
    ed.undo()
    check ed.attachments[0].attachment.id == value.id
    ed.clearLine()
    ed.releaseRecoverable()
    check ed.attachmentStore.len == 0

  test "a new edit clears redo and releases its recoverable attachments":
    let d = newDriver()
    var ed = visualEditor(d)
    let value = captured(ed, "redo-invalidated")
    check ed.insertAttachment(value)
    ed.deletePrevious()
    check ed.attachments.len == 0
    ed.undo()
    check ed.attachments.len == 1
    ed.redo()
    check ed.attachments.len == 0
    ed.undo()
    ed.insertText("plain")
    check ed.line.text == attachmentLabel(1) & "plain"
    check ed.redoStack.len == 0
    check ed.attachmentStore.len == 1
    ed.clearLine()
    ed.releaseRecoverable()
    check ed.attachmentStore.len == 0

  test "selection replacement expands to whole attachment spans":
    let d = newDriver()
    var ed = visualEditor(d)
    ed.insertText("pre ")
    let old = captured(ed, "old")
    check ed.insertAttachment(old)
    ed.insertText(" post")
    let start = "pre ".len
    let stop = start + attachmentLabel(1).len
    # Even a programmatically interior selection cannot split the unit.
    ed.selAnchor = start + 2
    ed.line.position = stop - 2
    check ed.selectionText() == attachmentLabel(1)
    ed.insertText("X")
    check ed.line.text == "pre X post"
    check ed.attachments.len == 0
    ed.undo()
    check ed.attachments.len == 1
    check ed.attachments[0].attachment.id == old.id
    checkSpans(ed)

  test "replace mode cannot overwrite only part of an attachment":
    let d = newDriver()
    var ed = visualEditor(d)
    ed.insertText("a")
    let value = captured(ed, "replace")
    check ed.insertAttachment(value)
    ed.insertText("b")
    ed.mode = mdReplace
    ed.line.position = 1
    ed.insertText("X")
    check ed.line.text == "aXb"
    check ed.attachments.len == 0
    ed.undo()
    check ed.line.text == "a" & attachmentLabel(1) & "b"
    check ed.attachments[0].attachment.id == value.id
    checkSpans(ed)

  test "history navigation stashes and restores live attachment identity":
    let d = newDriver()
    var ed = visualEditor(d)
    ed.history.entries.addLast "old"
    let value = captured(ed, "history")
    check ed.insertAttachment(value)
    ed.historyPrevious()
    check ed.line.text == "old"
    check ed.attachments.len == 0
    check ed.attachmentStore.len == 1
    ed.historyNext()
    check ed.line.text == attachmentLabel(1)
    check ed.attachments.len == 1
    check ed.attachments[0].attachment.id == value.id
    check ed.attachmentStore.len == 1
    ed.historyPrevious()
    ed.historyNext()
    check ed.attachments[0].attachment.id == value.id
    ed.clearLine()
    ed.releaseRecoverable()
    check ed.attachmentStore.len == 0

  test "history search abort restores and accept releases the saved attachment":
    for abortSearch in [true, false]:
      let d = newDriver()
      var ed = visualEditor(d)
      ed.history.entries.addLast "old"
      let value = captured(ed, "search")
      check ed.insertAttachment(value)
      ed.line.position = 2
      ed.isearchStart(false)
      check ed.line.text == attachmentLabel(1)
      check ed.attachments.len == 0
      check ed.attachmentStore.len == 1
      ed.isearchShow(0)
      check ed.line.text == "old"
      check ed.attachments.len == 0
      if abortSearch:
        ed.isearchAbort()
        check ed.line.text == attachmentLabel(1)
        check ed.line.position == 2
        check ed.attachments.len == 1
        check ed.attachments[0].attachment.id == value.id
        check ed.attachmentStore.len == 1
      else:
        ed.isearchAccept()
        check ed.line.text == "old"
        check ed.attachments.len == 0
        check ed.attachmentStore.len == 0

  test "search accept without a match restores rather than strands the draft":
    let d = newDriver()
    var ed = visualEditor(d)
    ed.history.entries.addLast "old"
    let value = captured(ed, "search-no-match")
    check ed.insertAttachment(value)
    ed.isearchStart(false)
    check ed.attachments.len == 0
    check ed.line.text == attachmentLabel(1)
    ed.isearchAccept()
    check ed.line.text == attachmentLabel(1)
    check ed.attachments.len == 1
    check ed.attachments[0].attachment.id == value.id
    check ed.attachmentStore.len == 1

  test "evicting old undo and redo snapshots releases unreferenced captures":
    let d = newDriver()
    var ed = visualEditor(d)
    let first = captured(ed, "evicted-undo")
    check ed.insertAttachment(first)
    ed.deletePrevious()
    ed.undo()
    ed.redo()
    check ed.attachmentStore.len == 1
    for _ in 0 ..< 128:
      ed.insertText("x")
      ed.deletePrevious()
    check ed.undoStack.len <= 128
    check ed.redoStack.len <= 128
    ed.clearEditorDraft()
    check ed.attachmentStore.len == 0
    check ed.attachmentStore.totalBytes == 0

  test "multiline narrow wrapping, selection, and resize keep caret at unit boundaries":
    var width = 12
    let d = newDriver(width = width)
    var ed = visualEditor(d)
    ed.getWidth = proc(): int = width
    ed.insertText("first line\ncompare ")
    let first = captured(ed, "wide-first")
    check ed.insertAttachment(first)
    ed.insertText(" and ")
    let second = captured(ed, "wide-second")
    check ed.insertAttachment(second)
    ed.insertText(" tail")
    let secondStart = ed.attachments[1].start
    let secondStop = ed.attachments[1].stop
    ed.line.position = secondStop
    ed.fullRedraw()
    check ed.renderRow == cursorVisual(ed.line.text, secondStop,
      ed.promptW, ed.contPromptW, max(2, width))[0]
    let beforeResize = ed.renderRowSpans()
    check beforeResize.len > 2
    check beforeResize.join("\n").contains("[Image")

    width = 19
    ed.fullRedraw()
    check ed.width == width
    check ed.line.position == secondStop
    check ed.renderRow == cursorVisual(ed.line.text, secondStop,
      ed.promptW, ed.contPromptW, max(2, width))[0]
    let resizedRows = ed.renderRowSpans().join("\n")
    check resizedRows.contains("[I")
    check resizedRows.contains("#1")
    check resizedRows.contains("#2")
    ed.selectLeft()
    check ed.line.position == secondStart
    check ed.selectionText() == attachmentLabel(2)
    ed.fullRedraw()
    checkSpans(ed)

  test "cancel prefill restores identity, bytes, and cursor without duplication":
    let d = newDriver()
    var ed = visualEditor(d)
    let value = captured(ed, "prefill-roundtrip")
    check ed.insertAttachment(value)
    ed.line.position = 0
    ed.stashPrefill()
    check ed.line.text == ""
    check ed.attachments.len == 0
    check ed.attachmentStore.len == 1
    let keys = @[int(13)]
    var index = 0
    let getCh: GetChProc = proc(): int =
      if index >= keys.len: return -1
      result = keys[index]
      inc index
    discard ed.readLineWith("> ", getCh,
      proc(s: string) = d.terminal.write(s))
    check ed.line.text == attachmentLabel(1)
    check ed.line.position == 0
    check ed.attachments.len == 1
    check ed.attachments[0].attachment.id == value.id
    check ed.attachments[0].attachment.data == value.data
    check ed.attachmentStore.len == 1

  test "redo command is configurable and retains attachment identity":
    initKeyTables()
    configuredShortcuts = {"redo": "CtrlG"}.toTable
    applyShortcuts(configuredShortcuts)
    defer: configuredShortcuts = initTable[string, string]()
    let d = newDriver()
    var ed = visualEditor(d)
    let value = captured(ed, "redo-key")
    check ed.insertAttachment(value)
    d.push Backspace
    d.push @[31]
    d.push @[7]
    d.push Enter
    check d.run(ed, prompt = "> ") == ""
    check ed.attachments.len == 0

  test "reset with plain prefill cannot manufacture an attachment from a label":
    let d = newDriver()
    var ed = visualEditor(d)
    let value = captured(ed, "prefill")
    check ed.insertAttachment(value)
    ed.prefillText = attachmentLabel(1)
    ed.line = Line(text: "", position: 0)
    ed.attachments = @[]
    check ed.attachmentStore.cancel(value.id)
    let keys = @[int(13)]
    var index = 0
    let getCh: GetChProc = proc(): int =
      if index >= keys.len: return -1
      result = keys[index]
      inc index
    discard ed.readLineWith("> ", getCh,
      proc(s: string) = d.terminal.write(s))
    check ed.line.text == attachmentLabel(1)
    check ed.attachments.len == 0

type
  PasteScript = ref object
    snapshot: ClipboardSnapshot
    calls: int
    locked: bool
    readWhileLocked: bool

proc pasteBackend(script: PasteScript): ClipboardBackend =
  result = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
    inc script.calls
    script.readWhileLocked = script.locked
    script.snapshot

proc pasteScript(outcome: ClipboardOutcome): PasteScript =
  result = PasteScript()
  case outcome.kind
  of ckImage:
    result.snapshot.image = some(outcome)
  of ckImageFile:
    result.snapshot.file = some(outcome)
  of ckText:
    result.snapshot.text = some(outcome)
  of ckFailure:
    result.snapshot.failure = some(outcome.failure)
  of ckEmpty:
    discard

proc textOutcome(text: string): ClipboardOutcome =
  ClipboardOutcome(kind: ckText, text: text)

proc imageOutcome(data: string): ClipboardOutcome =
  ClipboardOutcome(kind: ckImage, image: ClipboardImage(
    data: data, mimeType: "image/png"))

proc fileOutcome(path: string): ClipboardOutcome =
  ClipboardOutcome(kind: ckImageFile,
    file: ClipboardFileReference(path: path))

suite "minline editor: clipboard paste keybindings":
  proc enabledEditor(script: PasteScript): LineEditor =
    result = initEditor()
    result.attachmentsEnabled = true
    result.clipboardBackend = pasteBackend(script)
    result.write = proc(_: string) = discard

  test "legacy Ctrl-V and Alt-V both use the typed clipboard pipeline":
    for keys in [@[22], @[27, 118]]:
      let script = pasteScript(textOutcome("clipboard text"))
      var ed = enabledEditor(script)
      let d = newDriver()
      d.push keys
      d.push Enter
      check d.run(ed, prompt = "> ") == "clipboard text"
      check script.calls == 1
      check ed.attachments.len == 0

  test "kitty and modifyOtherKeys Ctrl-V and Alt-V use the same bindings":
    let encodings = [
      @[27, 91, 49, 49, 56, 59, 53, 117],       # CSI 118;5u
      @[27, 91, 50, 55, 59, 53, 59, 49, 49, 56, 126], # CSI 27;5;118~
      @[27, 91, 49, 49, 56, 59, 51, 117],       # CSI 118;3u
      @[27, 91, 50, 55, 59, 51, 59, 49, 49, 56, 126]  # CSI 27;3;118~
    ]
    for keys in encodings:
      let script = pasteScript(textOutcome("enhanced"))
      var ed = enabledEditor(script)
      let d = newDriver()
      d.push keys
      d.push Enter
      check d.run(ed, prompt = "> ") == "enhanced"
      check script.calls == 1

  test "custom paste and quoted-insert bindings replace the defaults":
    configuredShortcuts = {
      "paste": "CtrlG",
      "quoted-insert": "CtrlQ CtrlV"
    }.toTable
    defer: configuredShortcuts = initTable[string, string]()
    let script = pasteScript(textOutcome("custom"))
    var ed = enabledEditor(script)
    let d = newDriver()
    d.push @[7]
    d.push @[22]
    d.push @[9]
    d.push Enter
    check d.run(ed, prompt = "> ") == "custom\t"
    check script.calls == 1

  test "raw image capture wins over file and text and owns immutable bytes":
    let original = readFile("testdata/images/tiny.png")
    let script = pasteScript(imageOutcome(original))
    script.snapshot.file = some(fileOutcome("testdata/images/tiny.jpg"))
    script.snapshot.text = some(textOutcome("must not appear"))
    var ed = enabledEditor(script)
    let d = newDriver()
    d.push @[22]
    d.push Enter
    check d.run(ed, prompt = "> ") == attachmentLabel(1)
    check ed.attachments.len == 1
    check ed.attachments[0].attachment.data == original
    check script.calls == 1
    script.snapshot = pasteScript(textOutcome("later clipboard")).snapshot
    script.snapshot.image = some(imageOutcome(readFile("testdata/images/tiny.jpg")))
    check ed.attachments[0].attachment.data == original
    check ed.attachmentStore.snapshot(ed.attachments[0].attachment.id).
      attachment.data == original

  test "a copied image file is captured instead of inserting fallback text":
    let source = getTempDir() / ("imgpaste-task12-" & $getCurrentProcessId() & ".png")
    let original = readFile("testdata/images/tiny.png")
    writeFile(source, original)
    defer: removeFile(source)
    let script = pasteScript(fileOutcome(source))
    script.snapshot.text = some(textOutcome("must not appear"))
    var ed = enabledEditor(script)
    let d = newDriver()
    d.push @[22]
    d.push Enter
    check d.run(ed, prompt = "> ") == attachmentLabel(1)
    check ed.attachments.len == 1
    check ed.attachments[0].attachment.data == original
    writeFile(source, readFile("testdata/images/tiny.jpg"))
    check ed.attachments[0].attachment.data == original

  test "invalid image data creates no phantom label and never falls back to text":
    let script = pasteScript(imageOutcome("not an image"))
    script.snapshot.text = some(textOutcome("must not appear"))
    var ed = enabledEditor(script)
    let d = newDriver()
    d.pushString "keep"
    d.push @[22]
    d.push Enter
    check d.run(ed, prompt = "> ") == "keep"
    check ed.attachments.len == 0
    check ed.attachmentStore.len == 0
    check script.calls == 1

  test "hidden wizard and dynamically masked prompts never capture images":
    for mode in ["hidden", "wizard", "masked"]:
      let script = pasteScript(imageOutcome(readFile("testdata/images/tiny.png")))
      var ed = enabledEditor(script)
      ed.wizardMode = mode == "wizard"
      if mode == "masked":
        ed.maskWhen = proc(_: string): bool = true
      let d = newDriver()
      d.push @[22]
      d.push Enter
      check d.run(ed, prompt = "> ", hidechars = mode == "hidden") == ""
      check ed.attachments.len == 0
      check ed.attachmentStore.len == 0
      check script.calls == 1

  test "dynamic secret detection before and during acquisition blocks images":
    for duringRead in [false, true]:
      let script = pasteScript(imageOutcome(readFile("testdata/images/tiny.png")))
      var ed = enabledEditor(script)
      ed.maskWhen = proc(text: string): bool = text.len > 0
      if duringRead:
        ed.line = Line(text: "", position: 0)
        ed.clipboardBackend = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
          {.cast(gcsafe).}:
            inc script.calls
            ed.line = Line(text: "sk-live", position: 7)
            script.snapshot
      else:
        ed.line = Line(text: "sk-live", position: 7)
      ed.pasteClipboard()
      check ed.attachments.len == 0
      check ed.attachmentStore.len == 0
      check "[Image" notin ed.line.text
      check script.calls == 1

  test "sensitive prompts still paste ordinary text without attachments":
    let script = pasteScript(textOutcome("secret"))
    var ed = enabledEditor(script)
    let d = newDriver()
    d.push @[22]
    d.push Enter
    check d.run(ed, prompt = "> ", hidechars = true) == "secret"
    check ed.attachments.len == 0
    check rowText(d.grid, 0).startsWith("> ******")
    check "secret" notin rowText(d.grid, 0)

  test "visible wizard and masked fields paste text but never images":
    for masked in [false, true]:
      let script = pasteScript(textOutcome("provider-name"))
      var ed = enabledEditor(script)
      ed.wizardMode = true
      ed.attachmentsEnabled = false
      if masked:
        ed.maskWhen = proc(_: string): bool = true
      let d = newDriver()
      d.push @[22]
      d.push Enter
      check d.run(ed, prompt = "> ") == "provider-name"
      check ed.attachments.len == 0
      check ed.attachmentStore.len == 0
      if masked:
        check "provider-name" notin rowText(d.grid, 0)

  test "sensitive Unicode text remains exact and masked":
    let script = pasteScript(textOutcome("sk-✓-√"))
    var ed = enabledEditor(script)
    let d = newDriver()
    d.push @[22]
    d.push Enter
    check d.run(ed, prompt = "> ", hidechars = true) == "sk-✓-√"
    check ed.attachments.len == 0
    check rowText(d.grid, 0).startsWith("> ******")
    check "✓" notin rowText(d.grid, 0)
    check "√" notin rowText(d.grid, 0)

  test "malformed hidden clipboard bytes are dropped without crashing":
    let script = pasteScript(textOutcome("sk-" & chr(0xE2) & chr(0x88) & "-end"))
    var ed = enabledEditor(script)
    let d = newDriver()
    d.push @[22]
    d.push Enter
    check d.run(ed, prompt = "> ", hidechars = true) == "sk--end"
    check ed.attachments.len == 0
    check "sk-" notin rowText(d.grid, 0)

  test "a literal Option-V rune inside bracketed paste remains text":
    let script = pasteScript(textOutcome("must not be read"))
    var ed = enabledEditor(script)
    let d = newDriver()
    d.push @[27, 91, 50, 48, 48, 126]
    d.pushString "literal √ [Image #1]"
    d.push @[27, 91, 50, 48, 49, 126]
    d.push Enter
    check d.run(ed, prompt = "> ") == "literal √ [Image #1]"
    check ed.attachments.len == 0
    check script.calls == 0

  when defined(macosx):
    test "macOS quoted insert keeps a literal Option-V rune as text":
      let script = pasteScript(textOutcome("must not be read"))
      var ed = enabledEditor(script)
      let d = newDriver()
      d.push @[17]
      d.pushString "√"
      d.push Enter
      check d.run(ed, prompt = "> ") == "√"
      check ed.attachments.len == 0
      check script.calls == 0

  test "clipboard acquisition runs outside the mutation lock before capture":
    let script = pasteScript(imageOutcome(readFile("testdata/images/tiny.png")))
    var ed = enabledEditor(script)
    ed.preMutate = proc(_: var LineEditor) = script.locked = true
    ed.postMutate = proc(_: var LineEditor) = script.locked = false
    ed.pasteClipboard()
    check not script.readWhileLocked
    check script.locked
    check ed.attachments.len == 1

  test "a modal transition during acquisition cannot receive an attachment":
    let script = pasteScript(imageOutcome(readFile("testdata/images/tiny.png")))
    var ed = enabledEditor(script)
    ed.clipboardBackend = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        inc script.calls
        ed.wizardMode = true
        ed.attachmentsEnabled = false
        script.snapshot
    ed.pasteClipboard()
    check script.calls == 1
    check ed.line.text == ""
    check ed.attachments.len == 0
    check ed.attachmentStore.len == 0

  when not defined(macosx):
    test "a raw Option-V rune is ordinary text off macOS":
      let script = pasteScript(textOutcome("must not be read"))
      var ed = enabledEditor(script)
      let d = newDriver()
      d.pushString "√"
      d.push Enter
      check d.run(ed, prompt = "> ") == "√"
      check script.calls == 0
      check ed.attachments.len == 0

  when defined(macosx):
    test "macOS Option-V raw and enhanced reports use the Alt-V paste binding":
      for keys in [@[0xE2, 0x88, 0x9A],
          @[27, 91, 56, 55, 51, 48, 59, 51, 117],
          @[27, 91, 50, 55, 59, 51, 59, 56, 55, 51, 48, 126]]:
        let script = pasteScript(textOutcome("option paste"))
        var ed = enabledEditor(script)
        let d = newDriver()
        d.push keys
        d.push Enter
        check d.run(ed, prompt = "> ") == "option paste"
        check script.calls == 1

    test "macOS raw runes sharing the Option-V lead byte remain text":
      let script = pasteScript(textOutcome("option paste"))
      var ed = enabledEditor(script)
      let d = newDriver()
      d.pushString "€√x"
      d.push Enter
      check d.run(ed, prompt = "> ") == "€option pastex"
      check script.calls == 1

    test "macOS Option-V pastes text when attachments are not enabled":
      let script = pasteScript(textOutcome("plain editor"))
      var ed = initEditor()
      ed.clipboardBackend = pasteBackend(script)
      let d = newDriver()
      d.pushString "√"
      d.push Enter
      check d.run(ed, prompt = "> ") == "plain editor"
      check script.calls == 1
      check ed.attachments.len == 0

    test "macOS Option-V follows custom bindings and sensitive context":
      configuredShortcuts = {"paste": "CtrlG"}.toTable
      defer: configuredShortcuts = initTable[string, string]()
      let script = pasteScript(textOutcome("custom"))
      var ed = enabledEditor(script)
      let d = newDriver()
      d.pushString "√"
      d.push @[7]
      d.push Enter
      check d.run(ed, prompt = "> ") == "√custom"
      check script.calls == 1

      let hiddenScript = pasteScript(textOutcome("must not be read"))
      var hidden = enabledEditor(hiddenScript)
      let hiddenDriver = newDriver()
      hiddenDriver.pushString "√"
      hiddenDriver.push Enter
      check hiddenDriver.run(hidden, prompt = "> ", hidechars = true) == "√"
      check hiddenScript.calls == 0
      check hidden.attachments.len == 0

proc pushBracketedPaste(d: Driver, payload: string) =
  d.push @[27, 91, 50, 48, 48, 126]
  d.pushString payload
  d.push @[27, 91, 50, 48, 49, 126]

proc pastedFileUri(path: string): string =
  var normalized = path.replace('\\', '/')
  when defined(windows):
    if not normalized.startsWith("/"): normalized = "/" & normalized
  result = "file://" & normalized
  var encoded = ""
  for c in result:
    if c in {'A'..'Z', 'a'..'z', '0'..'9', '-', '.', '_', '~', '/', ':'}:
      encoded.add c
    else:
      encoded.add "%" & int(c).toHex(2)
  result = encoded

type PastedPathProbeScript = ref object
  calls: int
  locked: bool
  readWhileLocked: bool

proc trackingProbe(script: PastedPathProbeScript): PastedPathProbe =
  result = proc(path: string): PastedPathFileKind {.closure, gcsafe, raises: [].} =
    inc script.calls
    script.readWhileLocked = script.locked
    nativeProbe(path)

suite "minline editor: bracketed paste image paths":
  setup:
    let root = getTempDir() / ("imgpaste-task13-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)

  teardown:
    removeDir(root)

  proc enabledEditor(script: PasteScript = nil): LineEditor =
    result = initEditor()
    result.attachmentsEnabled = true
    if script != nil: result.clipboardBackend = pasteBackend(script)
    result.write = proc(_: string) = discard

  test "quoted, escaped-space, and file-URI image paths become one attachment":
    let source = root / "my picture.png"
    let original = readFile("testdata/images/tiny.png")
    writeFile(source, original)
    var payloads = @["\"" & source & "\"", pastedFileUri(source)]
    when not defined(windows):
      payloads.add source.replace(" ", "\\ ")
      payloads.add "'" & source & "'"
    for payload in payloads:
      let script = pasteScript(textOutcome("must not be read"))
      var ed = enabledEditor(script)
      var mutations = 0
      ed.onMutate = proc(_: var LineEditor) = inc mutations
      let d = newDriver()
      d.pushBracketedPaste payload
      d.push Enter
      check d.run(ed, prompt = "> ") == attachmentLabel(1)
      check ed.attachments.len == 1
      if ed.attachments.len == 1:
        check ed.attachments[0].attachment.data == original
      writeFile(source, readFile("testdata/images/tiny.jpg"))
      if ed.attachments.len == 1:
        check ed.attachments[0].attachment.data == original
      writeFile(source, original)
      check ed.attachmentStore.len == 1
      check mutations == 1
      check ed.undoStack.len == 1
      check script.calls == 0

  when defined(windows):
    test "a native unquoted Windows image path becomes one attachment":
      let source = root / "shot.png"
      writeFile(source, readFile("testdata/images/tiny.png"))
      var ed = enabledEditor()
      let d = newDriver()
      d.pushBracketedPaste source
      d.push Enter
      check d.run(ed, prompt = "> ") == attachmentLabel(1)
      check ed.attachments.len == 1
      if ed.attachments.len == 1:
        check ed.attachments[0].attachment.sourceName == source

  test "multiline prose, source code, missing paths, and non-images stay exact text":
    let nonImage = root / "not an image.png"
    writeFile(nonImage, "plain text, not image bytes")
    let missing = "  \"" & (root / "missing image.png") & "\"\t"
    let payloads = @[
      "first line\nsecond line\n",
      "first\r\nsecond\rthird",
      "proc main() =\n  echo \"hello\"\n",
      missing,
      "\"" & nonImage & "\""
    ]
    for payload in payloads:
      var ed = enabledEditor()
      var mutations = 0
      ed.onMutate = proc(_: var LineEditor) = inc mutations
      let d = newDriver()
      d.pushBracketedPaste payload
      d.push Enter
      let expected = payload.replace("\r\n", "\n").replace("\r", "\n")
      check d.run(ed, prompt = "> ") == expected
      check ed.attachments.len == 0
      check ed.attachmentStore.len == 0
      check mutations == 1
      check ed.undoStack.len == 1

  test "path recognition and capture run outside the mutation lock":
    let source = root / "locked.png"
    writeFile(source, readFile("testdata/images/tiny.png"))
    let script = PastedPathProbeScript()
    var ed = enabledEditor()
    ed.preMutate = proc(_: var LineEditor) = script.locked = true
    ed.postMutate = proc(_: var LineEditor) = script.locked = false
    ed.pastedPathProbe = trackingProbe(script)
    ed.pasteBracketedPayload(source)
    check script.calls == 1
    check not script.readWhileLocked
    check script.locked
    check ed.attachments.len == 1

  test "a modal transition during capture preserves the original text fallback":
    let source = root / "modal.png"
    writeFile(source, readFile("testdata/images/tiny.png"))
    var ed = enabledEditor()
    ed.pastedPathProbe = proc(path: string): PastedPathFileKind {.closure, gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        ed.wizardMode = true
        ed.attachmentsEnabled = false
        nativeProbe(path)
    ed.pasteBracketedPayload(source)
    check ed.line.text == source
    check ed.attachments.len == 0
    check ed.attachmentStore.len == 0

  test "one image paste is one editor operation and EOF does not submit it":
    let source = root / "shot.png"
    writeFile(source, readFile("testdata/images/tiny.png"))
    var ed = enabledEditor()
    var mutations = 0
    ed.onMutate = proc(_: var LineEditor) = inc mutations
    let d = newDriver()
    d.pushBracketedPaste "\"" & source & "\""
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check not ed.submitted
    check ed.line.text == attachmentLabel(1)
    check ed.attachments.len == 1
    check mutations == 1
    check ed.undoStack.len == 1

  test "one multiline text paste never submits before the following Enter":
    var ed = enabledEditor()
    var mutations = 0
    ed.onMutate = proc(_: var LineEditor) = inc mutations
    let d = newDriver()
    d.pushBracketedPaste "first\nsecond"
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check not ed.submitted
    check ed.line.text == "first\nsecond"
    check mutations == 1

  test "sensitive bracketed paste never recognizes or captures an image path":
    let source = root / "secret.png"
    writeFile(source, readFile("testdata/images/tiny.png"))
    for mode in ["hidden", "wizard", "masked"]:
      var ed = enabledEditor()
      ed.wizardMode = mode == "wizard"
      if mode == "masked":
        ed.maskWhen = proc(_: string): bool = true
      let d = newDriver()
      d.pushBracketedPaste source
      d.push Enter
      check d.run(ed, prompt = "> ", hidechars = mode == "hidden") == source
      check ed.attachments.len == 0
      check ed.attachmentStore.len == 0
      if mode != "wizard":
        check source notin rowText(d.grid, 0)

suite "minline editor: attachment submission handoff":
  proc submissionEditor(): LineEditor =
    result = initEditor()
    result.attachmentsEnabled = true
    result.write = proc(_: string) = discard

  proc capture(ed: var LineEditor, fixture, sourceName: string): DraftAttachment =
    let result = ed.attachmentStore.captureImage(
      readFile("testdata/images/" & fixture), sourceName)
    check result.ok
    result.attachment

  test "image-only and mixed submissions strip only metadata-owned labels":
    var ed = submissionEditor()
    let first = capture(ed, "tiny.png", "/private/temp/first.png")
    check ed.insertAttachment(first)
    ed.insertText(" compare ")
    let second = capture(ed, "tiny.jpg", "/private/temp/second.jpg")
    check ed.insertAttachment(second)
    ed.insertText(" literal [Image #3]")

    let submitted = ed.submissionDraft()
    check submitted.text == " compare  literal [Image #3]"
    check submitted.attachments.len == 2
    check submitted.attachments[0].id == first.id
    check submitted.attachments[0].offset == 0
    check submitted.attachments[0].data == first.data
    check submitted.attachments[1].id == second.id
    check submitted.attachments[1].offset == "[Image #1] compare ".len
    check submitted.attachments[1].data == second.data
    check "/private/temp" notin submitted.text

    var imageOnly = submissionEditor()
    check imageOnly.insertAttachment(capture(imageOnly, "tiny.gif", "clipboard"))
    let only = imageOnly.submissionDraft()
    check only.text == ""
    check only.attachments.len == 1
    check only.attachments[0].offset == 0

  test "deleted attachments never enter the submission payload":
    var ed = submissionEditor()
    let deleted = capture(ed, "tiny.png", "deleted")
    check ed.insertAttachment(deleted)
    ed.insertText(" keep ")
    let kept = capture(ed, "tiny.webp", "kept")
    check ed.insertAttachment(kept)
    ed.line.position = 0
    ed.deleteNext()
    check ed.attachments.len == 1
    check ed.attachments[0].attachment.id == kept.id

    let submitted = ed.submissionDraft()
    check submitted.text == " keep "
    check submitted.attachments.len == 1
    check submitted.attachments[0].id == kept.id
    check submitted.attachments[0].offset == " keep ".len
    check submitted.attachments[0].data == kept.data
    for attachment in submitted.attachments:
      check attachment.id != deleted.id

  test "queue rejoin restores ordered images and preserves the current draft":
    var source = submissionEditor()
    let first = capture(source, "tiny.png", "first")
    check source.insertAttachment(first)
    source.insertText(" and ")
    let second = capture(source, "tiny.jpg", "second")
    check source.insertAttachment(second)
    let submitted = source.submissionDraft()

    var ed = submissionEditor()
    ed.insertText("current ")
    let current = capture(ed, "tiny.gif", "current")
    check ed.insertAttachment(current)
    check ed.restoreSubmissionAttachments(submitted.text, submitted.attachments,
      source.line.text)
    check ed.attachments.len == 3
    check ed.line.text == "[Image #1] and [Image #2]current [Image #3]"
    check ed.attachments[0].attachment.data == first.data
    check ed.attachments[1].attachment.data == second.data
    check ed.attachments[2].attachment.id == current.id
    let rejoined = ed.submissionDraft()
    check rejoined.text == submitted.text & "current "
    check rejoined.attachments.len == 3
    check rejoined.attachments[0].data == first.data
    check rejoined.attachments[1].data == second.data
    check rejoined.attachments[2].data == current.data

  test "input queue preserves image bytes, offsets, and separate display text":
    let first = readFile("testdata/images/tiny.png")
    let second = readFile("testdata/images/tiny.jpg")
    fatprompt.pushInputEvent(InputEvent(kind: ieLine, text: " compare ",
      displayText: "[Image #1] compare [Image #2]", attachments: @[
        SubmittedAttachment(id: AttachmentId(1), offset: 0, data: first,
          mimeType: "image/png", sourceName: "/tmp/first"),
        SubmittedAttachment(id: AttachmentId(2), offset: 8, data: second,
          mimeType: "image/jpeg", sourceName: "/tmp/second")]))
    let event = fatprompt.pollInputEvent()
    check event.kind == ieLine
    check event.text == " compare "
    check event.displayText == "[Image #1] compare [Image #2]"
    check event.attachments.len == 2
    check event.attachments[0].offset == 0
    check event.attachments[0].data == first
    check event.attachments[1].offset == 8
    check event.attachments[1].data == second
    check fatprompt.pollInputEvent().kind == ieNone

  test "consumeQueuedInput returns attachments with an image-only line":
    let png = readFile("testdata/images/tiny.png")
    fatprompt.pushInputEvent(InputEvent(kind: ieLine, text: "", attachments: @[
      SubmittedAttachment(id: AttachmentId(1), offset: 0, data: png,
        mimeType: "image/png", sourceName: "clipboard")]))
    var line = "unset"
    var attachments: seq[SubmittedAttachment]
    var rows = 0
    var quit = false
    var interrupt = false
    var displayText = ""
    check fatprompt.consumeQueuedInput(line, attachments, rows, quit, interrupt,
      displayText)
    check line == ""
    check attachments.len == 1
    check attachments[0].data == png
    check not quit and not interrupt

  test "editor submission event carries stripped text and fresh image bytes":
    var ed = submissionEditor()
    let first = capture(ed, "tiny.png", "/private/staging/first.png")
    check ed.insertAttachment(first)
    ed.insertText(" and ")
    let second = capture(ed, "tiny.jpg", "/private/staging/second.jpg")
    check ed.insertAttachment(second)
    let submitted = ed.submissionDraft()
    fatprompt.pushInputEvent(InputEvent(kind: ieLine, text: submitted.text,
      displayText: ed.line.text, attachments: submitted.attachments))
    ed.clearEditorDraft()
    let event = fatprompt.pollInputEvent()
    check event.text == " and "
    check event.displayText == "[Image #1] and [Image #2]"
    check event.attachments.len == 2
    check event.attachments[0].data == first.data
    check event.attachments[1].data == second.data
    check event.attachments[0].offset == 0
    check event.attachments[1].offset == "[Image #1] and ".len
    check "/private/staging" notin event.text
    check ed.attachmentStore.len == 0

  test "submissionEvent keeps command-looking captions as image prompts":
    var ed = submissionEditor()
    ed.insertText(":q")
    let image = capture(ed, "tiny.png", "caption")
    check ed.insertAttachment(image)
    let event = fatprompt.submissionEvent(ed)
    check event.kind == ieLine
    check event.text == ":q"
    check event.displayText == ":q[Image #1]"
    check event.attachments.len == 1
    check event.attachments[0].data == image.data

    var plain = submissionEditor()
    plain.insertText(":q")
    let command = fatprompt.submissionEvent(plain)
    check command.kind == ieLine
    check command.text == ":q"
    check command.attachments.len == 0

  test "failed queue rejoin leaves the current draft and store unchanged":
    var ed = submissionEditor()
    ed.insertText("current")
    let before = ed.line.text
    let storeBefore = ed.attachmentStore.len
    check not ed.restoreSubmissionAttachments("", @[SubmittedAttachment(
      id: AttachmentId(99), offset: 0, data: "not an image",
      mimeType: "image/png", sourceName: "bad")])
    check ed.line.text == before
    check ed.attachments.len == 0
    check ed.attachmentStore.len == storeBefore

suite "minline editor: attachment failure notices":
  proc noticeEditor(script: PasteScript; hidechars = false): LineEditor =
    result = initEditor()
    result.attachmentsEnabled = true
    result.clipboardBackend = pasteBackend(script)
    result.write = proc(_: string) = discard
    result.hidechars = hidechars

  test "an empty clipboard shows a brief notice and attaches nothing":
    let script = pasteScript(ClipboardOutcome(kind: ckEmpty))
    var ed = noticeEditor(script)
    let d = newDriver()
    ed.write = proc(s: string) = d.terminal.write(s)
    ed.prompt = "> "
    ed.width = d.width
    ed.fullRedraw()
    ed.insertText("draft")
    ed.pasteClipboard()
    check ed.line.text == "draft"
    check ed.attachments.len == 0
    check ed.notice == "clipboard is empty"
    check ed.renderSuffix == minline.NoticePrefix & "clipboard is empty"
    check "clipboard is empty" in rowText(d.grid, 0)
    check "draft" in rowText(d.grid, 0)
    # The notice is chrome, never buffer text.
    let submitted = fatprompt.submissionEvent(ed)
    check submitted.text == "draft"
    check "clipboard" notin submitted.text
    # The next key retires it.
    check ed.runCommandsForKey("insert")
    check ed.notice.len == 0
    check ed.renderSuffix.len == 0
    check ed.line.text == "draft"

  test "backend failures and capture failures name the reason":
    for (outcome, expected) in [
        (ClipboardOutcome(kind: ckEmpty), "clipboard is empty"),
        (ClipboardOutcome(kind: ckFailure, failure: ClipboardFailure(
          kind: cfUnavailable)), "clipboard is unavailable"),
        (ClipboardOutcome(kind: ckFailure, failure: ClipboardFailure(
          kind: cfTimeout)), "clipboard read timed out"),
        (ClipboardOutcome(kind: ckFailure, failure: ClipboardFailure(
          kind: cfMalformed)), "clipboard holds a malformed value"),
        (ClipboardOutcome(kind: ckFailure, failure: ClipboardFailure(
          kind: cfRejected)), "clipboard read was refused"),
        (imageOutcome("not an image at all"), "not a valid supported image")]:
      var ed = noticeEditor(pasteScript(outcome))
      ed.pasteClipboard()
      check ed.attachments.len == 0
      check ed.line.text == ""
      check expected in ed.notice

  test "a sensitive prompt neither reads nor shows a notice":
    let script = pasteScript(imageOutcome("not an image"))
    var ed = noticeEditor(script, hidechars = true)
    ed.pasteClipboard()
    check script.calls == 1
    check ed.attachments.len == 0
    check ed.notice.len == 0
    check ed.renderSuffix.len == 0

  test "a corrupt pasted image file stays text and reports the failure":
    let path = getTempDir() / ("imgpaste-task15-" & $getCurrentProcessId() & ".png")
    writeFile(path, "plain text, not a png")
    defer: removeFile(path)
    var ed = noticeEditor(nil)
    ed.pasteBracketedPayload(path)
    check ed.attachments.len == 0
    check ed.line.text == path
    check "image file not attached: not a valid supported image" in ed.notice
    check ed.renderSuffix == minline.NoticePrefix & ed.notice

  test "an expired notice clears itself and repaints once":
    var ed = noticeEditor(pasteScript(ClipboardOutcome(kind: ckEmpty)))
    ed.pasteClipboard()
    check ed.notice.len > 0
    check not ed.expireEditorNotice()
    ed.noticeDeadline = epochTime() - 1.0
    check ed.expireEditorNotice()
    check ed.notice.len == 0
    check ed.renderSuffix.len == 0
    check not ed.expireEditorNotice()

  test "an app-owned render suffix outranks the notice":
    var ed = noticeEditor(pasteScript(ClipboardOutcome(kind: ckEmpty)))
    ed.renderSuffix = "⧖"
    ed.pasteClipboard()
    check ed.renderSuffix == "⧖"
    check ed.noticeDeadline == 0.0

  test "a submit reset drops a pending notice":
    var ed = noticeEditor(pasteScript(ClipboardOutcome(kind: ckEmpty)))
    ed.pasteClipboard()
    check ed.notice.len > 0
    ed.clearEditorDraft()
    check ed.notice.len == 0
    check ed.renderSuffix.len == 0
