discard """
  # The ask gate, locked in across the non-bash half of the catalogue
  # (timing, read, write, patch, apply_patch; bash cases live in
  # test_ask_matrix.nim). Together the two files partition askCases().
"""
import std/[sequtils, unittest]
import ../ask_matrix_runner

suite "ask gate matrix (tools and timing)":
  test "every non-bash catalogue case meets its expectation":
    discard ensureStubBinary()
    verifyAskMatrix(askCases().filterIt(it.group != "bash"))
