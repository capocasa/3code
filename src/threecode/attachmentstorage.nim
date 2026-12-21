## Validated, bounded, disposable storage for draft image attachments.
##
## Capture copies bytes into private memory; source paths and clipboard buffers
## are never ownership references. Snapshots are payload-fresh copies so callers
## cannot mutate stored values, including during cross-thread handoff. The store
## is disjoint from persistent session-image storage.

import std/[locks, os]
import threecode/[attachments, images]

when defined(posix):
  import std/posix

const
  DefaultMaxDraftAttachments* = 32
  DefaultMaxAttachmentBytes* = 16 * 1024 * 1024
  DefaultMaxDraftBytes* = 64 * 1024 * 1024
  DefaultMaxImagePixels* = 40_000_000

type
  AttachmentStorageLimits* = object
    maxAttachments*: int
    maxBytesPerAttachment*: int
    maxTotalBytes*: int
    maxImagePixels*: int

  AttachmentCaptureError* = enum
    aceNone
    aceStoreClosed
    aceTooManyAttachments
    aceAttachmentTooLarge
    aceDraftTooLarge
    aceImageDimensionsTooLarge
    aceInvalidImage
    aceFileUnreadable
    aceFileNotRegular

  AttachmentCaptureResult* = object
    ok*: bool
    error*: AttachmentCaptureError
    message*: string
    attachment*: DraftAttachment

  AttachmentSnapshot* = object
    found*: bool
    attachment*: DraftAttachment

  DraftAttachmentOwner* = enum
    daoDraft
    daoRecoverable
    daoSubmitting

  StoredAttachment = object
    value: DraftAttachment
    owners: array[DraftAttachmentOwner, int]

  DraftAttachmentStoreObj = object
    lock: Lock
    limits: AttachmentStorageLimits
    ids: AttachmentIds
    entries: seq[StoredAttachment]
    totalBytes: int
    closed: bool

  DraftAttachmentStore* = ref DraftAttachmentStoreObj
    ## Serialized owner of one disposable draft's captured values. Every
    ## successful `retain` must be paired with one `release` by that owner;
    ## counts permit multiple independent undo states or submission attempts.

proc defaultAttachmentStorageLimits*(): AttachmentStorageLimits =
  AttachmentStorageLimits(
    maxAttachments: DefaultMaxDraftAttachments,
    maxBytesPerAttachment: DefaultMaxAttachmentBytes,
    maxTotalBytes: DefaultMaxDraftBytes,
    maxImagePixels: DefaultMaxImagePixels)

proc freshString(s: string): string =
  ## A plain assignment can alias an ORC string's refcount cell. Capture and
  ## snapshot boundaries instead allocate payload owned by the receiving thread.
  if s.len == 0: return ""
  result = newString(s.len)
  copyMem(addr result[0], unsafeAddr s[0], s.len)

proc freshAttachment(value: DraftAttachment): DraftAttachment =
  DraftAttachment(
    id: value.id,
    data: freshString(value.data),
    mimeType: freshString(value.mimeType),
    sourceName: freshString(value.sourceName),
    state: value.state)


proc `=destroy`(store: var DraftAttachmentStoreObj) =
  store.lock.deinitLock()

proc newDraftAttachmentStore*(
    limits = defaultAttachmentStorageLimits()): DraftAttachmentStore =
  ## Construct an empty store. Limits are fixed for its lifetime and must be
  ## positive; delivery's smaller per-message image cap is applied separately.
  if limits.maxAttachments <= 0 or limits.maxBytesPerAttachment <= 0 or
      limits.maxTotalBytes <= 0 or limits.maxImagePixels <= 0:
    raise newException(ValueError, "attachment storage limits must be positive")
  result = DraftAttachmentStore(
    limits: limits, ids: initAttachmentIds())
  result.lock.initLock()

proc failure(error: AttachmentCaptureError, message: string): AttachmentCaptureResult =
  AttachmentCaptureResult(ok: false, error: error, message: message)

proc errorMessage(error: AttachmentCaptureError): string =
  case error
  of aceNone: ""
  of aceStoreClosed: "attachment draft is closed"
  of aceTooManyAttachments: "attachment count limit reached"
  of aceAttachmentTooLarge: "image exceeds the attachment byte limit"
  of aceDraftTooLarge: "image exceeds the draft storage byte limit"
  of aceImageDimensionsTooLarge: "image dimensions exceed the pixel limit"
  of aceInvalidImage: "not a valid supported image (png/jpeg/gif/webp/bmp)"
  of aceFileUnreadable: "image file cannot be read"
  of aceFileNotRegular: "image source is not a regular file"

