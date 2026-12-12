## The Ctrl-X digit fallback: `CtrlX>N` must reach the same command
## Ctrl+N binds on a kitty-protocol terminal, because terminals that drop
## Ctrl+digit (Apple Terminal, Alacritty) still deliver Ctrl-X and a digit.
## `retry` is Ctrl-G now, so 9 is deliberately absent: `CtrlX>9` must
## reach nothing.
import std/[tables, unittest]
import threecode/minline
import minline_testutils as mtu

var fired: seq[string]

proc rec(name: string): KeyCallback =
  result = proc(ed: var LineEditor) =
    fired.add name

const Cases = [('1', "allow"), ('2', "allow-dir"), ('4', "deny"),
               ('6', "show-last"), ('8', "expand-shell")]

suite "Ctrl-X digit fallback":
  test "every bound digit dispatches its command":
    for (digit, want) in Cases:
      fired.setLen 0
      var ed = initEditor()
      let d = mtu.newDriver()
      minline.CommandProcs["allow"] = rec("allow")
      minline.CommandProcs["allow-dir"] = rec("allow-dir")
      minline.CommandProcs["deny"] = rec("deny")
      minline.CommandProcs["expand-shell"] = rec("expand-shell")
      minline.CommandProcs["show-last"] = rec("show-last")
      minline.configuredShortcuts = initTable[string, string]()
      d.push @[24]          # Ctrl-X starts the chord
      d.pushString $digit   # the digit completes it
      d.push mtu.Enter
      discard d.run(ed, prompt = "> ")
      check fired == @[want]

  test "CtrlX>9 is retired with the digit alias":
    # `retry` is Ctrl-G now: the chord falls through the dead-end rule
    # and reaches no command, leaving the line untouched.
    fired.setLen 0
    let retryKey: KeyCallback = rec("retry")
    minline.CommandProcs["retry"] = retryKey
    minline.CommandProcsAll["retry"] = retryKey
    defer:
      minline.CommandProcs.del("retry")
      minline.CommandProcsAll.del("retry")
    var ed = initEditor()
    let d = mtu.newDriver()
    minline.configuredShortcuts = initTable[string, string]()
    d.push @[24]          # Ctrl-X starts the chord
    d.pushString "9"    # 9 completes no chord any more
    d.push mtu.Enter
    check d.run(ed, prompt = "> ") == ""
    check fired.len == 0
