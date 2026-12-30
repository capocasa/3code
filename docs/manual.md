.. title:: 3code - the economical coding agent

## Introduction

3code is the coding agent I wanted for my own work: capable, quiet, and not
forever looking for new ways to spend tokens. It works with OpenAI-compatible
providers, including free tiers, flat-rate coding plans, and local servers.

The design rule is simple: get a correct result with the least model work,
token use, and computer time. Open models, especially GLM, are good enough for
most of my programming work. 3code gives them a focused prompt, a small tool
set, persistent sessions, and a terminal interface that stays out of the way.

The standard way to use 3code is also the simplest one: type what you want,
like `fix the flickering caret in the resize path` or `add tests for the
parser edge cases`, and press Enter. Current models read the code, do the
work, and report back, without asking you anything in between. If a task is
overly broad (`improve this project`), you will get questions or a plan
first; narrow it down and it is back to hands-off. The interface exists to
stay out of that loop: scrollback is plain terminal history, the footer is
two rows, and everything else is your terminal's own scrolling, search, and
selection.

This manual is organized how-to style: getting a provider, daily use, the
screen, sessions, the sandbox, embedding. The dry inventory of every config
key, command-line switch, and `:` command lives in the
[reference](reference.html); the internal API, for embedding and
contributing, in the [developer docs](dev.html).

## Quickstart

