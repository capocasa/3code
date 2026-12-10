## Data-gathering sweep for the sandbox ask gate.
##
## Permission asking is flaky by construction: half of it scrapes a
## child's bash output for a denial line and guesses which path the
## kernel refused, and the other half renders a card, arms a stdin gate
## and races the answer against a countdown. This tool runs the whole
## catalogue (tests/ask_catalogue.nim) against a real binary under a
## real PTY, repeats each case so a flake shows up as a flake rather
## than as a one-off, and writes a report: what was asked, which path
## the card named, whether the re-execution note reached the model, the
## policy file afterwards, and the side effect.
##
## Usage:
##   ask_sweep [--repeat N] [--group NAME] [--case NAME] [--fast]
##             [--out FILE] [--quiet]
##     --repeat N   run every case N times (default 2) and report the
##                  pass rate, so an intermittent miss is visible
##     --group G    only cases in that group (bash, read, write, ...)
##     --case NAME  only that case
##     --fast       one pass, no settle waits - a quick smoke of the
##                  catalogue before a long run
##     --out FILE   report path (default testresults/ask-sweep-<ts>.log,
##                  relative to the repo root)
##     --quiet      no per-case output, just the summary
##
## Exit status is 0 unless a case failed that is not one of the
## documented policy-placement gaps (`GrantPlacementGaps`, where only the
## rule ORDER may be wrong). Flakes, known gaps and regressions are all
## in the report, and every row carries the two observations this tool
## exists to keep honest: `note=` (the re-execution note reached the
## model) and `icon=` (the same note was painted under the sandbox icon),
## plus `hints=` (gate strings that should never reach the model).
import std/[json, os, osproc, parseopt, sequtils, strformat, strutils, times]
import ../ask_catalogue

var
  repeat = 2
  groupFilter = ""
  caseFilter = ""
  outPath = ""
  quiet = false

# std/parseopt only fills `val` for `--key=value`, so a separated
# `--group bash` arrives as an option with an empty value followed by a
# bare argument: remember the pending option and let the argument fill it.
var pending = ""
for kind, key, val in getopt():
  case kind
  of cmdLongOption, cmdShortOption:
    if val.len == 0 and key in ["repeat", "group", "case", "out"]:
      pending = key
      continue
    case key
    of "repeat": repeat = parseInt(val)
    of "group": groupFilter = val
    of "case": caseFilter = val
    of "fast": repeat = 1
    of "out": outPath = val
    of "quiet": quiet = true
  of cmdArgument:
    # A bare argument arrives in `key`, with `val` empty.
    case pending
    of "repeat": repeat = parseInt(key)
    of "group": groupFilter = key
    of "case": caseFilter = key
    of "out": outPath = key
    pending = ""
  of cmdEnd: discard

proc kernelFenceWorks(): bool =
  ## Whether this host's sandbox actually denies: the kernel rows need a
  ## real EACCES, and a scripted line cannot stand in for one. Same
  ## probe shape the tty suite uses (a policy-driven restrict, a write
  ## outside the writable root, a denial in the output).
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

proc selected(c: AskCase): bool =
  if groupFilter.len > 0 and c.group != groupFilter: return false
  if caseFilter.len > 0 and c.name != caseFilter: return false
  true

type Row = object
  name, group, note: string
  passes, runs: int
  problems: seq[string]
  cardLine: string
  bannerSeen: bool
  noteSeen: bool        ## the re-execution note reached the model
  iconSeen: bool        ## the note item was painted under the sandbox icon
  hintHits: seq[string] ## gate hints found in the session (must be empty)
  ms: int
  skipped: bool

proc `$`(r: Row): string =
  let rate = if r.runs > 0: $r.passes & "/" & $r.runs else: "-"
  var line = align(r.name, 20) & " " & align(r.group, 12) & " " &
    align(rate, 6) & " " & align($r.ms & "ms", 9) & " note=" &
    (if r.noteSeen: "y" else: "n") & " icon=" & (if r.iconSeen: "y" else: "n") &
    " hints=" & $r.hintHits.len
  if r.skipped: line & " skipped"
  elif r.passes == r.runs: line & " ok"
  else: line & " GAP"

