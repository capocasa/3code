## Attachment lifecycle across conversation state: prompt history, the
## persistent draft sidecar, session persistence and draft teardown. Every
## plain-text surface records the stripped prompt text, so no restored prompt
## can show a live-looking `[Image #N]` token without its image data.

discard """
  action: compile
"""

import std/[deques, json, os, strutils, unittest]
import threecode/[attachments, attachmentstorage, images, minline, session, types]

const Images = "testdata/images"

proc bareEditor(historyFile = ""): LineEditor =
  result = initEditor(historyFile = historyFile)
  result.attachmentsEnabled = true
  result.write = proc(s: string) = discard
  result.getWidth = proc(): int = 80

proc captured(ed: var LineEditor, sourceName: string): DraftAttachment =
  let captured = ed.attachmentStore.captureImage(
    readFile(Images / "tiny.png"), sourceName)
  doAssert captured.ok
  captured.attachment

proc scratchDir(name: string): string =
  result = getTempDir() / ("3code-attlife-" & name & "-" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)

suite "attachment lifecycle: plain-text surfaces":
  test "history records the stripped prompt text, not the labels":
    let root = scratchDir("history")
    defer: removeDir(root)
    var ed = bareEditor(historyFile = root / "history")
    ed.insertText("explain ")
    let value = captured(ed, "/private/drafts/secret.png")
    check ed.insertAttachment(value)
    ed.insertText(" this")
    check ed.line.text == "explain " & attachmentLabel(1) & " this"
    check ed.submissionText() == "explain  this"
    ed.historyAdd()
    check ed.history.entries.len == 1
    check ed.history.entries[^1] == "explain  this"
    check readFile(root / "history") == "explain  this"

  test "a recalled submitted prompt carries no token and no identity":
    let root = scratchDir("recall")
    defer: removeDir(root)
    var ed = bareEditor(historyFile = root / "history")
    ed.insertText("look ")
    let value = captured(ed, "recalled")
    check ed.insertAttachment(value)
    ed.historyAdd()
    ed.clearEditorDraft()
    check ed.attachmentStore.len == 0
    ed.historyPrevious()
    check ed.line.text == "look "
    check ed.attachments.len == 0
    let recalled = ed.submissionDraft()
    check recalled.text == "look "
    check recalled.attachments.len == 0

  test "literal lookalike labels stay text in history and delivery":
    var ed = bareEditor()
    ed.insertText("see " & attachmentLabel(1))
    check ed.attachments.len == 0
    ed.historyAdd()
    check ed.history.entries[^1] == "see [Image #1]"
    let draft = ed.submissionDraft()
    check draft.text == "see [Image #1]"
    check draft.attachments.len == 0

  test "cancelling a draft releases the store and records no history":
    let root = scratchDir("cancel")
    defer: removeDir(root)
    var ed = bareEditor(historyFile = root / "history")
    ed.insertText("drop me ")
    let value = captured(ed, "cancelled")
    check ed.insertAttachment(value)
    ed.clearEditorDraft()
    check ed.attachmentStore.len == 0
    check ed.attachmentStore.totalBytes == 0
    check ed.history.entries.len == 0
    check readFile(root / "history") == ""

  test "delivery hands off custody before the draft owner is released":
    var ed = bareEditor()
    let value = captured(ed, "custody")
    check ed.insertAttachment(value)
    let draft = ed.submissionDraft()
    check draft.text == ""
    check draft.attachments.len == 1
    check draft.attachments[0].data == readFile(Images / "tiny.png")
    check ed.attachmentStore.retain(value.id, daoSubmitting)
    ed.clearEditorDraft()
    # The editor dropped its draft owner; the submitting owner still holds the
    # bytes the controller owns a copy of.
    check ed.attachmentStore.len == 1
    check ed.attachmentStore.totalBytes == (readFile(Images / "tiny.png")).len
    check ed.attachmentStore.release(value.id, daoSubmitting)
    check ed.attachmentStore.len == 0
    check ed.attachmentStore.totalBytes == 0

  test "the persistent draft sidecar records the stripped prompt text":
    let root = scratchDir("sidecar")
    defer: removeDir(root)
    let savedXdg = getEnv("XDG_DATA_HOME")
    putEnv("XDG_DATA_HOME", root / "data")
    defer: putEnv("XDG_DATA_HOME", savedXdg)
    var sess = Session(savePath: root / "s.3log", cwd: root)
    var ed = bareEditor()
    check ed.insertAttachment(captured(ed, "sidecar"))
    ed.insertText(" what is this.")
    saveDraft(sess, ed.submissionText())
    let restored = loadPendingDraft(root)
    check restored == " what is this."
    check "[Image #" notin restored
    # An image-only draft has no plain-text form, so no sidecar is left behind
    # claiming an attachment that process exit could not preserve.
    ed.clearEditorDraft()
    check ed.insertAttachment(captured(ed, "sidecar-only"))
    saveDraft(sess, ed.submissionText())
    check loadPendingDraft(root) == ""
    check not fileExists(currentDraftPath(sess))
    # Once the session has a transcript the sidecar moves to the session-keyed
    # scope that resume reads.
    ed.clearEditorDraft()
    check ed.insertAttachment(captured(ed, "sidecar-resumed"))
    ed.insertText("resumed words.")
    writeFile(sess.savePath, "user hello\n")
    saveDraft(sess, ed.submissionText())
    check loadDraft(sess.savePath) == "resumed words."

