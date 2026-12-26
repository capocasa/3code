## Shell command analysis for the read cache.
##
## Does NOT run any commands - pure parsing only. Tokenizes shell snippets and
## extracts the mutation target (if any) so the read cache can invalidate
## stale entries when a file is written via shell (sed -i, tee, cp, mv, etc.)
## rather than the `write`/`patch` tools.

import std/[os, strutils]

proc shellTokens*(s: string; cmdExe = false): seq[string] =
  ## Tokenize a shell snippet by whitespace, honoring single + double quotes.
  ## Backslash-escapes the next character outside quotes unless `cmdExe` is
  ## true (Windows `cmd.exe` keeps backslashes literal). Not a real shell
  ## parser — used only for path extraction for the read cache and sandbox.
  var cur = ""
  var quote: char = '\0'
  var i = 0
  while i < s.len:
    let c = s[i]
    if quote != '\0':
      if c == quote: quote = '\0'
      else: cur.add c
      inc i
    elif c in {'\'', '"'}:
      quote = c
      inc i
    elif not cmdExe and c == '\\' and i + 1 < s.len:
      cur.add s[i + 1]
      i += 2
    elif c in {' ', '\t', '\n', '\r'}:
      if cur.len > 0: result.add cur; cur = ""
      inc i
    else:
      cur.add c; inc i
  if cur.len > 0: result.add cur

proc splitStatements*(cmd: string; cmdExe = false): seq[string] =
  ## Split on top-level `;`, `\n`, `&&`, `||`, `|`, and standalone `&`
  ## (not inside quotes; redirection forms like `2>&1` and `&>` stay intact).
  ## Pipeline stages count as separate statements so `tee`/`sed -i`
  ## mid-pipeline still get extracted.
  result.add ""
  var quote: char = '\0'
  var i = 0
  while i < cmd.len:
    let c = cmd[i]
    if quote != '\0':
      result[^1].add c
      if c == quote: quote = '\0'
      inc i
    elif not cmdExe and c == '\\' and i + 1 < cmd.len:
      if cmd[i + 1] == '\n':
        i += 2
      elif cmd[i + 1] == '\r' and i + 2 < cmd.len and cmd[i + 2] == '\n':
        i += 3
      else:
        result[^1].add c
        result[^1].add cmd[i + 1]
        i += 2
    elif c in {'\'', '"'}:
      quote = c
      result[^1].add c
      inc i
    elif c == ';' or c == '\n':
      result.add ""
      inc i
    elif (c == '&' or c == '|') and i + 1 < cmd.len and cmd[i + 1] == c:
      result.add ""
      i += 2
    elif c == '|':
      result.add ""
      inc i
    elif c == '&' and not (i > 0 and cmd[i - 1] in {'>', '<'}) and
        not (i + 1 < cmd.len and cmd[i + 1] == '>'):
      result.add ""
      inc i
    else:
      result[^1].add c
      inc i

proc bashMutationInStmt*(raw: openArray[string]): string =
  ## Best-effort: return the first file path that a single tokenized shell
  ## statement would mutate, or "" if no mutation pattern matches.
  if raw.len == 0: return ""
  var toks: seq[string]
  var i = 0
  while i < raw.len:
    let t = raw[i]
    if t == ">" or t == ">>":
      if i + 1 < raw.len: return raw[i + 1]
      i += 2
    elif t.startsWith(">") and t.len > 1 and t[1] != '&':
      return if t.startsWith(">>"): t[2..^1] else: t[1..^1]
    elif t == "<" or t == "2>" or t == "&>" or t == "2>>":
      i += 2
    elif t.startsWith("<") or t.startsWith("2>") or t.startsWith("&>"):
      inc i
    else:
      toks.add t
      inc i
  if toks.len == 0: return ""
  case toks[0]
  of "sed", "perl":
    var inPlace = false
    for t in toks[1..^1]:
      if t == "-i" or t.startsWith("-i.") or t.startsWith("-i'") or
         t.startsWith("-i\""):
        inPlace = true
        break
    if inPlace:
      for j in countdown(toks.len - 1, 1):
        if not toks[j].startsWith("-"): return toks[j]
  of "ed", "ex":
    # Line editors that read a script and write the file. `ed -s file`
    # / `ex -s -c '…' file` etc. — last positional is the file. Also the
    # zero-positional case (`ed file`); short flags like `-s`, `-c CMD`,
    # `-G`, `-V`, `-p PROMPT` get filtered by the leading-dash check.
    for j in countdown(toks.len - 1, 1):
      let t = toks[j]
      if not t.startsWith("-") and not (j >= 2 and toks[j - 1] in ["-c", "-p"]):
        return t
  of "tee":
    for t in toks[1..^1]:
      if not t.startsWith("-"): return t
  of "cp", "mv":
    var last = ""
    for t in toks[1..^1]:
      if not t.startsWith("-"): last = t
    if last.len > 0: return last
  of "rm", "touch", "mkdir":
    for t in toks[1..^1]:
      if not t.startsWith("-"): return t
  else: discard
  ""

