## Short-option cluster expansion, shared by the main CLI, the headless
## parser, the `--acp`/`--rpc` surfaces and `config.scanConfigFlags`' early
## scan, so all of them read a stack the same way.
##
## A short cluster is a stack of flags and the value belongs to the last
## option in it: `-rs foo` is `-r -s foo`, `-la` is `-l -a`. The value
## arrives from the next argv token through each parser's pending
## mechanism, or attached with `=`/`:` (`-s=foo`, `-rs=foo`).
##
## Attached values stay reachable where the trailing letters cannot be a
## stack: `-mzai.glm-5.3` is `-m zai.glm-5.3` because `z`, `.` and the
## rest are not short options. A value that does spell a stack keeps its
## separator form (`-m=la`), which is unambiguous.
##
## Expansion emits one token per option (`-x`, or `-x=VALUE` for the one
## that owns a value). Parsers with an empty `shortNoVal` split clusters
## themselves; parsers that declare `shortNoVal` would take the trailing
## letters as an attached value instead, which is why they need this.

const
  BuiltinValueShortOpts* = {'m', 's', 'c', 'C', 'r'}
    ## Built-in short options that take a value.
  BuiltinFlagShortOpts* = {'v', 'h', 'g', 'x', 'p', 'D', 'i', 'l', 'a', 'f'}
    ## Built-in short options that take none.

proc splitShortCluster*(arg: string; valueShorts, flagShorts: set[char]): seq[string] =
  ## The tokens one argv word expands to. Anything that is not a
  ## multi-letter short cluster (`--long`, `--`, `-`, a bare argument, a
  ## single-letter option) comes back as itself.
  if arg.len <= 2 or arg[0] != '-' or arg[1] == '-':
    return @[arg]
  let known = valueShorts + flagShorts
  # A `=`/`:` after a stack of known short options splits the cluster from
  # its value: the option right before it owns the value. Anything else
  # (a separator inside what is not a stack) stays part of the word and is
  # read as an attached value below.
  var cluster = arg
  var value = ""
  var haveValue = false
  for sep in 2 ..< arg.len:
    if arg[sep] notin {'=', ':'}: continue
    var stacked = true
    for j in 1 ..< sep:
      if arg[j] notin known:
        stacked = false
        break
    if stacked:
      cluster = arg[0 ..< sep]
      value = arg[sep + 1 .. ^1]
      haveValue = true
    break
  var i = 1
  while i < cluster.len:
    let c = cluster[i]
    if i == cluster.len - 1 and haveValue:
      result.add "-" & c & "=" & value
      return
    let rest = cluster[i + 1 .. ^1]
    if c in valueShorts and rest.len > 0:
      var stacked = true
      for r in rest:
        if r notin known:
          stacked = false
          break
      if not stacked:
        result.add "-" & c & "=" & rest
        return
    result.add "-" & c
    inc i

proc expandShortClusters*(args: seq[string];
                          valueShorts, flagShorts: set[char]): seq[string] =
  ## `args` with every short cluster expanded by `splitShortCluster`.
  for a in args:
    for t in splitShortCluster(a, valueShorts, flagShorts):
      result.add t