proc findEntry(store: DraftAttachmentStore, id: AttachmentId): int =
  for i, entry in store.entries:
    if entry.value.id == id: return i
  -1

proc capacityErrorLocked(store: DraftAttachmentStore,
    incomingBytes: int): AttachmentCaptureError =
  if store.closed: return aceStoreClosed
  if incomingBytes > store.limits.maxBytesPerAttachment:
    return aceAttachmentTooLarge
  if store.entries.len >= store.limits.maxAttachments:
    return aceTooManyAttachments
  # Subtraction cannot overflow because accepted entries respect the total.
  if incomingBytes > store.limits.maxTotalBytes - store.totalBytes:
    return aceDraftTooLarge
  aceNone

proc capacityError(store: DraftAttachmentStore,
    incomingBytes: int): AttachmentCaptureError =
  acquire store.lock
  defer: release store.lock
  store.capacityErrorLocked(incomingBytes)

proc validateImage(data: string, limits: AttachmentStorageLimits):
    tuple[format: string, error: AttachmentCaptureError] =
  let format = imageFormatFromData(data)
  if format.len == 0: return ("", aceInvalidImage)
  let (width, height) = imageDimensionsFromData(data)
  if width <= 0 or height <= 0: return ("", aceInvalidImage)
  # Division avoids overflowing width * height on malicious 32-bit dimensions.
  if width > limits.maxImagePixels div height:
    return ("", aceImageDimensionsTooLarge)
  (format, aceNone)

proc captureImage*(store: DraftAttachmentStore, data: string,
    sourceName = "clipboard"): AttachmentCaptureResult =
  ## Validate and copy one in-memory image. Byte/count/aggregate limits are
  ## checked before header validation and again atomically before insertion.
  var error = store.capacityError(data.len)
  if error != aceNone: return failure(error, errorMessage(error))
  let validated = validateImage(data, store.limits)
  if validated.error != aceNone:
    return failure(validated.error, errorMessage(validated.error))

  acquire store.lock
  defer: release store.lock
  error = store.capacityErrorLocked(data.len)
  if error != aceNone: return failure(error, errorMessage(error))
  let id = store.ids.allocate()
  let value = DraftAttachment(
    id: id,
    data: freshString(data),
    mimeType: freshString("image/" & validated.format),
    sourceName: freshString(sourceName),
    state: dasLive)
  var owners: array[DraftAttachmentOwner, int]
  owners[daoDraft] = 1
  store.entries.add StoredAttachment(value: value, owners: owners)
  store.totalBytes += data.len
  AttachmentCaptureResult(ok: true, error: aceNone,
    attachment: freshAttachment(value))

proc regularFile(info: FileInfo): bool =
  info.kind == pcFile and not info.isSpecial

proc openCaptureFile(path: string, file: var File): bool =
  when defined(posix):
    # A path can be replaced between stat and open. Nonblocking mode makes a
    # swapped-in FIFO harmless; fstat on the opened handle rejects it below.
    let fd = posix.open(path.cstring, posix.O_RDONLY or posix.O_NONBLOCK)
    if fd < 0: return false
    result = open(file, FileHandle(fd), fmRead)
    if not result: discard posix.close(fd)
  else:
    result = open(file, path, fmRead)

proc captureImageFile*(store: DraftAttachmentStore,
    path: string): AttachmentCaptureResult =
  ## Capture a regular file through a bounded read. The path is stat'ed before
  ## opening so FIFOs/devices are rejected without blocking; the opened handle
  ## is stat'ed again and the read is capped to detect growth or replacement.
  var error = store.capacityError(0)
  if error != aceNone: return failure(error, errorMessage(error))

  let pathInfo = try: getFileInfo(path, followSymlink = true)
                 except CatchableError:
                   return failure(aceFileUnreadable, errorMessage(aceFileUnreadable))
  if not regularFile(pathInfo):
    return failure(aceFileNotRegular, errorMessage(aceFileNotRegular))
  if pathInfo.size < 0 or pathInfo.size > BiggestInt(store.limits.maxBytesPerAttachment):
    return failure(aceAttachmentTooLarge, errorMessage(aceAttachmentTooLarge))
  error = store.capacityError(int(pathInfo.size))
  if error != aceNone: return failure(error, errorMessage(error))

  var file: File
  if not openCaptureFile(path, file):
    return failure(aceFileUnreadable, errorMessage(aceFileUnreadable))
  defer: close(file)
  let openedInfo = try: getFileInfo(file)
                   except CatchableError:
                     return failure(aceFileUnreadable, errorMessage(aceFileUnreadable))
  if not regularFile(openedInfo):
    return failure(aceFileNotRegular, errorMessage(aceFileNotRegular))
  if openedInfo.size < 0 or
      openedInfo.size > BiggestInt(store.limits.maxBytesPerAttachment):
    return failure(aceAttachmentTooLarge, errorMessage(aceAttachmentTooLarge))

  var data = ""
  var buffer: array[64 * 1024, char]
  try:
    while true:
      let want = if data.len == store.limits.maxBytesPerAttachment:
                   1
                 else:
                   min(buffer.len, store.limits.maxBytesPerAttachment - data.len)
      let count = readBuffer(file, addr buffer[0], want)
      if count == 0: break
      if data.len == store.limits.maxBytesPerAttachment:
        return failure(aceAttachmentTooLarge, errorMessage(aceAttachmentTooLarge))
      for i in 0 ..< count: data.add(buffer[i])
  except CatchableError:
    return failure(aceFileUnreadable, errorMessage(aceFileUnreadable))
  store.captureImage(data, path)

