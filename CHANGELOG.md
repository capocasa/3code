Changelog

Unreleased

- **`:setting KEY VALUE` changes any `[settings]` key live and on disk.**
  Bare `:setting` lists every `[settings]` key with its live value,
  `:setting KEY` shows one, and `:setting KEY VALUE` validates the value
  against the same schema the config parser uses (rejecting bad
  booleans, numbers, enums and unknown keys with the parser's wording),
  applies it to the running session, and writes it back to the config
  file. Aliases (`max-timeout`, `mode`, `sandbox_enabled`, ...) resolve to
  their canonical key, values with spaces can be quoted, and keys that
  previously had no config writer (`editing-mode`, `bash`, `bash_path`,
  `limitproviders`, `auto-update`, runtime knobs) now round-trip instead
  of being dropped on the next write. `:setting current P.M` delegates to
  the `:model` switch path.
- **Vision marks cover every hosting of a vision-capable model.**
  The vision flag had been curated per row, so hostings added after the
  vision rollout (entrim/hetzner GLM-5.3-Flash, the DeepSeek V4.1 Flash
  `-1214` rows, kimi-k3, the qwen3.5/3.8 hostings, Gemma 4) were left
  vision-off and 3code refused images with "this model cannot see
  images". `visionIdentity` now folds routing, quantization and
  abliterated lanes onto their base weights, every row of a
  vision-capable model carries the mark (84 rows updated, 509 total),
  and a test asserts hostings of a marked model agree — the only
  vision-off rows left in a marked group are nebius (its proxy rejects
  image parts) and the claude family (no image-part translation on the
  Anthropic wire).
- **`3code snap apply` and `3code snap drop` work from the shell.** Both
  snapshot lifecycle verbs are now `3code` subcommands, without a session:
  `3code snap drop [NAME]` discards a snapshot and `3code snap apply
  [yes] [NAME]` merges it back into its parent and retires it. `NAME`
  defaults to the snapshot the invocation directory sits in
  (`.3code/snaps/<name>`), so both `cd .3code/snaps/alpha && 3code snap
  apply` and `3code snap apply alpha` from the parent tree work; `apply`
  is the approval (a hunk resolution that had a choice is printed as the
  proposed resolutions it applied), and `apply`/`drop` are no longer
  mistaken for snapshot names.
- **Bare `:snap` reports instead of creating.** `:snap` on its own is now
  a query: inside a snapshot it shows the name, title, path, parent, age
  and whether an apply is only waiting for cleanup, and outside one it
  lists the snapshots this tree has. It no longer creates a snapshot
  under the next free auto name — that entry is `:snap!`, and `:snap NAME`
  still names the workspace.
- **A snapshot resolution with only one possibility applies without
  confirmation.** An overlapping text cluster whose two sides spell out
  the same span text is no conflict in the planner: the span merges as a
  plain step, so `:snap apply` (and `3code snap apply`) writes it and
  returns to the parent with no proposed resolutions, no provider call
  and no `:snap apply yes`. The confirmation gate itself now consults
  `resolutionHasChoice`: only a resolution with a hunk whose two sides
  differ is shown as a proposal and held for approval, so a
  single-possibility resolution that does reach the gate commits straight
  away.
- **`3code snap -l` lists the snapshots of this tree.** `-l` / `--list`
  combined with a nameless `snap` (`3code snap -l`, `-s -l`, `-l -s`)
  lists the snapshot store instead of the parent's sessions, newest
  first, in the same row shape as the session listing (mark, name,
  quoted title, `(created <age> ago)`); `*` marks the snapshot the
  process sits in. `3code snap NAME -l` still lists that snapshot's
  sessions and `-l` alone still lists this directory's.
- **Short options stack, the value goes to the last one.** `-rs foo`
  now means `-r -s foo` (previously `-r` took `s` as its value). An
  attached value still works where the trailing letters cannot be a
  stack (`-mzai.glm-5.3`), and a value that spells a stack keeps its
  separator form (`-m=la`, `-s=foo`). The same rule drives the headless
  parser, `--acp` / `--rpc` and the early `-c` / `-C` config scan, which
  now read `-cC v` as `-c -C v`.
- **Snapshot commands live under `:snap`.** `:apply` is now `:snap apply`
  (`:snap apply yes` for the approved resolutions) and `:drop` is
  `:snap drop`; the bare `:snap [NAME]` entry is unchanged, and `apply` /
  `drop` are refused as workspace names. `3code -s NAME` now prints
  `snap 'NAME' created; working in <path>` when it builds a new
  workspace, the notice `:snap NAME` prints, instead of entering quietly.

- **`3code -s NAME` enters that snapshot.** `-s` / `--snap` is the flag
  form of `3code snap NAME`: the process roots in `.3code/snaps/NAME`
  and takes that directory's lock, not the directory it was started in,
  so several 3code processes can share one tree under different
  snapshots. A custom transcript path is `--session PATH`.
- **Dynamic directory tokens in sandbox rules.** A rule target may be a
  `$token` with an optional subpath (`allow $cache/pip`): `$tmp` (the platform
  temp dir, `getTempDir`, so it honours `$TMPDIR` and `%TEMP%`), `$usertmp`
  (your own temp dir: `/var/folders/...` on macOS, `%LOCALAPPDATA%\Temp` on
  Windows, `/tmp/user/<uid>` on Linux when it exists), `$config`, `$data`,
  `$cache`, `$state`, `$bin`, `$repo`, resolved per OS when the policy is
  parsed. The built-in default policy now uses them, so a custom `$TMPDIR` or
  the macOS per-user `/var/folders/...` temp dir is granted without a
  hand-written rule. Unknown tokens and a `$repo` with no git root are refused
  instead of written as dead rules; the completer offers all eight names.
- **Fenced commands stop leaking preload noise.** An inherited
  `LD_PRELOAD` entry the policy denies is dropped before the child runs
  instead of handed down, where `ld.so` printed `cannot be preloaded ...
  ignored` on the command's own stderr on every exec.
- **Ask cards only for local fence denials.** Denial-shaped text scraped from
  a command's output no longer raises a card when the command runs a remote
  session (`ssh`, `vmssh`, `mosh`, ...) or when the line was merely printed
  (a source file, a build log) and the path does not exist on this host: no
  local grant could lift the denial, so the text is ignored.
- **Reasoning in the scrollback (`show_reasoning`).** Model reasoning used
  to appear only as a one-line ticker scrub above the prompt, off the
  record. With `show_reasoning = on` in `[settings]` (off by default)
  reasoning streams into the scrollback as a plain muted `✻` item - no
  markdown, wrapped to the terminal width, a two-space continuation indent
  - committed line by line exactly like a reply, and the ticker row goes
  off (it stays reserved for retry countdowns and live notices). The
  setting only affects tokens going forward: reasoning from earlier turns
  appears after you exit and resume, replayed from the `reasoning` record
  the session log has always kept next to its assistant message. No
  `:command`; `show-reasoning` spelling accepted.

- **Long diffs fold between whole hunks.** A patch diff over the
  head/tail budget cut at a fixed line count, so the fold row landed
  inside a hunk and the rows after it resumed mid-hunk with no `@@`
  header, making the next hunk look like a fresh diff (#78). The fold
  now hides whole middle hunks and the tail starts at a hunk header.

0.9.4  Kimi K3.2 Flash, curated model rows, wizard sorting,
       sandwall 0.5.41

- **Kimi K3.2 Flash known-good on Kimi Code:** `k3.2-flash`, always
  thinking, `off` never offered, vision mark off until probed.
- **Kimi K3.2 Flash on OpenRouter:** `moonshotai/kimi-k3.2-flash` is
  curated there too, same always-thinking `low`/`high`/`max` effort,
  temperature omitted.
- **Sailresearch and OpenRouter rows curated:** retired rows dropped,
  sailresearch kimi rows lose the `off` rung, current OpenRouter line in
  including `deepseek-v4.1-flash-1214`.
- **Wizard model lists sort by family**, reversed within a family.
- **Splice tokens** (`@.` `@!` `@$` `@>`) answer across `:clear` and
  resume, a valueless token splices nothing, tokens may follow
  punctuation.
- **Long diffs fold between whole hunks (#78).**
- **Prompts stop the DeepSeek harness spelunking** and drop retired
  skill references.
- **Leaner session context:** the preamble carries git state only (no
  `cwd:` line, no top-level file listing), and bash drops a redundant
  leading `cd <session dir> &&` from model commands.
- **sandwall pinned to 0.5.41** (landlock self roots for `nim devel`).

0.9.3  read grants, finished-block Ctrl-O, Nix host roots,
       Mistral 5, Gemini Helium, sandwall 0.5.40

- **Read asks grant `read`, not readonly.**
- **Ctrl-O expands the newest finished bash block.**
- **Sandbox grants Nix and custom prefix roots.**
- **Mistral 5 Flash and Nano added.**
- **Gemini Helium known-good, alias folds in.**
- **Dropped vibe aliases, curated GLM and DeepSeek.**
- **sandwall 0.5.40 fixes the Windows fence probe.**

0.9.2  Ctrl-O live follow, Gemini parallel tools, local ask cards,
       idle `:!` draft, sandwall 0.5.36

- **Ctrl-O toggles the live follow.**
- **Parallel tool calls on the Gemini wire.**
- **Ask cards only for local fence denials.**
- **An idle `:!` keeps its draft.**
- **Stale sandwall mask scratch is swept.**

0.9.1  readonly grants, `:resume` replay, quieter asks, DeepSeek rows

- **Read asks grant `readonly`, writes still ask.**
- **Uncorroborated directory probes stay quiet.**
- **macOS probes ask for the named file.**
- **Cascade reload finds the owning directory.**
- **`:resume` replays history into scrollback.**
- **Ctrl-D quits, ESC flushes the queue.**
- **Command rerun hint renders off-white.**
- **DeepSeek treats tools as black boxes.**
- **DeepSeek V4.1 Flash `-1214` rows added.**

0.9.0  ask gate, goal mode, `:btw`, ACP, vision, vi mode, plugins

- **Ask gate is the default sandbox floor.**
- **OS baselines live in the default policy.**
- **Windows isolates across 32 sandwall slots.**
- **Windows keeps HOME and native drive paths.**
- **Linux runs as you, macOS reads denials live.**
- **`:sandbox` toggles persist per directory.**
- **`:goal` loops against filesystem snapshots.**
- **`:btw` asks without polluting context.**
- **Prompts queue while a turn runs.**
- **Named sessions lock, save, and resume.**
- **Private mode skips saving the transcript.**
- **Flail guard stops a wedged goal.**
- **`--acp` and `--rpc` expose headless fronts.**
- **Vision models take image attachments.**
- **Native plugins hook turns and commands.**
- **`.3code/config` cascades up the tree.**
- **`nimdiff` replaces the old line diff.**
- **Vi mode sits beside the Emacs keys.**
- **Windows console reads native key chords.**
- **Elision rows name `:show` and Ctrl-O.**
- **`@` mentions stop before punctuation.**
- **Bedrock, Meta, Relace, and sference added.**
- **GPT-6, Gemini 4, and GLM-5.4 added.**
- **Kimi K3, MiniMax-M4, and Qwen4 added.**
- **`:model provider.model` selects across providers.**
- **`3code update` replaces a renamed binary.**

0.8.4  macOS signing, static OpenSSL, in-app wrap, kitty keys, `:resume`

- **macOS release binaries are ad-hoc signed.**
- **OpenSSL is static, CA bundle embedded.**
- **Release archives extract flat, no wrapper.**
- **`javac` compiles inside the macOS fence.**
- **Overlong lines wrap inside the app.**
- **Kitty keys bind on Mac keyboards.**
- **`:resume` swaps sessions without restarting.**
- **Elided output links the full log.**
- **`:!` streams in the live viewport.**
- **The network fence is HTTP(S) only.**
- **gemini-4-argon joins the known-good set.**
- **Resize mid-stream no longer crashes.**
- **`/help` is a synonym for `:help`.**
- **Unique completion appends a trailing space.**

0.8.3  flail guard, toolchain defaults, OAuth re-login, auto-update,
       patch field synonyms

- **Wedged thinking is cut mid-stream.**
- **Flail guard arms for every model family.**
- **Defaults keep git and toolchains working.**
- **`:provider edit` can re-login OAuth.**
- **GPT-5.3 Codex and 5.6 Pro known-good.**
- **Haiku 5.5 known-good, with an effort knob.**
- **Tesseracted collapses before the message cap.**
- **Unknown Gemini ids ride the Gemini wire.**
- **The tab title shows turn state.**
- **Mistral preamble rewritten, one prompt.**
- **`patch` accepts other harnesses' field names.**
- **Linux and Windows auto-update works again.**
- **The setting is `auto-update`, hyphen only.**

0.8.2  Mistral Large 4, vibe-cli aliases, Mistral prompt

- **Mistral Large 4 is known-good.**
- **Vibe CLI aliases curated under Mistral.**
- **Mistral prompt mined from the Vibe CLI.**

0.8.1  provider refresh, Kolibri, transcript search, text selection,
       macOS universal binary, Windows console keys

- **`:provider update` refreshes the model list.**
- **`:provider pull` adds models you lack.**
- **macOS universal tarball includes Intel.**
- **Tesseracted hosts Kolibri-1, no local GPU.**
- **The provider wizard masks API keys.**
- **Kolibri-1 known-good, Hermes tool calls.**
- **Stealth models left the known-good table.**
- **Markdown links render as OSC 8.**
- **The spinner no longer blinks a caret.**
- **`-f` searches transcripts across sessions.**
- **Windows reads console keys as records.**
- **Shift-arrows select text in the prompt.**
- **Oversized requests collapse and retry.**
- **Flail guard ignores a changing subject.**
- **`3code provider` manages providers headless.**
- **Sonnet 5.5 and GPT-6 Sol known-good.**
- **`browserfetch` renders JS pages in Chrome.**
- **Submit no longer eats the line above.**
- **Wrapped commands no longer leave stale rows.**

0.8.0  private mode, per-model params, cache-hot resume,
       Anthropic, commandcode, platte, PortableGit

- **Anthropic speaks the native Messages wire.**
- **Xiaomi provider, MiMo 2.6 Pro and Flash.**
- **Editor buffer hard-capped at 512KB.**
- **Wrapped-prompt crash in release builds fixed.**
- **Think-back is configurable per provider.**
- **A dead OAuth token hints at re-login.**
- **Autosends show their exact text.**
- **Grok 4.7 known-good on the main hosts.**
- **MiMo 2.6 known-good on DeepInfra and nano-gpt.**
- **Retry notice boxed, absorbed on reconnect.**
- **`-c` reads an alternate config file.**
- **`max_timeout` raises the bash ceiling.**
- **Model names canonicalize after the slash.**
- **Prompt caret uses the palette white.**
- **Token bar survives a usage-less turn end.**
- **Catalog sweep drops the dead combos.**
- **Session files are mode 0600 again.**
- **The Windows installer bundles PortableGit.**
- **Bash detection covers Git, MSYS2, and legacy.**
- **Missing bash drops the tool and warns.**
- **`sandbox = off` silences the host warning.**
- **Startup warns when the net fence is gone.**
- **New commandcode provider, one key.**
- **SSE parser accepts a spaceless `data:`.**
- **New platte provider, GLM 5.3 in the EU.**
- **union-alpha stealth preview on OpenRouter.**
- **GLM-5.3 on Mistral, thinking-only ladder.**
- **Sessions store the skills catalog, not the prompt.**
- **OpenCode Zen takes top-level reasoning effort.**
- **Startup errors when bash cannot be confined.**
- **JSON errors pick the longest string leaf.**
- **A dead host says "not responding", not TLS.**
- **Windows sandboxed bash no longer wedges.**
- **Caret parks at the right margin.**
- **Empty patch edits are rejected.**
- **Caret steps over typed trailing spaces.**
- **Drawn caret, physical cursor stays hidden.**
- **Termux no longer writes a freed frame.**
- **Retry waits show an hourglass.**
- **Long-session SSL and thread leaks fixed.**
- **GLM-5.2 on Mistral folds chunked thinking.**
- **Windows sandbox survives another account's setup.**
- **Bash falls back to Git for Windows.**
- **Esc clears the draft, not the turn.**
- **Hy4 and Mistral join the known-good registry.**
- **DeepSeek V4.1 Flash known-good on five hosts.**
- **Typing no longer resets the turn clock.**
- **Private mode is `-p`, with a magenta bar.**
- **Per-model params override temperature and tokens.**
- **Retry notices stay on one row.**
- **Resume re-sends a byte-identical history.**
- **GPT-6 Astra known-good on openai and chatgpt.**

0.7.0  key rebinding, editor handoff, stuck-loop guard

- **Every key command is rebindable.**
- **Alt-E edits the draft in `$EDITOR`.**
- **`:!` runs a shell command yourself.**
- **Flail guard nudges twice, then aborts.**
- **Frames skip, keystrokes paint as diffs.**
- **Kimi K3 and GLM-5.3 get reasoning knobs.**
- **Requests send a User-Agent header.**
- **Catalog adds Qwen, DashScope, and more.**
- **Resume replays through shared formatters.**
- **Termux release tarball can auto-update.**
- **Checkpoint markers stripped from transcripts.**

0.6.3  catalog sweep

- **GLM-5.3, Qwen 3.8, and DeepSeek V4 widened.**

0.6.2  GLM-5.3-Flash

- **GLM-5.3-Flash on z.ai, GLM-5.3 on the API.**

0.6.1  `--no-sandbox`, paste-aware input, catalog refresh

- **`--no-sandbox` turns the fence off.**
- **Pasted newlines stay one draft.**
- **Experimental wizard lists every model.**
- **Catalog adds stealth previews and free tiers.**
- **Late OSC replies and startup keys fixed.**

0.6.0  filesystem sandbox, subscription logins, network wall

- **Each policy line is deny, readonly, or allow.**
- **Landlock, Seatbelt, and Windows tokens enforce it.**
- **A network wall proxies bash egress.**
- **ChatGPT and SuperGrok log in via the browser.**
- **OpenAI requests use the Responses API.**
- **Retries back off for hours, not seconds.**
- **The provider wizard offers known-good models.**
- **Windows captures bash output in-process.**
- **Blocking `AgentSession` API, example web UI.**
- **Termux arm64 release archive shipped.**
- **Ctrl-C, Esc, and Ctrl-D behave consistently.**

0.5.2  Exa, Brave, and Parallel search

- **Search runs on Exa, Brave, or Parallel.**
- **Exa runs keyless, other engines need a key.**

0.5.1  new providers, GLM-5.2 reasoning, Qwen family

- **OpenCode, Kimi, nano-gpt, and zaicode added.**
- **GLM-5.2 reasoning fixed on Together.**
- **Qwen is a first-class model family.**
- **Shared provider keys and URLs are allowed.**

0.5.0  Windows support, new providers, stability

- **Windows support, with session locking.**
- **Ollama, Eurouter, Lyceum, Regolo, and more.**
- **A quiet stream times out and retries.**
- **Resume uses a per-directory session index.**
- **Resize redraws on a single GUI thread.**
- **Bash timeout needs no GNU coreutils.**
- **Bad UTF-8 and binary diffs fail softly.**
- **`--version` names the branch and commit.**

0.4.0  error icons, pinned bar, no raw JSON

- **Failed tools show an error icon.**
- **The status bar stays pinned at the bottom.**
- **Replies no longer dump raw JSON.**

0.3.5  tool bullets, cyan receipts, bar ticks

- **Tool rows mark shell, read, and write.**
- **Receipts render in bright cyan.**
- **The token bar grows tick marks.**

0.3.4  docs site, interactive flag, streaming ping

- **The initial docs site is published.**
- **`-i` forces the interactive REPL.**
- **A streaming ping checks the provider.**

0.3.3  icon banners, history fixes, display polish

- **Tool banners use icons, not labels.**
- **Prompt history recall is fixed.**
- **Display polish on receipts and the bar.**

0.3.2  native read, binary bash guard, DeepSeek

- **Native `read` tool, no shell required.**
- **Bash refuses to dump a binary file.**
- **DeepSeek joins the known-good set.**

0.3.1  `update_plan`, gpt-oss reasoning

- **The `update_plan` tool is added.**
- **gpt-oss reasoning prompts are tuned.**

0.3.0  `--good`, stream cancel, linux-arm64

- **`--good` prints the known-good catalog.**
- **Ctrl-C cancels a live stream.**
- **Linux arm64 release builds added.**

0.2.7  inline receipts, gpt-oss grounding

- **Tool receipts render inline in scrollback.**
- **gpt-oss prompts stay grounded in the repo.**

0.2.5  token bar, skill autoloader, web research

- **Token bar shows cache hits.**
- **Skills autoload from the catalog.**
- **A web research tool is added.**

0.2.1  per-model tools, multiline input, table fit

- **Tool dispatch varies per model.**
- **The prompt accepts multiline input.**
- **Markdown tables fit the terminal width.**

0.2.0  initial public release

- **First public release of 3code.**
