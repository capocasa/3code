## Shared runner for the sandbox ask-gate matrix tests
## (tests/tty/test_ask_matrix.nim and tests/tty/test_ask_matrix_tools.nim).
import std/[os, osproc, sequtils, strutils, unittest]
import ask_catalogue

export ask_catalogue

const
  GrantPlacementGaps* = [
    "bash-touch", "bash-tee", "bash-sh-create", "bash-eperm",
    "bash-wrapper-prefix", "bash-spaces", "bash-multiline",
    "bash-stderr-only", "bash-draft-answer", "bash-answer-rushed",
    "bash-readonly", "bash-answer-late", "bash-exit0-denial",
    "grant-keeps-nested-deny"]
  ## One defect, fourteen witnesses: a `:a` on a file under an ask DIRECTORY
  ## is widened to the ask root, and that widened grant is written with
  ## sandwall's appendRule, which strips the ask rule and re-appends the
  ## allow at the END of the file instead of flipping it in place. Two
  ## consequences: the two spellings of the same grant (`:a` and `:f`)
  ## leave different file layouts, and a deny nested under the ask rule
  ## is outranked by the moved allow - granting one file silently un-
  ## denies a path the user explicitly locked. The `:f` cases pass
  ## because the exact-target grant takes the in-place upsert path.

  GapReason* = "policy is"
  ## The only problem a listed case may have: the policy file's line
  ## ORDER. Everything else about these cases (the card, the path it
  ## named, the marker, the side effect) must be green, so a second
  ## defect hiding behind the same name still fails this test.

proc kernelFenceWorks*(): bool =
  ## The two kernel rows need a real EACCES; a scripted line cannot
  ## stand in for one. Same probe shape the rest of the tty suite uses.
  let tmp = getTempDir() / ("3code_askfence_" & $getCurrentProcessId())
  removeDir(tmp)
  createDir(tmp / "proj")
  writeFile(tmp / ".sandbox", "deny /\nallow ./\nask ./proj/vault\n")
  let probe = getTempDir() / ("3code_askfence_out_" & $getCurrentProcessId())
  removeFile(probe)
  let cmd = "\"" & ensureStubBinary() & "\" sandbox --policy " &
    (tmp / ".sandbox").quoteShell & " restrict -- " &
    ("sh -c " & ("echo x > " & probe).quoteShell).quoteShell
  var output = ""
  try:
    let r = execCmdEx(cmd)
    output = r.output
    let lo = output.toLowerAscii
    result = r.exitCode != 0 and not fileExists(probe) and
      ("denied" in lo or "not permitted" in lo)
  except CatchableError:
    result = false
  removeDir(tmp)

proc summary*(r: AskResult): string =
  ## Everything a failing case observed, in the order it happened.
  result = "\n    case " & r.name & " (" & r.group & ", " & $r.ms & "ms)"
  if r.cardLine.len > 0: result.add "\n      card: " & r.cardLine
  if r.policy.len > 0: result.add "\n      policy: " & $r.policy
  for p in r.problems: result.add "\n      - " & p

proc verifyAskMatrix*(cases: seq[AskCase]) =
  # Shorter waits than the sweep: a miss here is a miss at 12s too,
  # and the tty shard pays for every idle second.
  CardWaitMs = 12_000
  MarkerWaitMs = 20_000
  let fence = kernelFenceWorks()
  var failures: seq[AskResult]
  var ran, skipped: seq[string]
  for c in cases:
    if c.needsBackend and not fence:
      skipped.add c.name
      continue
    let r = runAskCase(c, verbose = false)
    ran.add c.name
    if not r.ok: failures.add r

  var unexpected: seq[AskResult]
  var fixedButListed: seq[string]
  for f in failures:
    let explained = f.name in GrantPlacementGaps and
      f.problems.allIt(it.contains GapReason)
    if not explained: unexpected.add f
  for g in GrantPlacementGaps:
    if g in ran and g notin failures.mapIt(it.name):
      fixedButListed.add g

  echo "  ran ", ran.len, " cases, skipped ", skipped.len,
       " (no kernel fence on this host)"
  if skipped.len > 0: echo "  skipped: ", skipped.join(", ")

  check unexpected.len == 0
  for u in unexpected:
    echo summary(u)
    echo "      ^ not a known gap: this is a regression"
  check fixedButListed.len == 0
  for g in fixedButListed:
    echo "    ", g, " passes now: remove it from GrantPlacementGaps"
  if failures.len > 0:
    echo "  grant-placement gaps still open: ",
         failures.mapIt(it.name).join(", ")
