.. title:: 3code - reference

## Introduction

This is the reference half of the documentation: every config file option,
every command-line switch, every interactive command, in one place. The
[manual](index.html) explains how to get things done; this page tells you
exactly what a key does and where it lives.

## Command line switches

```
usage: 3code [options] [prompt...]
       3code good                                   # list known-good provider/variant combos
       3code provider add <name|preset|url|api-key> [--key KEY] [--models "a b c"]
                                  # local presets (no key/flag): ollama, lmstudio,
                                  # vllm, llamacpp; local urls need no flag
       3code sandbox [--policy FILE] restrict DIR -- CMD   # run CMD sandboxed (alias: sb)
       3code setup [--status]                       # elevated Windows sandbox setup / status
       3code snap [name]                            # work in an isolated copy of this tree
       3code snap -l                                # list this tree's snapshots
       3code snap apply [yes] [NAME]                # merge that snapshot back, retire it
       3code snap drop [NAME]                       # discard that snapshot
       3code --headless [options] [prompt...]       # zero-output oneshot run
       3code --gui [options]                        # host an in-process frontend plugin
```

| switch | effect |
| --- | --- |
| `-m`, `--model PROVIDER[.MODEL]` | pick a model from the config, overriding `[settings] current` |
| `-c`, `--config FILE` | add FILE to the config layer stack for this run, replacing the user config; repeatable, later files win per key (see [Config file](#config-file)) |
| `-C`, `--config-clear [FILE]` | clear the config stack — user config and project `.3code/config` are not read — then read FILE if given; later `-c` layers stack on top of it |
| `-r`, `--resume[=TARGET]` | resume the latest session from this directory, or a specific one by ID, unique ID prefix, `:rename` name, or 0-based `--list` index (`-r1` is the previous session; `-r ID`, `-rID`, `-r=ID`, `-r:ID`, `--resume=ID` — every value option takes these forms) |
| `-s`, `--snap NAME` | work in snapshot NAME (`.3code/snaps/NAME`), same as `3code snap NAME`. The directory lock is taken for that snapshot, not the directory you started in, so other snapshots can share it. `3code snap -l` (also `-s -l`, `-l -s`) lists the snapshots this tree has, shaped like the `-l` session list; with a NAME it lists that snapshot's sessions |

`3code snap drop [NAME]` discards a snapshot and `3code snap apply [yes] [NAME]`
merges it back into its parent and retires it, without opening a session.
NAME defaults to the snapshot the current directory is inside (`.3code/snaps/
<name>`); from the parent tree the name is required. `apply` is the approval:
a hunk resolution that had a choice is printed as the proposed resolutions it
applied. Exit code 0 means the snapshot was merged/discarded and retired;
a refusal (busy parent, unsupported or unresolvable conflict) exits nonzero
with the parent untouched and the snapshot intact.
| `--session PATH` | write/use the `.3log` session transcript at PATH |
| `-i`, `--interactive` | drop into the REPL after running an initial prompt; without it, a prompt argument runs once and exits |
| `-l`, `--list` | list recent sessions for this directory (max 20) and exit; with `snap` (`3code snap -l`) the snapshots of this tree instead |
| `-a`, `--all` | with `-l` / `-f`: every directory, not just this one |
| `-f`, `--find TERMS...` | search session transcripts for TERMS and exit (case-insensitive; a quoted arg is a phrase) |
| `--page N` | later screenful of `--list` / `--find` results |
| `-g`, `--good` | list known-good provider/variant combos plus local presets/defaults and exit |
| `-x`, `--experimental` | allow combinations outside the known-good list (local/LAN providers are always allowed) |
| `-p`, `--private` | private mode: only allow-private providers/models run and transcripts save under `sessions-private/` (see [Private mode](index.html#private-mode)) |
| `--no-sandbox` | disable sandbox enforcement for this run (bash runs unconfined) |
| `-D`, `--debug` | colored debug trace to stderr |
| `--no-rpc` | disable the interactive session's embedded loopback RPC listener (same as `[settings] rpc = off`) |
| `--promoted` | internal: started by a promoted attach viewer, skips the startup banner and scrollback replay |
| `--continue` | with `--resume`, run a continuation turn immediately (used across detach handoffs) |
| `--acp` | speak [ACP v1](index.html#agent-client-protocol) on stdio as the agent, for editors and custom clients (must be first arg; takes no prompt) |
| `--rpc[=PORT]` | serve the plain-text [HTTP RPC](index.html#headless-http-rpc) surface on loopback (`127.0.0.1`, ephemeral port if omitted; must be first arg; one session per process) |
| `--headless` | run with zero stdout/stderr output; exit code is the whole report (`0` ok, `1` failed/interrupted, `2` usage, `3` config; must be first arg; see [Headless and native GUI frontends](index.html#headless-and-native-gui-frontends)) |
| `--gui` | run headless and hand ownership to a plugin exporting `tc_frontend` (must be first arg) |
| `-v`, `--version` | print version (non-tag builds carry branch/commit provenance) |
| `-h`, `--help` | the usage message, including the resolved config read/write stack and any plugin-registered CLI commands/options |

Short options stack into one word and the value belongs to the last
option in the stack: `-rs foo` is `-r -s foo`, `-la` is `-l -a`. An
attached value still works where the trailing letters cannot be a stack
(`-mzai.glm-5.3` is `-m zai.glm-5.3`); when the value itself spells a
stack, use the separator form (`-m=la`, `-s=foo`).

Subcommands: `good` (same as `--good`), `provider` (`list`, `add`, `models`,
`rm` — non-interactive provider management; `add` accepts a catalog name,
local preset, URL, or API key, and local/LAN providers need no key or flag,
with live model discovery when `--models` is omitted), `sandbox` / `sb`
(run a command under a [filesystem policy](index.html#what-is-sandboxed);
`--policy FILE`
enforces `FILE` literally with no implicit OS baseline), `setup` (including
`setup --status` for Windows 32-slot status) and `unsetup` (Windows
sandbox/network-wall install and removal, see
[Windows sandbox isolation](index.html#windows-sandbox-isolation)).
`attach` / `a`, `detach` / `d` and `orchestrator` / `o` manage live sessions
and the optional fleet daemon; see [Local RPC, attach, detach, orchestrator](#local-rpc-attach-detach-orchestrator).
Subcommands, `provider` verbs and `orchestrator` verbs accept their shortest
unambiguous prefix (`3code o sta` is ambiguous, `3code o stat` is `status`).

A prompt given as an argument runs one turn and exits (oneshot); `-r`
continues the directory's latest session the same way. Exit codes: 0 for
a completed turn, 2 usage, 3 config, 1 crash. See
[Scripting](index.html#scripting) in the manual for the pattern and its
parsing limitation.

## Interactive commands

Everything typeable at the `❯` prompt. Tab completes commands, provider
names, model names, and paths where supported. Commands resolve by shortest
unambiguous prefix (`:g` → `:goal`, `:v` → `:version`), and a trailing `!`
is the force marker where supported (such as `:goal!`).

Most inspection commands also work while a turn is running. Mutating commands
queue for the next turn boundary, echoed pinned above the footer with an
hourglass (`⧖`) and pullable back into the editor with Backspace at column 0:
the conversation (`:clear`, `:summarize`, `:resume`, `:! CMD`), the session
(`:rename X`, `:private`), the profile (`:model X`, `:provider X`,
`:reasoning X`, `:verifier X`), goal mutations (`:goal <text>`, `:goal new`,
`:goal cancel`, `:goal!`, `:goal edit` — the editor opens immediately on a
snapshot and applies at the turn boundary), `:cmd [N] edit`, the sandbox
policy (except when an ask card waits, where answers and rule commands apply
on the spot), or the turn's own conduct (`:streaming`, `:retry`,
`:setting KEY VALUE`, `:plugin`).

| command | effect |
| --- | --- |
| `:help` / `:?` | command and key list with current bindings |
| `:tokens` | token usage for this session (input, cached, output, total) |
| `:clear` | reset the conversation, keep provider and model; `:clear <text>` runs the text as the first prompt |
| `:goal` | show the active goal |
| `:goal <text>` / `:goal new <text>` | arm [goal mode](index.html#goal-mode) and start the kickoff turn immediately (refuses an already-active goal without `!`) |
| `:goal! <text>` | force-replace an active goal and start the new kickoff turn |
| `:goal edit` | edit the active goal in `$VISUAL`/`$EDITOR` (unchanged = no-op, empty = cancel, edited = re-arm) |
| `:goal cancel` / `:goal!` | cancel and retire the active goal (`⊘`) |
| `:model` | list models for the current provider, `*` marks the current |
| `:model X` | switch to model X within the current provider |
| `:model P.X` / `:model P/X` | switch to model X on provider P in one word |
| `:provider` | list configured providers; the current one shows its model |
| `:provider X` | switch to provider X |
| `:provider add` | add a provider (interactive wizard) |
| `:provider add X` | same, with X as name, preset, local URL, or API key |
| `:provider edit X` | edit provider X (url, key, models; local providers also offer optional family; re-login for OAuth twins) |
| `:provider update X` | replace provider X's model list (key and url unchanged) |
| `:provider new [X]` | list models the provider serves that the config doesn't list yet (all providers when X is omitted) |
| `:provider pull [X [M...]]` | append those models to X's list, or every provider's; specific models optional |
| `:provider rm X` | remove provider X (`remove` alias) |
| `:reasoning` | list reasoning levels for the current model, `*` marks active |
| `:reasoning X` | switch reasoning level |
| `:tier` | list service tiers for the current model, `*` marks active |
| `:tier X` | switch service tier (a scheduling/price lane of the same model) |
| `:streaming` | show streaming mode |
| `:streaming on/off` | toggle SSE streaming; off is the reliable fallback for flaky SSE |
| `:verifier` | show the goal-mode verifier (off = the session model checks) |
| `:verifier list` | list the verification-class models available to you |
| `:verifier X` | run goal checks on X (a listed verifier, or any model of the current provider) |
| `:verifier on/off` | toggle the verifier without losing the selection |
| `:notify` | show notify mode |
| `:notify on/off` | toggle the desktop notification that fires when a turn ends or an ask waits (mid-turn flips at once, config saves at rest) |
| `:tab-title` | show tab-title mode |
| `:tab-title on/off` | toggle the `3code` brand + spinner glyph in the terminal tab (same mid-turn rule as `:notify`) |
| `:setting` | list every `[settings]` key with its live value |
| `:setting KEY` | show KEY's live value |
| `:setting KEY VALUE` | change any `[settings]` key live and persist it to the config file; values validate against the same schema the parser uses, aliases (`max-timeout`, `mode`, ...) resolve, and a quoted value keeps its spaces |
| `:retry` | send the current state as a request, like Enter on an empty prompt (cuts an active retry backoff short) |
| `:retry list` | show patient-retry mode |
| `:retry on/off` | toggle patient retry of 429/5xx/network errors |
| `:private` | show private mode and trusted providers |
| `:private on/off` | toggle private mode for this session (bar recolors, transcript moves to `sessions-private/`) |
| `:private allow X [M]` | trust provider X, optionally one model, with private data |
| `:private deny X [M]` | revoke private-mode trust for provider X (or model M) |
| `:prompt` | show the active system prompt (compiled-in, or the [file override](index.html#system-prompt-override) if one matched) |
| `:show [N]` | print tool call N's full output into scrollback (default: running call, else latest; negative N counts back from latest, e.g. `-1`); while N still runs, follow its output live until `:unshow` |
| `:s [N]` | same as `:show` |
| `:unshow` | stop live-following a running tool call and return to the capped viewport |
| `:cmd [N]` | show the full command of bash tool call N (default: last), the multiline text the banner previews |
| `:cmd [N] edit` | open bash command N (default: last) in `$VISUAL`/`$EDITOR` (`vi`/`notepad` fallback) |
| `:log` | list all tool calls this session |
| `:sessions [all]` | list recent sessions saved in this directory (max 20); `all` / `-a` lists across every directory |
| `:session` | show this session's ID (for `--resume=ID`) |
| `:rename [NAME / off]` | show, set, or clear this session's human-readable name (stored in `.3log`, searchable by `--resume` and `--find`) |
| `:resume [TARGET]` | list this directory's sessions; with TARGET (ID, unique prefix, `:rename` name, or 0-based index like `:resume 1`), swap the running REPL onto that session |
| `:summarize` | collapse old turns into a synthetic recap |
| `:btw Q` | ask the model a side question about the conversation; the `?` question item lands at once, the dim `!` answer + receipt async; never enters model context, replayed from `.3log` on resume, works mid-turn |
| `:snap` | show the snapshot this session is in (name, title, path, parent, age); outside a snapshot, list this tree's snapshots. It never creates one |
| `:snap NAME` / `:snap!` | enter a snapshot workspace (`.3code/snaps/NAME`), creating or reopening it; `:snap!` takes the next free auto name |
| `:snap apply [yes]` | merge the snapshot back into the parent three-way and return the session to the parent; `yes` approves the proposed resolutions. A resolution with only one possible outcome applies without a proposal |
| `:snap drop` | discard the snapshot and return to the parent |
| `:version` | show the running 3code version |
| `:sandbox` / `:sb` | the sandbox state line (`▤ on`/`off`), then the active rules when enforcing (`:sandbox show` is the same dump) |
| `:sandbox on/off` | toggle sandbox enforcement live and save `sandbox` into the current directory's settings store |
| `:sandbox allow T` | add/rewrite a writable/connectable rule |
| `:sandbox readonly P` | add/rewrite a read-only rule |
| `:sandbox read P` | add/rewrite a read rule: reads pass, a write offers the one-key approval card |
| `:sandbox deny T` | add/rewrite a deny rule |
| `:sandbox ask P` | deny P, offering a one-key approval card when a sandboxed command or file tool lands on P; approving a read grants `read` (writes ask again), approving a write grants `allow` |
| `:sandbox clear T` | remove every rule matching target T regardless of verb |
| `:sandbox edit` | open the policy file in `$VISUAL`/`$EDITOR`, reload on quit; typed at a waiting ask, a rule change ends the question (an added allow retries it) |
| `:a` / `:allow` / `:sandbox allow` | answer the waiting ask: allow the asked path |
| `:f` / `:allow-dir` | answer it: allow the asked path's parent directory |
| `:d` / `:deny` / `:sandbox deny` | answer it: decline once, write no rule |
| `:a P` / `:allow P` | write `allow P` — an ordinary rule write, ask waiting or not |
| `:d P` / `:deny P` | write `deny P`: persistent, and not an answer |
| `:f P` | write `allow` for P's parent directory (basename shaved when P names a file) |
| `:plugins` / `:plugin [list]` | list loaded plugin libraries, hooks, call counts, registered tools |
| `:plugin debug [on/off]` | show or toggle plugin call tracing to `[settings] debug_log` (or stderr) |
| `:! CMD` | run a shell command yourself through the sandbox, output streamed live to scrollback only |
| `:detach [headless]` | hand the session off and exit: a connected `local-tty` viewer is promoted in place on POSIX, otherwise a detached `3code --rpc --resume` keeps the session alive; `:detach!` skips the step-boundary wait |
| `:quit` / `:q` / `:exit` | leave |

Bare answers and rule writes are the same commands with and without an
argument: `:a`, `:allow` and `:sandbox allow` are aliases of one
operation, and an argument turns the answer into the rule write it
stands for. `@^` in an argument is the path the ask named (the card's own
path while it waits, else the most recent one), so `:d @^` is a
persistent deny of that path and `:sandbox readonly @^` grants read-only
access, while bare `:d` is a one-time decline (`@d` is the old spelling of
`@^`). A rule command typed at a waiting card is applied on the spot under
those rules: a real change ends the question (and, if it added an allow,
retries the denied operation), while a failed or no-op edit leaves the card
waiting.

A rule target may also be a dynamic directory token with an optional
subpath, e.g. `:sandbox allow $cache/pip`: the token is written to the
policy file the way you typed it and resolved when the policy is parsed.
An unknown token (`$bogus`) or a `$repo` with no git repository above the
working directory is refused with an error, never written as a dead rule;
the tab completer offers the eight names. [The manual](index.html#dynamic-directory-tokens)
documents each token and its per-OS resolution.

### Key bindings

Default keys at the prompt. `:help` prints the ones in effect;
[rebinding keys](index.html#rebinding-keys) covers how to change them, and
[Vi editing mode](index.html#vi-editing-mode) covers `editing = vim|both`.

| key | action |
| --- | --- |
| Enter | submit; on an empty prompt, continue the ongoing session (a turn runs with nothing appended) |
| Shift+Enter or Alt+Enter | insert a newline (works in native Windows console too) |
| Shift+Space | insert a space (kitty keyboard protocol / modifyOtherKeys) |
| Up / Down | move through visual rows, then history |
| Ctrl+Arrow | move by word |
| Cmd+A | select all (kitty keyboard protocol terminals) |
| Ctrl+K / Ctrl+U | delete to end / start of line (into the kill ring) |
| Ctrl+W / Alt+D / Ctrl+Delete | delete previous / next word (into the kill ring) |
| Ctrl+T | transpose characters around the cursor |
| Ctrl+Y | yank the last kill |
| Alt+Y | cycle older kills right after Ctrl+Y |
| Alt+. | insert the last word of the previous history entry |
| `Ctrl+_` or `Ctrl+/` | undo; a typed run retracts in one step |
| Alt+R | revert to the recalled entry as recorded (empty draft at the prompt) |
| Alt+T | transpose the words around the cursor |
| Alt+U / Alt+L / Alt+C | upcase / downcase / capitalize the next word |
| Ctrl+Q | insert the next key literally (a real tab, an escape byte) |
| Ctrl+V or Alt+V | paste the system clipboard through 3code itself: an image or a copied image file attaches as `[Image #N]`, anything else pastes as text (`paste`; on macOS a raw Option+V `√` is the same command) |
| Ctrl+] | jump to the next occurrence of the next typed character |
| Ctrl+@ or Ctrl+Space or Alt+Space | set the mark |
| Ctrl+X x | exchange point and mark (a second press swaps back) |
| Ctrl+H | delete backward, like Backspace (at column 0, joins the last queued prompt back into the editor) |
| Ctrl+I | complete, like Tab |
| Ctrl+R / Ctrl+S | incremental history search: type to narrow, Ctrl+R/Ctrl+S step older/newer, arrows/Home/End keep the match for editing, Enter submits, Esc accepts, Ctrl+G aborts |
| Ctrl+5 / Ctrl+8 or Ctrl-X 5 / 8 | expand/collapse the running shell viewport to a bit less than the terminal height (`expand-shell`; inert when nothing streams) |
| Ctrl+6, Ctrl+O or Ctrl-X 6 | `:show` as a key: at the idle prompt it expands the newest bash view in place, all lines and no second block; mid-turn the latest tool call's full output inline, and a toggle while a call runs - the next press collapses the follow back to the capped viewport (`show-last`; Ctrl+O is the elision row's key and yields to the ask card's `allow-dir` while a card waits) |
| Ctrl+G | cuts a visible retry backoff short (`retry`, inert when no countdown shows); while an ask card waits with no retry countdown, allows the asked path (`:a`) without touching your draft |
| Ctrl+O | while an ask card waits, allows the asked path's parent directory (`:f`); otherwise runs `show-last` (idle: expand the newest bash view in place; mid-run: expand the follow, press again to collapse) |
| Esc | while an ask card waits, declines once (`:d`, turn keeps running); otherwise clears input or cancels when empty (claimed by Normal mode when `editing` is `vim` or `both` and `vi-mode` is `ESC`) |
| Ctrl+1 / Ctrl+2 / Ctrl+4 or Ctrl-X 1 / 2 / 4 | digit aliases for `allow` / `allow-dir` / `deny` (kitty-protocol terminals, native Windows console, and `Ctrl-X` fallback) |
| Alt+P / Alt+N | history search completed at Enter |
| Alt+< / Alt+> | jump to the oldest entry / back to the draft |
| Alt+E or Ctrl+X e | edit the whole draft in `$VISUAL`/`$EDITOR`, returned unsent (`Ctrl+X Ctrl+E` too) |
| Ctrl+Z | suspend 3code cleanly in cooked mode and repaint the prompt on `fg` (POSIX) |
| Ctrl+C | interrupt the running request (draft and queued prompts survive); at the idle prompt clear the current input, or cancel when it is empty |
| Ctrl+D | exit on an empty prompt; with text, delete the character under the cursor (at the end of a nonempty draft, nothing) |

## Config file

### The layer stack

3code reads config as a stack of layers, lowest first; a key set by a
later layer wins. Three kinds of layer:

- the **user config** — `~/.config/3code/config` on Linux,
  `~/Library/Application Support/3code/config` on macOS,
  `%APPDATA%\3code\config` on Windows; `XDG_CONFIG_HOME` overrides the
  base directory on every platform.
- **explicit layers** — every `-c FILE` / `--config FILE`, in command-line
  order. Any `-c` replaces the user config for that run (the original
  single-`-c` meaning: point a run at a different config, isolated from
  yours).
- the **project config** — the nearest `.3code/config` found walking up
  from the working directory to the filesystem root. It always applies
  last, so a repository pin outranks everything; `-C` is the explicit
  opt-out. `.3code/` is already the project slot for skills, prompt
templates, and per-directory settings, so the config joins its own file
there.

| invocation | read stack (later wins) |
| --- | --- |
| `3code` | user config, then project |
| `3code -c a` | a, then project |
| `3code -c a -c b` | a, b, then project |
| `3code -C a -c b` | a, b (no user config, no project) |
| `3code -c a -C b` | b (the `-C` resets everything) |
| `3code -C` | empty stack (first-run state) |

`-C` / `--config-clear [FILE]` clears the stack — the implicit layers
included — and then adds its operand when given. `3code -h` prints the
exact stack a run would read and the file it would write.

Merge rules, per key, later layer winning:

- `[settings]` scalars: per key.
- `current`: the highest layer that sets it. A project-layer `current` also
  owns model selection for the directory — the per-directory sticky
  selection cannot defeat the repo pin.
- `[provider]` blocks: by name. A later same-name block replaces the
  earlier one except that a missing `key` or `url` is inherited from the
  namesake below — an API key stays in your user config while a
  committed project config pins providers and models.
- `[params]`: per (provider, model) scope, per key.
- `[search]`, `[colors]`, `[shortcuts]`: per key.

Two keys are user-config only: `dirconfig` (where per-directory stores live)
and `allow_root` are ignored in a project `.3code/config`. Every other
`[settings]` key — including `sandbox` and `sandbox_wall_warn` — cascades
nearest-wins across directory stores, and user config plus ancestor store
configs are hidden read-only to the model (see
[per-directory settings](index.html#perminusdirectory-settings-and-config-protection)).

Every layer is validated on its own, so an error names the offending file
and line (`path:line: ...`).

### Writes

The write target is the last explicit `-c`/`-C` layer, else the user
config; 3code rewrites it whenever providers or models change. The project
config is never written — it is a hand-maintained baseline. Only the write
target's own provider definitions (plus providers added during the
session) persist: a definition that came from another layer stays in that
layer's file, and a `current` naming such a provider never lands in the
target. A long-lived session layered over a project config does not notice
project-file edits made mid-session; restart to pick them up.

Values are Nim string literals, always wrapped in double quotes. parsecfg
treats `:`, `=`, and `#` as syntax in unquoted values, so an unquoted URL or
API key can silently truncate. `;` and `#` start comments. An unknown
section is a startup error with a `file:line:` pointer, so a typo cannot
quietly disable a setting. An unknown key prints a `file:line:` warning at
startup and is ignored, so a config written by a newer 3code still boots.
Annotated example: `docs/config.example` in the repository.

A minimal config:

```
[settings]
current = "baseten.glm5"

[provider]
name = "baseten"
url = "https://inference.baseten.co/v1"
key = "..."
models = "zai-org/GLM-5"
```

### settings

Keys under `[settings]`:

| key | values | meaning |
| --- | --- | --- |
| `current` | `PROVIDER[.MODEL]` | the default for directories without their own pick; `-m` overrides it. `:provider`/`:model` stick in the directory's `.3code` store instead: they cascade from the nearest store up the parent chain, and this value is the floor |
| `editing` | `readline`/`vim`/`both` (default `readline`) | editor keymap: classic readline, vi command mode, or both layered together (see [Vi editing mode](index.html#vi-editing-mode)); `editing-mode`/`editing_mode` spellings accepted |
| `notify` | `on`/`off` (default on) | desktop notification when a turn ends or a sandbox ask waits; off on Termux |
| `tab-title` | `on`/`off` (default on) | `3code` brand + spinner glyph and project directory in the terminal tab title |
| `streaming` | `on`/`off` (default on) | SSE streaming; `off` uses plain request/response, the reliable fallback for providers with flaky SSE |
| `show_reasoning` | `on`/`off` (default off) | show model reasoning as scrollback items (see [the thinking ticker](index.html#the-thinking-ticker)): `off` scrubs it through the one-line ticker row; `on` takes the ticker off and streams reasoning as a plain muted `✻` item — no markdown, wrapped to the terminal width — live like a reply and replayed from the session log on resume. Affects tokens going forward only: earlier reasoning appears after exiting and resuming. No `:command`; the value is read at startup. `show-reasoning` spelling accepted |
| `sandbox` | `on`/`off` (default on) | filesystem sandbox enforcement; `off` also silences the Windows host-rules warning. `:sandbox on/off` writes this switch into the current directory's own store instead of the user config, and the nearest store in the cascade wins |
| `sandbox_enabled` | `on`/`off` | alias for `sandbox`; in a store, `sandbox` wins when both are set |
| `rpc` | `on`/`off` (default on) | embedded loopback RPC for `3code attach`, orchestrator and mobile clients; `off` disables it for this run (`--no-rpc` overrides) |
| `dirconfig` | `project`/`user` (default `project`) | where per-directory settings stores live: `<dir>/.3code/` inside each project, or `~/.config/3code/dirs/<mangled-dir>/` under your config root. User-config only: a project store never relocates the stores |
| `patient_retry` | `on`/`off` (default on) | long backoff for 429/5xx/network errors (see [patient retry](index.html#patient-retry)); `patient-retry` spelling accepted |
| `network-quiet-timeout` | seconds, or `0` (default unset) | generation-silence allowance for both streaming and non-streaming requests. Unset keeps the built-in streaming default of 300 seconds and the 30-minute (1800s) non-streaming ceiling; a positive integer applies to both paths without the 30-minute cap; `0` disables silence expiry on both (a stalled stream is never retried or aborted on silence, though Ctrl-C still interrupts and post-interrupt cleanup stays on its short budget). Negative, non-integer, empty, and millisecond-overflow values are rejected; `network_quiet_timeout` spelling accepted. Connection establishment keeps its 30-second timeout |
| `sandbox_wall_warn` | `on`/`off` (default on) | the Windows warning shown when host rules exist but `3code setup` has not run |
| `tone` | `auto`/`dark`/`light` (default auto) | color palette selection; `auto` detects the terminal background via OSC 11. The legacy key `mode` and value `bright` still work |
| `bash_path` | full path | Windows only: force a specific bash; auto-detection order is `bash_path`, PortableGit, Git for Windows, MSYS2, legacy msys64 tree; `bash-path` spelling accepted |
| `bash` | `auto` or full path (default auto) | any OS: a full path overrides all detection; `auto` keeps the normal order |
| `system-command-prefixes` | characters (default `:`) | characters that introduce commands; whitespace between them is optional, each non-whitespace character is one prefix, duplicates are ignored, and a later line replaces the set. Default `:` leaves slash-prefixed input (`/usr/bin`, URLs) as ordinary prompts; `": /"` opts in — `/start` then recognizes, dispatches and completes exactly like `:start` (tab completion keeps the typed prefix), at the cost of slash-prefixed input being subject to command interpretation; `system_command_prefixes` spelling accepted |
| `max_timeout` | seconds (default 600) | the one setting for long builds: raises both the bash ceiling (what a model-requested `timeout` is clamped to) and the default cap (what a run gets when the model passes no `timeout`, 120 out of the box). `max_timeout = 1800` and a 30-minute compile survives whether or not the model asks for more time; `max-timeout` spelling accepted |
| `force_timeout` | seconds | every bash run gets exactly this cap, regardless of what the model requested (or omitted); `force-timeout` spelling accepted. When set it wins over both the model's `timeout` and `max_timeout`. Rarely needed now that `max_timeout` also raises the default; it remains the blunt instrument for boxes where nothing may run long, in either direction |
| `banner_lines` | lines (default 1) | how many lines of a multiline bash command the `$` banner shows; the rest collapses into a linked `… +N lines · T<idx>.cmd ↗` tail row. `:cmd N` prints the whole command, `:cmd N edit` opens it in `$VISUAL`/`$EDITOR`; `banner-lines` spelling accepted |
| `auto-update` | `true`/`false` | self-update on launch; default on for prebuilt binaries, off for source builds. Non-tag builds report branch and commit |
| `verifier_model` | `PROVIDER.MODEL` | the model goal mode's satisfaction check runs on (see [verifier models](index.html#verifier-models)); a decision model answers typed questions in one request. Not set = the session model checks (the default); `verifier-model` spelling accepted |
| `verifier` | `on`/`off` | enable/disable the selected verifier without clearing it; absent means on while a model is selected |
| `allow-empty-prompt` | `on`/`off` (default on) | submitting an empty prompt continues the ongoing session: a turn runs on the messages as they stand, appending no user message; `off` restores the old reject-everywhere behavior (the terminal prompt ignores Enter, the library raises `AgentError`, ACP answers invalid params, the HTTP surface answers 400); `allow_empty_prompt` spelling accepted |
| `user_agent` | template (default `$name $version`) | legacy alias for `[agent-identity] user-agent`; both spellings are accepted and write the same template |
| `limitproviders` | comma-separated provider names (default empty) | the provider whitelist: when set, only the named providers may run turns, serve `:provider`/`:model` picks, completion and the verifier pool in this session; a configured `current` outside the list falls back to the first allowed provider. Provider management (`:provider add/edit/rm`, the CLI) always sees the full list, and the key is never written by 3code itself; `limit-providers`/`limit_providers` spellings accepted |
| `browserfetch` | `on`/`off` (default off) | enable optional headless-Chrome `web_fetch` (inert unless compiled with `-d:browserFetch`) |
| `app_attribution` | `on`/`off` (default on) | send the `[agent-identity]` OpenRouter headers (`HTTP-Referer`, `X-OpenRouter-Title`, `X-Title`, `X-OpenRouter-Categories`) on model requests to `openrouter` (or any profile whose url host is `openrouter.ai`) so the app appears in OpenRouter rankings and analytics; `off` drops them; `app-attribution` spelling accepted |

### `[agent-identity]`

Names the agent and the app it sends to providers. Hyphenated keys only;
every value is a template over `$name`, `$title`, `$binary` (the running
executable's filename minus its extension, not a setting), `$version` (the
full build version, e.g. `0.9.0-main-a1b2c3d4`), `$branch` (`-main`),
`$commit` / `$hash` (`-a1b2c3d4`), `$stage` (`-unstaged` when the build's
sources differed from HEAD; each empty when not applicable), `$os`, `$arch`,
and `$$` for a literal `$`; unknown `$names` pass through verbatim.

| key | default | meaning |
| --- | --- | --- |
| `name` | `3code` | the agent's name: `$name`, and the default `title` |
| `title` | `$name` | the app's display name: `$title`, which `openrouter-title` inherits |
| `identifier` | `https://3code.app` | the OpenRouter app's URL, sent as `HTTP-Referer`: the app's unique key in rankings and analytics (the first request with a new URL creates a public app page), so change it only when you mean to attribute to a different app |
| `openrouter-title` | `$title` | `X-OpenRouter-Title` and the legacy `X-Title` |
| `openrouter-categories` | `cli-agent` | `X-OpenRouter-Categories`: up to 2 recognized marketplace categories, separated by commas and/or whitespace |
| `user-agent` | `$name $version` | the `User-Agent` header on every model request |

What the block above sends to an OpenRouter profile (with `app_attribution`
on): `User-Agent: <user-agent>`, `HTTP-Referer: <identifier>`,
`X-OpenRouter-Title` and `X-Title: <openrouter-title>`,
`X-OpenRouter-Categories: <categories, comma-joined>`.

Every `[settings]` key resolves through the cascade: compiled default <
user config < the nearest `.3code/config` up the parent chain (or its twin
under `~/.config/3code/dirs/` with `dirconfig = "user"`), except
`dirconfig` and `allow_root`, which are user-config only (see
[per-directory settings](index.html#perminusdirectory-settings-and-config-protection)).
A session's config writes never copy a store's value into the user config —
an in-session toggle writes your choice, and the store re-applies its own
on the next launch.

### provider

One `[provider]` section per provider; repeat the section header for each.
Sections may share a `url` and `key`; two sections with the same `name` are
a config error.

| key | meaning |
| --- | --- |
| `name` | provider name, used in `current` and `:provider` |
| `url` | OpenAI-compatible base URL; plain `http://` is allowed only for local/LAN hosts (loopback, mDNS, private/link-local/ULA IPs) |
| `key` | API key; optional for a local/LAN `url` (omitted or empty is canonicalized to `local` and sent as `Authorization: Bearer local`), required for remote providers; empty for `auth = "oauth"` subscription logins |
| `models` | space-separated model IDs offered by `:model`; local/LAN ids are stored verbatim |
| `current_model` | the model `:model` last picked here; switching back to the provider returns to it (`current-model` alias accepted; written automatically) |
| `reasoning` / `reasonings` | remembered reasoning level (default or per-model map written by `:reasoning`) |
| `tier` / `tiers` | remembered service tier (default or per-model map written by `:tier`) |
| `auth` | `oauth` for browser-OAuth subscription logins (`supergrok`, `chatgpt`, `claudecode`) |
| `family` | family name for the provider's profiles (one relative filename component such as `local-coding` or `glm`, stored lowercase). Resolution order, with or without `--experimental`: a non-empty `family` wins (for curated and uncurated models alike), then the curated known-good family, then the built-in Google/Gemma, Meta, and Muse-host inferences, else `other`. A built-in name keeps its prompt, tool, and wire behavior; a custom name is the identity for the [prompt-file override](index.html#system-prompt-override) while tools and wire fields use the generic `other` path. A missing prompt file falls back to the generic prompt. Path separators, `.`, `..`, and absolute paths are rejected. Decision (`jev`) verification profiles ignore the override. `--experimental` is still required to run a turn on an uncurated remote provider/model pair; local/LAN providers are ungated |
| `model_prefix` | legacy: prepended to bare `models` names; expanded on load, never written back |

A local/LAN provider is the second, ungated category: no `--experimental`,
no API key, arbitrary model ids stored verbatim, never known-good and
never greyed out. Setup presets: `ollama` (`http://localhost:11434/v1`,
overridden by `OLLAMA_HOST`), `lmstudio` (`:1234/v1`), `vllm`
(`:8000/v1`), and `llamacpp` (`:8080/v1`). Model discovery calls
`GET <url>/models` and falls back for local/LAN hosts to Ollama
`GET <root>/api/tags` (where `<root>` strips a trailing `/v1`); no 1-token
verification runs. Off-table defaults apply (128,000 context heuristic,
8,192 output budget, no temperature), overridden field by field by
`[params]`. At add/edit/update/pull time a best-effort metadata probe
records detected context windows as model-scoped `[params] context-window`
entries; an explicit `context-window` always wins and probe failures are
ignored.

### params

`[params]` sections override request parameters per (provider, model).
`provider` scopes to one provider; `model` is optional: omit it (or leave it
empty) and the entry covers every model of that provider. A model-scoped
entry beats a provider-wide one; among equals the last section in the file
wins. A set key always wins over the curated table and the generic
defaults. Unset keys use the known-good value when the pair is on the
table; off the table, `context-window` falls back to the model heuristic
(128,000 unless a recognized slug such as `claude` gives more),
`max-tokens` falls back to `min(8192, effective context window)`, and
temperature stays omitted.

| key | values | meaning |
| --- | --- | --- |
| `temperature` | float | sampling temperature; overrides the table and is the only way to set it for an off-table pair |
| `max-tokens` | int | per-turn output budget (`max_tokens` accepted); `0` omits the field and wins over the table/default |
| `think-back` | `none`/`turn`/`all` | how much of the assistant's own `reasoning_content` is replayed in request history (`think_back` accepted). `none` strips it everywhere (strict validators), `turn` keeps only the active tool loop, `all` keeps every turn (deepseek demands it; glm/kimi reward it) |
| `context-window` | int, tokens | effective context window: drives compaction thresholds and the context gauge, and clamps the generic 8192 output budget when smaller (`context_window` accepted). Local setup records detected windows as model-scoped entries; an explicit value always wins |
| `allow-private` | bool | trust this provider (or just this model) with [private mode](index.html#private-mode) data (`allow_private` accepted); model-scoped beats provider-wide, `false` revokes |
| `vision` | `on`/`off` | override the curated vision mark for this provider/model (see [Images](index.html#images)) |

### search

The `[search]` section configures the `web_search` tool.

| key | values | meaning |
| --- | --- | --- |
| `engine` | `exa`/`parallel`/`brave` (default exa) | search backend. No automatic failover: the chosen engine is used as-is |
| `exa-key` | string | Exa paid tier (Exa runs keyless otherwise) |
| `brave-key` | string | required for the brave engine |
| `key` | string | legacy bare key, filed under the active engine |

### colors

Under `[colors]`, the white-family colors respond to the light/dark tone;
the colorful colors (cyan, green, red, magenta) are fixed in both tones.

| key | default (dark) | default (light) | meaning |
| --- | --- | --- | --- |
| `bright-white` | `\x1b[97m` | `\x1b[30m` | primary text: command help, `:command` tokens |
| `off-white` | `\x1b[38;5;252m` | `\x1b[38;5;238m` | tool banners, prompt chrome |
| `dim-white` | `\x1b[38;5;244m` | `\x1b[38;5;250m` | subtle FYI text |
| `token-bar` | `\x1b[36m` | same | the live token bar |
| `private-bar` | `\x1b[35m` | same | the bar while [private mode](index.html#private-mode) is on |

Values are quoted ANSI escape sequences; parsecfg interprets backslash
escapes, so `"\x1b[36m"` becomes a real ESC byte. A plain key sets both
tones; a `-light` suffixed key (`bright-white-light`) sets the light tone
only and wins there.

### shortcuts

`[shortcuts]` handles key rebinding for every editor command; see [rebinding
keys](index.html#rebinding-keys) in the manual for the key-name grammar
and the full command list. Values merge onto the defaults; an empty value
unbinds a command. The sandbox ask answers are commands here too, one
per action — `allow` (default `CtrlG Ctrl1 CtrlX>1`), `allow-dir`
(default `CtrlO Ctrl2 CtrlX>2`) and `deny` (default `Esc Ctrl4 CtrlX>4`) —
so each rebinds or unbinds independently; an unbound action's card row
shows only its written `:a` / `:f` / `:d`.

### plugins

The `[plugins]` section controls the native plugin tier (hooks and
tools in dynamically loaded libraries); the keys are covered in detail
in [plugins](plugins.html).

| key | effect |
| --- | --- |
| `disable` | comma-separated plugin names (lib file stems) to skip at load |
| `tools` | `"on"` advertises plugin-registered tools to the model (opt-in) |
| `debug` | `"on"` traces every plugin call with mutation diffs |
| `lib` | extra plugin discovery directory, scanned before the defaults |

### Runtime knobs in the config file

3code keeps every runtime knob in the config file — it reads no
environment variables of its own. The `[settings]` section carries the
user-facing switches, `[plugins]` the plugin tuning:

| key | section | effect |
| --- | --- | --- |
| `allow_root` | `[settings]` | `on` allows running as root (POSIX; refused otherwise) |
| `debug_log` | `[settings]` | append the `-D` debug trace to this path (POSIX) |
| `trace_file` | `[settings]` | write startup timing milestones here (startup-trace builds) |
| `termdbg` | `[settings]` | arm terminal-model probes, logged to this path, for rendering bug reports |
| `force_sync_output` | `[settings]` | `on` re-enables DEC 2026 synchronized repaints (off by default) |
| `ask_timeout_ms` | `[settings]` | ask-gate wait cap in ms (default 60000); any key press restarts the countdown, so only real silence expires the card |
| `sync_ms` | `[plugins]` | sync-hook deadline override in ms (default 2000) |
| `tool_ms` | `[plugins]` | plugin tool-exec default timeout in ms (default 120000) |

A `[test]` section exists for the test harness (stub responses, the frame
channel ids); it changes without notice and belongs in throwaway configs,
not a user config. The full audit of what replaced each removed
environment variable — including the installers' and the test tooling's
former knobs — is recorded in [env-to-config](env-to-config.html).

## Environment variables

3code reads no environment variables of its own. The one foreign-tool
variable it consults is `OLLAMA_HOST`, only as the default URL for the
`ollama` local preset (an explicit URL or another preset is unaffected).
The OS-standard ones it consumes:

| variable | effect |
| --- | --- |
| `OLLAMA_HOST` | optional override for the `ollama` local preset's base URL (`127.0.0.1:11434`, `http://host:port`, or a bare host; normalized to a `/v1` base) |
| `XDG_CONFIG_HOME` | relocates the config root: config file, user skills, global prompts |
| `XDG_DATA_HOME` | relocates the data root: sessions, history, auth tokens, builtin skills |

Both XDG variables work on every platform, including Windows, and expect
absolute paths. They exist so tests and isolated setups can redirect all of
3code's state; the platform defaults apply when they are unset. Everything
else (PATH, HOME, TERM, DISPLAY, proxy variables for sandboxed child
processes) is OS plumbing, not 3code configuration.

## Local RPC, attach, detach, orchestrator

Every interactive session serves a hardened loopback RPC listener on
`127.0.0.1:<ephemeral>` by default. The registry row lives under
`$XDG_DATA_HOME/3code/rpc/<pid>` (`0700` directory, `0600` file) with a
256-bit bearer token. Requests with an `Origin` header, a non-loopback
`Host`, or a missing/wrong bearer token are rejected (`403`/`401`).

```
3code a [-l] [--no-replay] [target]     # attach viewer (a)
3code d [target] [--force] [--headless] # detach a running session (d)
3code o start|stop|status|sessions|new|install|uninstall|pair|join|peers
```

- `3code attach` discovers live local sessions from the RPC registry without
  any orchestrator and lists remote fleet sessions when a local orchestrator
  runs. `3code a <prefix>` attaches directly, `3code a -l` lists, and a bare
  `3code a` opens a numbered picker when several sessions match. The viewer
  replays scrollback at its own terminal width, streams events, sends
  `POST /cancel` on Ctrl-C, and leaves with Ctrl-D, `:q` or `:detach`.
- `:detach` in the direct session yields at the next step boundary (or
  `:detach!` interrupts now), saves a handoff sidecar with pending grants and
  rate-limit deadline, promotes the most recent local viewer in place on
  POSIX when one is attached, and otherwise spawns a detached headless
  `3code --rpc --resume`. `3code detach` does the same from the CLI.
- `3code orchestrator` is an opt-in disposable daemon (`o start` in the
  foreground or `o install` for a `systemd --user` / `launchd` service).
  Stopping or upgrading it never kills running sessions; on restart it
  reconciles `sessions.tsv` and respawns `auto_resume` sessions.
  `o pair` prints a `3code://pair?...` URI plus a compact ASCII QR (`--no-qr`
  suppresses it), and `o join URI` imports the fleet key and peers,
  hot-reloading a running local daemon. Peer changes propagate on change only
  (`/peers/sync`, strict rev merge) and emit `peers_changed` on `GET /events`;
  foreign-fleet sync attempts are rejected.