when isMainModule:
  let fence = kernelFenceWorks()
  var rows: seq[Row]
  var t0 = epochTime()
  for c in askCases():
    if not selected(c): continue
    var row = Row(name: c.name, group: c.group, note: c.note)
    if c.needsBackend and not fence:
      row.skipped = true
      rows.add row
      if not quiet: echo "  skip ", c.name, "  (no kernel fence on this host)"
      continue
    var seen: seq[string]
    for i in 0 ..< repeat:
      let r = runAskCase(c, verbose = not quiet)
      inc row.runs
      if r.ok: inc row.passes
      if r.cardLine.len > 0:
        row.cardLine = r.cardLine
        row.bannerSeen = r.bannerSeen
      row.ms = max(row.ms, r.ms)
      row.noteSeen = row.noteSeen or r.noteSeen
      row.iconSeen = row.iconSeen or r.iconSeen
      for hint in r.hintHits:
        if hint notin row.hintHits: row.hintHits.add hint
      for p in r.problems:
        if p notin seen: seen.add p
      if i + 1 < repeat: sleep(200)
    row.problems = seen
    rows.add row

  let elapsed = int(epochTime() - t0)
  echo ""
  echo "---- ask sweep: ", rows.len, " cases, ", repeat, " pass(es), ",
       elapsed, "s, kernel fence: ", fence, " ----"
  # A gap is only a regression when it is NOT the one documented defect
  # (the widened grant's append instead of upsert, GrantPlacementGaps):
  # everything else about a listed case - the card, the one harness note,
  # its icon item, the absence of any other gate hint - must be green.
  var known, gaps, flakes, skipped: int
  for r in rows:
    if r.skipped: inc skipped
    elif r.passes == r.runs: continue
    elif r.name in GrantPlacementGaps and
        r.problems.allIt(it.contains GapReason): inc known
    elif r.passes == 0: inc gaps
    else: inc flakes
  echo "known gaps: ", known, "  regressions: ", gaps, "  flaky: ", flakes,
       "  skipped: ", skipped
  for r in rows:
    echo "  ", $r, (if r.note.len > 0: "  # " & r.note else: "")
    if r.cardLine.len > 0:
      echo "        card: ", r.cardLine, "  (command banner ",
           (if r.bannerSeen: "kept)" else: "dropped by the card)")
    for p in r.problems: echo "        - ", p

  # The kept artifact: one file per sweep, machine-readable plus the
  # table above, so a later run can be diffed against it.
  if outPath.len == 0:
    let root = getCurrentDir()
    outPath = (if dirExists(root / "testresults"): root / "testresults"
               else: root / "tests" / "testdata") & "/"
    outPath = outPath & "ask-sweep-" &
      getTime().format("yyyyMMdd-HHmmss") & ".log"
  createDir(parentDir(outPath))
  var text = "ask sweep " & getTime().format("yyyy-MM-dd HH:mm:ss") &
    "  repeat=" & $repeat & "  fence=" & $fence & "\n"
  for r in rows:
    text.add($r & "\n")
    if r.cardLine.len > 0:
      text.add("      card: " & r.cardLine &
        (if r.bannerSeen: "  banner kept" else: "  banner dropped") & "\n")
    for p in r.problems: text.add("      - " & p & "\n")
  let payload = %*{
    "repeat": repeat, "kernel_fence": fence, "seconds": elapsed,
    "rows": rows.mapIt(%*{"name": it.name, "group": it.group,
      "passes": it.passes, "runs": it.runs, "ms": it.ms,
      "skipped": it.skipped, "card": it.cardLine,
      "banner": it.bannerSeen, "problems": it.problems,
      "note": it.noteSeen, "icon": it.iconSeen, "hints": it.hintHits})
  }
  text.add "\n" & $payload
  writeFile(outPath, text)
  echo "report: ", outPath
  quit(if gaps > 0: 1 else: 0)
