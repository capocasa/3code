## CLI subcommand table and unambiguous prefix resolution.
##
## Top-level subcommands (`attach`, `detach`, `orchestrator`, `provider`,
## `sandbox`, `setup`, `unsetup`, `wall`) and sub-subcommands share the
## same rule: exact matches (including explicit aliases) always win;
## otherwise a token that is a strict prefix of exactly one canonical
## candidate resolves to that candidate (`3code a` -> `attach`,
## `3code o` -> `orchestrator`, `3code p` -> `provider`). Ambiguous
## prefixes (such as `s` matching `sandbox` and `setup`) report
## `smAmbiguous` with the matching names.

import std/[algorithm, strutils]

type
  SubcmdMatchKind* = enum
    smNone
    smMatch
    smAmbiguous

  SubcmdMatch* = object
    kind*: SubcmdMatchKind
    canonical*: string
    candidates*: seq[string]

  LeadingSubcmd* = object
    found*: bool
    match*: SubcmdMatch
    token*: string
    rest*: seq[string]
    hadDoubleDash*: bool

const
  TopSubcommands* = [
    "attach",
    "detach",
    "orchestrator",
    "provider",
    "sandbox",
    "setup",
    "unsetup",
    "wall",
  ]
  TopAliases* = [
    ("sb", "sandbox"),
    ("box", "sandbox"),
  ]

func resolveSubcommand*(token: string;
                        candidates: openArray[string];
                        aliases: openArray[(string, string)] = @[]): SubcmdMatch =
  ## Resolve `token` against `candidates` and `aliases`.
  ## Exact match (canonical or alias) always wins; otherwise an unambiguous
  ## prefix of one canonical candidate matches. Tokens containing whitespace
  ## or starting with `-` never match.
  if token.len == 0 or token[0] == '-' or ' ' in token or '\t' in token:
    return SubcmdMatch(kind: smNone)
  for c in candidates:
    if token == c:
      return SubcmdMatch(kind: smMatch, canonical: c)
  for a in aliases:
    if token == a[0]:
      return SubcmdMatch(kind: smMatch, canonical: a[1])
  var hits: seq[string]
  for c in candidates:
    if c.startsWith(token):
      hits.add c
  if hits.len == 1:
    result = SubcmdMatch(kind: smMatch, canonical: hits[0])
  elif hits.len > 1:
    hits.sort()
    result = SubcmdMatch(kind: smAmbiguous, candidates: hits)
  else:
    result = SubcmdMatch(kind: smNone)

func scanLeadingSubcommand*(rawParams: openArray[string];
                            candidates: openArray[string];
                            aliases: openArray[(string, string)] = @[]): LeadingSubcmd =
  ## Scan `rawParams` past leading global flags (`-c`/`--config`,
  ## `-C`/`--config-clear`, `-x`/`--experimental`) to find the first bare
  ## token and resolve it as a subcommand. A `--` before any bare token
  ## terminates subcommand scanning so prompt text starting with a
  ## subcommand word (e.g. `3code -- a quick question`) stays a prompt.
  var i = 0
  while i < rawParams.len:
    let tok = rawParams[i]
    if tok == "--":
      result.hadDoubleDash = true
      return
    elif tok in ["-c", "--config"]:
      inc i, 2
    elif tok.startsWith("--config=") or tok.startsWith("-c="):
      inc i
    elif tok in ["-C", "--config-clear"]:
      if i + 1 < rawParams.len and not rawParams[i + 1].startsWith("-"):
        inc i, 2
      else:
        inc i
    elif tok.startsWith("--config-clear=") or tok.startsWith("-C="):
      inc i
    elif tok in ["-x", "--experimental"]:
      inc i
    elif tok.startsWith("-"):
      # Any other leading flag belongs to the main CLI parser (e.g. `-h`, `-v`,
      # `--rpc`, `--acp`, `-m ...`), not a bare leading subcommand.
      return
    else:
      result.found = true
      result.token = tok
      result.match = resolveSubcommand(tok, candidates, aliases)
      if i + 1 < rawParams.len:
        result.rest = @(rawParams[i + 1 .. ^1])
      return

func formatAmbiguous*(scope, token: string; candidates: openArray[string]): string =
  scope & ": ambiguous subcommand '" & token & "' (matches: " &
    candidates.join(", ") & ")"
