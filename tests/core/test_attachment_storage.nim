discard """
  action: run
"""

import std/[os, strutils, unittest]
import threecode/[attachments, attachmentstorage]

when defined(posix):
  import std/posix

const Images = "testdata/images"

proc limits(maxAttachments = 16, maxBytesPerAttachment = 1024 * 1024,
    maxTotalBytes = 4 * 1024 * 1024, maxImagePixels = 1_000_000):
    AttachmentStorageLimits =
  AttachmentStorageLimits(
    maxAttachments: maxAttachments,
    maxBytesPerAttachment: maxBytesPerAttachment,
    maxTotalBytes: maxTotalBytes,
    maxImagePixels: maxImagePixels)

proc captured(store: DraftAttachmentStore, data: string,
    sourceName = "clipboard"): DraftAttachment =
  let capture = store.captureImage(data, sourceName)
  require capture.ok
  capture.attachment

suite "draft attachment capture and immutable storage":
  test "all supported formats are validated by content and copied":
    let store = newDraftAttachmentStore()
    defer: store.close()
    let fixtures = [
      ("png", "tiny.png"), ("jpeg", "tiny.jpg"), ("gif", "tiny.gif"),
      ("webp", "tiny.webp"), ("bmp", "tiny.bmp")]
    for (format, name) in fixtures:
      let data = readFile(Images / name)
      let result = store.captureImage(data, "misleading.txt")
      check result.ok
      check result.error == aceNone
      check result.attachment.data == data
      check result.attachment.mimeType == "image/" & format
      check result.attachment.sourceName == "misleading.txt"
      check result.attachment.state == dasLive
      check result.attachment.id.int > 0
    check store.len == fixtures.len

  test "changing the clipboard buffer cannot change a captured image":
    let store = newDraftAttachmentStore()
    defer: store.close()
    let original = readFile(Images / "tiny.png")
    var clipboard = original
    let capture = store.captureImage(clipboard)
    require capture.ok
    let attachment = capture.attachment
    var returned = capture.attachment
    returned.data[0] = 'Z'
    check store.snapshot(attachment.id).attachment.data == original
    clipboard[0] = 'X'
    clipboard = readFile(Images / "tiny.jpg")

    let snap = store.snapshot(attachment.id)
    check snap.found
    check snap.attachment.data == original
    check snap.attachment.mimeType == "image/png"

    var changedSnapshot = snap.attachment
    changedSnapshot.data[0] = 'Y'
    changedSnapshot.sourceName = "changed"
    changedSnapshot.state = dasReleased
    let again = store.snapshot(attachment.id)
    check again.found
    check again.attachment.data == original
    check again.attachment.sourceName == "clipboard"
    check again.attachment.state == dasLive

  test "modifying and deleting the source file cannot change a capture":
    let root = getTempDir() / ("attachment-storage-source-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    let store = newDraftAttachmentStore()
    defer: store.close()
    let source = root / "source.txt"
    let original = readFile(Images / "tiny.png")
    writeFile(source, original)
    let attachment = captured(store, readFile(source), source)
    let fromFile = store.captureImageFile(source)
    require fromFile.ok

    writeFile(source, readFile(Images / "tiny.jpg"))
    check store.snapshot(fromFile.attachment.id).attachment.data == original
    removeFile(source)
    let afterDelete = store.snapshot(fromFile.attachment.id)
    check afterDelete.found
    check afterDelete.attachment.data == original
    check afterDelete.attachment.mimeType == "image/png"
    check store.snapshot(attachment.id).attachment.data == original

  test "invalid and truncated images fail without consuming storage or identity":
    let store = newDraftAttachmentStore()
    defer: store.close()
    let png = readFile(Images / "tiny.png")
    var zeroDimensions = png
    for i in 16 .. 23: zeroDimensions[i] = '\x00'
    for data in ["", "plain text", png[0 ..< 12], zeroDimensions]:
      let result = store.captureImage(data)
      check not result.ok
      check result.error == aceInvalidImage
      check result.message.len > 0
      check store.len == 0
      check store.totalBytes == 0
    let valid = store.captureImage(png)
    check valid.ok
    check valid.attachment.id.int == 1

  test "byte, count, aggregate, and pixel limits are explicit":
    let png = readFile(Images / "tiny.png")
    let jpeg = readFile(Images / "tiny.jpg")

    let byteLimited = newDraftAttachmentStore(limits(maxBytesPerAttachment = 64))
    defer: byteLimited.close()
    let tooBig = byteLimited.captureImage(repeat('x', 65))
    check not tooBig.ok
    check tooBig.error == aceAttachmentTooLarge
    check byteLimited.len == 0

    let countLimited = newDraftAttachmentStore(limits(maxAttachments = 1))
    defer: countLimited.close()
    check countLimited.captureImage(png).ok
    let overCount = countLimited.captureImage(jpeg)
    check not overCount.ok
    check overCount.error == aceTooManyAttachments
    check countLimited.len == 1

    let aggregateLimited = newDraftAttachmentStore(limits(
      maxBytesPerAttachment = 1024 * 1024,
      maxTotalBytes = png.len + 1))
    defer: aggregateLimited.close()
    check aggregateLimited.captureImage(png).ok
    let overAggregate = aggregateLimited.captureImage(jpeg)
    check not overAggregate.ok
    check overAggregate.error == aceDraftTooLarge
    check aggregateLimited.len == 1
    check aggregateLimited.totalBytes == png.len

    let pixelLimited = newDraftAttachmentStore(limits(maxImagePixels = 100))
    defer: pixelLimited.close()
    let overPixels = pixelLimited.captureImage(png)
    check not overPixels.ok
    check overPixels.error == aceImageDimensionsTooLarge
    check pixelLimited.len == 0

    expect ValueError:
      discard newDraftAttachmentStore(limits(maxAttachments = 0))
    expect ValueError:
      discard newDraftAttachmentStore(limits(maxImagePixels = 0))

  test "file capture rejects missing, non-regular, oversized, and non-image inputs":
    let root = getTempDir() / ("attachment-storage-files-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    let store = newDraftAttachmentStore(limits(maxBytesPerAttachment = 64))
    defer: store.close()

    check store.captureImageFile(root / "missing.png").error == aceFileUnreadable
    check store.captureImageFile(root).error == aceFileNotRegular
    let oversized = root / "oversized.png"
    writeFile(oversized, repeat('x', 65))
    check store.captureImageFile(oversized).error == aceAttachmentTooLarge
    let text = root / "text.png"
    writeFile(text, "not an image")
    check store.captureImageFile(text).error == aceInvalidImage
    check store.len == 0

    when defined(posix):
      let fifo = root / "fifo.png"
      check mkfifo(fifo.cstring, 0o600) == 0
      check store.captureImageFile(fifo).error == aceFileNotRegular
      check store.len == 0

suite "draft attachment ownership and cleanup":
  test "cancellation releases an unreferenced value and is idempotent":
    let store = newDraftAttachmentStore()
    defer: store.close()
    let attachment = captured(store, readFile(Images / "tiny.png"))
    check store.cancel(attachment.id)
    check store.len == 0
    check store.totalBytes == 0
    check not store.snapshot(attachment.id).found
    check not store.cancel(attachment.id)
    check not store.release(attachment.id, daoDraft)

  test "cancellation preserves recoverable and submitting owners until release":
    let store = newDraftAttachmentStore()
    defer: store.close()
    let attachment = captured(store, readFile(Images / "tiny.png"))
    check store.retain(attachment.id, daoRecoverable)
    check store.retain(attachment.id, daoSubmitting)
    check store.cancel(attachment.id)
    check store.len == 1
    let submitting = store.snapshot(attachment.id)
    check submitting.found
    check submitting.attachment.state == dasSubmitting
    check store.release(attachment.id, daoRecoverable)
    check store.len == 1
    check store.failSubmission(attachment.id)
    check store.len == 1
    check store.snapshot(attachment.id).attachment.state == dasLive
    check store.cancel(attachment.id)
    check store.len == 0
    check not store.snapshot(attachment.id).found

  test "deletion retains undo data until the recoverable owner releases it":
    let store = newDraftAttachmentStore()
    defer: store.close()
    let attachment = captured(store, readFile(Images / "tiny.png"))
    check store.retain(attachment.id, daoRecoverable)
    check store.release(attachment.id, daoDraft)
    let recoverable = store.snapshot(attachment.id)
    check recoverable.found
    check recoverable.attachment.data == readFile(Images / "tiny.png")
    check store.release(attachment.id, daoRecoverable)
    check store.len == 0
    check not store.release(attachment.id, daoRecoverable)

  test "independent undo states retain bytes until the final release":
    let store = newDraftAttachmentStore()
    defer: store.close()
    let original = readFile(Images / "tiny.png")
    let attachment = captured(store, original)
    check store.retain(attachment.id, daoRecoverable)
    check store.retain(attachment.id, daoRecoverable)
    check store.cancel(attachment.id)
    check store.release(attachment.id, daoRecoverable)
    check store.len == 1
    check store.snapshot(attachment.id).attachment.data == original
    check store.release(attachment.id, daoRecoverable)
    check store.len == 0
    check not store.release(attachment.id, daoRecoverable)

  test "failed submission returns the same editable bytes":
    let store = newDraftAttachmentStore()
    defer: store.close()
    let original = readFile(Images / "tiny.png")
    let attachment = captured(store, original)
    check store.retain(attachment.id, daoSubmitting)
    check store.release(attachment.id, daoDraft)
    check store.snapshot(attachment.id).attachment.state == dasSubmitting
    check store.failSubmission(attachment.id)
    let restored = store.snapshot(attachment.id)
    check restored.found
    check restored.attachment.state == dasLive
    check restored.attachment.data == original
    check restored.attachment.id == attachment.id
    check store.cancel(attachment.id)
    check store.len == 0

  test "capture failure and normal shutdown leave no draft resources":
    let root = getTempDir() / ("attachment-storage-shutdown-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    let persistent = root / "persistent-session-image.png"
    let original = readFile(Images / "tiny.png")
    writeFile(persistent, original)
    let store = newDraftAttachmentStore()
    check not store.captureImage("bad image").ok
    check store.len == 0
    let attachment = captured(store, original)
    check store.retain(attachment.id, daoRecoverable)
    store.close()
    check store.isClosed
    check store.len == 0
    check store.totalBytes == 0
    check not store.snapshot(attachment.id).found
    check store.captureImage(original).error == aceStoreClosed
    check not store.retain(attachment.id, daoDraft)
    store.close()
    check readFile(persistent) == original
