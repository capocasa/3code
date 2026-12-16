discard """
  action: run
"""
import std/unittest
import threecode/subcmd

suite "subcmd prefix resolution":
  test "exact canonical and alias matches always win":
    let m1 = resolveSubcommand("attach", TopSubcommands, TopAliases)
    check m1.kind == smMatch and m1.canonical == "attach"
    let m2 = resolveSubcommand("sb", TopSubcommands, TopAliases)
    check m2.kind == smMatch and m2.canonical == "sandbox"
    let m3 = resolveSubcommand("box", TopSubcommands, TopAliases)
    check m3.kind == smMatch and m3.canonical == "sandbox"

  test "unambiguous prefixes resolve":
    for (tok, expected) in [
      ("a", "attach"), ("at", "attach"), ("att", "attach"),
      ("d", "detach"), ("de", "detach"),
      ("o", "orchestrator"), ("or", "orchestrator"), ("orch", "orchestrator"),
      ("p", "provider"), ("pr", "provider"), ("prov", "provider"),
      ("sa", "sandbox"), ("se", "setup"),
      ("u", "unsetup"), ("w", "wall")
    ]:
      let m = resolveSubcommand(tok, TopSubcommands, TopAliases)
      check m.kind == smMatch
      check m.canonical == expected

  test "ambiguous prefix reports candidates":
    let m = resolveSubcommand("s", TopSubcommands, TopAliases)
    check m.kind == smAmbiguous
    check m.candidates == @["sandbox", "setup"]

  test "non-matching, flagged, and multi-word tokens return smNone":
    check resolveSubcommand("add", TopSubcommands, TopAliases).kind == smNone
    check resolveSubcommand("a quick question", TopSubcommands, TopAliases).kind == smNone
    check resolveSubcommand("-a", TopSubcommands, TopAliases).kind == smNone
    check resolveSubcommand("", TopSubcommands, TopAliases).kind == smNone

  test "leading subcommand scanner skips -c/-C/-x and respects --":
    let s1 = scanLeadingSubcommand(@["-c", "my.conf", "-x", "p", "ls"],
                                   TopSubcommands, TopAliases)
    check s1.found and s1.match.kind == smMatch
    check s1.match.canonical == "provider"
    check s1.rest == @["ls"]

    let s2 = scanLeadingSubcommand(@["--", "a", "quick", "question"],
                                   TopSubcommands, TopAliases)
    check s2.hadDoubleDash
    check not s2.found

    let s3 = scanLeadingSubcommand(@["add", "a", "provider", "for", "x"],
                                   TopSubcommands, TopAliases)
    check s3.found and s3.match.kind == smNone
