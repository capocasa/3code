## Short-option cluster expansion: a stack of flags whose value belongs to
## the last option. Unit-level (the binary-level contract lives in
## tests/core/test_cli_args.nim).

discard """
  targets: "c"
  matrix: ""
"""

import std/unittest
import threecode/cliargs

const
  valueShorts = BuiltinValueShortOpts
  flagShorts = BuiltinFlagShortOpts

proc expand(args: openArray[string]): seq[string] =
  expandShortClusters(@args, valueShorts, flagShorts)

suite "cliargs: short clusters":
  test "flags stack and the value goes to the last option":
    check expand(["-rs", "foo"]) == @["-r", "-s", "foo"]
    check expand(["-sr", "foo"]) == @["-s", "-r", "foo"]
    check expand(["-la"]) == @["-l", "-a"]

  test "a separator value stays on its own letter":
    check expand(["-rs=foo"]) == @["-r", "-s=foo"]
    check expand(["-r:ID"]) == @["-r=ID"]
    check expand(["-la:1"]) == @["-l", "-a=1"]

  test "an attached value works when the tail cannot be a stack":
    check expand(["-mzai.glm-5.3"]) == @["-m=zai.glm-5.3"]
    check expand(["-lmzai.glm-5.3"]) == @["-l", "-m=zai.glm-5.3"]
    check expand(["-r20260101T110000"]) == @["-r=20260101T110000"]

  test "a value that spells a stack keeps its separator form":
    check expand(["-m=la"]) == @["-m=la"]

  test "everything that is not a multi-letter short cluster is untouched":
    check expand(["--snap", "--", "-", "-r", "prompt", "--config=a"]) ==
      @["--snap", "--", "-", "-r", "prompt", "--config=a"]