proc snapshot*(store: DraftAttachmentStore,
    id: AttachmentId): AttachmentSnapshot =
  ## Return a payload-fresh value, never an alias of the stored byte string.
  acquire store.lock
  defer: release store.lock
  let index = store.findEntry(id)
  if store.closed or index < 0: return AttachmentSnapshot()
  AttachmentSnapshot(found: true, attachment: freshAttachment(store.entries[index].value))

proc retain*(store: DraftAttachmentStore, id: AttachmentId,
    owner: DraftAttachmentOwner): bool =
  ## Add one ownership reference. Multiple recoverable states may retain the
  ## same identity; each successful retain requires one matching release.
  acquire store.lock
  defer: release store.lock
  let index = store.findEntry(id)
  if store.closed or index < 0 or store.entries[index].owners[owner] == high(int):
    return false
  inc store.entries[index].owners[owner]
  if owner == daoSubmitting: store.entries[index].value.state = dasSubmitting
  elif owner == daoDraft and store.entries[index].owners[daoSubmitting] == 0:
    store.entries[index].value.state = dasLive
  true

proc release*(store: DraftAttachmentStore, id: AttachmentId,
    owner: DraftAttachmentOwner): bool =
  ## Drop one ownership reference. The bytes are released only after the last
  ## draft, recoverable, or submitting owner is gone. Missing/repeated releases
  ## are harmless and return false.
  acquire store.lock
  defer: release store.lock
  let index = store.findEntry(id)
  if store.closed or index < 0 or store.entries[index].owners[owner] == 0:
    return false
  let size = store.entries[index].value.data.len
  dec store.entries[index].owners[owner]
  var remaining = 0
  for count in store.entries[index].owners: remaining += count
  if remaining == 0:
    store.entries.delete(index)
    store.totalBytes -= size
  elif store.entries[index].owners[daoSubmitting] == 0:
    # A recoverable owner can still restore the value, so it remains live.
    store.entries[index].value.state = dasLive
  true

proc cancel*(store: DraftAttachmentStore, id: AttachmentId): bool =
  ## Cancel only the editable draft's reference. Undo or submission owners
  ## retain the captured value until they independently release it.
  store.release(id, daoDraft)

proc failSubmission*(store: DraftAttachmentStore, id: AttachmentId): bool =
  ## Return a failed submission to the editable draft. If cancellation or an
  ## external-editor handoff already released the draft reference, this failure
  ## restores that reference rather than destroying the submission's only copy.
  ## A recoverable owner continues to retain the same value until its release.
  acquire store.lock
  defer: release store.lock
  let index = store.findEntry(id)
  if store.closed or index < 0 or store.entries[index].owners[daoSubmitting] == 0:
    return false
  dec store.entries[index].owners[daoSubmitting]
  inc store.entries[index].owners[daoDraft]
  store.entries[index].value.state = dasLive
  true

proc len*(store: DraftAttachmentStore): int =
  acquire store.lock
  defer: release store.lock
  store.entries.len

proc totalBytes*(store: DraftAttachmentStore): int =
  acquire store.lock
  defer: release store.lock
  store.totalBytes

proc isClosed*(store: DraftAttachmentStore): bool =
  acquire store.lock
  defer: release store.lock
  store.closed

proc close*(store: DraftAttachmentStore) =
  ## Normal shutdown releases every value still owned by this disposable store.
  ## It never touches session images; a controller must already own any value
  ## it intends to preserve. Closed stores reject all further operations.
  acquire store.lock
  defer: release store.lock
  if store.closed: return
  store.closed = true
  store.entries.setLen(0)
  store.totalBytes = 0