proc literalWriteTarget*(cmd: string): string =
  ## Preflight needs a definite target, not the cache's best guess.
  ## Leave quoting, expansion, pipelines and multi-statement input to bash.
  const literal = IdentChars + {'-', '.', '/'}
  if not cmd.allCharsInSet(literal + {' ', '\t', '>'}): return
  let redirect = cmd.find('>')
  if redirect >= 0:
    let dest = redirect + (if cmd.continuesWith(">>", redirect): 2 else: 1)
    let path = cmd[dest .. ^1].strip
    if path.len == 0 or path[0] == '/' or not path.allCharsInSet(literal): return
    return bashMutationInStmt([">", path])
  let words = cmd.splitWhitespace()
  if words.len == 0: return
  # Only simple, option-free forms with a single destination.
  case words[0]
  of "touch", "mkdir", "tee":
    if words.len != 2: return
  of "cp", "mv":
    if words.len != 3: return
  else: return
  for word in words:
    if word[0] == '-': return
  if words[^1][0] != '/': return bashMutationInStmt(words)

proc bashMutationPath*(cmd: string): string =
  ## Best-effort: return the first file path that this bash command would
  ## mutate, or "" if no mutation pattern matches. Surfaces `sed -i` and
  ## similar so the read cache knows the file changed even when the model
  ## never emits a dedicated write action.
  ##
  ## Recognised patterns (per top-level statement):
  ## - explicit redirect: `> path`, `>> path`, `>path`, `>>path`
  ## - `sed -i`, `perl -i` (file is the last positional)
  ## - `tee [-a] path`
  ## - `cp/mv path... DEST` (destination is the last positional)
  ## - `rm path`, `touch path`
  for stmt in splitStatements(cmd):
    let mut = bashMutationInStmt(shellTokens(stmt.strip))
    if mut.len > 0: return mut
  ""

proc bashReadPath*(cmd: string): tuple[path: string, fullFile: bool] =
  ## Best-effort: return the file path of a pure single-statement read command,
  ## with `fullFile = true` for `cat path` (the only form eligible for
  ## cache-dedupe of unchanged-since-last-read). Returns ("", false) on
  ## anything compound, piped, redirected, or unrecognised. Used to:
  ##   - port the read-cache stale-write guard onto cat/sed-n (so `patch`
  ##     after an external edit still errors)
  ##   - dedupe a re-read of an unchanged file
  let stmts = splitStatements(cmd)
  if stmts.len != 1: return ("", false)
  let raw = shellTokens(stmts[0].strip)
  if raw.len == 0: return ("", false)
  var toks: seq[string]
  for t in raw:
    if t == ">" or t == ">>" or t == "<" or t == "2>" or t == "&>" or t == "2>>":
      return ("", false)
    if t.startsWith(">") or t.startsWith("<") or
       t.startsWith("2>") or t.startsWith("&>"):
      return ("", false)
    toks.add t
  if toks.len < 2: return ("", false)
  case toks[0]
  of "cat":
    var paths: seq[string]
    for t in toks[1..^1]:
      if t.startsWith("-"): continue
      paths.add t
    if paths.len == 1: return (paths[0], true)
  of "sed":
    var hasN = false
    var paths: seq[string]
    var i = 1
    while i < toks.len:
      let t = toks[i]
      if t == "-n": hasN = true; inc i; continue
      if t == "-e" or t == "--expression" or t == "-f":
        i += 2; continue
      if t.startsWith("-"): inc i; continue
      paths.add t
      inc i
    # `sed -n 'A,Bp' path` → paths = ['A,Bp', path]; the script counts as a
    # positional but isn't a file. Require exactly two positionals (script +
    # one file) so we don't false-positive on `sed -n '1p' a b`.
    if hasN and paths.len == 2: return (paths[1], false)
  of "head", "tail":
    var paths: seq[string]
    var i = 1
    while i < toks.len:
      let t = toks[i]
      if t == "-n" or t == "-c":
        i += 2; continue
      if t.startsWith("-"): inc i; continue
      paths.add t
      inc i
    if paths.len == 1: return (paths[0], false)
  else: discard
  ("", false)

