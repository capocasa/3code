discard """
  # The ask gate, locked in across the whole catalogue.
  #
  # Permission asking is the flakiest surface in the program: half of it
  # scrapes a child's bash output and guesses which path the kernel
  # refused, the other half paints a card, arms a stdin gate and races a
  # typed answer against a countdown. tests/ask_catalogue.nim holds one
  # case per shape (bash denial lines in every wording, the three
  # answers, the timeout, and the read/write/patch/apply_patch tools
  # that know their path exactly), plus the controls that must NOT ask.
  #
  # This test runs all of them against a real binary under a real PTY
  # and pins two things:
  #
  # 1. Every case meets its expectation: the card appears (or does not),
  #    it names the path that was actually denied, the decision marker
  #    reaches the model, the policy file ends in the expected shape,
  #    and the tool's side effect lands or does not.
  # 2. The set of cases that fail is EXACTLY `GrantPlacementGaps`, and
  #    each of those may only fail on the policy file's line order. A
  #    gap that gets fixed must come off that list in the same change
  #    (the test goes red until it does), and a new regression anywhere
  #    in the catalogue goes red immediately instead of hiding behind
  #    "asking is flaky anyway".
  #
  # The data-gathering twin of this file is tests/tools/ask_sweep.nim:
  # same catalogue, repeats and a written report, for when a flake needs
  # chasing rather than a verdict.
"""
import std/[os, osproc, sequtils, strutils, unittest]
import ../ask_catalogue

const
  GrantPlacementGaps* = [
    "bash-touch", "bash-tee", "bash-sh-create", "bash-eperm",
    "bash-wrapper-prefix", "bash-spaces", "bash-multiline",
    "bash-stderr-only", "bash-draft-answer", "bash-answer-rushed",
    "bash-answer-late", "bash-exit0-denial", "grant-keeps-nested-deny"]
  ## One defect, thirteen witnesses: a `:a` on a file under an ask DIRECTORY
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

proc kernelFenceWorks(): bool =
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
    result = r.exitCode != 0 and not fileExists(probe) and
      "denied" in output.toLowerAscii
  except CatchableError:
    result = false
  removeDir(tmp)

proc summary(r: AskResult): string =
  ## Everything a failing case observed, in the order it happened.
  result = "\n    case " & r.name & " (" & r.group & ", " & $r.ms & "ms)"
  if r.cardLine.len > 0: result.add "\n      card: " & r.cardLine
  if r.policy.len > 0: result.add "\n      policy: " & $r.policy
  for p in r.problems: result.add "\n      - " & p

suite "ask gate matrix":
  test "every catalogue case meets its expectation":
    # Shorter waits than the sweep: a miss here is a miss at 12s too,
    # and the tty shard pays for every idle second.
    CardWaitMs = 12_000
    MarkerWaitMs = 20_000
    let fence = kernelFenceWorks()
    var failures: seq[AskResult]
    var ran, skipped: seq[string]
    for c in askCases():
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
