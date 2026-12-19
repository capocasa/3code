## Attachment identity, draft values, and their ownership contract.
##
## This module deliberately contains no clipboard, path, image-decoding,
## storage, editor, or delivery behavior. Later layers enforce this contract:
##
## * `AttachmentId` is allocated by one draft's `AttachmentIds`, is stable and
##   nonzero, and is never reused. It is independent of the derived
##   `[Image #N]` label. Typed label text is never parsed to manufacture or
##   find an attachment; editor state carries identity explicitly.
## * `DraftAttachment.data` means owned, immutable captured bytes, never a
##   borrowed clipboard buffer or lazy source path. Capture must copy and
##   validate bytes, with resource limits, before constructing a live draft
##   value. `sourceName` is diagnostic metadata, not an ownership reference.
## * Live draft/editor state owns disposable draft resources. Recoverable undo
##   states retain the same identity and captured value, not just its label.
##   Cancellation or deletion releases a value only when no live, recoverable,
##   or submitting owner still references it. Repeated cleanup is harmless.
## * Submission logically transfers custody to the controller. Cancellation
##   must not release a submitting value; failed submission returns it to the
##   editable draft without losing bytes. Successful delivery releases draft
##   custody only after the controller owns the delivered value.
## * Persistent session images have a different owner and lifetime. Draft
##   cancellation, failure, shutdown, and cleanup must never remove them.
## * These are ORC values: cross-thread handoff requires payload-fresh owned
##   copies and destruction in the receiving owner's critical section, not a
##   lock-protected mutable alias. Cleanup releases ownership; it is not a
##   secure-memory erasure guarantee.

type
  AttachmentId* = distinct int
    ## Stable identity local to one draft allocator; zero is invalid.

  DraftAttachmentState* = enum
    dasLive        ## Editable draft/recoverable editor state owns the value.
    dasSubmitting  ## A submission owner has custody; draft cannot cancel it.
    dasSubmitted   ## Controller accepted ownership; no longer draft cleanup.
    dasCancelled   ## Cancelled; no owner may use the draft value again.
    dasReleased    ## Released; no recoverable owner references the value.

  DraftAttachment* = object
    ## One indivisible attachment value. Treat `data` as immutable. Storage
    ## and capture are implemented separately from this contract type.
    id*: AttachmentId
    data*: string
    mimeType*: string
    sourceName*: string             ## Diagnostic only, never an ownership ref.
    state*: DraftAttachmentState

  SubmittedAttachment* = object
    ## Payload-fresh captured bytes and the attachment's original editor
    ## byte offset. Identity is retained for queue rejoin and lifecycle bookkeeping;
    ## sourceName is diagnostic and never a delivery path.
    id*: AttachmentId
    offset*: int
    data*: string
    mimeType*: string
    sourceName*: string

  SubmissionDraft* = object
    ## Text and captured images crossing the interactive submission boundary.
    ## Attachment offsets refer to the original label-bearing editor text and
    ## are used for queue rejoin, not provider block interleaving.
    text*: string
    attachments*: seq[SubmittedAttachment]

  AttachmentIds* = object
    ## Identity allocator for one editable draft, including its undo states.
    next: int

proc `==`*(a, b: AttachmentId): bool {.borrow.}
proc `$`*(id: AttachmentId): string {.borrow.}

proc initAttachmentIds*(): AttachmentIds =
  ## Construct a fresh allocator. A new draft must not reuse old identities.
  AttachmentIds()

proc allocate*(ids: var AttachmentIds): AttachmentId =
  ## Allocate identity only; no visible token or attachment is manufactured.
  inc ids.next
  AttachmentId(ids.next)

proc attachmentLabel*(position: int): string =
  ## Derive a one-based display label from current editor position, not ID.
  ## Deliberately no inverse parser exists: lookalike typed text stays text.
  "[Image #" & $position & "]"