proc stripSelfCd*(cmd, cwd: string; toplevel = ""): string =
  ## Drop a leading `cd <dir> &&` / `cd <dir>;` whose target resolves to the
  ## session directory itself. The shell already starts there, so the prefix
  ## is pure waste: it spends output tokens, pads the banner, and hands the
  ## read-cache path extraction a directory that never changed. A target that
  ## resolves anywhere else is left alone — that `cd` is real work.
  ##
  ## `toplevel` is the work tree root, for resolving a
  ## `$(git rev-parse --show-toplevel)` target; "" leaves those untouched.
  const IdentArgs = [".", "./", "$PWD", "${PWD}", "$(pwd)", "`pwd`",
                     "$(pwd -P)", "$(/bin/pwd)"]
  var cwds = @[cwd]
  let home = getHomeDir().replace('\\', '/')
  let norm = cwd.replace('\\', '/')
  if home.len > 0 and norm.startsWith(home):
    var rel = norm[home.len .. ^1]
    while rel.startsWith("/"): rel = rel[1 .. ^1]
    cwds.add(if rel.len == 0: "~" else: "~/" & rel)
  result = cmd
  for _ in 0 ..< 4:
    let s = result.strip(leading = true, trailing = false)
    if not s.startsWith("cd "): break
    var i = 2
    while i < s.len and s[i] in {' ', '\t'}: inc i
    var target = ""
    var quote = '\0'
    var depth = 0
    while i < s.len:
      let c = s[i]
      if quote != '\0':
        if c == quote: quote = '\0'
        else: target.add c
        inc i
      elif c in {'\'', '"'}:
        quote = c
        inc i
      elif depth > 0 and c == ')':
        dec depth
        target.add c
        inc i
      elif s.continuesWith("$(", i):
        inc depth
        target.add "$("
        i += 2
      elif depth == 0 and (c in {' ', '\t', ';', '\n'} or
                         s.continuesWith("&&", i)):
        break
      else:
        target.add c
        inc i
    while i < s.len and s[i] in {' ', '\t'}: inc i
    var sepLen = 0
    if s.continuesWith("&&", i): sepLen = 2
    elif i < s.len and s[i] in {';', '\n'}: sepLen = 1
    if sepLen == 0: break
    let rest = s[i + sepLen .. ^1].strip(leading = true, trailing = false)
    if rest.len == 0: break
    let t = target.strip
    let gitTargets = ["$(git rev-parse --show-toplevel)",
                      "$(git rev-parse --show-toplevel 2>/dev/null || pwd)",
                      "$(git rev-parse --show-toplevel || pwd)",
                      "$(git rev-parse --show-toplevel 2>/dev/null || echo .)"]
    let isSelf = t in IdentArgs or t in cwds or
      (toplevel.len > 0 and toplevel == cwd and t in gitTargets)
    if not isSelf: break
    result = rest

proc semanticExitNote*(cmd: string, code: int, body: string): string =
  ## Non-error interpretation of exit codes that weak models read as
  ## failures and panic-retry. grep/find/diff/test exit 1 on "no match" /
  ## "condition false" / "files differ" by POSIX design; `test`/`[` exit 1
  ## means the tested condition is false. Returning a one-line verdict
  ## (zcode-style) keeps the model from re-running the same command or
  ## switching strategies over a successful lookup. Empty for codes we
  ## can't interpret: the raw failure path is untouched.
  if code != 1: return ""
  let first = cmd.strip.splitLines[0].strip
  # Shell pipelines report the LAST command's status, so qualify on the
  # final segment after the last pipe/&&/; (that is whose exit 1 this is).
  var seg = first
  for sep in ["|", "&&", ";"]:
    let i = seg.rfind(sep)
    if i >= 0: seg = seg[i + sep.len ..^ 1].strip
  let words = seg.split(Whitespace)
  if words.len == 0: return ""
  # Strip a leading sudo/env/nohup prefix to find the real program.
  var wi = 0
  while wi < words.len and words[wi] in ["sudo", "env", "nohup"]: inc wi
  if wi >= words.len: return ""
  let pw = words[wi].split("/")[^1]
  case pw
  of "grep", "egrep", "fgrep", "rg":
    if body.strip.len == 0:
      "[exit 1: no matches — this is a normal grep/rg result, not an error]"
    else:
      "[exit 1: matches found but a pattern/test in the command failed]"
  of "find":
    "[exit 1: some traversed directories were inaccessible; results above are what was reachable]"
  of "diff":
    "[exit 1: files differ — that is diff's success signal, not an error]"
  of "test", "[", "[[":
    "[exit 1: condition is false]"
  else:
    ""