suite "attachment lifecycle: session persistence and teardown":
  var root = ""
  var savedXdg = ""

  setup:
    root = scratchDir("session")
    savedXdg = getEnv("XDG_DATA_HOME")
    putEnv("XDG_DATA_HOME", root / "data")

  teardown:
    putEnv("XDG_DATA_HOME", savedXdg)
    removeDir(root)

  proc deliveredMessages(imgDir: string; text: string;
      data: string): tuple[info: ImageInfo, messages: JsonNode] =
    let (info, err) = encodeBytesForVision(data, imgDir, nextImageIndex(imgDir),
      "Image #1")
    doAssert err == ""
    var msgs = %*[
      %*{"role": "system", "content": "sys"},
      %*{"role": "user", "content": imageContentBlocks(text, @[info])},
      %*{"role": "assistant", "content": "noted"},
    ]
    (info, msgs)

  test "draft teardown never removes persistent session images":
    var sess = Session(savePath: root / "s.3log", cwd: root)
    var ed = bareEditor()
    check ed.insertAttachment(captured(ed, "delivered"))
    let draft = ed.submissionDraft()
    let imgDir = sessionImageDir(sess.savePath)
    let (info, msgs) = deliveredMessages(imgDir, draft.text,
      draft.attachments[0].data)
    saveSession(sess, msgs)
    let stored = imgDir / info.path.extractFilename
    check fileExists(stored)
    let storedBytes = readFile(stored)
    let logBefore = readFile(sess.savePath)
    var before: seq[string]
    for f in walkFiles(imgDir / "*"): before.add f.extractFilename
    # Process exit: the editor clears and its disposable draft store closes.
    ed.clearEditorDraft()
    ed.attachmentStore.close()
    check ed.attachmentStore.len == 0
    check fileExists(stored)
    check readFile(stored) == storedBytes
    check readFile(sess.savePath) == logBefore
    var after: seq[string]
    for f in walkFiles(imgDir / "*"): after.add f.extractFilename
    check after == before

  test "an interrupted turn resumes and a retry still carries the image":
    var sess = Session(savePath: root / "s.3log", cwd: root)
    var ed = bareEditor()
    check ed.insertAttachment(captured(ed, "interrupted"))
    let draft = ed.submissionDraft()
    let imgDir = sessionImageDir(sess.savePath)
    let (_, msgs) = deliveredMessages(imgDir, "over to you",
      draft.attachments[0].data)
    # The user message is persisted before the request goes out, so an
    # interrupted generation or a retry after a restart re-sends the image.
    saveSession(sess, msgs)
    ed.clearEditorDraft()
    check ed.attachmentStore.len == 0
    let log = sess.savePath
    sess = Session()
    ed = initEditor()
    ed.attachmentStore.close()
    let (resumed, messages) = loadSessionFile(log)
    check resumed.savePath == log
    let content = messages[1]{"content"}
    require content.kind == JArray
    check content.len == 2
    check content[0]{"text"}.getStr == "over to you"
    check content[1]{"image_url"}{"url"}.getStr ==
          msgs[1]{"content"}[1]{"image_url"}{"url"}.getStr
