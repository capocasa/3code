discard """
  # The ask gate, locked in across the bash half of the catalogue
  # (non-bash cases live in test_ask_matrix_tools.nim so the 36 cases
  # balance across CI shards, especially on Windows).
"""
import std/[sequtils, unittest]
import ../ask_matrix_runner

suite "ask gate matrix (bash)":
  test "every bash catalogue case meets its expectation":
    discard ensureStubBinary()
    verifyAskMatrix(askCases().filterIt(it.group == "bash"))
