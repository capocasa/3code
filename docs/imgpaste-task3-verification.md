# Task 3 verification: image identification by content

Date: 2026-12-18  
Worktree: `/home/carlo/p/3code/dev/imgpaste`  
Compiler: Nim 2.4.4, Linux amd64, ORC

## Result

Fresh `nim c -r` runs against the final source all exited 0:

| Test | Result | Raw log (Git-ignored) |
|---|---:|---|
| `tests/core/test_images.nim` | **19 OK, 0 failed** | `testresults/imgpaste-task3-final-images.log` |
| `tests/core/test_attach.nim` | **26 OK, 0 failed** | `testresults/imgpaste-task3-final-attach.log` |
| `tests/core/test_images_persist.nim` | **5 OK, 0 failed** | `testresults/imgpaste-task3-final-persist.log` |
| `tests/stream/test_vision_wire.nim` | **2 OK, 0 failed** | `testresults/imgpaste-task3-final-wire.log` |
| `tests/stream/test_vision_wire.nim` (feedback rerun) | **2 OK, 0 failed** | `testresults/imgpaste-task3-feedback-vision-wire.log` |

Total for the four distinct targets: **52 passing tests, 0 failures**. `git diff --check` passed. The new
coverage initially failed to compile because `imageFormatFromData` did not
exist (`testresults/imgpaste-task3-red.log`), establishing the regression
before implementation.

The image tests cover PNG, JPEG, GIF, lossy/lossless/extended WebP and BMP
identification from bytes; BMP Windows and OS/2 core dimensions, including a
top-down height; every proper prefix before a complete dimension header;
zero, negative and inconsistent dimensions; arbitrary non-image bytes;
misleading extensions; extensionless files; and content-based passthrough
format selection when no resizer is installed. `testdata/images/tiny.bmp` is
a new 16x12 fixture.

Commands used the task 1 baseline's `--skipParentCfg:on`, explicit worktree
`src`/`tests`, `--noNimblePath`, locked dependency paths and per-test
nimcache. `test_images` needs only the worktree paths and its own nimcache.
The requested feedback rerun used fresh nimcache
`/tmp/imgpaste-nimcache/task3-feedback-wire` and captured complete stdout and
stderr with `tee` in `testresults/imgpaste-task3-feedback-vision-wire.log`.
That log confirms the per-test `test_vision_wire.nims` configuration was
loaded, both compile/link steps succeeded, and both wire tests ran and passed.
No full suite was run.

## Implementation and newly confirmed constraints

- `imageFormatFromData` is the shared magic-byte detector and returns the
  canonical provider subtype (`png`, `jpeg`, `gif`, `webp`, `bmp`, or empty).
  `imageFormat` reads only a 32-byte file header. Signature recognition is
  deliberately distinct from dimension validation.
- `imageDimensionsFromData` dispatches through that detector. BMP supports
  OS/2 core and Windows info headers, signed top-down heights, and rejects
  invalid dimensions. PNG/JPEG/GIF/WebP validation now also rejects zero
  dimensions and malformed/truncated headers.
- WebP dimension sniffing must accept a complete header in a decoded data-URI
  prefix. RIFF and chunk lengths are checked against each other, not against
  the available prefix length; requiring the entire pixel chunk would break
  `dataUriDimensions` and `userTextContent`.
- `encodeForVision` now derives passthrough MIME format from bytes rather
  than the filename suffix. `isImagePath` remains the existing extension-based
  routing heuristic for `@file`/tool reads; changing that heuristic would
  alter unrelated text-file routing and is left to the attachment integration
  tasks. Direct encoding of extensionless or misleadingly named files works.
- Existing pre-task clipboard/attachment worktree changes were not modified.
  `.3code/cyber` was not edited.

No native Windows, macOS, real-terminal, clipboard, or full-suite validation
was performed; this task is deterministic byte/header processing on Linux.