First, give 3code somewhere to run inference: an API provider or a local
OpenAI-compatible server. Local models can work (Ollama and friends speak
the same API), though small ones still have a rough time with difficult
coding tasks. A local server needs no API key and no `--experimental`:
`:provider add ollama` (or `lmstudio`, `vllm`, `llamacpp`) discovers its
models live — see [Local models](#local-models).

### Get a provider

There are plenty of compatible providers. A free tier is a good place to
start. Pay for one after you know which model actually works for your projects.

#### Free providers

[NVIDIA Build](https://build.nvidia.com) and
[Novita](https://novita.ai) often have useful free models. The lists and rate
limits move around, as free things tend to do, so check before signing up.

#### Flat-rate coding plans

The [z.ai coding plan](https://z.ai/subscribe) is my main setup. GLM is capable,
inexpensive, and happy to keep working through a long task.

3code can also log in with ChatGPT Plus/Pro and SuperGrok or X Premium+
subscriptions. These are separate from OpenAI and xAI API billing, despite the
similar names.

#### EU providers

For EU hosting, I recommend [entrim.ai](https://entrim.ai/). It runs models in
its own EU data center. To connect it to 3code, run `:provider add entrim`.

#### Low-cost providers

DeepInfra, OpenCode, nano-gpt, Novita, and similar aggregators serve quantized
open models cheaply. Quality and availability vary, so a little comparison
shopping pays off.

#### Other models

DeepSeek, MiniMax, Kimi, Tencent Hy, Qwen, Grok, and LongCat are all supported
somewhere. The registry changes too often for a copied list to age gracefully,
so ask 3code for the current one:

```
3code --good
```

OpenRouter and Eurouter are handy when you want to try many models through one
account. Once you settle on one, a direct provider account removes a service
from the request path and is often cheaper. The [provider
catalog](#provider-catalog) below lists who hosts what, where, and which ones
serve quantized weights.

### Install

```
# macOS / Linux: download the installer, read it, run it
curl -fsSLO https://3code.capocasa.dev/install
less install                 # see for yourself what it does
sh install

# Windows (PowerShell)
irm https://3code.capocasa.dev/install.ps1 -OutFile install.ps1
notepad install.ps1           # see for yourself what it does
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

The install script is the recommended way to install 3code; it verifies
the release archive against the `SHASUMS256.txt` published with each
release before installing. npm is there
for those who prefer it:

```
npm install -g 3code
```

Both install the same release binaries.

### Manual install on Windows

The PowerShell one-liner also downloads a private PortableGit tree (bash
+ unix tools) into `%LOCALAPPDATA%\3code\git`, so 3code always has a shell
of its own. If you would rather not, install
[Git for Windows](https://git-scm.com/download/win) and run 3code from a plain
release folder:

1. Download `3code-windows-amd64.zip` from the
   [latest release](https://github.com/capocasa/3code/releases/latest) and
   unpack it, for example to `C:\tools\3code`. The zip carries `3code.exe`
   and docs; OpenSSL and the CA bundle are compiled into the exe, so the
   folder is self-contained.
2. Put the folder on your `PATH`, or call `3code.exe` by full path.
3. Run it. 3code resolves bash in this order: a `bash_path` setting, then
   the installer's own PortableGit tree (`%LOCALAPPDATA%\3code\git`), then
   the Git for Windows install, then a standalone MSYS2 (`C:\msys64`), then
   the legacy `%LOCALAPPDATA%\3code\msys64` tree. With Git for Windows
   present, no MSYS2 download is needed. A `bash` setting overrides
   the automatic order with a full path to the shell (any OS); `auto`
   (the default) keeps the order above. Both keys are documented in
   [settings in the reference](reference.html#settings).

The bash tool has its own timeout and diff computation built in, so it
needs no GNU coreutils on the host; a bare PortableGit or MSYS2 bash is
enough. If no bash can be found at all, 3code warns and drops the bash
tool (file tools keep working) instead of failing to start.

The one-time `3code setup` (sandbox user + network fence) is still required
on Windows. It needs admin rights: run it from a console/RDP session and it
asks for them via the Windows UAC prompt (from ssh it prints what to do
instead; there the run must come from an admin account or elevated shell).

### Termux on Android arm64

Inside Termux, the same installer installs the Android arm64 build:

```
pkg install curl
curl -fsSLO https://3code.capocasa.dev/install
less install && sh install
```

It detects Termux via `$PREFIX` and installs to `$PREFIX/bin`, which is
already on PATH. If you prefer to build where it will run, Termux only needs:

```
pkg install nim git openssl
nimble install https://github.com/capocasa/3code
```

The binary uses Termux OpenSSL for TLS. Android has no OS sandbox or desktop
notifications, but the in-process path checks still apply. Notifications do
nothing. To update, install again or unpack a new archive.

### Add a provider

Run `3code` in your project directory. With no provider configured, it goes
straight to the setup wizard. You can return to the wizard later with:

```
:provider add
```

The first field accepts:

- a catalog name, such as `nvidia`, `zai`, `xai`, or `openai`
- a local server preset (`ollama`, `lmstudio`, `vllm`, `llamacpp`) or any
  local/LAN server URL — no API key and no `--experimental` needed
- a remote provider URL when `--experimental` is enabled
- an API key with a recognized prefix
- `supergrok` for SuperGrok or X Premium+ login
- `chatgpt` for ChatGPT Plus/Pro login
- `claudecode` for Claude Pro/Max login

For a catalog provider the wizard lists its known-good models (a curated
registry of combinations 3code has tested) and saves your selection as-is.
With `--experimental` the wizard queries the provider's models endpoint and
verifies each selection with a 1-token call; press Esc to stop verification.

A local server is the second, ungated category: the wizard never asks for
an API key, discovers models live from the running server (OpenAI `/models`,
falling back to Ollama `/api/tags`), accepts any model id verbatim, and
skips the verification ping because cold loads can take tens of seconds. It
asks an optional family after the models (`other` on Enter). The supported
list prints the curated providers, with local presets on a separate
`local:` line. See [Local models](#local-models).

The same steps work without the wizard, from the command line:

```
3code provider add zai --key $ZAI_KEY
3code provider add zai --key $ZAI_KEY --models "glm-5.3 glm-5.3-flash"
3code provider add ollama
3code provider models zai glm-5.3
3code provider list
3code provider rm zai
```

`add` takes the same first field as the wizard (catalog name, local preset
name, URL, API key, or a subscription login name) plus `--key` and
`--models`. Local presets and local/LAN URLs need neither `--key` nor
`--experimental`; without `--models` their model list is discovered live
from the server and stored verbatim. For a remote provider without
`--models` it stores the full known-good list. `models` replaces the list.
No verification ping runs; a bad key surfaces on the first turn.

### Run your first prompt

```
❯ Build a Hello World program in Nim
```

That is enough to get started.

The same prompt given as a command-line argument runs once and exits, for
scripts and one-offs; `-i`/`--interactive` runs it and then drops you into
the REPL. Chaining one-shot runs into a scripted session is covered in
[Scripting](#scripting). All switches are in the
[reference](reference.html#command-line-switches).

## Providers and authentication

`:provider` lists configured providers and marks the current one, along with
the model a switch would land on. `:model` does the same for its models. Both
commands have tab completion, so there is no need to memorize catalog names.
Model choices are sticky per provider: switching back with `:provider` returns
to the model you last used there, not the first one in its list. The current
provider and model are also sticky per directory: each project starts where
it last left off, while directories never touched by `:provider` / `:model`
keep the global config default. All of this lives in the config file; see
[config file in the reference](reference.html#config-file) for every key.

Config is read as a layer stack: the user config first, then every
`-c FILE` in order (repeating works; a later file wins per key), then the
nearest `.3code/config` walking up from the working directory. A
repository can therefore pin providers, models, and settings for everyone
who opens it — with the API key left out, inherited from your user config
— and `-C` (with or without a file) opts out for one run. The full truth
table and merge rules live in the reference's
[config file](reference.html#config-file) section.

Which provider a fresh start runs on follows a fixed ladder: the `-m` flag,
then the directory's sticky pick (its own `.3code/config` or the nearest
parent's), then the config's `current`. When none of those name a provider —
a new install, or a config whose `current` was removed — the default is the
**most used** provider: every start counts in a small ledger
(`~/.local/share/3code/provider-usage`), and its highest-count entry that
still resolves wins, ahead of the first `[provider]` section. Providers you
removed from the config fall out of the running automatically.

```
:provider nvidia
:model glm-5.3-flash
```

A model name can carry its provider: `:model nvidia.glm-5.3-flash` (or
`nvidia/z-ai/glm-5.3-flash`) switches both in one step, and every id printed by
`3code --good` works verbatim as a `:model` argument. Tab completion
follows suit: type the provider and the dot, get that provider's models.

When a provider ships new models, `:provider update <name>` re-runs just
the models step of the wizard: the offered list refreshes (curated in
regular mode, live discovery for a local/LAN server, the provider's
`/models` endpoint under `--experimental`) and Enter keeps the current
selection. Name, URL, and key pass through untouched; `:provider edit <name>`
is the full wizard when those need changing too.

To see what you are missing without entering the wizard,
`:provider new` lists every configured provider's not-yet-configured
models (`:provider new <name>` for one provider), and
`:provider pull` brings them in, optionally scoped the same way or
down to named models: `:provider pull nvidia glm-5.4`. New models
append to the stored list; nothing is removed, and under
`--experimental` each addition is verified with a one-token call
first (local/LAN additions are accepted verbatim without a ping).

### API keys

Most providers use an API key, and the wizard recognizes the common prefixes.
For an unknown remote provider or a custom remote URL, start 3code with
`--experimental`. The flag is deliberate: compatibility is likely, not
promised. Local/LAN servers are the exception: they need no API key and no
flag, and an omitted or empty key is canonicalized to `local` (see
[Local models](#local-models)).

Keys die: they expire, get revoked, get rotated on you. Nothing breaks
at startup, the provider's own 401 just shows up on the next turn. To
re-enter a key, run `:provider edit <name>`; every field offers
enter-to-keep, so the re-entry is one paste and a few Enters. The same
wizard renews a subscription login (ChatGPT, SuperGrok, Claude Code)
with its optional browser re-login. `:provider` lists your providers
and the verbs; tab completes both.

### xAI and SuperGrok

An `xai-` key creates a normal `xai` provider. Enter `supergrok` instead to
sign in with a SuperGrok or X Premium+ subscription. They can live side by
side, which is useful if you have both kinds of account.

The browser OAuth flow stores tokens in:

```
$XDG_DATA_HOME/3code/auth/xai.json
```

On POSIX systems the file is created with mode 0600, and tokens refresh
automatically; a refresh token that dies ends the turn with a re-login
hint, not a crash. Switch accounts with `:provider xai` and
`:provider supergrok`.

### OpenAI and ChatGPT

An OpenAI API key creates an `openai` provider. Enter `chatgpt` instead to use
a ChatGPT Plus/Pro subscription. As with xAI and SuperGrok, both providers can
exist together.

ChatGPT login opens the OpenAI browser OAuth flow and stores tokens in:

```
$XDG_DATA_HOME/3code/auth/openai.json
```

On POSIX systems the file is created with mode 0600, and tokens refresh
automatically; a dead refresh token ends the turn with a re-login hint
rather than a crash. ChatGPT model listings and requests go through the Codex backend
at `chatgpt.com/backend-api/codex`.

OpenAI and ChatGPT use the Responses API. Other OpenAI-compatible providers use
Chat Completions. The Codex backend is internal, unversioned, and intended for
first-party clients. It works, but using it through 3code is your
responsibility.

Switch accounts with:

```
:provider openai
:provider chatgpt
```

### Anthropic and Claude

An `sk-ant-` key (or `anthropic` in the wizard) creates a normal API-key
provider against api.anthropic.com. Claude runs on the native Anthropic
Messages wire, not a compatibility shim: the system prompt is a top-level
field, tool calls are typed content blocks. Pick a thinking level with
`:reasoning`. Claude 5.x always thinks; models that reject `off` simply do
not offer it. Thinking summaries stream to the reasoning ticker while you
wait.

Thinking survives the long haul. Blocks replay across tool loops with
their signatures, and a compacted or interrupted history degrades instead
of failing.

A Claude Pro or Max subscription works like the ChatGPT login: enter
`claudecode` in the provider wizard and finish the browser OAuth on
claude.ai. Tokens live in:

```
$XDG_DATA_HOME/3code/auth/anthropic.json
```

On POSIX systems the file is created with mode 0600, and tokens refresh
automatically. The subscription token only works against api.anthropic.com
(the url is pinned), authenticates as a Bearer with Anthropic's OAuth beta
opt-in, and the endpoint requires the request's system prompt to open with
the Claude Code line — 3code sends that line first and its own Claude
preamble second. An API-key `anthropic` provider can sit beside it.

The same caveat as the ChatGPT/Codex twin applies: the OAuth surface is
scoped to Anthropic's own client and is neither versioned nor offered to
third parties. It works today; using it through 3code is your
responsibility, and it can stop at any time.

### Command Code

A Command Code plan (GOAT, Pro, Max, or the Provider plan) gives API access
through their provider gateway. Generate a key in Command Code Studio (the
same key authenticates their `cmd` CLI) and add it with `:provider add
commandcode`, or paste the key and pick `commandcode` when asked:

```
:provider add commandcode
```

The open-model lineup (DeepSeek, GLM, Kimi, MiniMax, Grok, MiMo) rides the
gateway's OpenAI-compatible `/provider/v1/chat/completions` endpoint.
Usage is metered against the plan's credits.

### Amazon Bedrock

Amazon Bedrock exposes an OpenAI-compatible endpoint shaped by AWS region.
Add it with the wizard:

```
:provider add bedrock
```

The wizard prompts for an AWS region (tab-completed across the 33 commercial
AWS regions), builds `https://bedrock-runtime.<region>.amazonaws.com/openai/v1`,
and asks for your region-minted Bedrock API key. From the command line,
`3code provider add bedrock --key ...` defaults to `us-west-2`.

The curated lineup includes Amazon Ergo (`global.amazon.ergo-1.0` and
`us.amazon.ergo-1.0` — native-style prompt, 1M context, 32k output, full
`low`..`max` reasoning ladder, with `temperature` omitted because Bedrock
rejects anything other than 1), alongside Bedrock-hosted OpenAI GPT-OSS, GLM,
DeepSeek, Kimi, Grok, and Qwen models. Region prefixes (`global.`, `us.`,
`eu.`, `apac.`) and vendor namespaces strip cleanly when resolving model
names. Claude is not included on Bedrock: Claude runs on the native Anthropic
Messages wire, which Bedrock's OpenAI-compatible endpoint does not speak.

## Provider catalog

Everything the wizard knows about, grouped by where inference actually
runs. A `★` marks the providers on the [home page
rotation](https://3code.capocasa.dev), which is the shortlist I recommend.
Rows marked **quantized** serve fp8 or fp4 weights: cheaper per token, but a
long agentic run hits the quality floor sooner than the same model at full
precision, so treat them as bulk workhorse power, not the model you trust
with a hard refactor. Hosting location is where your
prompts run, not where the company is registered; for retention policies see
[Picking a private provider](#picking-a-private-provider). `3code --good`
prints the validated provider/model pairs for whichever of these you
configure.

### Model labs

First-party APIs from the labs that trained the models. Three of the home page
names are subscription logins rather than catalog entries: `chatgpt` is a
ChatGPT Plus/Pro login that rides on `openai`, `supergrok` is a SuperGrok
or X Premium+ login that rides on `xai`, and `claudecode` is a Claude Pro/Max
login that rides on `anthropic`.

| provider | hosting | notes |
| --- | --- | --- |
| ★ zaicode | China (Z.ai, intl endpoint) | GLM coding plan, flat rate, my main setup |
| ★ zai | China (Z.ai, intl endpoint) | GLM pay-as-you-go |
| ★ deepseek | China (intl endpoint) | DeepSeek V4 line |
| ★ kimi / kimicode | China (intl endpoints) | Kimi API and Kimi coding plan subscription |
| moonshot / moonshot-cn | China | same models; `moonshot-cn` is the domestic endpoint |
| minimax / minimax-cn | China | `minimax-cn` is the domestic endpoint |
| qwen / qwen-cn / qwen-us | China (Alibaba) | intl, domestic, and US-hosted DashScope endpoints |
| tencent | China (intl endpoint) | Hunyuan Hy4 GA on Tencent MaaS (the retired `hy4-preview` id folds onto `hy4`) |
| volccode | China (Beijing) | Volcengine (ByteDance) Ark coding plan: GLM, Kimi, MiniMax, and Doubao under one subscription, 5-hour windows |
| alibabatoken / alibabatoken-cn | China (Singapore / Beijing regions) | Alibaba Model Studio token plan: credits subscription carrying GLM and DeepSeek alongside Qwen |
| ★ openai | US | API key, or log in as `chatgpt` on a Plus/Pro subscription |
| ★ xai | US | API key, or log in as `supergrok` on SuperGrok/X Premium+ |
| anthropic | US | Claude on the Messages wire, or log in as `claudecode` on Pro/Max |
| google | US | Gemini 4 (Carbon, Neon, Hydrogen, Argon) and Gemma 4 on the native generateContent wire |
| meta | US | Meta Model API: Muse Wonder / Spark / Ember on the OpenAI-compatible `/v1` (1M context, 64k output); curated `muse-wonder-1.0`, `muse-spark-1.3` / `1.2` / `1.1`, `muse-ember-1.1` / `1.0`; reasoning only (effort minimal..max, no off), streaming, structured tool calls, vision; `LLM_` keys infer the provider |
| mistral | France (EU) | Mistral first-party, plus hosted GLM |

### US inference clouds

| provider | hosting | notes |
| --- | --- | --- |
| bedrock | AWS (33 commercial regions) | Amazon Bedrock OpenAI-compatible runtime: Amazon Ergo (`global.amazon.ergo-1.0`, `us.amazon.ergo-1.0`) plus hosted GPT-OSS, GLM, DeepSeek, Kimi, Grok, and Qwen; region-shaped URL picked in the wizard |
| baseten | US | |
| cerebras | US | wafer-scale serving, fast GLM |
| deepinfra | US | **quantized** (fp8 weights); hosts Muse Glimmer 30B (`meta-models/Muse-Glimmer-30B`) |
| fireworks | US | zero data retention by default |
| groq | US | fast small models |
| hyperbolic | US | |
| nvidia | US | free credits to start |
| sambanova | US | |
| together | US | no training on API data by default; hosts the open-weight Muse pair (`meta-models/Muse-Glimmer-30B`, `meta-models/Muse-Spark-Open-816B-A42B`) |
| venice | US | privacy-leaning |
| arcee | US | |
| friendli | US | Korean-founded inference cloud |
| perplexity | US | |
| neuralwatt | US and EU (multi-region) | energy-metered vLLM fleet: per-request Wh and CO2 on every response, pay-per-kWh or token pricing; one graded reasoning knob across families |
| relace | US | Relace hosts their open-weight coding line (GLM, DeepSeek, Kimi, all 1M context) behind one `rlc-` key at aggressive prices; **quantized** (fp4 weights, per their /models catalog); their purpose-built apply/search models live on separate endpoints 3code does not use |
| sailresearch | US (multi-region upstreams) | Sail Research serves reference-weight open models by default (quantized builds use their own ids): GLM-5.3 / 5.3-flash, DeepSeek V4 / V4.1 flash, Kimi K3 / K3.1 Pro, Gemma 4 31B, and Amazon Ergo; zero data retention by default with no training on inference data; `service_tier` defaults to asap, and `:tier` picks asap / balanced / flex (balanced and flex trade latency for much lower token prices); keys are plain `sk_...` with no identifying prefix, so add it by name (`3code provider add sailresearch --key ...`); its Qwen3.6-35B-A3B is Flex-only (background Responses/Batch), so it is not curated |
| darkbloom | varies (provider Macs worldwide) | Eigen Labs' network of people-owned Apple-silicon Macs serving **quantized** MLX builds with per-request hardware attestation; one `sk-db-` key, `/v1/models` is the authoritative catalog and it moves (rows pin what passed a live turn); glm-5.3-flash serves a 262k window there (1M elsewhere); gemma/ternary-bonsai builds stay experimental |

### EU providers

Where to point 3code when data must stay under EU jurisdiction.

| provider | hosting | notes |
| --- | --- | --- |
| ★ [entrim.ai](https://entrim.ai/) | EU (own data center) | Recommended EU provider. GPU host serving GLM-5.3 / 5.3-flash, DeepSeek V4.1 flash and Qwen3.8-27B on an OpenAI-compatible API, plus abliterated "Uncensored" builds of the GLM pair and the DeepSeek flash snapshot; no training on API data, prepaid credits |
| greenpt | EU | **quantized** |
| nebius | EU (Netherlands) | |
| inceptron | EU (Sweden) | zero data retention, EU residency; GLM-5.3 / 5.3-flash, the DeepSeek V4 / V4.1 flash snapshots, Kimi K2.6 and K2.7 Code |
| ovh | France | no training, billing-only retention |
| scaleway | France | |
| sference | EU (AWS eu-central-1) | open-weight coding line (GLM-5.3 / 5.3-flash, DeepSeek V4.1 / V4 flash), exact catalog ids with no moving `latest` alias; 1M context; thinking on by default; 50% off between 22:00 and 06:00 Europe/Berlin; keys are plain `sk_...` with no identifying prefix, so add it by name (`3code provider add sference --key ...`) |
| hetzner | Germany | free experiment, **quantized** (fp8/fp4 ids) |
| together-eu | EU | Together's EU endpoint |
| ★ platte | Germany | EU sovereign host; url embeds your username, wizard asks for it |
| ★ kolibri | your own hardware | Aleph Alpha's Kolibri-1 (open weights, Apache 2.0, German/English): serve it yourself with vLLM + the aleph-alpha-inference plugin, then `:provider add kolibri` (url `http://localhost:8000/v1`) |
| ★ tesseracted | Germany | Tesseracted Labs' hosted Kolibri-1 (same weights, their GPUs): `:provider add tesseracted` (url `https://api.tesseracted.com/v1`); still in preview, so model access is granted manually: email modelaccess@tesseracted.com describing your use case and they send a key (`tl_live_...`) |
| aki | EU | |
| lyceum | EU | |
| cortecs | EU (gateway) | routes to EU-sovereign upstreams (TensorX, Nebius, ...) under one API; GDPR posture, retention policy varies by route |

### Routers and aggregators

One account, many models. The model you get is the model some upstream
provider served; quantization, price, and policy vary by route, so check the
route before blaming the model.

| provider | hosting | notes |
| --- | --- | --- |
| ★ openrouter | US company, upstreams worldwide | the easy way to try many models; serves the Muse line first-party (`meta/muse-spark-1.3` / `1.2` / `1.1`, unversioned `meta/muse-wonder` / `meta/muse-ember`, plus open-weight `meta/muse-spark-open` and `meta/muse-glimmer-30b`); reasoning mandatory there (`none` is a 400), as on Meta itself |
| novita | Singapore | free tier; often **quantized** |
| nanogpt | varies | crypto payments; often **quantized** |
| opencode / opencodego | gateway | OpenCode Zen (metered) and Go (subscription) gateways |
| vercel | US company, upstreams worldwide | **parked.** Vercel AI Gateway lists the Muse line, but every inference call answers 403 `customer_verification_required` ("add a credit card") until the account is payment-verified, at any key tier and for every model, so the provider is out of the wizard catalog and its curated rows are commented out. `:provider add vercel https://ai-gateway.vercel.sh/v1` still works by hand on a verified account (rows run under `--experimental` until they are curated again) |
| aihubmix | China | aggregator speaking four wire protocols; a one-time $1 top-up unlocks permanent daily free GLM/Kimi/MiniMax coding quotas |
| commandcode | gateway | Command Code subscription gateway (DeepSeek, GLM, Kimi, MiniMax, Grok, MiMo) |
| engy | varies (GPU fleet) | verified inference from a permissionless fleet; cheapest DS 4.1 flash around, GLM capped at 328K context |
| jarvislabs | India | GPU cloud's per-token Token Factory API: GLM, DeepSeek, Qwen, Nemotron on their own H200s (fp8/fp4), one credit balance with their GPU rentals |
| huggingface | varies | router to partner clouds |
| cheaperinference | varies | discount aggregator; serves Muse at below-OpenRouter prices (Spark 1.3 / 1.2, Wonder, Ember, Spark Open, Glimmer 30B) and, unlike Meta/OpenRouter, honors `reasoning_effort: "none"` |
| mimo | China | Xiaomi MiMo first-party API |

The known-good registry also covers a few providers that are not in the
wizard catalog: TensorX (EU, Dublin and Helsinki), poolside, kilo, LongCat,
and LiteLLM. Add those by hand as custom providers when wanted.

Local inference servers are not part of this catalog: they are the separate,
ungated second category. Add them by preset or local/LAN URL; see
[Local models](#local-models).

## Interactive use

At the interactive prompt, describe the result you want or enter a command
beginning with `:`. Tab completes commands, provider names, model names, and
paths where supported. The `:` is configurable: `[settings]
system-command-prefixes = ": /"` makes `/` introduce commands exactly like
`:` does — same recognition, dispatch and completion, with tab completion
keeping the prefix you typed (`/he` → `/help`). The default `:` leaves
slash-prefixed input (`/usr/bin`, URLs) as ordinary prompts; enabling `/`
subjects it to command interpretation instead. `:` stays canonical in help
and documentation either way.

3code loads `3CODE.md` and `AGENTS.md` from the project directory and its
parents. These are good homes for project rules, build commands, and style
requirements. To include a file directly in a prompt, prefix its path with
`@`:

```
Review @src/parser.nim and add tests for malformed input.
```

`@path` reads a file. The bare-punctuation tokens splice recent session
state in place of the token: `@.` the model's last output, `@>` your
previous prompt, `@!` the last run command, `@$` its output, `@?` the
last `:btw` question and answer, `@^` the path a sandbox ask named. They
exist for what would not reach the model otherwise (`:!` output never
does), and `@>` is the cheap way to iterate on the same instruction. A
splice inserts text and never reads a file or expands what it inserted.
A token with no value yet splices nothing at all, so the sentence keeps
its own spacing. The values outlive a `:clear` boundary, and `@>` also
outlives a resume.

`@^` is how you talk about the path a permission card asked about
without retyping it - the card's own path while it waits, and the most
recent one afterwards:

    Why did you need @^ ?

A mention may carry sentence punctuation or a `:12` line reference
(`@notes.md,`, `@src/parser.nim:12`) — it rides outside the name, and a
file that really ends in punctuation still wins. A splice token likewise
ends at punctuation, so `@.:` splices the model's last output and keeps
the colon. The boundary before the token is as loose as the one after:
whitespace or punctuation opens it, so `(@.)` and `"@>"` splice, and
only a word character glues the `@` into something else (`foo@>` stays
text).

To run a shell command yourself without sending anything to the model,
prefix it with `:!`:

```
:! cargo test
```

Output streams into a live viewport while the command runs, then folds into
your scrollback; the model never sees it. The command runs through the same
sandbox policy and the same executor as model-run commands.

The daily keys:

| key | action |
| --- | --- |
| Enter | submit |
| Shift+Enter or Alt+Enter | insert a newline |
| Up / Down | history |
| Ctrl+Arrow | move by word |
| Ctrl+R / Ctrl+S | search history as you type |
| Ctrl+G | retry now while the retry countdown shows: cuts the backoff short (`retry`); with no countdown Ctrl+G is the ask's allow key |
| Ctrl+8 or Ctrl-X 8 | expand/collapse the running shell viewport to a bit less than the terminal height (`expand-shell` as a key; Ctrl+5 / Ctrl-X 5 are bound to the same command) |
| Ctrl+6, Ctrl+O or Ctrl-X 6 | `:show` as a key: at the idle prompt it expands the newest bash view in place, all lines and no second block (`show-last`); mid-turn the latest tool call's full output inline, followed live while it still runs, and a toggle there - the next press collapses the follow back to the capped tail (Ctrl+O is the elision row's spelling and yields to the ask card's `allow-dir` while a card waits) |
| Alt+E or Ctrl+X e | edit the whole draft in $VISUAL/$EDITOR and return with it, unsent |
| Ctrl+C | interrupt the running request (a typed draft survives and returns prefilled) |
| Esc | answer a sandbox ask with a denial; otherwise clear the input, or cancel when it is empty |
| Ctrl+D | exit on an empty prompt; with text, delete the character under the cursor |
| Ctrl+H / Ctrl+I | backspace / completion, the classic bytes for Backspace and Tab |
| Ctrl+Q | insert the next key literally (`quoted-insert`) |
| Ctrl+V or Alt+V | paste the clipboard through the attachment pipeline: an image, a copied image file, else text (`paste`) |
| Ctrl+Space | set the mark; Ctrl+X x exchanges point and mark (press twice to swap back) |

If you forget one, `:help` prints the keys in effect. The full table,
kill ring and all, lives in the [reference](reference.html#key-bindings).

Pasting behaves the way you want: a multi-line paste stays one draft instead
of submitting on the first embedded newline, so you can paste a code block,
edit it, and submit with Enter. `:!` and `@file` prefixes still work inside
a pasted draft.

An empty prompt is a real gesture: press Enter with nothing typed and the
ongoing session continues — a turn runs on the conversation exactly as it
stands, no user message appended. It is the cheap way to say "keep going"
after a turn you want more of. On a fresh session with no turns yet it
does nothing. The same gesture exists on the embedding surfaces: an empty
library prompt, ACP `session/prompt` with an empty array, or an empty HTTP
`POST /prompt` body all continue the turn. `allow-empty-prompt = off` in
`[settings]` turns the gesture off (it is on by default) and restores the
old reject behavior on every surface: the terminal prompt ignores Enter,
the library raises `AgentError`, ACP answers invalid params, HTTP answers
400.

Both prompts and `:` commands are recorded in prompt history, so Up and
`Ctrl+R` recall commands like `:sandbox allow` and `:model` alongside ordinary
prompts. During `Ctrl+R` / `Ctrl+S` incremental search, pressing an arrow key,
Home, or End keeps the matched entry in the editor for editing instead of
snapping back to your old draft.

### Mid-turn queueing

You do not have to wait for a turn to finish before typing the next prompt or
command. Whatever you submit while a turn (or a `:!` command) runs is handled
immediately or queued depending on whether it touches the active turn:

- **Prompts and mutating commands queue** behind the running turn and pin
  above the footer marked with an hourglass (`⧖`). You can stack several in a
  row. When the current turn finishes (or yields after pairing a tool batch),
  they run in order and the hourglass clears as each one commits.
- **Backspace join pulls a queued prompt back:** press Backspace at the start
  of the editor (column 0, or on an empty line) and the newest queued entry
  rejoins your editor buffer so you can revise or extend it before it runs.
- **Read-only commands run immediately** without waiting: `:help`, `:tokens`,
  `:show` / `:unshow`, `:cmd`, `:log`, `:sessions`, `:session`, `:prompt`,
  `:version`, `:plugins`, `:sandbox` (status), bare `:goal` / `:rename`,
  `:btw`, and `:notify` / `:tab-title` toggles.
- **Ask-card answers and sandbox rule commands** (`:a`, `:f`, `:d`, `:sandbox
  readonly ...`, `:sandbox edit`) typed while a permission card is waiting act
  on the card immediately instead of queueing behind the turn.
- **`:goal edit`** opens your editor immediately on a snapshot of the active
  goal while the turn keeps running behind it, then applies your edit at the
  next turn boundary.

Interrupting a turn with `Ctrl+C` (or `Esc`) keeps any half-typed draft
prefilled and leaves already-queued prompts intact; the next queued prompt
starts cleanly instead of being swallowed by the cancellation.

### Vi editing mode

`editing = both` in `[settings]` layers vi command mode on top of the
readline bindings, the way `set -o vi` does in bash: ESC (or a rebound
`[shortcuts] vi-mode` key) enters command mode, `i a I A R` return to
insert mode, and every logical line starts in insert mode. The
implemented set is readline's vi-mode (`vi_mode.c`), not full vim:
motions `h l 0 ^ $ w b e W B E f{c} F{c} t{c} T{c} ; , %`, edits
`x X r{c} ~ D C s S cc dd yy d{motion} c{motion} y{motion} p P u J`,
counts like `3dw`, and `/` / `?` for history search. Ctrl keys keep
their readline meaning in every mode.

`editing = vim` is the same command set with the readline letter
bindings out of the way; `editing = readline` (the default) is the
classic keymap. When the vi-mode key is ESC, ESC is withdrawn from
readline's cancel/clear — and from the sandbox card's deny, which then
falls back to its next key and `:d` — so one key switches modes; bind
`[shortcuts] vi-mode` to any other key and ESC keeps its readline
role.

The defaults are the same readline-style Ctrl keys everywhere, including
macOS. If you want the Mac editing keys instead, bind the `Cmd` names in
the config; they arrive through the kitty keyboard protocol (kitty,
Ghostty, iTerm2, WezTerm, foot, Warp), which 3code enables automatically
where available:

```
[shortcuts]
edit-in-editor   = AltE CmdE CtrlX>CtrlE
home             = Home CtrlA CmdLeft
end              = End CtrlE CmdRight
word-left        = AltB CtrlLeft AltLeft
word-right       = AltF CtrlRight AltRight
delete-to-bol    = CmdBackspace
delete-word-left = CtrlW AltBackspace
```

Terminals without the protocol ignore the handshake, and unbound Cmd keys
simply do nothing. This is what makes the Command key usable on macOS:
Option composes characters there (a dead accent on German layouts, so
Alt+E and friends cannot arrive as keystrokes), while Cmd chords are
reported as-is through the protocol. `Cmd+A` selects the whole buffer,
`Shift+Space` inserts an ordinary space, and `Ctrl+Z` suspends cleanly in
cooked mode and repaints the prompt when you `fg` back.

On Windows, the console reader consumes native console key events directly,
so `Ctrl+digit`, `Shift+Enter`, and multi-line single-draft paste work in the
Windows console without extra wrappers. On POSIX terminals that drop
`Ctrl+digit`, every digit shortcut has a `Ctrl-X` chord fallback (`Ctrl-X 1`,
`2`, `4`, `5`, `6`, `8`).

### Selecting text

The input buffer is a real text widget: hold Shift with the arrows (or
Home/End, Ctrl+Arrow for words, Ctrl+Shift+Home/End for the whole buffer)
and the range highlights in reverse video. Cmd+A selects the whole
buffer. Then:

| key | action |
| --- | --- |
| Alt+W | copy the selection |
| Ctrl+Y | paste the last cut/copied text (kill ring) |
| Ctrl+X x | exchange point and mark (after Ctrl+Space) |
| Ctrl+X e | edit the whole draft in $VISUAL/$EDITOR, unsent |

Any edit (typing, backspace, delete) replaces the selection, and any
plain cursor motion drops it, the way every desktop text field behaves.
Copy publishes to the system clipboard through OSC 52, which most modern
terminals honor (xterm needs `allowWindowOps`), and the kill ring keeps
every kill, so Ctrl+Y (and Alt+Y for older kills) bring text back inside
3code. Copy is Alt+W and paste is Ctrl+V (Alt+V is bound to the same
command): the `paste` command reads the system clipboard through 3code
itself, so it can carry an image or a copied file, not just text. Cut ships
unbound because Ctrl+X is the emacs chord prefix; bind `cut = <key>` in
`[shortcuts]` if you want it on a key. Whatever the terminal keeps for
itself arrives as bracketed paste instead (a mouse paste, or Cmd+V /
Ctrl+Shift+V), which is also what a multi-line paste uses to stay one draft.

### Rebinding keys

Keys are commands, and commands are reassignable in the config file
(`~/.config/3code/config`; see [config file in the
reference](reference.html#config-file) for every platform). Add a
`[shortcuts]` section that maps a command name to a space-separated list of
keys:

```
[shortcuts]
cancel = DoubleESC
```

Now a single Esc does nothing and two quick Esc presses cancel the current
turn, handy if you keep brushing Esc by accident. Values are merged onto the
defaults, so a command keeps its built-in keys until you override it. An
empty value unbinds a command entirely:

```
[shortcuts]
suspend =
```

The commands: `cancel`, `clear`, `quit-if-empty`, `home`, `end`, `left`,
`right`, `word-left`, `word-right`, `up`, `down`, `history-previous`,
`history-next`, `backspace`, `delete`, `insert`, `delete-word-left`,
`delete-to-boundary-left`, `delete-word-right`, `delete-to-boundary-right`,
`delete-to-eol`, `delete-to-bol`, `suspend`, `complete`,
`reverse-complete`, `edit-in-editor`, `insert-newline`, `buffer-start`,
`buffer-end`, `select-left`, `select-right`, `select-up`, `select-down`,
`select-home`, `select-end`, `select-word-left`, `select-word-right`,
`select-all`, `select-buffer-start`, `select-buffer-end`, `cut`, `copy`,
`paste`, `yank`, `yank-pop`, `yank-last-arg`, `transpose-chars`,
`transpose-words`, `upcase-word`, `downcase-word`, `capitalize-word`,
`undo`, `revert-line`, `isearch-backward`, `isearch-forward`,
`nonincremental-search-backward`, `nonincremental-search-forward`,
`history-begin`, `history-end`, `set-mark`, `exchange-point-and-mark`,
`quoted-insert`, `char-search`, `char-search-backward`,
`delete-horizontal-space`, `tab-insert`, `retry`, `expand-shell`,
`allow`, `allow-dir`, `deny`, `show-last`, `vi-mode`.

`retry` is the retry-backoff key: while the countdown is on screen it
cuts the wait short and retries at once. It binds Ctrl+G and nothing
else: the key acts only while a countdown is visible, so with no wait
on screen the press does nothing at all - an expired wait can never
cut a later one short, the half-typed draft is never touched, and no
`:retry` request is queued. Ctrl+G is also the sandbox ask's allow key
(see below); while a countdown shows the allow side stands down, so
one press never answers both. `expand-shell`
does the same on Ctrl+8 (Ctrl+5 is bound to it too): while a bash tool
streams it toggles the live viewport between its capped 8-line tail and
an expanded tail a bit less than the terminal height; with a follow
(`:show`) running it collapses the follow first. Inert when nothing is
streaming.
`show-last` does the same on Ctrl+6: at the idle prompt it expands the
newest bash view where it stands (see the tool-output section), and a
draft in the editor goes to history first (Up recalls it). Mid-turn it is
`:show` as a key, the latest tool call printed in full (followed live
while it still runs). While a call runs the
key is a toggle: the press follows the call live, the next one collapses
that follow back to the capped viewport (`:unshow`), so the follow's own
stop hint names Ctrl-O. Ctrl+O is the same key (the elision row names it,
since every terminal delivers that byte); while a sandbox ask card waits,
Ctrl+O answers the card (`allow-dir`) and `show-last` stands down,
exactly as Ctrl+G splits retry and allow.

The sandbox ask card's answers have keys too, one key per card:
`allow` (Ctrl+G) grants the requested path, `allow-dir` (Ctrl+O) grants
the folder around it, and `deny` (Esc) turns just that request down —
the turn itself keeps running, and Ctrl+C remains the whole-turn
interrupt. The tool banner stays bright white while the sandbox prompt
below it — the `▤ allow` question, key rows, and countdown — paints
magenta so a waiting permission request reads at a glance.
Ctrl+G and Ctrl+O do nothing for the card when none is up (a visible
retry countdown turns Ctrl+G into its retry key instead, and idle
Ctrl+O runs `show-last`), and while a card is up a press never submits
the typed command: it posts the same decision the command would post,
without filling the prompt or touching your draft. Ctrl+1/Ctrl+2/Ctrl+4
and `Ctrl-X` then the digit stay bound to the same answers where the
terminal reports Ctrl+digit, and the written `:a` / `:f` / `:d` always
work. The keys answer only while the card is up, and a press answers at
most the card it was pressed on: an expired card or a replaced one
cannot be granted by a stale keystroke.
The card names the key you actually have, so a `[shortcuts]` override
shows up in its rows. Each answer rebinds on its own — `allow`,
`allow-dir` and `deny` are ordinary shortcut commands, so e.g.
`allow = "CmdG"` moves the grant to Cmd-G alone (Ctrl+G then does
nothing for it), and an empty value unbinds one action entirely,
leaving its written `:a` / `:f` / `:d` on the card. Rebinding never
changes what a press does — only which key posts the decision, and
only while the card waits. In vi mode Esc belongs to vi (Normal
mode), so the card names the next key and `:d` instead.

The card is not modal. Any rule command typed while it waits is a decision
about the policy the original call was denied under, so the waiting turn
applies it on the spot:

| typed at the card | effect |
| --- | --- |
| `:a` / `:f` / `:d` | the card's three answers (bare `:sandbox allow\|deny` too) |
| `:a P`, `:f P`, `:d P` | the ordinary rule write, under the ordinary rule semantics |
| `:d @^`, `:sandbox deny @^` | a persistent deny of the path the card names (`@d` is the old spelling) |
| `:sandbox readonly @^` | grant read-only access to the asked path instead of read-write |
| `:sandbox read @^` | grant reads of the asked path, with a write asking again |
| `:sandbox readonly P`, `ask P`, `clear P` | the policy change, applied now |
| `:sandbox edit` | `$VISUAL`/`$EDITOR` opens on the policy file with the countdown paused |

A failed or no-op edit (an error, an invalid argument, an editor
cancellation, a rule already exactly as typed) changes nothing and
leaves the question waiting where it stood. A real change ends it,
whatever the target: if the new policy adds an allow, the denied
operation runs once more under it, and if it does not, the denial
stands and nothing is retried. Removing a deny is not adding an allow,
so it ends the question without a retry.

Keys joined by `>` form a chord: pressed in sequence, they run the
command once. The default `edit-in-editor` binding is exactly that:

```
[shortcuts]
edit-in-editor = AltE CtrlX>CtrlE
```

Alt+E opens the editor directly, and so does Ctrl+X followed by Ctrl+E
(the emacs `edit-and-execute-command` chord). While a chord is half
pressed, the first key is reserved for the chord: its own single-key
commands wait (Ctrl+X cuts only when a selection exists), a key that
completes no chord is swallowed, and Esc abandons the chord without
touching the line. A space still means alternatives, so `Home End`
binds two keys, while `CtrlX>CtrlE` binds one chord.

While the editor is up it owns the terminal. 3code parks its input reader,
hands the tty over in cooked mode, and stops painting: every frame it would
have written meanwhile - a turn still streaming behind the editor, the footer
spinner - goes into a buffer instead, and the buffer is replayed in order the
moment the editor exits. Nothing repaints the editor's screen, and 3code's
own screen comes back exactly as its renderer last knew it, with the work the
turn did while you were away.

Key names look like `CtrlC`, `AltF`, `CmdE`, `ShiftTab`, `Home`, `End`,
`Up`, `Down`, `Left`, `Right`, `Backspace`, `Delete`, `Insert`, `Tab`, or
`ESC`. `CmdX` (alias `SuperX`) is the macOS Command key, delivered by
terminals with the kitty keyboard protocol. Modified navigation keys take
a prefix: `ShiftLeft`, `ShiftHome`,
`CtrlLeft`, `CtrlRight`, `CtrlDelete`, `CtrlShiftLeft`, `CtrlShiftEnd`,
and so on across the arrows, Home, End, and Delete. Control + Shift +
digit has no navigation equivalent and is written `CtrlShift1` through
`CtrlShift9` (kitty protocol, like `Ctrl1`). Names are
case-insensitive (`ctrlc` is `CtrlC`). `Double` requires two quick
presses, as in `DoubleESC` or `DoubleCtrlC`.

`:help` always shows the bindings currently in effect.

## The screen

3code is not a TUI. The screen is ordinary terminal history scrolling up
(your terminal's own scrollback, search, and mouse selection all work), plus
a small live footer at the bottom: a thinking ticker row and a token bar
above the prompt. Everything committed below the footer stays in the
scrollback forever and can be re-read or copied like any shell output.

### Scrollback contents

Each conversation event gets a one-character marker or banner icon:

| icon | item |
| --- | --- |
| `❯` | your prompt, echoed as submitted (with a trailing `⧖` while queued behind a running turn) |
| `●` | assistant message, rendered as markdown (headings, code fences, tables fitted to the terminal width, `[text](url)` links as clickable OSC 8 hyperlinks with the target kept visible) |
| `✻` | model reasoning, muted plain text (only with `show_reasoning = on`, see [the thinking ticker](#the-thinking-ticker)) |
| `»` | a harness-autosend: a note 3code itself sent to the model (empty-reply steer, loop nudges), with the exact text shown |
| `⚑` | goal-mode kickoff or continuation; `✓` (green), `✗` (red), and `⊘` (dim) mark satisfied, unmet/blocked, and cancelled goal verdicts |
| `?` / `!` | `:btw` side question and its dim async answer |
| `▤` | sandbox ask prompt, policy diff receipt, or skipped optional read |
| `$` | bash command with its command line; the icon turns `Ø` when the exit code is nonzero |
| `r` | file read (path and line range) |
| `w` | file write (path; the diff follows) |
| `p` | patch, banner shows the first changed line |
| `▸` | `update_plan` call, rendered as a checklist |
| `⌕` | web search (query) |
| `⇊` | web fetch (URL) |
| `⟳` | context clear, followed by the handoff prompt for the fresh context |
| `✉` | `dmail` (kimi family only): revert context to a checkpoint, keep the files |
| `✕` | error, or a tool 3code does not know |

Tool output below the banner is dimmed to keep the model's prose the
loudest thing on screen. Long output is elided in the middle (`... N lines
omitted · :show N to list or Ctrl-O to expand`); `:show` prints the whole
capture of the latest call as a fresh scrollback block, `:show N` picks call N,
and a negative N counts back from the latest (`:show -1` is the call
before it, `:show -2` the one before that); `:log` lists every tool call
of the session. A patch diff over the fold budget hides whole middle
hunks, so the rows below the fold row still start at a `@@` header.
Ctrl-O at the idle prompt expands the newest bash block
where it stands instead: the rows are re-rendered with every line, the
blocks above keep their folds, and nothing new is appended. A multiline
bash command shows its first line(s) in the
banner (`banner_lines` in the config widens that, default 1) and collapses
the rest into a linked `… +N lines · T7.cmd ↗` tail row; `:cmd N` prints
the whole command, `:cmd N edit` opens it in `$VISUAL`/`$EDITOR`. While tool call N is still running, the same `:show N`
(or a Ctrl-O press, rebindable as `show-last`) follows its output
live: the held lines flush into scrollback and every new line lands as
it arrives; `:unshow` - or Ctrl-O again, the key is a toggle - returns
to the capped viewport, and the fold pins only the banner plus the dump
link. Ctrl-8 without an active follow
toggles the running viewport between its capped tail and an expanded
near-full-terminal tail instead; a second press collapses it. Ctrl-6
(`show-last`) is the same `:show` as a key, mid-turn: the latest call
printed in full and followed live, with the draft stashed to history
first (Up recalls it). At the idle prompt it is the in-place expand
above: the newest bash block grows to all its lines where it stands, the
earlier blocks keep their folds, and nothing is appended. While a call runs
it is the toggle above:
one press follows the call, the next collapses it. Ctrl-O is that same
key, and the elision row names it because every terminal delivers that
byte; while a sandbox ask card waits, Ctrl-O answers the card
(`allow-dir`) instead. The row needs no mouse, then: `:show N` prints the
captures it elided, and Ctrl-O expands the latest call from the prompt
you are already typing in. Diffs are painted green/red, and every
painted row is itself a hyperlink into the edited file at that row's line
(`file://path:line`: the line is the number after the last colon, so a
`file:` handler that understands `path:line` (a `$VISUAL` wrapper, an IDE)
lands on the exact spot; the `r`/`w`/`p` banner paths link the same way).
A long diff is clipped the same linked way rather than flooding the
screen, and the `w` write block's diff rows carry the same per-line links.
Failed tools mark their banner so a red `Ø`/`✕` scan tells you where a
turn went wrong without reading anything.

Grey `·` rows are 3code's own commentary: the context gauge warning before
auto-summarization, the elapsed time when a turn ends without usage, the
`● resumed` banner after `--resume`. The `»` rows deserve a second look when
something odd happened: they are the interventions described in
[when the model misbehaves](#when-the-model-misbehaves), shown verbatim
instead of hidden, so you can see exactly what was sent on your behalf.

Long lines clip cleanly inside the live viewport rather than triggering
terminal auto-wrap mismatches, vertical cursor movement inside the multiline
editor avoids full-frame repaints, and resizing a POSIX terminal window
re-breaks committed scrollback at the new width. On quit, unhandled
exceptions, or fatal signals (`SIGSEGV`, `SIGABRT`, `SIGTERM`, `SIGHUP`),
3code restores terminal echo, cursor visibility, and input modes before
exiting so a crash never leaves your shell wedged in raw mode.

### The token bar

While a turn runs, the footer's bottom row is the token bar:

```
⠋ ◔25%  ↑4.2k  ↻18k  ↓1.1k  00:12
```

| field | meaning |
| --- | --- |
| `⠋` | braille spinner: a request is in flight; during a retry backoff it becomes an hourglass `⧗` while the notice row counts down |
| `◔N%` | context window used; the circle fills (`○ ◔ ◑ ◕ ●`) as the window fills, one glance tells you how close you are to summarization |
| `↑` | fresh input tokens this turn |
| `↻` | cached input tokens: served from the provider's prompt cache, usually a tenth of the price |
| `↓` | output tokens |
| `00:12` | elapsed time for the live turn |

The bar is an instrument panel, not a decoration: watch `↻` dominate `↑`
to confirm the cache is hot (resuming a session re-sends byte-identical
history precisely so it stays that way), watch the filling circle to decide
between `:summarize` now and a clean `:clear` later, and treat a nonzero `Ø`
together with a stuck spinner as your cue to look at the last `»` row. In
[private mode](#private-mode) the whole bar repaints magenta so the mode is
visible from across the room. Its color is configurable
([token-bar in the reference](reference.html#colors)).

### The thinking ticker

The row above the token bar is a one-line ticker. By default, while a
reasoning model thinks, its planning text scrolls through it like a stock
ticker, then the row goes quiet when the answer starts. It is an activity
indicator and a quick-glance channel: enough to see the model is reasoning
about the right files, not a panel to read. In this mode nothing on it
enters the transcript. Reasoning text is replayed to the provider only
when the model's family needs it (the `think-back` parameter, see
[params in the reference](reference.html#params)). The same row doubles
as the notice row for retry countdowns and live warnings.

`show_reasoning = on` in `[settings]` (default off, no `:command`) trades
the ticker for the transcript: reasoning streams into the scrollback as a
`✻` item of plain muted text — no markdown, wrapped to the terminal width,
with a two-space continuation indent — committed line by line the same way
a reply streams, and replayed from the session log on resume. The ticker
row goes off so no reasoning is scrubbed through it; it keeps serving
retry countdowns and live notices. The setting only affects tokens going
forward: reasoning from earlier turns appears after you exit and resume
the session (`3code -r`).

### Receipts and conversation cost

Each response ends with a compact token receipt spliced under the last
scrollback item of the turn:

```
  ○12%  ↑4.2k  ↻18k  ↓1.1k  8s
```

| field | meaning |
| --- | --- |
| `○N%` | context window used at that turn |
| `↑` | fresh input tokens |
| `↻` | cached input tokens |
| `↓` | output tokens |
| `Xs` | elapsed time |

The receipts are a per-turn cost ledger. `↑` and `↻` are what the provider
bills as input (cached usually at a steep discount), `↓` is the output you
waited for, and the percentage tells you how much of the window the turn
consumed. Adding the `↑`, `↻`, and `↓` columns down the scrollback gives
the token cost of the whole conversation, which is usually more interesting
than any single turn: it shows the cache working (a hot session is mostly
`↻`), the moment a task went sideways (a jump in `↑`), and the true price of
those `just one more thing` follow-ups. `:tokens` totals the same columns
for the session so far. If a field is missing, the provider did not report
it. 3code declines to invent accounting.

## Patient retry

Patient retry is enabled by default. On `429` limits, `5xx` responses, and
network failures, 3code backs off exponentially rather than failing
immediately. Delays are capped at 2048 seconds and retries can continue for
about 36 hours, long enough to outwait a rolling limit or a bad connection.

After the short initial retry period, attempts become part of the transcript:

```
429 from zaicode: Usage limit reached for the past 5 hours. retry 42/64 in 2048s
```

Use these commands to inspect or change the setting:

```
:retry list
:retry off
:retry on
```

`:retry` with no argument is the empty submit: it queues exactly what
Enter on an empty prompt queues, and the controller answers with a
turn that sends the conversation state as it stands — no user message
appended, nothing echoed beyond the command line. It needs an ongoing
conversation (a system-only session has nothing to continue); at idle
without one it does nothing. Typed while a turn runs, it never
touches a request in flight — but a live backoff cuts short: the
wait ends, the curve restarts from zero, and the next attempt fires
immediately (the notice row's `:retry or Ctrl-G to retry now` hint names
the key). At idle the submit lines up behind the turn and fires when the
turn yields. Ctrl+G is the countdown's own key: with no countdown on
screen it does nothing, so an expired wait never cuts a later one
short, and the key never queues a `:retry` request.

Even with patient retry off, 3code gives transient failures about a minute
before returning to the interactive prompt. The setting is stored as
`patient_retry` in `[settings]` ([settings in the
reference](reference.html#settings)). Press Esc to cancel the wait.
Hung providers and broken streams are caught and retried on their own:
connections time out after 30 seconds, a live stream that goes silent past
the silence allowance or drops mid-reply before completion is closed and
retried, and non-streaming calls (`:streaming off`) default to a 30-minute
ceiling so long reasoning passes survive while black-holed peers still
abort. `[settings] network-quiet-timeout` (alias `network_quiet_timeout`)
sets the generation-silence allowance in seconds for both paths:

| `network-quiet-timeout` | Streaming | Non-streaming |
| --- | --- | --- |
| unset | 300 seconds | 30 minutes (1800 seconds) |
| positive integer | that many seconds | that many seconds (not capped at 30 minutes) |
| `0` | no silence expiry | no silence expiry |

A positive value must be a whole number of seconds whose millisecond form
fits in an int; negative, non-integer, empty, and overflowing values are
rejected. Setting `0` means 3code will wait indefinitely on silence: a
stalled or black-holed stream will not be retried or aborted on its own
until it produces data or is cancelled. Ctrl-C (and Esc at the retry wait)
still interrupts promptly even with an unlimited allowance; connection
establishment keeps its 30-second timeout, and cleanup of a wedged worker
uses a short fixed join budget rather than the generation allowance.

For a provider whose streaming is the problem rather than its availability,
`:streaming off` switches requests to plain request/response mode: the
reliable fallback when a provider's SSE implementation drops or truncates
responses. The setting is per session, or permanent as `streaming = off`
in `[settings]`.

## When the model misbehaves

Two failure modes are common enough across providers that 3code guards
against them automatically. Both guards are deliberately small: a few
hundred tokens of mechanism for a failure mode that would otherwise burn
millions. Provider API errors along the way surface as formatted messages,
never raw JSON bodies.

### The flailing detector

Sometimes a model gets stuck repeating the same tool call: the same failing
patch, the same unhelpful grep, a loop it cannot think its way out of. Every
repeat burns another round trip and another batch of output tokens while
making no progress. The flailing detector fingerprints each tool call and
watches the recent window for repeats: identical calls back to back whose
output stopped saying anything new (progress-gated, so a repeated poll that
still reports fresh lines is left alone), A-B-A-B cycles, or a long
uninterrupted streak of near-identical calls to the same tool whose results
have gone stale; a call about something else restarts the streak, and a
streak that keeps delivering
fresh output is never a loop no matter how similar the calls look, so a
systematic scan (one fixed query walked over successive windows of a
file) runs uninterrupted: every window is a new question, and "no match
here" is its answer, not a repeat. A verification run retrying one
command while reading other files in between is not a loop either. When
a streak does flag, the recovery ladder climbs one rung per model
response: a batch of parallel tool calls gets one nudge it can actually
see, never three warnings and a sentence in a single breath.

When it sees one, it intervenes in the model's voice of authority: a tool
result is replaced by a short `SYSTEM` note naming the loop and demanding a
strategy change. Two more escalations follow if needed, the last one
telling the model to stop and report what is blocking it. A fourth flagged
repeat aborts the turn and hands control back to you. Every intervention
appears in the scrollback as a `»` row with the exact text sent, so nothing
happens invisibly. A genuinely new tool call resets the ladder; normal
work never sees it.

### The thinking loop guard

Reasoning models have their own version of getting stuck: the thinking
stream wedges on one phrase and re-emits it until the model escapes, the
output budget dies, or you interrupt. No tool call is ever emitted, so the
flailing detector watches in vain. The stream itself carries the guard:
while a reply is still pure thinking, the recent tail is scanned for one
phrase repeating, and a wedged stream is cut mid-flight. What lands
instead is an empty turn plus a `»` re-prompt naming what happened -
"your reasoning kept repeating itself" - which is usually enough; two
re-prompts that both re-wedge end the turn with a notice instead of
burning retries. The tripwire is calibrated against 63,479 recorded
reasoning passes: thinking that merely repeats a topic phrase, or quotes
dense tables of output, sails under it; every recorded loop trips it.

### The empty response handler

Some providers occasionally return a reply with no content and no tool
calls: the model spent its budget thinking, or the gateway clipped the
response. 3code refuses to accept that as an answer. Depending on what the
response signaled, it either raises the output budget (the reply was cut
off by `length`) or sends a short steering note demanding a real answer,
then retries. Bare empties are retried up to twelve times with increasing
backoff, and each attempt is visible as a grey or `»` scrollback row
saying why and when the next attempt fires. If the provider stays empty,
the turn ends with a notice instead of a silent nothing, and the scrollback
shows exactly what was tried.

If a long session hits an opaque HTTP 400 (typically an undocumented payload
or message-count ceiling), 3code automatically compacts the conversation,
clamps oversized tool tails while keeping tool-call pairing intact, and
retries once rather than dropping the turn.

## Bash timeouts

Every bash tool call runs under a cap: 120 seconds unless the model passes
`timeout`, clamped to a 600 second ceiling. A run that outlives its cap is
killed (sending `SIGTERM` to the process group and escalating to `SIGKILL` so
children that trap or ignore `SIGTERM` cannot wedge a cancel or timeout) and
the result carries a harness note stating the fact and nothing
else: a `»` row reading `Timed out after 600s`, above that run's partial
output, the same shape every other harness note has. What to do next (raise
the timeout? background the work? change the command?) depends on the
command, so the note leaves it to the model.

One setting in the config file makes that whole dance unnecessary on a box
where long builds are legitimate:

```
[settings]
max_timeout = 1800
```

That raises the ceiling *and* the default: every bash run is eligible for
the full 1800 seconds whether or not the model asks for more time, and the
model is told the real numbers: the tool description quotes the configured
values, the timeout note quotes the cap the run actually got. A big Rust
compile on a small VPS survives with no model cooperation at all.

`force_timeout = N` still exists for the blunt case (every run gets
exactly N seconds, model requests ignored), but with `max_timeout` raising
the default too it is rarely the answer anymore. Both are documented in
[settings in the reference](reference.html#settings).

### Shell and diffs

On POSIX, the bash tool uses your login `$SHELL` when it is a working
bash-compatible shell (`bash` or `zsh`; non-POSIX shells like `fish` or `nu`
are skipped in favor of `bash`, then `zsh`), inheriting your full launching
environment. Wrapper path prefixes are stripped from bash and zsh diagnostics
so command errors read like ordinary shell output.

File diffs in `write`, `patch`, `apply_patch`, and goal-mode workspace
snapshots are computed in-process with `nimdiff` (linear-space Myers diff),
removing both the external `diff` dependency and the old O(n×m) size cap.

## Private mode

Private mode is incognito mode for the agent: off by default, on for one
session only, never persisted. While it is on, turns only run on providers
you have marked as trusted with your data, and the live token bar repaints
in the private color (magenta by default) so the mode is always visible.
Scrollback receipts keep the normal color, so old receipts also show which
turns ran private.

Turn it on either way:

```
3code -p            # from the start
:private on         # mid-session (turns the bar magenta)
```

A provider or model is *allow-private* when:

1. you set it explicitly with `:private allow`, or in the config:

   ```
   [params]
   provider = "together"
   allow-private = "true"

   [params]
   provider = "zai"
   model = "glm-5.3"
   allow-private = "true"
   ```

   With `model` empty the whole provider is trusted; a model-scoped entry
   beats a provider-wide one, and `allow-private = "false"` revokes.

2. or its known-good entry is curated for a provider whose published policy
   is zero data retention with no training on API data. Curated today:
   `together`, `fireworks`, `ovh`, `novita`, `sailresearch`. Everything else,
   including all first-party labs, must be allowed explicitly.

Everything else is refused at the gate with a pointer to the fix:

```
zai.glm-5.2 is not allow-private (trust it with :private allow zai, or
switch to a zero-training provider; :private lists)
```

The goal-mode verifier is fenced the same way: the satisfaction check ships
the goal text and the session change log (net per-path diffs of what the
session changed on disk), so while private mode is on a
verifier that is not allow-private never sees them — the check quietly
takes the session model instead (a dim note in scrollback says so). Trust a
verifier with `:private allow` like any other model.

### Private transcripts

A private session's transcript never lands in the ordinary sessions
directory: it is written to a sibling directory of its own
(`~/.local/share/3code/sessions-private/` on Linux, next to `sessions/`),
and the per-session image deliveries sit beside it. Turning private on
mid-session (`:private on`, `3code -p --resume <id>`) moves the live
transcript there on the spot, conversation intact. The move is one-way:
turning private off keeps writing where it is, so private turns can never
end up in the plain directory.

The sandbox fences that directory absolutely: it rides as a hidden deny
that no policy rule can re-allow, so no agent session — private or
not — can read private transcripts off disk through bash or the file
tools. `:sessions`, `--list` and `--find` still show them (marked
`private`), `--resume` finds them by id, and only `[settings] sandbox = off`
(or the one-shot `--no-sandbox`) lifts the fence.

### Picking a private provider

Pick a provider with a zero-training policy you are satisfied with (a strict
zero data retention policy, or at least a no-training plus bounded retention
policy). A shortlist by region:

| region | provider | policy |
| --- | --- | --- |
| EU | [TensorX](https://tensorx.ai) | zero data retention; GPUs in Dublin and Helsinki, Irish/EU jurisdiction (add it as a custom provider, it is not in the catalog) |
| EU | [OVHcloud AI Endpoints](https://www.ovhcloud.com/en/public-cloud/ai-endpoints/) | no training on your data, retention for billing only; hosted in France (catalog: `ovh`) |
| USA | [Together AI](https://together.ai) | no storage of inputs/outputs by default; training is opt-in and off (catalog: `together`) |
| USA | [Fireworks AI](https://fireworks.ai) | zero data retention by default; no logging of prompts or generations (catalog: `fireworks`) |
| Asia | [Novita](https://novita.ai) | zero data retention by default, no training on your content, per their terms of service (catalog: `novita`) |
| Asia | Z.ai pay-as-you-go | routing guides report zero retention on the paid API; read the current DPA before trusting it (catalog: `zai`) |

Or pick any provider you trust, and allow it explicitly. That is a judgment
call, not a recommendation.

### Walkthrough

```
❯ :provider myprovider
❯ :model glm-5.3
❯ :private allow myprovider glm-5.3   # persisted as [params] allow-private
❯ :private on                         # bar turns magenta, turns are gated
```

`:private` with no argument shows the mode, whether the current model is
allowed, and which configured providers are trusted. `:private deny`
removes trust. The bar color is configurable like the other colors
([colors in the reference](reference.html#colors)):

```
[colors]
private-bar = "\x1b[95m"
token-bar = "\x1b[36m"
```

## Reasoning

`:reasoning` lists the levels the current model actually supports and marks the
active one:

```
:reasoning
:reasoning high
:reasoning off
```

There is no common scale. Most models use `low`, `medium`, and `high`.
Some start at `off`, some end at `max`, some cannot turn thinking off at
all. 3code knows the scale of the model you picked and sends the right
field for it. A level missing from the list is a level the model does
not have.

When a provider streams reasoning text, 3code keeps it moving through a
one-line ticker above the interactive prompt; it is not added to the
transcript. `show_reasoning = on` in `[settings]` streams it into the
scrollback as a `✻` item instead (see
[the thinking ticker](#the-thinking-ticker)).

## Service tiers

A tier is how the endpoint serves and prices the same model: a faster
lane, a cheaper queue, or a free quota. It never changes what the model
can do, so it is a separate knob from the model list:

```
:tier
:tier balanced
:tier highspeed
```

`:tier` lists the lanes the current provider and model actually offer,
with `*` on the active one. The value is persisted per provider like
`:reasoning`, and the intro block shows a `tier` row when one is set.

Two wire shapes hide behind the one command. Field providers take a
`service_tier` body value on the same model id (Sail Research:
`asap`, `balanced`, `flex`). Endpoint providers sell the lane under a
sibling model id, so 3code keeps one row per model and swaps the id on
the wire (Fireworks `fast` for Kimi K3, `priority`/`spot` on
`service_tier`; `highspeed` on the Kimi hosts, MiniMax, Tencent, Venice,
Novita, NanoGPT and CheaperInference; `ultraspeed` on the MiMo hosts;
`fast` on Baseten GLM and Venice DeepSeek; `free` on OpenCode's
DeepSeek). The old suffixed ids still resolve: picking
`kimi-k3.1-pro-highspeed` lands on `kimi-k3.1-pro` with tier
`highspeed`.

## Web research

The model has two web tools: `web_search` (titles, URLs, snippets) and
`web_fetch` (a URL rendered to readable text, boilerplate stripped). Ask
for research in plain language and the tools load; the system prompt's web
skill is only injected when the task needs it, so ordinary coding turns do
not pay for it.

The search backend is configurable: Exa (default, runs keyless), Parallel
(keyless), and Brave (needs a free API key). Pick one in the config:

```
[search]
engine = "brave"
brave-key = "..."
```

There is no automatic failover between engines; the chosen one is used as
is. See [search in the reference](reference.html#search) for all keys.

## Local models

Local inference servers are a second provider category: **supported and
ungated, but not known-good**. 3code does not ship weights or vouch for
their quality; you pick the model and are responsible for its results.
They never require `--experimental`, never require an API key, and accept
any model id the server serves. `3code --good` keeps the curated registry
and prints the local presets separately.

### Local servers and presets

| preset | default base URL |
| --- | --- |
| `ollama` | `http://localhost:11434/v1` |
| `lmstudio` | `http://localhost:1234/v1` |
| `vllm` | `http://localhost:8000/v1` |
| `llamacpp` | `http://localhost:8080/v1` |

Any other OpenAI-compatible server on a local or LAN host works too; pass
its `/v1` base URL. A host counts as local/LAN when it is loopback
(`localhost`, `::1`, `*.localhost`), an mDNS name (`.local`,
`.localdomain`), or a private/link-local/ULA address (RFC1918 IPv4,
`169.254.0.0/16`, `fe80::/10`, `fc00::/7`). Plain `http://` is allowed
only for these hosts; remote hosts stay `https://`-only. A name that needs
DNS lookup, such as `nas.lan`, is not in the local set — use its IP
address or an mDNS name. The scheme does not decide the category:
`https://localhost:...` is local too.

`OLLAMA_HOST`, when set (for example `127.0.0.1:11434` or
`http://192.168.1.9:11434`), overrides the `ollama` preset's URL and is
normalized to a `/v1` base. It affects only the `ollama` preset, not other
presets or a URL you paste yourself.

### Setup and model discovery

In the first-run wizard or `:provider add`, enter a preset name or paste a
local base URL. Alternatively one CLI command sets up and discovers:

```
3code provider add ollama
3code provider add lmstudio --models "qwen3-coder-30b"
3code provider add http://127.0.0.1:8080/v1
```

No API key is prompted or needed, and no `--experimental` flag is needed.
The wizard/CLI discovers the live model list by calling
`GET <base>/models`, falling back for local/LAN hosts to Ollama's
`GET <root>/api/tags` (where `<root>` is the base URL without `/v1`). You
can pick from that list or type any model ids yourself; ids are stored
verbatim, including case, slashes, tags, and quant names, and any id is
accepted without a verification ping. If the server is unreachable, the
wizard accepts a typed model list (and the CLI takes `--models`) and setup
still succeeds; start the server later.

A local provider needs no key in the config. An omitted or empty `key` on
a local/LAN `url` is canonicalized to `local`; requests still send
`Authorization: Bearer local`, which local servers ignore or accept. The
wizard also asks an optional `family` after the models (Enter =
`other`); a built-in family such as `qwen` or `glm` selects that family's
prompt and wire behavior, while a custom name such as `local-coding`
points at the system-prompt override `.3code/local-coding.txt` (see
[System prompt override](#system-prompt-override)). `:provider edit`
changes url, key, models, and family later; `:provider update`,
`:provider new`, `:provider pull`, `:model`, and tab completion work the
same as for curated providers, ungated, with local model ids kept
verbatim. Local providers are never greyed out in `:provider`.

Hand-written config looks the same, with `key` optional and `family`
optional:

```
[provider]
name = "ollama"
url = "http://localhost:11434/v1"
key = "local"
models = "qwen3:32b qwen3-coder:480b"
```

### Defaults and context window

Local profiles are off the known-good table and use its generic defaults:
128,000-token context window (the model-slug heuristic may give more for
recognized names such as `claude`), 8,192-token output budget clamped to
the effective context, and no temperature field. `[params]` overrides each
field per provider or model.

At add/edit/update/pull time, 3code makes a best-effort, short-timeout
probe of server metadata for the real context window (OpenAI `/models`,
LM Studio `/api/v0/models`, llama.cpp `/props`, and Ollama `/api/tags`,
`/api/ps`, `/api/show`). Detected values are recorded as model-scoped
`[params] context-window` entries, and the CLI prints a
`context window: model=...` line when one was stored. An explicit
`[params]` `context-window` always wins; probe failures are ignored and
never block setup.

## Known-good models

Provider APIs differ in small, consequential ways. 3code therefore keeps a
registry of combinations tested with the right prompt, reasoning settings,
token fields, and context size.

Print the current registry with:

```
3code --good
```

For combinations outside the registry, `--experimental` opens the gate.
The flag is still required to run a turn on an uncurated remote
provider/model pair; local/LAN servers are the second, ungated category
(see [Local models](#local-models)) and never need it. `--good` prints the
curated list and, separately, the local presets and their defaults.

A profile's family is resolved independently of `--experimental`, in this
order (first non-empty wins):

1. the provider's explicit `family = "..."` setting (stripped and
   lowercased; it wins for curated and uncurated models alike)
2. the curated family for a known-good provider/model pair
3. the built-in Google/Gemma, Meta, and Muse-host inferences
4. `other`

A built-in family name (`glm`, `qwen`, `gpt`, `gpt-oss`, ...) keeps that
family's prompt, tools, and wire behavior. A custom name such as
`local-coding` is an identity, not a new behavior: it names the prompt
file to look for, while tools and wire fields use the generic `other`
path. Decision models (the goal-mode verifier) keep their built-in `jev`
family and never take the provider override.

Off the known-good table, a model gets a 128,000-token context window
(recognized model slugs keep their larger heuristic, for example `claude`
at 200,000), an 8,192-token output budget clamped to the effective context
window, and no temperature field. Curated pairs keep their table values.
`[params]` always wins field by field: `context-window` sets the effective
window, `max-tokens` sets the request budget (including `0`, which omits
the field), and `temperature` sets sampling. A provider-wide `[params]`
section yields to a model-scoped one, and among equals the last section in
the file wins. This is also the default for local/LAN profiles.

## System prompt override

Each model family's system prompt is compiled in, but a file override
can replace it wholesale. Place a `<family>.txt` in one of these (first
match wins):

1. `.3code/<family>.txt` in the project
2. `.agents/<family>.txt` in the project (the vendor-neutral name)
3. `<family>.txt` in the user config root (`~/.config/3code/` on Linux,
   `~/Library/Application Support/3code/` on macOS,
   `%APPDATA%\3code` on Windows)

The `<family>` in the path is the profile's family name (see
[Known-good models](#known-good-models)): `3code --good` shows each curated
combo's family, and `[provider] family` picks one for a custom model or an
off-registry combination without needing `--experimental`. The value must
be a single relative filename component (`local-coding`, `glm`, and so on;
letters, digits, `_`, `-`, `.`; path separators, `..`, and absolute paths
are rejected) and is stored lowercase. Built-in names keep their built-in
behavior; a custom name uses the generic `other` tools and wire fields but
its own prompt file. For example, a local OpenAI-compatible endpoint:

```
[provider]
name = "local-coding"
url = "http://localhost:11434/v1"
key = "local"
family = "local-coding"
models = "my-coder other-coder"
```

with a prompt in `.3code/local-coding.txt` gives both models on that
provider the same custom prompt. If the file is absent, they fall back to
the generic `other` prompt rather than failing to start. When an override
matches, startup announces it on stderr, and `:prompt` shows the exact
prompt in effect. The wizard's optional family prompt sets `family` for a
local server; `key` may be omitted for a local/LAN url.

Two placeholders are substituted into the file: `{{credit}}` (the
provider credit line) and `{{skills}}` (the discovered skill catalog).
A file without them runs without those sections.

An override takes effect in new sessions; a running session keeps its
prompt until restart or profile change.

## Images

Vision-capable models can see images. Three ways to get one in front of the
model:

- **Paste**: Ctrl+V (or Alt+V) a screenshot or a copied image file, or drop an
  image file on the terminal window. See [Pasting an
  image](#pasting-an-image) for the details, limits and platform notes.
- **Attach**: put `@mockup.png` in your prompt. The image rides the message
  as an image block (not 64 KB of inlined binary), the echo shows
  `@mockup.png 🖼`, and the model answers about what it sees.
- **Read**: the model calls `read` on an image path — e.g. to inspect its own
  rendered output — and the image rides the next message. The tool result is
  a one-line text receipt
  (`image logo.png 1920x1080 PNG -> delivered 1280x720 JPEG; attached below`),
  the transcript shows `· read img logo.png 1920x1080 -> 1280x720`, and the
  follow-up message carries the pixels.

Which models can see: the ones `--good` marks as `(vision)`. The mark
is a property of the model identity, not the hosting: every curated row
of a vision-capable model carries it, and `visionIdentity` (in
`prompts.nim`) folds routing, quantization and abliterated lanes
(`-free`, `-uncensored`, `-cyber`, `-nvfp4`, `-fp8`, `:free`) onto their
base weights. A test enforces the agreement, so a newly added hosting of
an already-marked model cannot start out blind. The mark is earned: a
real image probe or the provider's own image-input capability. Across
the curated catalog that covers
Gemini 3 and Gemini 4 (`carbon`, `neon`, `hydrogen`, `argon`), Grok, the
GPT chat line, GLM-5.4 and GLM-5.3-Flash (including the uncensored and
free lanes), DeepSeek V4.1 Flash (the base alias, `-1017`, `-1214`,
`-uncensored`, `-cyber`, plus `v4-flash-vision-exp`), Meta Muse, Kimi K3
/ K3.1 Pro, MiniMax-M4, Qwen4-Max, the Qwen3.5/3.8 line, Tencent Hy4,
Mistral Large 4, Mistral 5 Flash / Nano, Gemma 4, and Nemotron 3.5
Super VL. Two exceptions stay off:
nebius, whose proxy rejects image parts outright, and the claude line,
whose Anthropic Messages wire path has no image translation yet.

DeepSeek V4/V3 text ids (`deepseek-v4-flash`, `deepseek-v4-pro`, `v3.2`,
`deepseek-chat`) are text-only weights; `[params] vision = "on"` opts an
unmarked model in once you have probed it, or `"off"` revokes a curated
row:

```
[params]
provider = "sference"
model = "deepseek-ai/DeepSeek-V4.1-Flash-1017"
vision = "on"
```

Nothing fails quietly either way: on a model without vision, `@x.png` and
`read x.png` both fail with a hint naming a model that has it.

Delivery is budgeted, not original: images are re-encoded once to JPEG q85
inside a 1280 px box and a 190 KB base64 budget, with a quality-then-scale
ladder shrinking further until it fits. The delivered bytes are written
under the session's image dir and
re-used verbatim, so a resumed session re-sends identical bytes and the
provider's prompt cache stays hot. At most 3 images attach per message and 4
per turn; repeated reads of the same image count as flailing.

Session files store `image <path> <sha1>` records, never base64. On resume
the image re-embeds from disk when file and checksum still match; otherwise
it becomes an `[image stale: name]` note. Compaction collapses old image
blocks to `[image WxH]` text notes — summaries never carry image blobs.

Resizing for the budget ladder uses ImageMagick (`magick` or `convert` on
`PATH`, on any OS including Windows) or, on macOS, `sips`. Without a resizer
installed, small originals under the 190 KB budget pass through unchanged
and larger ones fail with an install hint.

### Pasting an image

Three ways to get an image into the prompt without typing a path:

- **Ctrl+V / Alt+V** reads the clipboard through 3code itself, in priority
  order: an image on the clipboard, then a file reference a file manager put
  there (a Finder copy, an X11 or Wayland `text/uri-list`), then ordinary
  text.
- **Drag and drop** a file onto the terminal window, or paste a quoted path.
  The terminal delivers it as a bracketed paste, and 3code recognizes it when
  the whole payload is one local image path (a path with spaces needs its
  quotes, in the form your shell would accept).
- **Copy the file** in your file manager and press Ctrl+V: the copied file
  reference attaches as the same token.

An attached image shows as `[Image #N]` at the caret, numbered in the order
you attached it. The label is metadata, not text: Backspace or Delete
removes the whole token, word motion and selection treat it as one unit,
cut, undo and redo keep its identity, and what reaches the model is the
image blocks plus your words (`@file` images first, then pasted ones in
editor order). Typing or pasting the literal characters `[Image #1]` is plain
text and attaches nothing.

Format is decided from the bytes, never the file name: PNG, JPEG, GIF, WebP
and BMP are recognized whatever the extension says, and anything else stays
text. Limits: 16 MiB per image, 32 attachments in one draft, and three
images per message combined with `@file` mentions; the model must also be
able to see images. A prompt that cannot be delivered is refused without
losing the draft: the text and the `[Image #N]` tokens stay in the editor, no
request goes out, and a line above the prompt says why (`this model cannot
see images`, `one message carries at most 3 images`, `image #1 could not be
encoded: ...`). Notices such as `clipboard is unavailable`, `clipboard is
empty`, `clipboard read timed out` or `image not attached: <reason>` mean
something was not captured; the draft and the clipboard are left as they
were.

The delivered bytes are stored with the session (`<session>.img/`, content
addressed) and resume re-sends the same bytes. An *unsent* image belongs to
the running process only: prompt history and the resume draft record your
words without the token, so a recalled prompt never claims an image that is
gone.

#### Platform notes

- **Helpers**: 3code reads the clipboard by running the platform helper.
  Linux: `wl-paste` (wl-clipboard) on Wayland first, then `xclip`, then
  `xsel` for text only. macOS: the native pasteboard through `osascript`
  (JXA), using `pngpaste` when it is installed. Windows: PowerShell in STA
  mode (`powershell.exe`), and `powershell.exe` from WSL2 for the Windows
  clipboard. Writing to the clipboard uses OSC 52, which needs no helper.
- **Windows Terminal**: it binds Ctrl+V to its own paste, so that key never
  reaches 3code as a chord; its paste is text and arrives as a bracketed
  paste, which is also how a path dropped on the window arrives. Use
  **Alt+V** there to make 3code read an image or a copied file from the
  clipboard itself.
- **macOS Option**: Option+V either sends Alt+V (with Option as Meta) or
  composes `√`. Both paste: a raw `√` keystroke is treated as Alt+V. Inside a
  bracketed paste, or after Ctrl+Q, it stays a literal `√`.
- **SSH**: the clipboard 3code reads is the clipboard of the machine it runs
  on. Over SSH that machine has no display and no helper, so Ctrl+V reports
  `clipboard is unavailable (no helper or display)`. Your terminal's own
  paste still reaches the remote 3code as text, and a pasted local path can
  only attach when that path exists on the remote host. An image on your own
  machine's clipboard cannot cross SSH, because the terminal only sends text.
- **Alacritty**: dragging a file onto the window inserts nothing, because
  Alacritty has no drop-to-path insertion. Copy the image itself and press
  Ctrl+V, or paste its quoted path as text.

## Sessions

List the 20 most recent sessions for the current directory:

```
3code --list
# or
3code -l
```

Resume the latest session:

```
3code --resume
# or
3code -r
```

A number counts back through the sessions of this directory in the order
`--list` shows them (latest first): `-r0` is the latest (the same as a
bare `-r`), `-r1` the one before it, `-r4` the fifth latest:

```
3code -r1
```

The positions are the same ones `:resume 1` accepts inside a session.

Resume a session by ID (any value-taking option accepts the value
attached, `=`/`:`-separated, or space-separated):

```
3code --resume=abc123
# or
3code -r abc123
3code -rabc123
3code -r:abc123
```

A unique prefix of an ID works too (`3code -r 2026` resumes the one
session of this directory started in 2026), and so does a session name:

### Naming a session

Timestamp IDs are hard to remember, so a session can carry a name. From
inside the session:

```
:rename Feature xyz
```

names it; bare `:rename` shows the current name and `:rename off` clears
it. Named sessions list with the name quoted next to the ID in
`:sessions` and `--list`, and both `:resume Feature xyz` and
`3code -r "Feature xyz"` find it by name (quote names containing spaces
on the command line). Names are matched case-insensitively within the
current directory's sessions, exactly before by prefix; several matches
are an error that lists the candidates, never a silent pick. The name
lives in the session's `.3log` (the session record's body), so it
survives copy and move with the file and `--find` matches it like any
other content.

The name is session identity, not display chrome: the terminal tab title
(`:tab-title`) is a separate feature and a rename does not touch it.

Or, without restarting, from inside a running 3code: `:resume` lists this
directory's sessions, `:resume abc123` swaps the running REPL onto that
session (state, locks, and profile move with it) and replays the whole
prior conversation into your scrollback, the same rows a startup `-r`
paints, below the command's own output. `:resume 1` takes a position in
that listing the same way `-r1` does.

Sessions are listed and searched per working directory by default, so
unrelated projects stay out of each other's history; `-a` opts out of the
scoping for both. Provider prompt caches may expire before a saved session
does. The session will still resume, but its old context may no longer get the
cache discount.

A resumed session replays the full prior conversation into your scrollback
(the same `❯`/`●`/tool banners, receipts included) so you land back in
context, and the history is re-sent byte-identically to the provider, which
keeps the prompt cache hot: a resume usually costs cached-input prices on
everything before your new prompt.

Session files are ordinary JSON under 3code's data directory and are
created readable only by your user (mode 0600 on POSIX). Also note that
3code refuses to run as root: it executes the shell commands the model
proposes, and root blast radius is unacceptable. Run it as your normal
user (`allow_root = on` in `[settings]` overrides, for containers).

### Session and directory locks

Only one 3code process may edit a given session or work in a given
directory at a time; a second one dies with an "already open in another
running 3code process" message naming the holder's pid (and session).
The claim is a kernel-level exclusive lock held open for as long as the
process runs, so a crash or kill -9 releases it instantly: the next
start takes the session or directory back, with nothing to delete.

The small lock files under `$TMPDIR/3code/lock` and
`$TMPDIR/3code/dirlock` are kept after use so the kernel lock always
refers to a stable file; they carry no secrets (owner-only permissions)
and need no manual cleanup.

Version mixing: a lock held by an old (pre-kernel-lock) 3code release is
still refused by a new one via the pid line it wrote, and the reverse —
but two releases cannot be made fully mutually exclusive through
advisory locking alone. Don't run mixed old/new 3code versions against
the same session or directory.

## Snapshots

A snapshot is an isolated working copy of the tree you are in, kept under
`.3code/snaps/<name>/`. Ordinary tools run in the copy — shell commands,
`write`, `patch`, `:!` — while the parent tree stays untouched. `:snap
apply` later merges the snapshot's edits back into the parent three-way
and returns the same conversation to the parent; `:snap drop` discards
the copy.
The session itself moves: the same process, the same `.3log`, the same
prompt state, one conversation continuing in the copy.

Nothing needs configuring to start. `.3code/` stays committable, and the
snapshot store is fenced from version control by its own
`.3code/snaps/.gitignore` (containing `*`) and `CACHEDIR.TAG`, so working
in it never adds noise to `git status`.

### Entering a snapshot

Three ways in, all rooted at `.3code/snaps/<name>/` under the directory
you start from:

- **In the session: `:snap NAME` (or `:snap!`).** `:snap NAME` creates
  or reopens that snapshot and moves the running conversation into it;
  `:snap!` takes the next free auto name (`a`, `b`, ... `z`, `aa`, ...).
  The parent directory lock is released and the snapshot's lock taken in
  the same transition, so a second 3code process may work in the parent
  while this one works in the copy. Bare `:snap` creates nothing: it
  reports the snapshot the session is in —

  ```
  ❯ :snap
  snap 'alpha' (created 5m ago)
    title:  wire the cli list
    path:   /home/you/proj/.3code/snaps/alpha
    parent: /home/you/proj
    :snap apply merges it back, :snap drop discards it
  ```

  and outside a snapshot it lists what this tree has to reopen
  (`not in a snapshot; this tree has 2 snapshots:` followed by the
  `3code snap -l` rows).
- **From the shell, named: `3code snap NAME` or `3code -s NAME`.**
  Creates the workspace on first use and starts the session in it,
  printing `snap 'NAME' created; working in <path>` — the notice `:snap
  NAME` prints. Reusing the name prints `Continuing existing snap
  'NAME' (created <age> ago)` and keeps its edits and creation time;
  `cd .3code/snaps/NAME && 3code` identifies the same workspace and
  prints the same notice. The process locks `.3code/snaps/NAME` — the
  directory it will run in — and not the directory you started in, so
  several 3code processes can share one tree as long as each uses a
  different snapshot. `--snap NAME` is the long form of `-s`.
- **Lazily: bare `3code snap`.** Nothing is created up front. Turn 1's
  instruction asks the model to open its reply with
  `<snap name="NAME" title="WHAT" />`; 3code strips the tag from the
  display and the `.3log`, creates the workspace under that name (or the
  lowest free auto name if the tag is missing, malformed, unsafe or
  already taken) and enters it before any tool call of that turn runs.
  A one-shot prompt with a lazy snap needs the `--` separator, because
  the first bare word after `snap` is the snapshot's name:

  ```
  3code snap -- "add the feature"
  ```

  Until the workspace exists, bare `3code snap` holds no parent
  directory lock, and `-r` / `-l` / `-f` refuse rather than showing the
  parent's history (`3code: no saved sessions for a new snap`).

### Listing snapshots

`3code snap -l` (also `-s -l` and `-l -s`) lists the snapshots this tree
has, newest first, one row per workspace, shaped like `-l`'s session
list:

```
$ 3code snap -l
    beta  "wire the cli list"   (created 2m ago)
  * alpha                        (created 3d ago)
```

The name is what `3code snap NAME` reopens, the quoted title comes from
the `<snap name= title= >` tag, and the mark `*` is the snapshot this
process sits in (from inside a snapshot the parent's store is listed).
`-l` with a name (`3code snap NAME -l`) still lists that snapshot's
sessions, and bare `-l` lists this directory's sessions.

Names are 1-20 characters of `a-z`, `0-9` and `-` (matched
case-insensitively and stored lowercase; leading/trailing `-`, the `:snap`
verbs `apply` and `drop`, and Windows device names such as `con` or `nul`
are refused). Only an explicit name
reopens an existing snapshot — an auto name always allocates a fresh one.
`:snap NAME` and `:snap!` refuse inside a snapshot (`snap: already in
snap '<name>'`), during an active turn, while a goal or cybernetic mode is
armed, and while an unnamed pending snap waits to be named; the bare
`:snap` query answers in all of those. `:sn` is the shortest unambiguous
prefix for `:snap`.

<!-- verified: lazy-entry -->
```
❯ create lazy.txt
● I'll write lazy.txt in the new snapshot.
...
● Wrote lazy.txt inside the snapshot.
❯ :snap drop
snap 'lazy' discarded; working in /home/you/proj
```

The `<snap ... />` tag never reaches the screen or the `.3log`. From the
shell, the same lazy entry is one command:

<!-- verified: lazy-cli -->
```
$ 3code snap -- "create cli.txt"
● I'll write cli.txt.
...
● Wrote cli.txt inside the snapshot.
```

### What gets copied: selection policy and ignore flags

The copy is a complete, byte-exact capture of the files selected from the
parent: every selected file's before-bytes land in
`<snap>/.3code/snapshot/` (the merge base) and are copied again as the
working tree of `<snap>/` — real copies, never hardlinks to the parent,
with executable bits preserved. Symlinks and special files are skipped,
`.3code/` is never selected, and there is no per-file or total size
budget; only a tree past 20,000 entries is refused (`snap: tree has too
many files to snapshot`). The workspace carries its own `.3code/` state:
`manifest.json` (name, title, created time, parent, selection policy,
base reference), the base, and its own goal and sub stores.

Selection is a single ordered policy, last match wins across tiers and
deeper directories win inside a tier:

1. global defaults (`~/p/nimignore` when present, else the built-in
   list: `.git/`, `.hg/`, `node_modules/`, `__pycache__/`, `target/`,
   `nimcache/`, `.nimcache/`, `.3code/`);
2. nested `.ignore` files;
3. nested `.gitignore` files (skipped entirely with `--no-gitignore`);
4. the alternate ignore file named by `--ignore-file PATH`
   (root-scoped, read after `.gitignore`);
5. the legacy `.3code/ignore`, then the committable `.3code/snap`
   overrides.

`.3code/` is excluded at every depth by the evaluator itself: no rule,
reinclusion included, selects it. The `.3code/snap` override file is a
conf file whose `[ignore]` section takes `exclude = PAT`, `include =
PAT` (the same as `!PAT`) and bare gitignore-style lines; lines before
any header also count as `[ignore]`, so other settings need their own
`[section]`. Entries are kept in file order:

```
[ignore]
exclude = *.tmp
!keep.log
```

The two ignore flags belong to snapshot entry on the command line
(`3code snap NAME --no-gitignore`, `3code snap NAME --ignore-file
EXTRA`):

<!-- verified: ignore-flags -->
```
$ 3code snap default -- "check selection"
$ ls -A .3code/snaps/default | grep -v '^.3code$'
.gitignore
app.txt
notes.txt
$ 3code snap nogit --no-gitignore -- "check selection"
$ ls -A .3code/snaps/nogit | grep -v '^.3code$'
.gitignore
app.txt
debug.log
notes.txt
$ 3code snap alt --ignore-file .3code/alt-ignore -- "check selection"
$ ls -A .3code/snaps/alt | grep -v '^.3code$'
.gitignore
app.txt
$ 3code snap includelog -- "check selection"
$ ls -A .3code/snaps/includelog | grep -v '^.3code$'
.gitignore
app.txt
debug.log
notes.txt
```

(`draft.tmp` is excluded by `.3code/snap`; `debug.log` is excluded by
`.gitignore` unless `--no-gitignore` is passed; `.3code/alt-ignore`
excludes `notes.txt`; adding `!debug.log` to `.3code/snap` re-includes
it because the override tier is evaluated last, while `!.3code` cannot
select the store.) The resolved policy is persisted in the manifest, so
later edits to `.gitignore` or `.3code/snap` do not change what `:snap apply`
selects for an existing snapshot; create a new snapshot to pick up the
edit.

### Sessions inside a snapshot

Every snapshot is its own directory with its own session history. `-r`,
`-l` and `-f` inside a snapshot see only that snapshot's sessions; the
parent's sessions are never offered or resumed from inside the copy, and
snapshot sessions never show up in the parent's listings. `3code snap
NAME -r` resumes the snapshot's latest session, `3code snap NAME -r --
"prompt"` resumes and runs the prompt, and `cd .3code/snaps/NAME &&
3code -r` does the same after direct entry. A bare `3code snap -r` has no
workspace to resolve against and refuses:

<!-- verified: resume -->
```
$ 3code snap alpha -l
Continuing existing snap 'alpha' (created <age> ago)
    <id>   (2 msgs)  start alpha work
$ 3code -l
3code: no saved sessions for /home/you/proj
$ 3code snap -r
3code: no saved sessions for a new snap: name it to resume history (3code snap <name> -r)
$ cd .3code/snaps/alpha && 3code -l
Continuing existing snap 'alpha' (created <age> ago)
    <id>   (2 msgs)  start alpha work
$ 3code snap alpha -r -- "follow up in alpha"
Continuing existing snap 'alpha' (created <age> ago)
...
● resumed <id>
❯ start alpha work
● Noted alpha work.
❯ follow up in alpha
● Follow-up reply inside alpha.
```

`-r` without a snap prefix in the parent lists and resumes the parent's
own sessions; the snapshot's stay out of sight.

### Applying a snapshot

`:snap apply` plans a deterministic three-way merge over base (the captured
before-bytes), snapshot (the copy as it is now) and parent (the tree as
it is now):

- parent-only edits, additions, deletions and type changes are
  preserved untouched;
- changes that already agree converge with nothing to do;
- identical and disjoint text hunks merge automatically;
- conflicting text hunks go to the provider for one toolless side call
  that answers only `RESOLVE <hunk-id> snap|parent` decisions — never
  file bytes. 3code reconstructs the candidate locally and prints a
  proposal; nothing is written and no parent lock is taken until you
  approve with `:snap apply yes`. An overlapping cluster whose two sides
  spell out the same text is not a conflict at all: with only one possible
  resolution, the span merges and `:snap apply` returns to the parent with
  no proposal and no confirmation;
- binary, type, add/add, edit/delete, delete/edit and mode conflicts are
  refused before any call (`snap apply: unsupported conflict(s): ...`), never
  guessed.

The commit runs under the parent directory lock, keeps that lock across
the return, and then retires the snapshot directory through the same
path as `:snap drop`. The conversation, `.3log`, prompt state and pending
draft all stay with you. A busy parent refuses with nothing applied:

```
snap apply: directory "/home/you/proj" is already open (pid ..., session ...)
in another running 3code process. ... (nothing applied; retry :snap apply
when the parent is free)
```

Parent drift between plan and commit replans and revalidates; only when
the conflict set itself changed does it ask for approval again.

Here is the whole loop on a Git fixture (commit a project, start a
session, enter a snapshot, edit in the copy, edit the parent in
parallel, apply, and keep prompting in the same session):

<!-- verified: worked-example -->
```
❯ :snap feature
snap 'feature' created; working in /home/you/proj/.3code/snaps/feature
❯ change line two and add feature.txt
● I'll change line two and add feature.txt in the snapshot.
...
● Updated app.txt inside the snapshot.
# in the parent tree, from another terminal:
$ printf 'line one\nline two-parent\nline three\n' > app.txt
$ printf 'parent only\n' > parent_only.txt
...
❯ :snap apply
proposed resolutions:
  app.txt
    hunk app.txt#1 (base line 2) -> snap
  base:
    |line two
  snap:
    |line two-feature
  parent:
    |line two-parent
    candidate: 37 bytes, sha1 fb0a14027dd896bdc04b621e1fc5c421b571b97e
apply these resolutions? run :snap apply yes to approve (nothing changed yet)
❯ :snap apply yes
snap 'feature' applied (2 files); working in /home/you/proj
❯ anything else?
● Post-apply follow-up in the parent.
$ git status --porcelain
 M app.txt
?? feature.txt
?? parent_only.txt
$ git diff
diff --git a/app.txt b/app.txt
index 0c2aa38..c18a436 100644
--- a/app.txt
+++ b/app.txt
@@ -1,3 +1,3 @@
 line one
-line two
+line two-feature
 line three
```

The diff carries only the intended parent edits: the snapshot's `app.txt`
hunk merged and its `feature.txt` addition landed, the parent's own
`parent_only.txt` addition survived, and nothing from the snapshot store
appears in `git status` (`.3code/snaps/.gitignore` keeps it out). The
same session is still usable afterwards — the follow-up reply landed in
the original `.3log` and the session lists under the parent's history.

#### Busy retry

Another 3code process working in the parent holds the parent directory
lock; `:snap apply` refuses without touching anything, and the same command
succeeds once that process exits:

<!-- verified: busy-retry -->
```
❯ :snap retry
snap 'retry' created; working in /home/you/proj/.3code/snaps/retry
❯ edit busy.txt
● Editing busy.txt in the snapshot.
...
● Edited busy.txt inside the snapshot.
❯ :snap apply
snap apply: directory "/home/you/proj" is already open (pid <pid>, session <id>) in another running 3code process. Lock file: /tmp/3code/dirlock/<lock> (last modified <time>). If no 3code is running, the lock is stale and the pid check failed — delete it: /tmp/3code/dirlock/<lock> (nothing applied; retry :snap apply when the parent is free)
# the other 3code exits, then:
❯ :snap apply
snap 'retry' applied (1 file); working in /home/you/proj
$ git status --porcelain
?? busy.txt
```

#### Failed cleanup and recovery

A committed apply is marked inside the workspace before cleanup starts
(`<snap>/.3code/applied`), so a retry can only finish cleanup and can
never replay the merge. When removal fails, the session is already back
in the parent and the message names the retained directory:

<!-- verified: cleanup-recovery -->
```
❯ :snap recover
snap 'recover' created; working in /home/you/proj/.3code/snaps/recover
❯ write recover.txt
● Writing recover.txt in the snapshot.
...
● Wrote recover.txt inside the snapshot.
$ chmod 500 .3code/snaps/recover
❯ :snap apply
snap apply: snap 'recover' committed, but cleanup remains at /home/you/proj/.3code/snaps/recover: Permission denied
Additional info: /home/you/proj/.3code/snaps/recover/recover.txt (reopen with :snap recover and run :snap drop to finish cleanup)
$ chmod 700 .3code/snaps/recover
❯ :snap recover
continuing existing snap 'recover' (created <age> ago)
❯ :snap apply
snap 'recover' already committed; cleanup complete; working in /home/you/proj
$ git status --porcelain
?? recover.txt
```

After the permission is fixed, `:snap recover` reopens the retained
workspace and `:snap apply` reports `already committed; cleanup complete`
without merging anything again; `:snap drop` finishes the same cleanup when
you would rather discard it. If the retained directory was damaged so
that it no longer validates, `:snap recover` refuses (`could not reopen
snap 'recover'`) and the reported path can be removed manually.

#### Discarding a snapshot

`:snap drop` stops and reaps session-owned child processes, releases the
snapshot lock, moves the session back to the parent (taking and keeping
the parent lock), and removes only this snapshot's directory. The parent
tree is byte-identical afterwards:

<!-- verified: discard -->
```
❯ :snap scratch
snap 'scratch' created; working in /home/you/proj/.3code/snaps/scratch
❯ write scratch.txt
● Writing scratch.txt in the snapshot.
...
● Wrote scratch.txt inside the snapshot.
❯ :snap drop
snap 'scratch' discarded; working in /home/you/proj
$ git status --porcelain
```

A busy parent leaves the session safely in the snapshot (`snap drop: ...
(still in snap '<name>')`); retry `:snap drop` once the parent is free. A
removal failure after the session moved back reports the retained path:
`snap drop: snap 'NAME' discarded, but cleanup remains at <path>: <error>`.

### Applying and dropping from the shell

Both verbs work without a session, using the `3code` command. The
snapshot is the one the current directory is inside, or the one named:

```
$ 3code snap apply [yes] [NAME]     # merge back into the parent, retire it
$ 3code snap drop [NAME]            # discard it
```

`NAME` defaults to the snapshot the invocation directory sits in, so
`cd .3code/snaps/alpha && 3code snap apply` and
`3code snap apply alpha` from the parent tree both work. `3code snap
apply` is the approval: a hunk resolution that had a choice is printed as
the proposed resolutions it applied, and nothing else is asked (`yes` is
accepted for symmetry with `:snap apply yes`). Exit code 0 means the
snapshot was merged (or discarded) and retired; a refusal (busy parent, a
conflict with no provider configured, an unsupported conflict kind) exits
nonzero and leaves the parent untouched, the snapshot intact.

### Goal store upgrade

Goal mode's verifier baseline and prompt live in the goal store:
`<store>/goal/prompt` and `<store>/goal/baseline/`. (With `dirconfig =
user` the store is the per-user directory store, so both follow it; a
snapshot's own goal store is always in-tree at
`<snap>/.3code/goal/`.) Goal mode itself is transcript state — arming a
fresh goal writes nothing, and a root `goal.md` left on disk arms
nothing. The old layout is still read, and the first goal arm upgrades
it in place, crash-safely (the text is staged in `goal.prompt.tmp`, the
baseline copy in `goal/baseline.tmp`, and legacy files are removed only
after the new copies are complete; an interrupted upgrade stays readable
and finishes on the next arm):

- the legacy `.3code/goal` prompt file becomes `.3code/goal/prompt`;
- the legacy `.3code/snapshot/` mirror becomes `.3code/goal/baseline/`.

A goal armed *inside* a snapshot keeps its baseline at
`<snap>/.3code/goal/baseline/`; `<snap>/.3code/snapshot/` is the
snapshot's merge base and is never treated as a legacy goal mirror.
Disarming or re-arming cleans up only `goal/baseline/`.

<!-- verified: goal-upgrade -->
```
$ find .3code -maxdepth 3
.3code/goal
.3code/snapshot/app.txt
❯ :goal finish the snapshot work
⚑ finish the snapshot work
...
● goal work started
❯ :goal abort
...
goal cancelled
$ find .3code -maxdepth 3
.3code/goal/baseline/app.txt
.3code/goal/prompt
$ cat .3code/goal/prompt
finish the snapshot work
```

### Platform notes

Snapshots work on Linux, macOS and Windows; deep Windows paths use
extended-length paths for snapshot I/O. The interactive REPL contract for
`:snap`, `:snap apply` and `:snap drop` is exercised by the Linux PTY suite; that
tty test is unavailable on macOS and Windows (see
`docs/windows-testing.md`), where the core suites
cover the same commands and entries instead.

## Attach, detach, and the orchestrator

A running interactive session can be observed and driven from another
terminal without tmux or mpx:

```
3code attach -l          # list live sessions
3code a <prefix>         # attach to one (a bare `3code a` picks among several)
```

The viewer mirrors scrollback and live output, sends prompts back to the
session, and leaves with `:q` or Ctrl-D without affecting the session.
Ctrl-C cancels the remote turn instead of killing the viewer. `:detach` hands
the session off and exits the direct process: on POSIX a connected local
viewer is promoted in place into the new direct session (same terminal and
PID), while any other viewers reconnect to it; with no local viewer a
detached headless `3code --rpc --resume` keeps the work alive. `3code detach`
does the same from a script.

The optional orchestrator adds a fleet layer and survives reboots:

```
3code o install          # systemd --user / launchd unit
3code o status
3code o new ~/proj       # spawn a managed durable session
3code o pair             # URI + ASCII QR to pair another machine
3code o join '3code://pair?...'
3code o peers
```

Stopping or crashing the orchestrator never affects running sessions. Each
interactive session also exposes the hardened loopback RPC by default; opt
out with `--no-rpc` or `[settings] rpc = off`. Tokens are written `0600`
under a `0700` directory, and requests with browser `Origin` headers or
non-loopback `Host` headers are refused. See the reference manual for the
full endpoint list and security model.

## Notifications and auto-update

When a turn ends, 3code can fire a desktop notification, useful when you
switched to a browser while a long turn grinds. It is on by default where
supported; toggle it with `:notify on|off` or the `notify` setting. On
Termux there is no notification service, so the setting does nothing.

The terminal tab title also reports state: a `3code` brand plus a spinner
glyph while a turn runs, then a checkmark (or an ✗ when you cancelled)
when it ends. The project directory rides along for wide tabs. Toggle it
with `:tab-title on|off` or the `tab-title` setting.

Prebuilt binaries self-update in the background: a detached worker checks
GitHub releases at most every four hours, downloads the flat release archive,
verifies it against `SHASUMS256.txt`, and atomically swaps the running binary
in place for the next launch — even if you renamed the executable (for
example `3code-09`). One dim line (`· updated to v...`) on the first launch
after a swap is the whole visible footprint. Source builds do not self-update
by default (what you built should not quietly replace itself); the
`auto-update` setting overrides the default either way. Both settings are
covered in [settings in the reference](reference.html#settings).

Pre-release builds also publish from CI as `main` builds
(`https://3code.capocasa.dev/main/builds/`) and `dev` channel builds
(`https://3code.capocasa.dev/dev/builds/`, unsigned on Windows) alongside
their `.sha256` checksum files; `-v` / `:version` prints the branch and
commit provenance of any non-tag build.

## Context management

`:clear` starts a new conversation with the same provider and model:

```
:clear
```

`:clear` also arms a follow prompt: `:clear <text>` clears first, then sends
`<text>` as an ordinary prompt on the fresh context. Scrollback shows the
clear's divider and the `❯` prompt item below it — the typed `:clear` line
itself is not echoed.

`:summarize` replaces older turns with a generated recap. It is useful when the
task must continue but the context has become expensive:

```
:summarize
```

If the old work is no longer relevant, clear it. A fresh context is safer than
a summary of things the model no longer needs.

### Side questions (:btw)

`:btw` asks the model a side question about the conversation — "what did that
error mean?", "why did we pick the parser rewrite?" — without touching the
context:

```
:btw why did we skip the cache in that last change?
```

The command returns at once: the typed line lands in scrollback as a
`?`-led item holding the question alone (the `:btw` is plumbing, the
question is the item), and the answer runs on a background request and
lands under a dim `!` block with its own token receipt as soon as it arrives,
so the prompt never waits for it. That holds while a turn is running too: a
`:btw` typed mid-turn asks right away and its answer lands under the live
reply, so you can question the work while it happens (its tokens join the bar
once the turn rests). The request retries like a normal one (a 429, 5xx, or
empty reply backs off and goes again), and an interrupt cancels it along with
the running turn: the question then gets a dim `! interrupted by user` row
instead of an answer.

Neither the question nor the answer enters the model's wire messages: the
next turn the model sees is exactly the conversation you had before asking,
so a `:btw` costs no context window — though its burned tokens are real spend
and are added to the session ledger and token bar. Both sides are recorded in
the `.3log` as scrollback-only entries, so `3code -r` replays your `?`
questions, `!` answers, and receipts right where they landed without adding
them to the model's history. To bring the last side answer into a real prompt
later, splice it with `@?`.

The side request carries the conversation verbatim — the same system
prompt, tool roster, and history the turn itself sends — so the provider's
prompt cache stays hot and the aside bills the history at cached-input
prices, with only the question and the answer fresh. Tool use is switched
off for that one request (`tool_choice: "none"`, or `"auto"` on Meta Muse),
so the answer is always prose: the model may read the tool calls in the
history but cannot answer with a run of its own. ChatGPT subscription
profiles stream both `:btw` and `:summarize` over the Codex SSE endpoint
just like regular turns.

## Chunked mode

For a large mechanical task, ask the model to split the work into files. Each
chunk ends by calling the `clear` tool with instructions for the next one. The
model carries the plan forward and leaves the spent context behind.

Example:

```
Divide this task into 4-6 chunks in impl-N.md files.
End each file by calling clear with instructions to read the next file.
Then execute chunk 1.

Task: add test coverage to the parser module.
```

Chunked mode works best when little human input is needed, such as adding basic
tests across many modules. If the model forgets to load the next chunk, the
task was probably too difficult or the plan too vague.

## Skills

A skill is a markdown file with instructions for a class of task: how to
run a systematic debug, how to write release notes, how to behave as a
thinking partner. Skills are cheap by construction: the system prompt
carries only the file list (one bullet per skill), and the model reads a
skill file with the normal `read` tool only when the task calls for it.
Nothing is preloaded, so a skill you never use costs nothing.

Skill files are found in these directories, first match wins on a name
collision:

1. `.3code/skills/` in the project
2. `.agents/skills/` in the project (the vendor-neutral name)
3. `~/.config/3code/skills/` (your overrides)
4. `~/.local/share/3code/skills/` (built-ins, extracted by 3code itself)

The built-ins shipped today are the role skills (conversational, sysadmin,
thinking partner, writing) and task-debug-systematic.
To override one, put a file with the same name in a directory higher up
the list. To add your own, drop a `.md` file in any of those directories
with an instructive name: the filename is the trigger, so
`release-notes.md` loads when the task smells like release notes.
For heavier machinery than a skill there is a native plugin tier
(C-ABI hooks, model-facing tools, even subcommands and options on the
3code command line itself, running host-side); see
[plugins](plugins.html). A skill file plus command-line tools still
covers most of the same ground at a fraction of the context cost.

## Goal mode

Goal mode is the sturdier option for a long coding task. Arm one with
`:goal <text>` stating the goal: what must be true when the work is done,
how to verify it.

The goal lives in the session's own scrollback, not in a file: the `⚑`
kickoff message is the goal, the verifier's verdict rows are its
retirement records, and a resumed session derives the mode from the
`.3log` alone — there is no `goal.md` to write, share, or clean up, and
nothing another session or tool can do to the goal from disk.

While a goal is armed, every turn end runs a satisfaction check: a fresh
side conversation with the session's own model, given the goal text, a
summary of what the turn actually did (files, patches, commands — never the
agent's own claims), and the session change log — the net per-path record
of everything the session changed on disk, shell commands included —
judges from those inputs alone and answers with a verdict. Not satisfied,
the agent is sent back in
with the verifier's feedback. Satisfied, the goal retires — the green `✓`
row the check just painted is the whole record — and the session idles
until a new `:goal` arms the next one. The check has no
tools and no rounds: orientation is the harness's job, so the check is one
model call. And it shows its work: the verifier's reply lands in scrollback
as a quote block of its own, the verdict spoken by the leading icon alone,
a dark green `✓` for a satisfied check and a dark red `✗` for any other,
cut by an indent line in that same dark green or dark red, with the prose
rendered as markdown in the assistant's bright white and the verdict line
stripped:

    ✓ │ **this is** the
      │ verdict text

A dark green `✓` when the goal is satisfied, a dark red `✗` when it is not
(or when the goal is blocked). Nothing the harness runs is ever silent. If the
verifier determines the task cannot proceed without missing user input or an
external prerequisite (`VERDICT: BLOCKED`), it prints `Goal blocked: ...`
and retires the goal cleanly instead of looping forever. The verdict rows
are session history, not live-only paint: each one is written into the `.3log`
at the spot it was committed, so `3code -r` replays them between the reply
they judged and the `⚑` continuation that followed — a resumed scrollback
shows every check the session ran, not just the feedback text the continuation
carries. (A compaction that collapses the history drops its verify rows with
it, like any other detail of the collapsed turns.)

### Workspace snapshots

File edits from `write`, `patch`, and `apply_patch` are easy to track, but
real work also runs shell commands that generate, rename, or delete files.
While a goal is armed, 3code maintains a cross-platform workspace snapshot in
the goal store, `.3code/goal/baseline/` (an older layout under
`.3code/snapshot/` is read and upgraded on the next goal arm; see
[Snapshots](#snapshots)), so the verifier sees the true net per-path diff of
the session, shell mutations included:

- **Gitignore and worktree aware:** the tree walk applies `.gitignore`
  cascades, `.3code/ignore`, and built-in skips (`.git/`, `.hg/`,
  `node_modules/`, `__pycache__/`, `target/`, `nimcache/`, `.3code/`),
  pruning ignored directories unless a later negation rule could re-include
  files beneath them. Nested git worktrees, symlinks, and special files are
  skipped automatically.
- **Incremental and backgrounded:** arming runs on a background thread
  behind an ephemeral `Snapshotting...` status line (cancellable with
  `Ctrl+C` or `Esc`), skipping files whose `(mtime, size, inode)` have not
  changed. After each bash command, 3code re-walks the tree, matches renames
  by file identity, and folds net diffs with `nimdiff`.
- **Bounded:** workspaces past 20,000 files or 512 MB refuse snapshotting
  with a notice and fall back to tool-write tracking instead of stalling.
  When the goal retires, `.3code/goal/baseline/` is cleaned up automatically
  (the goal prompt and a snapshot's merge base are never touched).

### Verifier models

The check can also run on a dedicated verification-class model:

```
:verifier                 show the verifier setting
:verifier list            list the verification-class models you can use
:verifier jev-latest      run every goal check on that model
:verifier off             back to the session model (the default)
```

Verification-class models are decision models — TypeSafe's Jev (served
through OpenRouter, so an existing OpenRouter key covers it) is the curated
one. A decision model does not write prose: it answers typed questions
(yes/no with a calibrated probability, pick-one-of-N) in a single forward
pass, which makes a check per turn end cheap enough to run always. The goal
check asks it two questions — is the goal satisfied, and what is the most
important gap — and turns the answers into the same verdict/feedback the
text verifier produces: `p(satisfied)` at or above 0.75 confirms the goal,
anything else sends the agent back in with the gap as its direction. The
decision lands in scrollback as an item in the verdict's own color with
the model's own numbers, exactly like a text check.

These models never appear in ordinary model lists (`:model`, completion,
the provider wizard): they cannot run a turn, they only judge one, so
`:model jev-latest` refuses and points here. Any ordinary model works as a
verifier too (`:verifier glm-5.3-flash` on the current provider) — that
check is the regular text side call, just on the named model instead of the
session's. `verifier off` is exactly the behavior from before verifier
models existed: the session model checks itself. The selection persists in
the config (`[settings] verifier_model = "openrouter.typesafe/jev-latest"`,
plus `verifier = "off"` only while disabled), and the welcome block grows a
`verifier` line naming the active verifier so the state is visible at a
glance. A verifier that stops resolving (provider removed, key gone) is
skipped with a visible note — the check falls back to the session model
rather than going silent.

Arming starts work immediately: `:goal <text>` lands the kickoff in the
conversation and runs the kickoff turn with no echoed command line and no
receipt — the kickoff item is the arm's whole announcement, and repeating
the goal text above it would say it twice. The kickoff speaks as one
scrollback item — the `⚑` flag plus the goal text alone. Work also starts
on its own when you reopen a session whose goal is still open: `3code -r`
lands the kickoff again and runs its turn, so a goal you left unfinished is
picked up the moment you come back. It does not start on its own after you
cancel a turn (your stop stands until you prompt again) or after a satisfied
check (the goal is retired). Each turn end runs the check; the
verifier's reply is the whole display, a markdown quote block cut by a
indent line in the same green or red and led by a dark green `✓` or
dark red `✗` over bright-white prose (the verdict line itself is
stripped; a failed or unreadable check shows the same dark red `✗`
row). A satisfied verdict
retires the goal; an unmet one sends the agent back in: the feedback
lands as a `⚑` row and the next turn starts on its own, no key pressed.
`:goal cancel` (or `:goal!`) cancels the active goal — a dim `⊘` row is
the retirement record (`:goal new <text>` is the balking synonym that
refuses a live goal, `:goal! <text>` replaces it, bare `:goal` shows
it, `:goal edit` revises the text in `$VISUAL/$EDITOR` through a scratch
copy — even mid-turn: a changed text re-arms, an unchanged buffer is a
no-op, and an emptied one cancels). Interrupt pauses (work and check skip;
an interrupt at the turn boundary retires the mode). A failing or empty
verifier call is retried at the next turn end; the harness does not give up
on its own. A `goal.md` left in the project root by an older 3code arms
nothing — the conversation is the whole protocol now.

## No sub-agents

3code does not provide sub-agents. They use plenty of tokens, and I have not
seen enough benefit to justify the little management consultancy they form.
For parallel or long-running work, use worktrees with goal mode.

## Sandbox

The model is useful, but it does not need the run of your entire computer.
3code applies a filesystem policy to every tool call. Bash commands also enter
an OS sandbox, and host rules can fence their network access.

For rules you wrote, the sandbox is questionless: it never interrupts the
turn to ask whether a command may run. That is a deliberate trade. An agent
that asks is an agent that costs a round trip and a context refresh every
time it touches a new directory, which in practice means either an agent
that nags or an agent whose guardrails get switched off. The boundary is
enforced by the kernel (Landlock, Seatbelt, Windows restricted tokens),
decided by a policy you wrote before the turn started, and a denial is
simply a failed command the model can read and route around. The tradeoff
is that the policy needs setting up first: a couple of minutes once per
project, and after that it does not stop on trivialities.

The escape hatch is the `ask` verb, and the built-in default leans on it:
its floor rule is `ask /`, so a path the default table does not name stays
closed but grants one key away instead of failing silent and forever. An
`ask` rule denies exactly like `deny`, but when a sandboxed bash command
fails on an ask-protected path,
or a `read`/`write`/`patch`/`apply_patch` call targets one, 3code keeps the
command banner in bright white, fires a desktop notification (`Permission
needed`, when notifications are on), and shows the sandbox question below it
in magenta:

```
$ cat ~/vault/notes/x.md

▤ allow ~/vault/notes/x.md?

  Ctrl-G   :a       yes
  Ctrl-O   :f       yes, with parent directory
  ESC      :d       no

  no in 60s
```

Press Ctrl-G (or type `:a`) to
allow the denied path itself, Ctrl-O (or `:f`) for the parent directory
(omitted when the asked target is already that directory), and Esc (or `:d`)
to decline once without writing a rule. A card a read raised asks for
`read`: the read is allowed from then on, and a write to the same path
asks again instead of being denied. To grant read-only access instead of
read-write, type `:sandbox readonly @^` while the card waits (`@^` expands
to the asked path), or `:sandbox read @^` for reads only. Esc answers
the question, not the turn: the turn goes on,
and Ctrl+C is still the interrupt. The keys are the plain ones every terminal
delivers; Ctrl+1/2/4 and `Ctrl-X` then the digit stay bound to the same
answers where the terminal reports Ctrl+digit, and the written commands
always work. One press answers one card, and a draft typed while the
card waits stays in the editor untouched. Grants are written into the active
project policy file (`.3code/sandbox`), so they stick for the session and
beyond; `:d` and timeouts write no rule. No answer
within 60 seconds counts as `d`, and the failed call is never retried
without an explicit grant. That countdown is a silence detector: any
key press — a movement key, an unrelated chord, plain typing — restarts
it at the full budget, so the card only expires once you have walked
away (and `:sandbox edit` pauses it while the editor is open). The budget is
`[settings] ask_timeout_ms` (milliseconds, 60000 by default). When the rule
that denied names the granted target — the path for `a` once it widens to an
ask root (an allow for a file under a directory `ask` has to cover that
directory, or the kernel mask would keep denying the retry), the folder for
`f` — that rule flips to the grant in its own line, so a rule below it keeps
the last word. Anything broader keeps its meaning and the grant is appended
after every existing rule. The file tools ask before running (the target path
is known exactly, so there is no failed call first); bash asks after the
denial, because the blocked path only surfaces in the command's error
output (on Windows, simple literal `:!` write commands also preflight before
ACL setup). The gate itself records nothing in the tool result: a denial
reaches the model as the fence's own error, and a grant as the retried
call's ordinary result. The one exception is bash running a command a
second time: scrollback shows the policy diff receipt (`▤ -...` / `▤ +...`)
with `command rerun` below it, and the tool result opens with
`Note: Command was re-executed after user approval`. When a command succeeds
(exit 0) after an uncorroborated optional read on an ask-covered path, 3code
prints a quiet `▤ skipped <path>` row once per session instead of popping a
card. A `read` of a file that does not exist still asks (the denial
hides existence, and skipping the ask would leak exactly that under a
policy written to gate it); a skill read of an ask path asks mid-load and
commits silently when answered. An `apply_patch` with ops under several
ask roots asks once per root, before any op runs.

Use `ask` for the gray zone: paths you would probably
allow if you were watching, like a browser profile or a notes vault, where
`deny` would cost a manual policy edit and `allow` feels too broad
unattended.

In practice:

- The project directory is writable out of the box (`allow ./` is in the
  built-in default), plus the temp directories. A fresh clone needs no
  setup at all.
- The default is short on purpose: the project, the temp dirs, and
  `~/.cache` are writable, git and mercurial user config and the system
  binaries are readable, and `~/.ssh/config` plus `known_hosts` keep
  `ssh` working. Everything else - toolchain caches included - rides the
  `ask /` floor: the first build that touches `~/.cargo`, `~/go/pkg/mod`
  or `~/.npm` pops the one-key grant, and the grant settles it for good.
  Files that carry tokens (`~/.git-credentials`, `~/.npmrc`,
  `~/.cargo/credentials`) and the private keys in `~/.ssh` stay fenced
  the same way. Every rule is listed in [the built-in
  default](#builtminusin-default) below, and stacks beyond it get
  recipes in [sandbox settings](#sandbox-settings-collection). On
  Windows, git gets a seeded copy of your global config, so it works
  there too.
- Stacks you use a lot can be pre-granted with one rule so they never
  ask: maven `:sandbox allow ~/.m2/repository`, gradle `:sandbox allow
  ~/.gradle/caches`, an npm prefix like `~/.node_modules` becomes
  `:sandbox readonly ~/.node_modules` (plus `:sandbox allow ~/.npm` for
  its cache).
- Other directories need a rule. When a task will wander (a monorepo
  sibling, `~/src`, the directory where you keep checkouts), consider
  adding them broadly (`:sandbox allow ~/src`) rather than playing
  whack-a-mole one path at a time; the model reads the policy and works
  within it without asking.
- Keep backups of what the sandbox protects. The fence is there so a
  confused model cannot rewrite `~/.ssh` or dotfiles; it is not a substitute
  for version control, and `git` inside a writable project remains your
  real undo.
- Use `deny` for sensitive data you know the model should never see or
  send: `deny ./secrets`, `deny ~/.ssh/`, credentials directories. Denial is
  cheap, silent, and total (read, write, and network), so err on the side
  of denying.

Exactly one policy source is active (walking up from the working directory,
nearest first):

1. `.3code/sandbox` in the project or an ancestor directory (or the matching
   slot under `~/.config/3code/dirs/` when `[settings] dirconfig = "user"`),
   falling back to a legacy `.sandbox` in the same directory
2. `~/.config/3code/sandbox`, if you created it
3. the built-in default, held in memory

Policies do not cascade or merge. One file wins, so what is allowed remains
inspectable. A project file replaces the user file. 3code never creates the
user file; create it yourself to set defaults for projects without a project
policy.

The first `:sandbox allow`, `:sandbox readonly`, `:sandbox read`,
`:sandbox deny`, `:sandbox ask`, `:sandbox edit`, or ask-gate grant in a
directory copies the effective
policy to that directory's own `.3code/sandbox` (or updates an existing
legacy `.sandbox` in place) before changing it, never mutating an ancestor's
policy or `~/.config/3code/sandbox`. You get a complete project policy, not a
mysterious patch on top of another file.

### Policy format

A policy has one rule per line:

==============  ==============================================
Word            Meaning
==============  ==============================================
``deny``        no read, write, or network connection
``readonly``    read and execute, for paths only
``allow``       read and write a path, or connect to a host
``ask``         deny, plus a one-key approval offer when a call
                lands on it (paths and hosts)
``read``        read and execute, and a write offers the same
                one-key approval instead of a hard denial (paths
                only)
==============  ==============================================

The target type is determined by its first character:

==============  ==============================================
Start           Target
==============  ==============================================
``/``           absolute path (POSIX), or all drives on Windows
``*:\``         all drives and network shares (Windows)
``X:``          Windows drive path (e.g. ``C:\Tools``)
``\\``          Windows UNC share (e.g. ``\\server\share``)
``~``           path under the home directory (``~/`` or ``~\``)
``.``           path relative to the project directory (``./`` or ``.\``)
``$``           dynamic directory token (``$tmp``, ``$cache``, ``$repo``, ...)
letter/digit    hostname or IP address, with an optional port
==============  ==============================================

On Windows, write native Windows paths (``*:\`` for all drives, ``.\``,
``~\...``, ``C:\...``). POSIX and Git-Bash spellings (``/``, ``./``, ``~/``,
``/c/...``) are also accepted on input so pasted bash paths and shared
policies still work, though mixing styles in one file is discouraged. If you
commit ``.3code/sandbox`` to a repository shared across Windows, macOS, and
Linux, use portable ``/`` paths (``ask /``, ``allow ./``, ``~/...``).

Paths cover the whole tree: a rule for a directory covers every entry
beneath it, at any depth.

==============  ==============================================
Target          Covers
==============  ==============================================
``./``          the project directory and everything under it
``.``           the same
``/``           every directory
``/home/``      the home directory and everything under it
``/home``       the same
==============  ==============================================

With `ask /` as the floor:

```
ask /
deny ~
```

denies the home directory and everything under it. And

```
ask /
allow ~/.cache
```

opens the cache tree for reading and writing, nothing else in the home
directory.

Paths are intentionally explicit. Use `./foo` for a project-relative path. An
access word on its own means the project directory itself:

```
deny /
allow ./
readonly /var/
deny ./secrets
```

Rules are read from top to bottom and the last matching path rule wins. In this
example the whole project is writable, `/var` and everything under it is
read-only, and `./secrets` and everything under it is denied. Everything
else is denied because unmatched paths are denied by default.

Blank lines and lines beginning with `#` are ignored. An access word only has
special meaning when followed by whitespace or the end of the line, so a host
such as `deny.example.com` remains a hostname.

### Dynamic directory tokens

A path target may start with `$` and one of eight token names, bare or with
a subpath (`$cache/pip`, `$repo/build`, `$config/git`). The token is resolved
to a real directory every time the policy is parsed, so one policy works on
Linux, macOS, and Windows and follows the environment (`$TMPDIR`, the
`$XDG_*` overrides):

- `$tmp` — the temp directory the platform hands out (`getTempDir`):
  `$TMPDIR` when set (or `$TEMP`, `$TMP`, `$TEMPDIR`), else `/tmp` on
  POSIX; `%TEMP%`, normally `~\AppData\Local\Temp`, on Windows.
- `$usertmp` — the user's own temp directory (`getUserTempDir`): `$TMPDIR`,
  else `/tmp/user/<uid>` when that is a real directory owned by you, else
  `/tmp` on Linux; `/var/folders/...` on macOS; `%LOCALAPPDATA%\Temp` on
  Windows (falling back to `$tmp` when that directory is missing).
- `$config` — user config directory: `$XDG_CONFIG_HOME` or `~/.config` on
  Linux, `$XDG_CONFIG_HOME` or `~/Library/Application Support` on macOS,
  `$XDG_CONFIG_HOME` or `%APPDATA%` on Windows.
- `$data` — user data directory: `$XDG_DATA_HOME` or `~/.local/share` on
  Linux, `~/Library/Application Support` on macOS, `%LOCALAPPDATA%` on
  Windows.
- `$cache` — user cache directory: `$XDG_CACHE_HOME` or `~/.cache` on Linux,
  `~/Library/Caches` on macOS, `%LOCALAPPDATA%\Cache` on Windows.
- `$state` — user state directory: `$XDG_STATE_HOME` or `~/.local/state` on
  Linux, `~/Library/Application Support` on macOS, `%LOCALAPPDATA%` on
  Windows.
- `$bin` — user executables: `~/.local/bin` on every platform.
- `$repo` — the nearest ancestor of the working directory holding a `.git`
  entry (a directory, or a file for a worktree or submodule).

A token that cannot resolve — an unknown name, or `$repo` outside a git
repository — is skipped by the parser, so the rule is dropped rather than
widened, and `:sandbox allow $bogus` reports an error instead of writing a
dead line. `:sandbox` keeps the token the way you spelled it
(`allow $cache/pip` stays portable), while deduplication still compares the
resolved path, so `:sandbox deny ~/.cache/pip` flips that same line.

On macOS `$tmp` and `$usertmp` are both the per-user `/var/folders/...`
directory that `$TMPDIR` names (falling back to `/tmp` when it is unset); the
built-in policy grants both, so compilers write to their native `$TMPDIR`,
while `/tmp` (which canonicalizes to `/private/tmp`) and `/var/tmp` stay
writable for tools that hardcode a temp path.

### Built-in default

The default is a plain text table in the source, one literal block per
OS, so it is as inspectable as any policy file:
[src/threecode/defaults.nim](https://github.com/capocasa/3code/blob/main/src/threecode/defaults.nim).
It changes only through ordinary commits.

OS baseline paths (system binaries, shared libraries, system config, and
required device nodes) live directly in this policy instead of being
silently auto-added by `sandwall`. What you see in the policy is the exact
set enforced by both the in-process file tools and the OS sandbox: removing
a baseline line removes that grant, and `3code sandbox --policy FILE restrict
-- CMD` enforces `FILE` literally. (Only standalone `3code sandbox restrict
DIR -- CMD` with no `--policy` keeps `sandwall`'s built-in OS baseline.)

On Linux (and other non-macOS POSIX systems), the built-in policy is:

```
ask /
readonly /usr
readonly /bin
readonly /sbin
readonly /lib
readonly /lib64
readonly /lib32
readonly /etc
readonly /proc
readonly /sys
readonly /dev/zero
readonly /dev/random
readonly /dev/urandom
readonly /dev/dri
readonly /dev/shm
allow /dev/null
allow /dev/ptmx
allow $usertmp
allow $tmp
allow /var/tmp
allow ./
allow $cache
readonly $bin
readonly ~/.gitconfig
readonly ~/.config/git
readonly ~/.hgrc
readonly ~/.config/hg
readonly ~/.ssh/config
readonly ~/.ssh/known_hosts
ask %
```

On macOS, the built-in policy is:

```
ask /
readonly /usr
readonly /bin
readonly /sbin
readonly /etc
readonly /System
readonly /Library
readonly /opt
readonly /Applications
readonly /private/var/db/timezone
readonly /private/var/db/dyld
readonly /private/etc
readonly /private/tmp
readonly /private/var/tmp
readonly /dev/zero
readonly /dev/random
readonly /dev/urandom
allow /dev/null
allow /dev/ptmx
allow $usertmp
allow $tmp
allow /tmp
allow /var/tmp
allow ./
allow ~/.cache
allow $cache
readonly $bin
readonly ~/.gitconfig
readonly ~/.config/git
readonly ~/.hgrc
readonly ~/.config/hg
readonly ~/.ssh/config
readonly ~/.ssh/known_hosts
ask %
```

This lets the model write in the project, the temp directories (`$tmp`,
`$usertmp`), and the cache dir (`$cache`: `~/.cache` on Linux,
`~/Library/Caches` on macOS — non-essential cache data per XDG), not wander
through other user files. The floor is `ask /`: a path the table
does not name stays closed, but a call that lands on one offers the one-key
grant instead of failing silently (headless sessions treat `ask` exactly
like `deny`). Toolchain homes are deliberately not pre-granted: the first
build that touches a cache or binary dir under `$HOME` (`~/.cargo`,
`~/go/pkg/mod`, `~/.npm`, a JDK) asks, and the grant (or a rule in the
policy file) settles it for good. Under `~/.ssh` only `config` and
`known_hosts` are readable, so `ssh` keeps resolving hosts and identities;
private keys stay under `ask /`. The version-control config lines exist
because git and mercurial abort when their user config exists but is
unreadable. `ask %` floors every network host at interactive ask (`%` means
all hostnames, following SQL/MySQL host-ACL precedent so it never reads like
a file glob; bare `*` stays accepted as a deprecated alias): on the first
connection to a host, 3code asks whether to allow that host (or, for a
subdomain like `foo.example.org`, the entire domain `*.example.org`) and
retries on approval.

On Windows, the built-in policy is:

```
ask *:\
readonly C:\Windows
readonly C:\Program Files
readonly C:\Program Files (x86)
allow $usertmp
readonly ~\.ssh\config
readonly ~\.ssh\known_hosts
allow .\
ask %
```

Windows rides the same wall proxy, and its kernel fence blocks every
non-loopback connect for the sandbox user, so the trailing `ask %` arms the
wall proxy and prompts on first connection just like POSIX. The same
all-drives floor (``ask *:\``) and ``~\.ssh`` rules apply; Windows OpenSSH
keeps its keys in ``~\.ssh`` too.

When no policy file exists, the built-in default is materialized into a
per-run temporary file for the Bash sandbox; nothing is written into the
project or the config directory. The default grants the project directory
itself (`allow ./`), so a fresh project is writable out of the box.

### Sandbox settings collection

Recipes for stacks you want pre-granted so they never trip the `ask /`
gate. The default policy already covers git, mercurial, the cache dir (`$cache`),
and system binaries; toolchain caches under
`$HOME` (`~/.cargo`, `~/go/pkg/mod`, `~/.npm`, user JDK homes) ride `ask /`
on first touch unless you grant them up front. On macOS the JVM's own
system-level lookups ride the sandbox profile (`kern.grade_cputype`,
opendirectoryd, and the `dirhelper` mach service that backs temp-dir
resolution — without the last one `java` hangs before `main` on a Mac), so
only a user-installed JDK home needs a rule. Copy the lines you need into
`.3code/sandbox` (via `:sandbox allow` / `:sandbox readonly`), or into
`~/.config/3code/sandbox` to make them your baseline. Each entry is the
tool's own documented home, narrowed wherever the tool keeps credentials
next to its data; the Windows line is given when the paths move.

`maven` (Java)::

    allow ~/.m2/repository/

    `~/.m2/settings.xml` holds server passwords, so never allow
    `~/.m2` whole. The rule is inert until the directory exists:
    run the first build unfenced once, or `mkdir -p ~/.m2/repository`.
    Inside a fenced network, JVM tools ignore `http_proxy`; pass
    `-Dhttps.proxyHost=127.0.0.1 -Dhttps.proxyPort=<port>` with the port
    from the `http_proxy` value 3code set for the fenced command.

`gradle`::

    allow ~/.gradle/caches/
    allow ~/.gradle/wrapper/
    allow ~/.gradle/jdks/

    Not `~/.gradle` whole: `gradle.properties` often holds
    credentials. Same JVM proxy note as maven.

`dotnet` (.NET / MSBuild)::

    allow ~/.nuget/packages/
    readonly ~/.nuget/NuGet/

    NuGet dies on an unreadable config (`~/.nuget/NuGet/NuGet.Config`
    can hold feed tokens, so it is readable, not writable - the same
    treatment `~/.gitconfig` gets), and the package cache and
    `~/.dotnet` are the writable dots it needs (SDK 10 writes a
    first-run `*.toolpath.sentinel` there; without it a build on a
    fresh machine dies). MSBuild's
    worker nodes and the dotnet diagnostic server bind unix sockets
    in the temp dir, which is writable by default; the socket rights
    ride the writable grant (sandwall 0.5.12). One more dot on
    Linux: the first-run NuGet migrations take their named mutex via
    mkdtemp in `$XDG_RUNTIME_DIR` (`/run/user/<uid>`), outside the
    fence, and the build dies with `EACCES` before the sentinel is
    ever consulted - run fenced builds with
    `XDG_RUNTIME_DIR=$TMPDIR` so the mutex lands in the granted temp
    dir. And landlock grants attach only to paths that exist, while
    first-run dotnet also creates its default NuGet.Config - which
    the readonly grant refuses: on a fresh machine run one unfenced
    `dotnet --version` first so the dots exist (or materialize
    `~/.nuget/NuGet/NuGet.Config` yourself) before the first fenced
    build. Inside a fenced network, dotnet honors
    `http_proxy`/`https_proxy`.

`ruby` (RubyGems + Bundler)::

    allow ~/.gem/ruby/
    allow ~/.local/share/gem/
    allow ~/.bundle/cache/

    `gem install --user-install` writes the first two (macOS uses
    ~/.gem/ruby, Linux's RubyGems prefers the XDG dir). Bundler needs
    ~/.bundle/cache for `bundle install`; point installs at the
    project (`bundle config set --local path vendor/bundle`) since the
    system gem dir is read-only. Fenced on purpose:
    ~/.gem/credentials (the rubygems push token) and ~/.bundle/config
    (can hold API tokens).

`pnpm`::

    allow ~/.local/share/pnpm/     (Windows: allow ~/AppData/Local/pnpm/)

`yarn` (berry)::

    allow ~/.yarn/
    readonly ~/.yarnrc            (can hold npm tokens)

`bun`::

    allow ~/.bun/

`deno`:: cache already rides `~/.cache` / `~/Library/Caches`; add
    `readonly ~/.deno` only for the old standalone layout.

`nvm` / `volta` (node version managers)::

    readonly ~/.nvm/
    readonly ~/.volta/

`pyenv` / `rbenv`::

    readonly ~/.pyenv/             (add allow ~/.pyenv/versions to install)
    readonly ~/.rbenv/             (add allow ~/.rbenv/versions to install)

`conda`::

    readonly ~/miniconda3/

    Writable envs belong in projects (`conda create -p ./env`).

`asdf` / `mise`::

    readonly ~/.asdf/
    allow ~/.local/share/mise/     (mise's installs; Windows:
                                   allow ~/AppData/Local/mise/)

`zig toolchain`:: the build caches are already covered
    (`~/.cache/zig`, project `.zig-cache`, Windows
    `~/AppData/Local/zig`). The compiler itself is wherever you
    unpacked it - typically `readonly ~/zig` or `/opt/zig`.

`flutter` / `dart`::

    allow ~/.pub-cache/
    readonly ~/flutter/            (wherever the SDK is cloned)

`android`::

    readonly ~/Android/Sdk/
    allow ~/.android/avd/          (emulator state, only if you run sims)

`julia`::

    allow ~/.julia/                (depots, artifacts, registries)

`R packages`::

    allow ~/R/                     (Windows: allow ~/Documents/R/)

`composer` (PHP):: cache rides `~/.cache/composer`;
    `~/.config/composer/auth.json` is a token file - keep it out and
    pass credentials via env.

`terraform`::

    allow ~/.terraform.d/plugin-cache/

`xcode`::

    allow ~/Library/Developer/Xcode/DerivedData/
    allow ~/Library/Developer/CoreSimulator/
    readonly ~/Library/MobileDevice/

    Prefer `-derivedDataPath <project>/build` so DerivedData stays in
    the project. Executing Xcode needs no rule: `/Applications` is a
    read-only baseline dir. CoreSimulator is only needed to run
    `xcodebuild test`. Not yet verified against a full Xcode install.

Deliberately not defaultable, because handing them over is handing
over the account: `~/.kube`, `~/.aws`, `~/.config/gcloud`,
`~/.gnupg`, `~/.pgpass`, `~/.my.cnf`, `~/.netrc`, and the docker
socket (`/var/run/docker.sock` is root-equivalent). If a task needs
one, allow it for that project, for that session, and revoke it.

### Network rules

`%` matches all hostnames (following SQL/MySQL host-ACL precedent; bare `*`
is still accepted as a deprecated alias). The built-in default ends with
`ask %`, which prompts on first connection to any host and lets you approve
either that host (`Ctrl-G` / `:a`) or, for a subdomain such as
`foo.example.org`, the entire domain `*.example.org` (`Ctrl-O` / `:f`).

With no host rules, every host is allowed. `allow %` says the same thing
explicitly. To close the network completely without prompting, use:

```
deny %
```

Host targets may be domains or IP addresses. A single `allow` rule turns the
policy into an allowlist: that host works and all others do not.

```
allow api.example.com
```

A single `deny` rule does the inverse: that host is blocked and the rest of the
network stays open.

```
deny telemetry.example.com
```

IP addresses work the same way, for example `allow 192.0.2.10` or
`deny 192.0.2.10`. The spelling matters: bare `foo` is a hostname, while
`./foo` is a file or directory named `foo` in the working directory.

A host without a port matches every port. Add one when it matters, as in
`allow github.com:443`. Wildcards work too: `allow *.example.org` allows that
domain pattern.

As with paths, the last matching rule wins. Any `allow` host rule makes
unmatched hosts denied. With only `deny` host rules, unmatched hosts remain
allowed. This is the small detail that decides whether you have made an
allowlist or a blocklist.

On Linux, macOS and Windows, fenced commands reach the network through a
local CONNECT and SOCKS5 allowlist proxy. Linux puts the command in a
network namespace, macOS confines it to loopback with Seatbelt, and the
Windows kernel fence blocks every non-loopback connect by the sandbox user.
3code sets the standard proxy variables for the child process, and routes
the proxy-unaware clients
itself: git gets an SSH proxy command, and ``ssh`` is shadowed by a wrapper
that tunnels through the wall proxy (``rsync`` and anything scripting
``ssh`` spawn it from PATH and ride along). Local hostnames such as
``martin`` or ``martin.local`` resolve at the proxy, so mDNS and search-domain
names work inside the fence like they do outside. Every TCP protocol is
carried the same way - the allowlist decides per host and port, loopback
targets included (on Linux they go through the proxy too; the fenced
namespace has no loopback of the host's). Denied HTTP connections return
403; denied SSH targets fail with a ``proxy denied`` message from the wrapper.
The wrapper also points `ssh` at a sanitized copy of `~/.ssh/config` (with
`~` expanded to absolute paths, `ControlMaster no` and `ControlPath none`
forced so OpenSSH never dies trying to bind a mux socket inside read-only
`~/.ssh`, and user/key/`known_hosts` fallbacks if uid mapping ever degrades
to `nobody`). When network rules are active it injects a `ProxyCommand`
through the wall proxy (and sets `GIT_SSH_COMMAND` when unset). Missing
default-identity diagnostics (`no such identity`) on a successful command
are filtered so they do not trigger false ask cards. This wrapper installs
for every POSIX fenced launch, proxied or not.

``scp`` and ``sftp`` are the exception: their binaries exec ``/usr/bin/ssh``
by absolute path (OpenSSH 9.8+), where no PATH wrapper or environment
variable can follow, so inside the fence they cannot reach the proxy and
fail. Use ``rsync``, ``ssh``, or git instead - same job, proxied.

.. note::

   Inside the fence, only clients that reach the proxy get out: ``curl``,
   ``wget``, git, package managers, ``ssh`` through its wrapper. ``ping``
   (ICMP) and ``host``/``dig`` (their own DNS queries) still fail: the
   fenced namespace has no route off the machine, and name resolution
   happens at the proxy. TCP only - anything UDP or ICMP needs its own
   adapter.

On Windows, host rules require one admin setup command:

```
3code setup
```

It asks for admin rights through the UAC prompt when run unelevated from a
console or RDP session; over ssh (no screen for the prompt) it says so and
exits - run it from an account with admin instead.

Without that setup, 3code warns and runs the command without a network fence.
That is safer than pretending the fence exists. Set `sandbox_wall_warn = off`
in `[settings]` if you no longer need the warning. `3code unsetup` removes the
firewall filters; it is safe to run repeatedly.

Windows tools that do not read the proxy variables work too: 3code writes
the wall proxy into the sandbox user's own Windows proxy settings before
each command, so schannel-based clients (``curl.exe``, git over https,
PowerShell) reach HTTPS hosts and can fetch the certificate revocation
lists crypt32 insists on. Without that the fetch would die on the loopback
fence and every https connection would fail with
``CRYPT_E_REVOCATION_OFFLINE``.

### Editing the policy

Use an editor or the sandbox commands:

```
:sandbox
:sandbox edit
:sandbox allow /opt
:sandbox readonly /var
:sandbox ask ~/vault
:sandbox deny ./secrets
:sandbox clear ~/vault
:sandbox on
:sandbox off
```

`:sandbox edit` tries `$VISUAL`, then `$EDITOR`, then the platform default,
and reloads the policy when the editor exits. Rule commands store project
paths in portable `./foo` form and reload immediately. A rule command for a
target the file already covers rewrites that rule where it sits instead of
stacking a new one at the end; the order you wrote is the order that is
enforced, and moving a rule would silently change what falls under it (the
last matching rule wins). `:sandbox clear TARGET` removes every rule
matching `TARGET` regardless of verb.

`:sandbox off` disables filesystem and network enforcement for the session,
live: the fence lifts (ask approvals included) and the wall proxy stops. The
setting is stored as `sandbox = "off"` in the `[settings]` of the current
directory's own settings store (`.3code/config`, or under
`~/.config/3code/dirs/` when `dirconfig = "user"`) — never in your user
config, and never in any other directory's — so the choice follows the
directory the way `:provider` does, and the global value in
`~/.config/3code/config` stays the floor every other directory falls back
to. `:sandbox on` restores enforcement just as live and the same way: the
running session arms with the same steps a launch uses, so bash and the file
tools fence immediately. Bare `:sandbox` prints the state line (`▤ off`,
`▤ on  <policy-path>`, or `▤ on  (session not armed; :sandbox on arms it)`)
and then the active rules; `:sandbox show` is the same dump spelled out. A
command already running keeps its fence until it exits; there is no
un-fencing a live process. The one-shot equivalent is the `--no-sandbox`
flag, and `3code sandbox --policy FILE restrict -- CMD` runs a single
command under a policy without starting the REPL.

To allow the full filesystem, replace the policy with `allow /`. Without host
rules, the network is unrestricted too. This is yolo mode. 3code makes you ask
for it explicitly and will not have the bright idea on its own.

### Per-directory settings and config protection

Every directory can carry its own settings store, `.3code/config`, cascading
nearest-first up the parent chain over `~/.config/3code/config`. Every
`[settings]` key resolves through this cascade (`current`, `sandbox`,
`sandbox_wall_warn`, `notify`, `tone`, timeouts, `verifier`, `limitproviders`,
and so on) — except `dirconfig` and `allow_root`, which are user-config only
and ignored in project stores.

A session's config writes never leak a directory store's value back into your
user config: toggling `:sandbox off` in one directory writes `sandbox = "off"`
into that directory's store alone while leaving your global config intact.

If you do not want settings or policies stored inside repositories (or want
to keep cloned repos' `.3code/` files out of the cascade), set
`dirconfig = "user"` in `~/.config/3code/config`. Each directory's store then
lives under `~/.config/3code/dirs/<mangled-path>/` under your config root,
where only you own it.

### Policy file protection

A policy is not much use if the model can edit it or disarm the next launch.
After loading the policy, 3code adds hidden read-only guards for every
cascade policy file (`.3code/sandbox`, legacy `.sandbox`, and
`~/.config/3code/sandbox`), your user config (`~/.config/3code/config`), and
every ancestor store `config` file in the cascade. They do not appear in
`:sandbox show`, and later policy rules cannot override them.

macOS, Windows, and Linux enforce these guards for both Bash and the
in-process file tools. On Linux, existing policy files, config files, and
ancestor `.3code` store directories sitting under a writable root are
bind-mounted read-only inside the user namespace (`open_tree` / `move_mount`
/ `mount_setattr`). Where unprivileged user namespaces are unavailable
(disabled by sysctl or seccomp), the in-process tools still enforce the
guards, but a Bash command under a policy that allows a file's parent can
write it.

The same mechanism carries one hidden deny: the private-mode transcript
directory (see [Private transcripts](#private-transcripts)). No policy rule
can open it, even under `allow /` — any session able to read it would
defeat private mode.

A denied Bash command usually reports `Permission denied`. 3code includes the
active policy path in denial messages, saving you from debugging the wrong
layer.

### What is sandboxed

The read, write, and patch tools check paths inside 3code itself. Bash needs a
stronger boundary, so commands are re-executed through:

```
3code sandbox --policy FILE restrict -- COMMAND
```

`3code sb` is the short alias. The command and all its children inherit the OS
restriction. The sandbox process reads the policy afresh, so an edit applies to
the next Bash launch.

### The environment is not fenced

Bash children inherit the full 3code environment. Everything your launching
shell exported rides along, `PASSWORD_STORE_DIR`, `DISPLAY`, tokens, all of
it. The wrapper force-overrides only a hygiene set (`PAGER`, `GIT_PAGER`,
`PSQL_PAGER` and `MYSQL_PAGER` to `cat`, `LESS=`, `TERM=dumb`, `CI=1`,
`NO_COLOR=1`, `GIT_TERMINAL_PROMPT=0`, `DEBIAN_FRONTEND=noninteractive`) so
tools page and paint instead of waiting on a terminal that is not there.
Nothing filters variable names, and nothing is planned to: a name filter
guesses wrong in both directions, while the fence already governs the files
and network those variables point at. Secret protection belongs at the output
boundary, not the spawn.

One consequence: anything prompt-shaped still has no terminal, because Bash
runs on pipes. `export GPG_TTY=$(tty)` in the shell that starts 3code routes
gpg-agent passphrase prompts to your terminal; the display recovers when the
command finishes.

### Linux and macOS hardening

On **Linux**, sandboxed commands run under your own uid and gid inside the
user namespace (no longer `nobody` / uid 65534), so file ownership and tool
lookups behave naturally; if `uid_map` fails in a restricted container,
3code warns and falls back. Every `/dev` character or block device node not
granted by the policy is bind-mounted over with a mode-`0000` scratch file
so ungranted devices fail honestly (`EACCES`), while baseline nodes
(`/dev/null`, `/dev/zero`, `/dev/random`, `/dev/urandom`, `/dev/dri`,
`/dev/shm`, `/dev/ptmx`) stay usable. Adding `allow /dev/tty` both skips the
mask and hands the child a private pty as its controlling terminal.

On **macOS**, 3code streams Seatbelt denials live via `/usr/bin/log stream`
rather than polling `log show`, so ask-covered paths surface immediately
when a command is blocked. Both Landlock and Seatbelt permit `AF_UNIX`
sockets in writable directories (keeping `.NET` / MSBuild working), and
macOS Seatbelt grants the `dirhelper` mach service needed by the JVM.

### Windows sandbox isolation

On Windows, `3code setup` creates 32 restricted-token slot groups
(`sandwall-0` through `sandwall-31`, `sandwall 0.5.30`) so concurrent and
sequential sessions do not share filesystem grants with each other. Each
command launches through an embedded restricted-token relay
(`sandwall-relay.exe`) that drops all other slot groups plus `Authenticated
Users`, `INTERACTIVE`, `BATCH`, and `SERVICE` from the child token, paired
with per-slot temp directories and grant ledgers.

- **Fast non-inheriting ACLs and read-only enforcement:** grants apply
  without recursing across unrelated subtrees (and bundled PortableGit /
  MSYS2 trees get a single read-execute grant), while read-only rules under
  writable roots remain enforced.
- **System root listing blocks:** listing `C:\`, `C:\Users`,
  `C:\Users\Public`, and `C:\ProgramData` is blocked by default and lifted
  temporarily only when a policy explicitly grants one of them.
- **Profile, git, and schannel plumbing:** `HOME` stays at your real user
  profile while `GIT_CONFIG_GLOBAL` points at a seeded temporary copy of
  `~/.gitconfig` (with `safe.directory = *`), and 3code publishes the wall
  proxy into the sandbox user's HKCU registry before each run so
  schannel/crypt32 clients (`curl.exe`, git, PowerShell) can complete HTTPS
  revocation checks.
- **Native paths and MSYS translation:** asks and policies use native drive
  paths (`C:\...`, `*:\`, `.\`, `~\...`), translate MSYS `/c/...` spellings
  automatically, and catch MSYS2 `EISDIR` denials on existing files so the
  ask gate still fires. Simple literal `:!` write commands also preflight
  before ACL setup.
- **Upgrades and status:** `3code` checks the setup version at launch and
  warns when a newer hardening version is available; re-running `3code setup`
  upgrades the slot groups and cleans up legacy project ACLs. Check slot
  readiness at any time with:

```
3code setup --status
```

### Platform behavior and fallback

The Bash backend uses Landlock on Linux, Seatbelt on macOS, and 32-slot
restricted tokens plus ACLs on Windows. 3code probes it at startup rather
than assuming it works. Old Linux kernels and containers whose seccomp
policy blocks Landlock can fail the probe.

If the OS backend is unavailable, Bash runs without filesystem confinement.
The in-process read, write, and patch checks remain active. This keeps 3code
usable, but the distinction matters: an arbitrary Bash command is then outside
the filesystem fence.

## Colors

3code detects whether your terminal has a dark or light background by
querying it directly (OSC 11) and picks the matching palette, so a light
theme just works without configuration. Terminals that do not answer are
assumed dark. To pin a palette regardless of the terminal:

```
[settings]
tone = "light"
```

The white family (prompt text, help, banners) adapts between tones; the
functional colors (cyan receipts, green/red diffs, magenta private bar) are
the same in both. Every white-family color plus the two bar colors can be
overridden with quoted ANSI escapes under `[colors]`; see
[colors in the reference](reference.html#colors).

Any `[settings]` key can be changed without editing the file: bare
`:setting` lists the keys with their live values, `:setting KEY` shows one,
and `:setting KEY VALUE` applies the change to the running session and
writes it back to the config file. Values are checked against the same
schema the parser uses, aliases (`max-timeout`, `mode`, `sandbox_enabled`,
...) resolve to their canonical key, and a quoted value keeps its spaces
(`:setting bash_path "/my bash/bin/sh"`).

## Design decisions

Why 3code looks and behaves the way it does. The through-line is economy:
the least tokens, the least computer time, the least of your attention.

### No TUI

3code renders plain scrolling text, not a full-screen terminal interface.
Committing to the shell/REPL paradigm buys a lot for free: your terminal's
own scrollback, search, copy-paste, and font rendering keep working; the
transcript is history in the literal sense, so yesterday's session is
`3code -r` and a scroll up; logging and terminal multiplexers capture it
unchanged. A TUI owns the screen, reimplements all of that worse, and adds
a rendering surface that can itself be buggy (every terminal-rendering bug
3code ever had lived in the footer, never in the history). The live
surface is deliberately two rows.

### Kernel enforcement, with an escape hatch

The sandbox enforces at the kernel (Landlock, Seatbelt, Windows restricted
tokens) from a static policy rather than running a judge model or prompting
on every shell command. A judge model re-reading every command is
unacceptable: it burns tokens on guesswork, adds latency to every tool call,
and is security by vibes, a second model approving what the first one wrote.
Per-command approval prompts are security by interruption, and in practice
train users to mash yes. A static kernel policy uses zero tokens, adds
microseconds, and fails closed; the built-in `ask /` floor adds a single
one-key escape hatch when the agent bumps into a path outside your policy,
writing the grant into `.3code/sandbox` once instead of nagging on every
call. And the honest calibration: most coding agent sessions run effectively
unfenced anyway (yolo mode, `--dangerously-skip-permissions` and friends),
so a fence that works out of the box and stays quiet after the first grant
is a real improvement over both the nagging gate and the absent one.

### One model, small tool set

No sub-agents, no trees of delegated prompts. A single conversation with
bash, file tools, plan, and web access, plus skills loaded on demand, keeps
the token budget on the work instead of on orchestration. When a task
outgrows one context, chunked mode and goal mode split it along worktrees
instead of spawning agents.

## Scripting

The REPL is optional. A prompt given as a command-line argument runs one
turn and exits (oneshot mode), and `-r` continues the directory's latest
session in another oneshot, so a shell script or cron job can hold an
ongoing conversation:

```
3code "list the failing tests in this repo"   # starts a session
3code -r "fix the first one and rerun"        # continues it
3code -r "commit what changed"                # and so on
```

Each `-r` call resumes the latest session saved for the working
directory with the full prior context, byte-identically, so the prompt
cache stays warm and the model sees the whole conversation. Run from the
project directory; sessions are per-directory, same as `--list`.

Oneshot output is the regular transcript rendering on stdout (the reply,
tool banners, receipts, exactly what the interactive screen commits);
diagnostics go to stderr. The limitation: for now that regular output is
all a script gets. The exit code separates a completed turn (0) from
usage, config, and crash failures (nonzero), but anything in between,
including provider errors mid-turn, has to be parsed out of the text. A
parseable-output flag is planned; until then, prompt for the shape you
need (`answer with just the file names, one per line`). For embedding
without parsing anything, the [library API](#library-api) returns events
as data.

## Library API

A Nim program can embed the same agent loop without bringing along the terminal
interface:

```nim
import threecode

let session = initAgentSession(
  AgentOptions(model: "deepinfra.deepseek-v3.2"))

# blocking: run a full turn (model calls + tool calls) and get the reply
let reply = session.prompt("what does this project do?")

# streaming: same call, events as they happen
session.onEvent = proc(event: AgentEvent) =
  case event.kind
  of aevDelta: stdout.write event.text        # assistant text chunks
  of aevRetry, aevTool: stderr.writeLine event.text  # tool results, notices
  of aevDone: echo event.usage                # per-call token usage
  else: discard
discard session.prompt("Run the tests and fix the failure.")

# colon commands work too
echo session.command(":tokens")
session.close()
```

`AgentOptions` mirrors the CLI flags: `model`, `cwd`, `resume`/`resumeId`,
`sessionPath`, `experimental`, `debug`. `prompt` blocks until the model
finishes calling tools and returns its reply. Meanwhile, `onEvent` receives
text, reasoning, tool output, retry notices, and usage. `promptAsync` puts the
turn on a library-managed thread and reports failures with `aevError`;
`interrupt` cancels it — the cancelled turn still saves what it had, and
the next `prompt` is admitted once the worker has been joined with
`joinTurn`. The lifecycle is enforced with stable errors: a second turn
while one runs (async or blocking) and a `close` during a turn raise
`AgentError` ("a turn is already running", "cannot close: a turn is in
flight"), and a closed session rejects every call with "session is
closed"; shutting down means `interrupt`, `joinTurn`, then `close`. A
transcript save failure raises `SessionSaveError` out of `prompt` (async
turns: `aevError`), keeps the conversation in memory, and preserves the
previous file on disk. Sessions use the same provider config, filesystem
policy, locks, and saved format as the CLI.

Only one `AgentSession` may be active in a process, and calls on it are not
thread-safe. In an asynchronous server, keep the session on one worker thread
and pass prompts and events through queues. This avoids sharing session state
across threads.

`example/webserve.nim` is the complete example: a web frontend that serves a
chat page, keeps the session on a worker thread, and streams replies to the
browser over server-sent events. `nim c -r example/webserve.nim` and open
http://localhost:8501.

## Agent Client Protocol

`3code --acp` turns the binary into an
[ACP](https://agentclientprotocol.com) v1 agent: newline-delimited JSON-RPC on stdin/stdout, the protocol Zed,
JetBrains, Neovim plugins, and a growing pile of custom clients speak. Your
editor launches 3code like any other ACP agent:

```
# Zed: agent settings, "Add custom agent"
Command: 3code
Arguments: --acp
```

One session per process. The session id is the `.3log` id, so `session/load`
resumes any past 3code conversation and `session/resume` reconnects without
replaying it. Prompt turns stream as `session/update` notifications
(message and reasoning chunks, tool activity, token usage when the context
window is known); `session/cancel` is Ctrl-C over the wire and answers the
prompt with `cancelled`. An empty `prompt` array is a continue: the turn
runs on the stored messages as they stand, nothing appended. That is what
a client sends after a cancelled turn to say "keep going". Model and
provider come from the normal config
(`-m` picks, `:model` philosophy otherwise); the sandbox and loop guard run
exactly as in the terminal.

Not advertised (because 3code does not do them over ACP yet): MCP servers,
client-side filesystem and terminal execution, permission requests,
elicitation, modes, and authentication.

Diagnostics go to stderr; stdout is protocol records only, so the stream
stays parseable.

## Headless HTTP RPC

`3code --rpc` (or `3code --rpc=PORT`) exposes a loopback-only (`127.0.0.1`)
plain-text HTTP surface for GUI clients and custom tools. One session per
process, one worker thread per turn, with stdout kept protocol-clean (one
startup line: `3code rpc listening on 127.0.0.1:<port> cwd=<dir>`) and
diagnostics on stderr.

```
3code --rpc=8501
curl -s http://127.0.0.1:8501/id
curl -s -X POST --data-binary 'summarize this repo' http://127.0.0.1:8501/prompt
curl -s 'http://127.0.0.1:8501/events?after=0'
```

On startup each instance writes a discovery row to
`~/.local/share/3code/rpc/<pid>` (`port`, `pid`, `cwd`, `epoch`, tab-separated);
on POSIX, dead PIDs are swept on the next start. Clients list that directory
and ping `/id`.

Request bodies are raw text and every response is `text/plain; charset=utf-8`,
either a status word or TSV rows where backslash, tab, CR, and LF are escaped
as `\\`, `\t`, `\r`, and `\n` so every row is one line:

| endpoint | response / behavior |
| --- | --- |
| `GET /id` | one TSV row: `pid`, `cwd`, `model`, `busy` (`0`/`1`), `version`, `sessionid`, `error` |
| `GET /events?after=N` | long-poll (up to 25 s) returning TSV rows `seq`, `kind`, `text`; `after=now` starts at the latest event (2000-row ring) |
| `GET /scrollback` | stored conversation as TSV rows `role`, `text` (`409` while a turn runs) |
| `POST /prompt` | raw prompt body (empty body continues the ongoing session unless `allow-empty-prompt = off`); returns `started`, `409 busy`, `400`, or `500 error: ...` |
| `POST /cancel` | interrupt the running turn; returns `ok` or `idle` |
| `POST /session/new?dir=DIR` | close the current session and open a fresh one in `DIR` (default: cwd); returns the new `sessionid`, `409 busy`, or `500 error: ...` |

Event kinds emitted by `/events`: `user`, `delta`, `reasoning`, `tool`,
`notice`, `retry`, `error`, `usage` (`prompt=N completion=N window=N elapsed=S`),
and `end` (`end_turn`, `cancelled`, or `error`). Accepts `-m`/`--model`,
`-c`/`--config`, `-C`/`--config-clear`, `--debug`, and `--experimental`.

## Headless and native GUI frontends

`3code --headless [flags] [prompt words...]` runs the agent with ZERO
output: no TUI, no banner, no tool lines, no stderr on failure. The exit
code is the whole report (0 ok, 1 turn failed or interrupted, 2 usage, 3
config), the session is saved like any other, and the flags are the usual
ones (`-m`, `-c`, `-r[=id]`, `-s`, `-x`, `-p`, `--no-sandbox`, `-D`). An
empty prompt with `-r` continues the resumed conversation one turn —
scriptable "keep going". Everything else (provider, sandbox, plugins,
sessions) is exactly the interactive setup.

`3code --gui` is the same headless process with a different owner: a
plugin. Any plugin exporting `tc_frontend` gets its own thread to be the
user interface — a native window, a webview — and drives the agent
in-process through the plugin `agent*` services: open the session, start
turns, poll streaming events, run colon commands, read scrollback. No
sockets, no second binary; see the [plugin manual](plugins.html) for the
full contract and a worked frontend.

`nimble gui` builds `bin/3code-gui`: the same program as a native
GUI-subsystem binary (`--app:gui`). On Windows that means WinMain with no
console attached — double-clicking opens no terminal — and the runtime
refuses anything but `--headless`/`--gui` (alerting with a MessageBox)
because a terminal UI without a console would be blind. On macOS the same
build links the GUI frameworks; on Linux it equals the console binary.
Installed beside the console binary, `3code-gui --gui` with a frontend
plugin IS the native app.

## Build from source

```
git clone https://github.com/capocasa/3code
cd 3code
nimble setup
nim c -d:release -o:3code src/threecode.nim
```

Requires [Nim](https://nim-lang.org) >= 2.0. Optional experimental features
(headless-Chrome `web_fetch` via `-d:browserFetch`) are compile-time gated
out of release builds. Cybernetic mode is on by default; `-d:noCybernetic`
compiles it out. For fast local debug builds, `--ic:on` enables Nim
incremental compilation.

## Contributing

Patches welcome at [github.com/capocasa/3code](https://github.com/capocasa/3code).

- **Known-good provider/model pairs** with test results
- **Bug fixes** with a clear reproduction case

Bug reports welcome, but make sure you give enough specific information to
reproduce the issue. Terminal rendering bugs need a visual PTY test that shows
the bad frame before the fix. A test that cannot show the bug has not
reproduced it yet.

Developer API documentation lives in the [developer docs](dev.html):
module-by-module, generated from the source doc comments.

## Prior art

3code is influenced by Claude Code, Goose, Pi, and Codex. It chooses different
tradeoffs, but the family resemblance is intentional. As a European, using
Claude Code can feel like driving a turbocharged Ford F-150 to buy a pack of
gum. It is still a fine truck.

3code omits features that do not help it write software reliably with fewer
resources. Economy is the feature, not a billing surprise.
