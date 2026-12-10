## The Ctrl-X digit fallback: `CtrlX>N` must reach the same command
## Ctrl+N binds on a kitty-protocol terminal, because terminals that drop
## Ctrl+digit (Apple Terminal, Alacritty) still deliver Ctrl-X and a digit.
import std/[tables, unittest]
import threecode/minline
import minline_testutils as mtu

var fired: seq[string]

proc rec(name: string): KeyCallback =
  result = proc(ed: var LineEditor) =
    fired.add name

const Cases = [('1', "allow"), ('2', "allow-dir"), ('4', "deny"),
               ('6', "show-last"), ('8', "expand-shell"), ('9', "retry")]

suite "Ctrl-X digit fallback":
  test "every bound digit dispatches its command":
    for (digit, want) in Cases:
      fired.setLen 0
      var ed = initEditor()
      let d = mtu.newDriver()
      minline.CommandProcs["allow"] = rec("allow")
      minline.CommandProcs["allow-dir"] = rec("allow-dir")
      minline.CommandProcs["deny"] = rec("deny")
      minline.CommandProcs["retry"] = rec("retry")
      minline.CommandProcs["expand-shell"] = rec("expand-shell")
      minline.CommandProcs["show-last"] = rec("show-last")
      minline.configuredShortcuts = initTable[string, string]()
      d.push @[24]          # Ctrl-X starts the chord
      d.pushString $digit   # the digit completes it
      d.push mtu.Enter
      discard d.run(ed, prompt = "> ")
      check fired == @[want]
