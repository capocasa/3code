## Config file parsing and provider/profile resolution.
##
## The config file is a sequence of `[provider]` sections and an optional
## `[settings]` section (see `docs/config.example` for the
## format). `parseConfigFile` turns it into a list of `ProviderRec` values;
## `buildProfile` resolves a provider.model string to a `Profile` ready for
## API calls.
##
## Known-good validation lives here: a profile must correspond to a
## `KnownGoodCombos` entry unless `experimentalEnabled` is true. Tab-completion
## and `:model` cycling walk the wizard-entered model order: the first model
## the user entered is the default and cycling follows config order.

import std/[options, os, parsecfg, sequtils, sets, streams, strformat, strutils, tables, terminal, uri]
from algorithm import sorted
import plugins
when defined(posix):
  import std/posix except SocketHandle
when defined(windows):
  import std/winlean
import types, prompts, util, auth_openai, modelname, minline, threecode/vim
import dirsettings, cliargs
import runtime

type
  ProviderRec* = object
    ## In-memory mirror of a [provider] section. `family` is the optional
    ## override (a built-in name like "glm"/"qwen"/"gpt-oss", or a custom
    ## identity) used to pick a system prompt. A non-empty value wins over
    ## KnownGoodCombos and host inferences; it is not gated on
    ## --experimental. Stored stripped and lowercase (one filename
    ## component) so the prompt path and the written `family = ` line
    ## agree; empty means no override. `models` is the list of
    ## full API model ids (e.g. "openai/gpt-oss-120b") as sent on the wire.
    ## `modelPrefix` is only populated transiently when reading old config
    ## files that stored a separate `model_prefix` key; it is expanded into
    ## the model ids on load and never written back out.
    name*, url*, key*, modelPrefix*, family*: string
    auth*: string  ## "oauth" = subscription login (tokens in the auth
                   ## store, `key` stays empty); anything else = static key.
    models*: seq[string]
    reasoning*: string  ## persisted current reasoning level for this
                        ## provider ("low" / "medium" / "high"), empty if
                        ## the user hasn't picked one — `buildProfile`
                        ## then falls back to the known-good default.
    reasonings*: seq[string]  ## available reasoning levels for `:reasoning`
                              ## listing. Empty means "fall back to the
                              ## model default" (`defaultReasoningsFor`).
    tier*: string  ## persisted current service tier for this provider
                   ## (`asap`/`balanced`/`flex` on sailresearch, `standard`/
                   ## `priority`/`spot`/`fast` on fireworks, `highspeed` on
                   ## kimi hosts), empty if the user hasn't picked one;
                   ## `buildProfile` then falls back to the known-good
                   ## default.
    tiers*: seq[string]  ## available tiers for `:tier` listing. Empty means
                         ## "fall back to the model default"
                         ## (`knownGoodTiers`).
    currentModel*: string  ## persisted last-used model for this provider
                           ## (`current_model` in the [provider] section).
                           ## `:provider <name>` switches back to it instead
                           ## of the first wizard-entered model. Empty means
                           ## no selection recorded yet.
  ParamsRec* = object
    ## One `[params]` section: model-parameter overrides scoped to a
    ## (provider, model) pair. `model` empty means the whole provider.
    ## Fields merge across matching sections at profile-build time
    ## (`resolveParams`): provider-wide entries apply first, then
    ## model-scoped ones over them, each in file order.
    provider*, model*: string
    params*: ModelParams

func shortModel*(model: string): string =
  ## The user-visible model name: everything after the last `/`, then
  ## canonicalized. Slash-delimited authors (`openai/gpt-oss-120b`)
  ## and dash-flattened ones (`zai-glm-5-3` on mistral,
  ## `z-ai-glm-5-3-flash` on venice) reduce to the same canonical form
  ## (`glm-5.3`), so one model shows one name regardless of provider.
  ## Ids no family parses keep their slash-stripped spelling.
  let slash = model.rfind('/')
  let bare = if slash < 0: model else: model[slash + 1 .. ^1]
  normalizeModelName(bare)

proc shortToFull*(models: seq[string]): Table[string, string] =
  ## Maps each canonical short name (`shortModel`) to the full model id.
  ## When two full ids share the short name — one model under two
  ## spellings, like mistral's `glm-5-2` and `zai-glm-5-2` — only the
  ## first occurrence is kept. This mirrors the display list: the user
  ## sees each model once, picks the short name, gets the first match.
  ## If genuine ambiguity arises in the future we can promote a conflict
  ## notice here; for now silent first-wins is the right trade-off.
  for m in models:
    let s = shortModel(m)
    if s notin result:
      result[s] = m

func findModel*(p: ProviderRec, name: string): int =
  ## Matches by full model id first, then by canonical short name, or by
  ## normalized name. Short-name matching handles
  ## `:variant <name>` from users who type the bare model name and old
  ## `current = provider.shortname` config values that haven't been
  ## rewritten yet. Normalized matching lets any provider spelling
  ## (`zai-glm-5-3-flash`, `glm-5p3-flash`) select the canonical entry.
  ## Exact ids come first so that two look-alike ids coexisting in one
  ## list (a local server serving both `Qwen/Qwen3-8B` and `qwen3-8b`)
  ## each stay reachable by their own spelling.
  for i, m in p.models:
    if m == name: return i
  for i, m in p.models:
    if shortModel(m) == name: return i
  let wanted = normalizeModelName(name)
  for i, m in p.models:
    if normalizeModelName(m) == wanted: return i
  -1

var activeCurrent*: string
var activeProviders*: seq[ProviderRec]
var baselineCurrent*: string
  ## The `current` value as loaded from the config file at startup (before
  ## any in-session command changed it). `writeConfigFile` diffs against it
  ## to tell "this instance changed current" apart from "another instance
  ## changed current on disk" — the latter must not be clobbered.
var baselineProviders*: seq[ProviderRec]
  ## Same startup snapshot for the provider list. A provider that differs
  ## from BOTH this baseline and the in-memory list was edited by another
  ## 3code instance since startup; `writeConfigFile` keeps the disk version.
var providerOrigins*: Table[string, seq[string]]
  ## Provider name -> every layer file that defined it, in read order
  ## (the last entry defined the version in `activeProviders`).
  ## `writeConfigFile` consults this so a definition that came ONLY from
  ## a non-target layer (a lower `-c` file, the project layer) is never
  ## copied into the write target; a name the target itself defines
  ## keeps its own entry there, and names missing from the table are
  ## in-session additions. Populated by the layered read
  ## (`tryLoadStateLayers`); empty in single-file loads, which filter
  ## nothing.
var activeParams*: seq[ParamsRec]
  ## Every `[params]` section from the active config, in file order. Kept
  ## so `writeConfigFile` can persist them and `buildProfile` can resolve
  ## the entry matching the current (provider, model).
var activeConfigWarnings*: seq[string]
  ## Unknown-key notices from the last `parseConfigFile` run. Startup
  ## callers print them once; the mid-session re-parse in `writeConfigFile`
  ## refreshes them silently — repeating the same file's warning under the
  ## live TUI would be noise, not news.
var activeSearchKey*: string = ""
  ## The key for the *active* search engine, resolved at config load from
  ## the engine-specific `[search] exa-key` / `brave-key`. Keyless by
  ## default: exa and parallel work without a key, brave requires one.

var activeSearchKeys*: Table[string, string]
  ## All configured search keys, keyed by engine name (`exa`, `brave`).
  ## Mirrors what was read from `[search] exa-key` / `brave-key`. The
  ## `activeSearchKey` is derived from this for the active engine; this map
  ## is kept so a future engine switch doesn't require a config re-read.

var activeSearchEngine*: string = "exa"
  ## Active search engine: "exa" (default), "parallel", or "brave". Set via
  ## `[search] engine = "..."`. No automatic failover — the chosen engine is
  ## used as-is, and a missing key is an error only if that engine needs one
  ## (brave does; exa and parallel are keyless by default).

var activeShortcuts*: Table[string, string]
  ## [shortcuts] map loaded from the active config, exposed so minline can
  ## apply the user's bindings at startup and after config reloads.

var activeExtraConf*: seq[tuple[section, key, value: string]]
  ## Raw lines of the runtime knobs — the `[test]` harness section and
  ## the `[settings]`/`[plugins]` keys `runtime.nim` consumes — exactly as
  ## the config file carried them. `writeConfigFile` round-trips them so a
  ## mid-session write does not silently drop the harness's frame
  ## handshake or a user's `allow_root` line; nothing in the session
  ## mutates them.

proc stashRuntime(section, key, value: string) =
  ## Feed one config line into the runtime store and the round-trip
  ## capture. `[plugins]` keys get a `plugin_` prefix in the store so
  ## they cannot collide with a same-named `[settings]` key.
  runtime.put(if section == "plugins": "plugin_" & key else: key, value)
  activeExtraConf.add (section, key, value)

var autoUpdateSetting* = ""
  ## `[settings] auto-update`: "on"/"off" once the user set it, "" while
  ## the build-time default decides (update.nim). `:setting` writes it
  ## live; `writeConfigFile` persists it as an explicit line.

var bashPathOverride*: string
  ## Windows-only. `[settings]` `bash_path = "..."` overrides bash
  ## detection in `streamexec.resolveBash` for users with bash at a
  ## non-standard location. Empty on POSIX (where the login shell,
  ## then bash, then zsh is used; there is no sh fallback — shPath
  ## halts when none is found).

var bashSourcePref*: string
  ## All OS. `[settings]` `bash = "..."`: "auto" (default) keeps
  ## the normal detection order; any other value is a full path to the
  ## shell to use, overriding detection. Same shape as `bash_path`, but
  ## honored on every OS.

var userSettingsRaw* = initTable[string, string]()
  ## The user config's own `[settings]` lines, canonical key -> raw
  ## value as written (pre env-expansion), captured by the last
  ## `parseConfigFile` run. `writeConfigFile` consults these while a
  ## directory store overlay is in effect (`storeOverlayKeys`) so a
  ## store's value is never serialized into the user config; absent
  ## means the compiled default, and the line is simply omitted.

var storeOverlayKeys* = initHashSet[string]()
  ## Canonical `[settings]` keys a directory store overlay currently
  ## supplies (see `applyDirSettingsOverlay`). While a key is in here
  ## its effective value came from a store, not the user config;
  ## `writeConfigFile` persists the `userSettingsRaw` line instead.
  ## An in-session setting command removes its key via `claimSetting`:
  ## the user just spoke, and this session's write must record it.

var settingOverrides = initTable[string, string]()
  ## Canonical `[settings]` keys assigned in-session through `:setting`
  ## that `writeConfigFile` has no dedicated serializer for
  ## (editing-mode, bash, bash_path, limitproviders, auto-update,
  ## computer). Emitting only explicitly-set keys keeps a project layer's
  ## value from leaking into the user config on an unrelated write.
  ## Cleared by a fresh `parseConfigFile`, kept across the disk re-parse
  ## in `writeConfigFile`.

var verifierExplicitSeen* = false
  ## True once a `verifier = on|off` line was applied this parse (from
  ## the user config or a store overlay): a selected `verifier_model`
  ## defaults to enabled, and only an explicit `verifier` line may say
  ## otherwise. The parse-time twin of parseConfigFile's old local.

proc isLocalUrl*(url: string): bool =
  ## True when the url addresses this machine or the LAN (loopback,
  ## mDNS `.local` names, RFC1918/link-local/ULA IPs) per
  ## `util.plainHttpHost`. Scheme is irrelevant: https to localhost is
  ## still local. Local models are the second provider category:
  ## supported and ungated, but never known-good.
  let host = try: parseUri(url).hostname except CatchableError: return false
  plainHttpHost(host)

proc isLocalProvider*(prov: ProviderRec): bool =
  ## True when the provider's url is local/LAN (see `isLocalUrl`).
  isLocalUrl(prov.url)

proc isLocalProfile*(p: Profile): bool =
  ## True when the profile's url is local/LAN (see `isLocalUrl`).
  isLocalUrl(p.url)

const LocalKeyDefault* = "local"
  ## Placeholder credential stored for a keyless local/LAN provider: the
  ## second category needs no api key, but the profile-completeness checks
  ## require a non-empty key and the wire always sends
  ## `Authorization: Bearer <key>` (which local servers ignore).

proc keyRequired*(prov: ProviderRec): bool =
  ## True when the provider has no credential and needs one: every remote
  ## provider does, a local/LAN provider never does, and a subscription
  ## login resolves its token elsewhere.
  prov.key == "" and prov.auth != "oauth" and not isLocalProvider(prov)

proc ensureLocalKey*(prov: var ProviderRec) =
  ## Canonicalize a keyless local/LAN provider's empty key to
  ## `LocalKeyDefault` at add time. Remote providers and subscription
  ## logins are left untouched.
  if prov.key == "" and prov.auth != "oauth" and isLocalProvider(prov):
    prov.key = LocalKeyDefault

const LocalProviderPresets*: seq[(string, string)] = @[
  ("ollama",   "http://localhost:11434/v1"),
  ("lmstudio", "http://localhost:1234/v1"),
  ("vllm",     "http://localhost:8000/v1"),
  ("llamacpp", "http://localhost:8080/v1"),
]
  ## Presets for the local/LAN OpenAI-compatible servers: the second
  ## provider category, supported and ungated but never known-good.
  ## Deliberately separate from `ProviderCatalog` (which feeds
  ## `catalogUrl` and remote validation) and from `KnownGoodCombos`.

proc localBaseFromAddr*(raw: string): string =
  ## Normalize a server address the way `OLLAMA_HOST` spells it
  ## (`127.0.0.1:11434`, `http://host:port`, a bare host) to the
  ## `<base>/v1` OpenAI-compatible base the chat and model endpoints hang
  ## off. Empty when `raw` is empty.
  var s = raw.strip()
  if s == "": return ""
  if "://" notin s: s = "http://" & s
  while s.endsWith("/"): s.setLen(s.len - 1)
  if s.endsWith("/v1"): return s
  s & "/v1"

proc localPresetUrl*(name: string): string =
  ## Base url for a local server preset name, with the `OLLAMA_HOST`
  ## environment override applied to the ollama default. "" for names
  ## that are not local presets.
  let n = name.strip().toLowerAscii
  for (pn, pu) in LocalProviderPresets:
    if pn == n:
      if pn == "ollama":
        let ov = localBaseFromAddr(getEnv("OLLAMA_HOST"))
        if ov != "": return ov
      return pu
  ""

proc localPresets*(): seq[(string, string)] =
  ## Effective local preset list (name, base url), `OLLAMA_HOST` applied.
  for (pn, _) in LocalProviderPresets:
    result.add (pn, localPresetUrl(pn))

proc localPresetNameForUrl*(url: string): string =
  ## Preset name whose base url matches `url`, "" when none does. Lets a
  ## pasted `http://localhost:11434/v1` be named `ollama` instead of
  ## `defaultNameFromUrl`'s `localhost`.
  let want = url.strip().strip(chars = {'/'}).toLowerAscii
  if want == "": return ""
  for (pn, pu) in LocalProviderPresets:
    if want == localPresetUrl(pn).strip(chars = {'/'}) or
       want == pu.strip(chars = {'/'}):
      return pn
  ""

proc localPresetsLine*(): string =
  ## The second-category hint line printed beside the known-good
  ## "supported:" list. Local presets are never merged into that list.
  var parts: seq[string]
  for (pn, pu) in localPresets():
    parts.add pn & " (" & pu & ")"
  "  local: " & parts.join(", ")

proc gateExperimental*(p: Profile): bool =
  ## True if the profile is allowed to run a turn under current policy:
  ## empty profile (caller handles that), known-good model, local/LAN
  ## provider (the second category: supported and ungated, never
  ## known-good), or the `--experimental` override. False otherwise —
  ## caller should bail out and call `explainExperimentalGate` for the
  ## user-facing hint.
  p.name == "" or isKnownGood(p) or isLocalProfile(p) or
    experimentalEnabled

proc emitTestFrameEvent*() =
  ## Same hook as turns.nim's emitTestFrameEvent, for render boundaries that
  ## live in config.nim (the experimental-gate refusal). Tests synchronize on
  ## this instead of wall-clock polling.
  when defined(posix):
    let fdText = runtime.get("frame_fd")
    if fdText.len > 0:
      try:
        let fd = cint(parseInt(fdText))
        var ch = 'f'
        discard posix.write(fd, addr ch, 1)
        let ackText = runtime.get("frame_ack_fd")
        if ackText.len > 0:
          let ackFd = cint(parseInt(ackText))
          var ack: array[1, char]
          discard posix.read(ackFd, addr ack[0], 1)
      except CatchableError:
        discard
  elif defined(windows):
    # Same handshake on named pipes; see turns.nim's twin.
    let hText = runtime.get("frame_fd")
    if hText.len > 0:
      try:
        let h = openTestPipe(hText, childWrites = true)
        var ch = 'f'
        var written: int32 = 0
        discard writeFile(h, addr ch, 1, addr written, nil)
        let ackText = runtime.get("frame_ack_fd")
        if ackText.len > 0:
          let ackH = openTestPipe(ackText, childWrites = false)
          var ack: array[1, char]
          var got: int32 = 0
          discard readFile(ackH, addr ack[0], 1, addr got, nil)
      except CatchableError:
        discard

proc experimentalGateText*(p: Profile): string =
  ## The experimental-gate notice as a string (magenta styling applied
  ## by the caller's err path). Empty when the profile is not gated.
  let dot = p.name.find('.')
  let display =
    if dot < 0: p.name
    else: p.name[0 ..< dot] & " " & p.name[dot+1 .. ^1]
  display & " is experimental (start 3code with --experimental to use anyway, not recommended)"

proc explainExperimentalGate*(p: Profile) =
  stdout.styledWriteLine fgMagenta,
    experimentalGateText(p),
    resetStyle
  emitTestFrameEvent()

proc hasKnownGoodModel*(prov: ProviderRec): bool =
  for m in prov.models:
    if knownGoodFamily(prov.name, m) != "": return true
  false

proc orderedModels*(prov: ProviderRec): seq[string] =
  ## Models in the order the user entered them in the provider wizard, as
  ## persisted in the config file. Completion cycling, `:model` listing and
  ## default selection all use this order; the first entry is the default
  ## when switching providers. Verification-class models never appear:
  ## decision models cannot run a turn, so ordinary lists skip them
  ## (`:verifier` is their only surface).
  for m in prov.models:
    if isDecisionModel(m): continue
    result.add m

proc firstModel*(prov: ProviderRec): string =
  ## First model in wizard-entered order: the default when switching
  ## providers or booting with a model-less `current`. Decision models
  ## are skipped (see `orderedModels`): the default must be a model that
  ## can actually run a turn.
  let m = orderedModels(prov)
  if m.len > 0: m[0] else: ""

proc rememberedModel*(prov: ProviderRec): string =
  ## The model `:provider <name>` lands on: the provider's persisted
  ## selection when it still resolves against its models list, else the
  ## first wizard-entered model. Stale entries (model since removed in an
  ## edit) fall back silently — and so does a remembered decision model,
  ## which is verifier-only and cannot carry ordinary turns.
  if prov.currentModel != "":
    let i = prov.findModel(prov.currentModel)
    if i >= 0 and not isDecisionModel(prov.models[i]):
      return prov.models[i]
  firstModel(prov)

proc setCurrentModel*(provName, model: string) =
  ## Record `model` as `provName`'s persisted default; the next
  ## `writeConfigFile` flushes it. `model` is resolved against the
  ## provider's models list first so the config always stores a list id,
  ## never a wire spelling that only the known-good table knows.
  for i, pr in activeProviders:
    if pr.name == provName:
      let idx = pr.findModel(model)
      activeProviders[i].currentModel =
        if idx >= 0: pr.models[idx] else: model
      break

proc currentProvider*(): ProviderRec =
  let dot = activeCurrent.find('.')
  let name = if dot < 0: activeCurrent else: activeCurrent[0 ..< dot]
  for pr in activeProviders:
    if pr.name == name: return pr
  ProviderRec()

proc providerAllowed*(name: string): bool =
  ## Whether `name` may run turns in this session: always true while
  ## `limitproviders` is empty (the default), else exact membership.
  ## Gates profile resolution, `:provider`/`:model` picks, completion
  ## and the verifier pool — never the provider management verbs.
  providerWhitelist.len == 0 or name in providerWhitelist

proc selectableProviders*(): seq[ProviderRec] =
  ## `activeProviders` narrowed to the `limitproviders` whitelist: the
  ## list every pick surface offers. Management ops (`:provider
  ## add|edit|rm`, the CLI, config writes) keep the full list, so a
  ## limited directory never loses the providers it cannot run.
  if providerWhitelist.len == 0: return activeProviders
  for pr in activeProviders:
    if providerAllowed(pr.name): result.add pr

proc providerForProfile*(prof: Profile): ProviderRec =
  ## The provider rec backing a profile, looked up by the provider prefix
  ## of `prof.name` ("nebius.zai-org/GLM-5.1" -> nebius). Falls back to
  ## `currentProvider()` when the name has no dot (e.g. a bare default).
  let dot = prof.name.find('.')
  if dot >= 0:
    let name = prof.name[0 ..< dot]
    for pr in activeProviders:
      if pr.name == name: return pr
  return currentProvider()

var subscriptionTokenForImpl*: proc(provider: string): string {.closure.}
  ## Indirection so config.nim stays free of the OAuth stack: startup
  ## installs auth_xai's resolver here. Nil means no subscription auth in
  ## this binary (tests, minimal builds) — oauth providers then fail
  ## closed (empty bearer).

proc subscriptionBearer*(p: Profile): string =
  ## Bearer resolver installed as `api.bearerHook` at startup. Returns ""
  ## for key-based providers (hook result falls back to `p.key`); for
  ## `auth = "oauth"` providers it vends the stored subscription token,
  ## refreshing when near expiry. During wizard verify the provider is not
  ## in `activeProviders` yet, so empty-key profiles whose name is a known
  ## subscription target also resolve.
  if subscriptionTokenForImpl == nil: return ""
  let dot = p.name.find('.')
  let name = if dot >= 0: p.name[0 ..< dot] else: ""
  for pr in activeProviders:
    if pr.name == name:
      if pr.auth != "oauth": return ""
      return subscriptionTokenForImpl(pr.name)
  if p.key == "" and name != "":
    return subscriptionTokenForImpl(name)
  ""

var extraHeadersImpl*: proc(provider: string): seq[(string, string)] {.closure.}
  ## Same indirection as `subscriptionTokenForImpl`: config stays free of
  ## the auth modules. Startup installs `chatgptExtraHeaders` below.

func isOpenRouterProfile*(p: Profile): bool =
  ## Provider prefix is the established dispatch; the URL host catches a
  ## renamed section (`or.foo`) still pointed at openrouter.ai.
  if providerOf(p) == "openrouter": return true
  try:
    parseUri(p.url).hostname.toLowerAscii == "openrouter.ai"
  except CatchableError:
    false

proc openrouterAttributionHeaders*(): seq[(string, string)] =
  ## App attribution (openrouter.ai/docs/app-attribution): the referer is
  ## the app's identity in rankings, the title its display name, the
  ## categories its marketplace placement. `X-Title` stays alongside the
  ## current `X-OpenRouter-Title` for older OpenRouter-compatible gateways.
  ## Every value is a template (`expandTemplate`), so a fork sets
  ## `[settings] name` / `title` / `identifier` / `openrouter_title` /
  ## `openrouter_categories` instead of inheriting 3code's identity.
  let ident = expandTemplate(
    if appIdentifierSetting != "": appIdentifierSetting
    else: DefaultAppIdentifier)
  if ident != "":
    result.add ("HTTP-Referer", ident)
  let title = expandTemplate(
    if openrouterTitleSetting != "": openrouterTitleSetting
    else: DefaultOpenRouterTitle)
  if title != "":
    result.add ("X-OpenRouter-Title", title)
    result.add ("X-Title", title)
  # Categories take any mix of commas and whitespace as the delimiter;
  # OpenRouter wants one comma-separated list.
  let rawCategories = expandTemplate(
    if openrouterCategoriesSetting != "": openrouterCategoriesSetting
    else: DefaultOpenRouterCategories)
  var categories: seq[string]
  for word in rawCategories.split({',', ' ', '\t', '\n', '\r'}):
    if word.len > 0: categories.add word
  if categories.len > 0:
    result.add ("X-OpenRouter-Categories", categories.join(","))

proc extraHeadersFor*(p: Profile): seq[(string, string)] =
  ## Extra request headers for `p`, resolved by provider prefix
  ## ("chatgpt.gpt-5.4" -> chatgpt). Installed as `api.extraHeadersHook`.
  if appAttributionEnabled and isOpenRouterProfile(p):
    for kv in openrouterAttributionHeaders(): result.add kv
  if extraHeadersImpl == nil: return
  let dot = p.name.find('.')
  if dot < 0: return
  for kv in extraHeadersImpl(p.name[0 ..< dot]): result.add kv

proc chatgptExtraHeaders*(provider: string): seq[(string, string)] =
  ## Headers the ChatGPT Codex backend requires on every request, keyed
  ## to the stored subscription token's account id. Empty seq for any
  ## other provider (and when logged out: the bearer fails first).
  if provider.toLowerAscii != "chatgpt": return
  result = @[("OpenAI-Beta", "responses=experimental"),
             ("originator", "3code")]
  let acc = auth_openai.accountId()
  if acc != "":
    result.add ("chatgpt-account-id", acc)

func dedupModels*(models: seq[string]): seq[string] =
  ## First occurrence wins, keyed on the canonical name. Providers list
  ## one model under two spellings (mistral serves `glm-5-2` and
  ## `zai-glm-5-2`); pickers and config writes want each model once.
  var seen: seq[string]
  for m in models:
    let key = normalizeModelName(m)
    if key notin seen:
      seen.add key
      result.add m

proc splitModels*(s: string): seq[string] =
  ## Whitespace- (and comma-) separated list of bare model names. Family
  ## lives elsewhere — a non-empty [provider] `family` overrides the
  ## curated family; otherwise KnownGoodCombos hardcodes it. Twin
  ## spellings of one model collapse to the first (`glm-5-2` and
  ## `zai-glm-5-2` are the same model on mistral).
  for raw in s.splitWhitespace:
    let m = raw.strip(chars = {',', ' '})
    if m.len > 0: result.add m
  result = dedupModels(result)

func dedupModelsExact*(models: seq[string]): seq[string] =
  ## Local servers own their model ids: two ids that only differ in
  ## spelling (case, author prefix, tag) are two models the server
  ## serves, so only exact repeats collapse.
  var seen: seq[string]
  for m in models:
    if m notin seen:
      seen.add m
      result.add m

proc splitModelsExact*(s: string): seq[string] =
  ## Whitespace- (and comma-) separated local model ids, kept verbatim:
  ## no `normalizeModelName` rewriting, no curated aliasing.
  for raw in s.splitWhitespace:
    let m = raw.strip(chars = {',', ' '})
    if m.len > 0: result.add m
  result = dedupModelsExact(result)

proc formatModels*(models: seq[string]): string = models.join(" ")

func canonicalSettingsKey*(key: string): string =
  ## The one spelling per `[settings]` key: aliases (`sandbox_enabled`,
  ## `max-timeout`, the legacy `mode`) collapse onto the canonical form
  ## so overlay bookkeeping (`userSettingsRaw`, `storeOverlayKeys`)
  ## cannot be split by a spelling choice, whatever file wrote it.
  case key
  of "sandbox_enabled": "sandbox"
  of "patient-retry": "patient_retry"
  of "max-timeout": "max_timeout"
  of "force-timeout": "force_timeout"
  of "network_quiet_timeout": "network-quiet-timeout"
  of "banner-lines": "banner_lines"
  of "verifier-model": "verifier_model"
  of "bash-path": "bash_path"
  of "allow_empty_prompt": "allow-empty-prompt"
  of "system_command_prefixes": "system-command-prefixes"
  of "user-agent": "user_agent"
  of "limit-providers", "limit_providers": "limitproviders"
  of "show-reasoning": "show_reasoning"
  of "app-attribution", "app_attribution": "app_attribution"
  of "editing_mode", "editing": "editing-mode"
  of "mode": "tone"
  else: key

proc parseNetworkQuietTimeout(raw: string; secs: var int): bool =
  ## True when `raw` is a legal `network-quiet-timeout`: a non-negative
  ## whole number of seconds whose millisecond form fits in `int`.
  ## 0 (unlimited) is legal. Negative, non-integer, empty, and overflow
  ## are not. `secs > high(int) div 1000` is the overflow `parseInt`
  ## itself does not catch.
  let s = raw.strip
  if s.len == 0: return false
  try:
    let n = parseInt(s)
    if n < 0 or n > high(int) div 1000: return false
    secs = n
    true
  except ValueError:
    false

proc applySettingsValue*(key, raw: string) =
  ## Apply one `[settings]` key/value to the process globals — the single
  ## dialect shared by `parseConfigFile`, the plugin-default bootstrap and
  ## the directory store overlay (`applyDirSettingsOverlay`), so every
  ## source behaves identically. `raw` is the value as written. Two keys
  ## are owned elsewhere and not handled here: `current` (a profile pointer each
  ## caller resolves its own way) and `dirconfig` (store placement is a
  ## user-config decision alone — a store can never relocate the stores,
  ## or it would grant itself authority).
  let v = raw
  case key
  of "editing-mode", "editing_mode", "editing":
    # Editor keymap: readline (default), vim, or both. Applied where the
    # shortcuts land (see configureEditing): ESC routing changes when vi
    # claims it.
    case v.strip.toLowerAscii
    of "readline", "emacs": vim.editingMode = vim.emReadline
    of "vim", "vi": vim.editingMode = vim.emVim
    of "both": vim.editingMode = vim.emBoth
    else: discard
  of "notify":
    case v.toLowerAscii
    of "on", "true", "yes", "1": notifyEnabled = true
    of "off", "false", "no", "0": notifyEnabled = false
    else: discard
  of "tab-title":
    # Same boolean dialect as `notify`. Default on; an explicit `off`
    # keeps 3code off the terminal tab title entirely.
    case v.toLowerAscii
    of "on", "true", "yes", "1": tabTitleEnabled = true
    of "off", "false", "no", "0": tabTitleEnabled = false
    else: discard
  of "streaming":
    # Same boolean dialect as `notify`. Default is on (set in types.nim);
    # an explicit `off` opts into the reliable request/response path.
    case v.toLowerAscii
    of "on", "true", "yes", "1": streamingEnabled = true
    of "off", "false", "no", "0": streamingEnabled = false
    else: discard
  of "show_reasoning", "show-reasoning":
    # Same boolean dialect. Default off (types.nim): an explicit `on`
    # streams model reasoning into scrollback as a reasoning item instead
    # of scrubbing it across the ticker row. Read at process start — no
    # in-session toggle, so it takes effect on the next session.
    case v.toLowerAscii
    of "on", "true", "yes", "1": showReasoningEnabled = true
    of "off", "false", "no", "0": showReasoningEnabled = false
    else: discard
  of "verifier":
    # Explicit enable/disable of the selected verifier model. Absent
    # means "on while a model is selected" so the common config
    # carries only the selection.
    verifierExplicitSeen = true
    case v.toLowerAscii
    of "on", "true", "yes", "1": verifierEnabled = true
    of "off", "false", "no", "0": verifierEnabled = false
    else: discard
  of "verifier_model", "verifier-model":
    if v.strip != "": verifierModelSpec = v.strip
  of "sandbox", "sandbox_enabled":
    # Same boolean dialect as `notify`/`streaming`. Default on; an
    # explicit `off` disables sandbox enforcement entirely (bash runs
    # unconfined, in-process checks pass through).
    case v.toLowerAscii
    of "on", "true", "yes", "1": sandboxEnabled = true
    of "off", "false", "no", "0": sandboxEnabled = false
    else: discard
  of "computer":
    # Same boolean dialect. Session-scoped in spirit: this line exists
    # so tests and scripted runs can arm computer use; the :computer
    # toggle never writes it back. Inert unless compiled with
    # -d:computerUse (computerUseBuild, the release kill-switch).
    case v.toLowerAscii
    of "on", "true", "yes", "1":
      if computerUseBuild: computerUseEnabled = true
    of "off", "false", "no", "0": computerUseEnabled = false
    else: discard
  of "allow-empty-prompt", "allow_empty_prompt":
    # Same boolean dialect. Default on; an explicit `off` makes an
    # empty submit a no-op again (the pre-continuation behavior).
    case v.toLowerAscii
    of "on", "true", "yes", "1": allowEmptyPromptEnabled = true
    of "off", "false", "no", "0": allowEmptyPromptEnabled = false
    else: discard
  of "app_attribution", "app-attribution":
    # Same boolean dialect. Default on (types.nim): an explicit `off`
    # drops the OpenRouter attribution headers from every model request.
    case v.toLowerAscii
    of "on", "true", "yes", "1": appAttributionEnabled = true
    of "off", "false", "no", "0": appAttributionEnabled = false
    else: discard
  of "patient_retry", "patient-retry":
    # Same boolean dialect. Default on; an explicit `off` makes
    # retryable failures surface after the initial ramp-up (~1min)
    # instead of entering the long patient hold.
    case v.toLowerAscii
    of "on", "true", "yes", "1": patientRetryEnabled = true
    of "off", "false", "no", "0": patientRetryEnabled = false
    else: discard
  of "browserfetch":
    # Same boolean dialect, default off (types.nim): opting in keeps
    # a shared headless Chrome around for JS-shell web fetches.
    # Inert unless compiled with -d:browserFetch
    # (browserFetchBuild, the kill-switch).
    case v.toLowerAscii
    of "on", "true", "yes", "1":
      if browserFetchBuild: browserFetchEnabled = true
    of "off", "false", "no", "0": browserFetchEnabled = false
    else: discard
  of "auto-update":
    # Same boolean dialect. Tri-state: "" keeps the build-time default.
    case v.strip.toLowerAscii
    of "on", "true", "yes", "1": autoUpdateSetting = "on"
    of "off", "false", "no", "0": autoUpdateSetting = "off"
    else: discard
  of "sandbox_wall_warn":
    # Silences only the Windows "wall not set up" warning; the
    # fence itself is unaffected.
    case v.toLowerAscii
    of "on", "true", "yes", "1": sandboxWallWarn = true
    of "off", "false", "no", "0": sandboxWallWarn = false
    else: discard
  of "max_timeout", "max-timeout":
    # Whole seconds. Schema validation already rejected non-numbers,
    # so a parse failure here is unreachable in practice.
    try: maxTimeoutSetting = v.strip.parseInt
    except ValueError: discard
  of "network-quiet-timeout", "network_quiet_timeout":
    # Tri-state seconds. 0 is unlimited and must stick; a bad value
    # leaves the previous setting alone (validateConfig already
    # rejected it on the file path).
    var secs = 0
    if parseNetworkQuietTimeout(v, secs): networkQuietTimeoutSetting = secs
  of "force_timeout", "force-timeout":
    try: forceTimeoutSetting = v.strip.parseInt
    except ValueError: discard
  of "banner_lines", "banner-lines":
    try: bannerLinesSetting = v.strip.parseInt
    except ValueError: discard
  of "tone", "mode":
    # `auto` detects the background (default); `dark`/`light` force a
    # palette. `mode`/`bright` are the legacy spellings and stay
    # accepted so existing configs keep working.
    case v.strip.toLowerAscii
    of "auto": colorModePref = cmAuto
    of "dark": colorModePref = cmDark
    of "light", "bright": colorModePref = cmLight
    else: discard
  of "bash_path", "bash-path":
    bashPathOverride = v
  of "bash":
    bashSourcePref = v.strip.toLowerAscii
  of "user_agent", "user-agent":
    # The `$vars` in the template belong to modelUserAgent's expansion,
    # not to any environment lookup.
    userAgentTemplate = raw
  of "system-command-prefixes", "system_command_prefixes":
    # Each non-whitespace character is one prefix; assignment (not
    # accumulation), so a later line replaces the inherited set.
    # An empty value is a schema error validateConfig reports with
    # path:line; keep the last good set here so a broken line
    # cannot strip command entry mid-parse.
    let norm = normalizeCommandPrefixes(v)
    if norm != "": commandPrefixes = norm
  of "limitproviders", "limit-providers", "limit_providers":
    # Comma- (or whitespace-) separated provider names; assignment, not
    # accumulation. Any name is legal — a whitelist may pre-list a
    # provider before it is configured. Empty value means no limit and
    # is a schema error (validateConfig), reached here only via a
    # plugin default.
    providerWhitelist = @[]
    for part in v.split({',', ' ', '\t'}):
      let n = part.strip
      if n.len > 0: providerWhitelist.add n
  of "allow_root", "trace_file", "debug_log", "force_sync_output",
     "termdbg", "ask_timeout_ms", "rpc":
    # Runtime knobs served by the runtime.nim store. Applied here, never
    # recorded: only `parseConfigFile` captures the file's own line for
    # the `writeConfigFile` round-trip, so a store overlay's value can
    # cascade into the store without leaking into the user config.
    runtime.put(key, v)
  else: discard

type
  RawEntry* = tuple[section, key, value: string, line: int]
    ## A key/value pair as written, with the line it
    ## appeared on. Collected during the streaming parse so `validateConfig`
    ## can report `path:line:` for a bad section/key/value without re-reading.

when computerUseBuild:
  const ComputerSettingKeys: seq[string] = @["computer"]
else:
  const ComputerSettingKeys: seq[string] = @[]

const
  PermittedSections = ["settings", "agent-identity", "search", "colors",
                       "provider", "params", "shortcuts", "plugins", "test"]
  AgentIdentityKeys = ["name", "title", "identifier", "openrouter-title",
                       "openrouter-categories", "user-agent"]
  EditingModes = ["readline", "vim", "both"]
  SettingsKeys = @["editing-mode", "editing_mode", "editing",
                  "current", "notify", "streaming", "sandbox",
                  "sandbox_enabled", "patient_retry", "patient-retry",
                  "sandbox_wall_warn", "max_timeout", "max-timeout",
                  "force_timeout", "force-timeout",
                  "network-quiet-timeout", "network_quiet_timeout",
                  "banner_lines", "banner-lines",
                  "browserfetch",
                  "show_reasoning", "show-reasoning",
                  "tone", "mode", "bash_path", "bash-path",
                  "bash", "auto-update", "tab-title",
                  "allow-empty-prompt", "allow_empty_prompt",
                  "app_attribution", "app-attribution",
                  "verifier", "verifier_model", "verifier-model",
                  "user_agent", "user-agent",
                  "dirconfig",
                  "system-command-prefixes", "system_command_prefixes",
                  "limitproviders", "limit-providers",
                  "limit_providers",
                  "allow_root", "trace_file", "debug_log",
                  "force_sync_output", "termdbg", "ask_timeout_ms", "rpc"] &
    ComputerSettingKeys
  SettingsRuntimeKeys = ["allow_root", "trace_file", "debug_log",
                         "force_sync_output", "termdbg", "ask_timeout_ms",
                         "rpc"]
    ## `[settings]` keys served by the `runtime.nim` store; their raw lines
    ## round-trip through `activeExtraConf`.
  SettingOverrideKeys = ["editing-mode", "bash", "bash_path",
                         "auto-update", "computer"]
    ## `[settings]` keys with no dedicated serializer in `writeConfigFile`:
    ## their lines round-trip from the write target's own parsed settings
    ## (`userSettingsRaw`) and `:setting` overrides them explicitly.
  SearchKeys = ["exa-key", "brave-key", "key", "engine"]
  ColorKeys = ["bright-white", "off-white", "dim-white", "token-bar",
               "private-bar"]
  ProviderKeys = ["name", "url", "key", "model_prefix", "family",
                  "models", "reasoning", "reasonings", "tier", "tiers",
                  "auth", "current_model", "current-model"]
  ProviderParamsKeys = ["temperature", "max-tokens", "max_tokens",
                        "think-back", "think_back",
                        "context-window", "context_window",
                        "allow-private", "allow_private", "vision"]
  ParamsScopeKeys = ["provider", "model"]
  PluginKeys = ["disable", "tools", "debug", "lib", "sync_ms", "tool_ms"]
  TestKeys = ["frame_fd", "frame_ack_fd", "ticker_fd", "ticker_ack_fd",
              "api_continue_fd", "gui_live", "stub_responses",
              "http_stub_responses", "stub_sandbox", "hold_sandbox_setup",
              "stub_verify_delay_ms", "screenshot_src", "geometry_audit",
              "config_write_trace", "btw_trace", "term_rows"]
  ThinkBackValues = ["none", "turn", "all"]
  SearchEngines = ["exa", "parallel", "brave"]
  # `light` is the canonical light-background value; `bright` is the
  # legacy spelling and stays accepted so existing configs keep working.
  ColorModes = ["auto", "dark", "light", "bright"]
  BoolValues = ["on", "true", "yes", "1", "off", "false", "no", "0"]

proc permittedKey(section, key: string): bool =
  case section
  of "settings": key in SettingsKeys
  of "agent-identity": key in AgentIdentityKeys
  of "search": key in SearchKeys
  of "colors":
    # Plain key or a `-light` suffixed variant of a permitted base.
    let base = if key.endsWith("-light"): key[0 ..< key.len - 6] else: key
    base in ColorKeys
  of "provider": key in ProviderKeys
  of "params": key in ProviderParamsKeys or key in ParamsScopeKeys
  of "plugins": key in PluginKeys
  of "test": key in TestKeys
  of "shortcuts": key in minline.ShortcutNames
  else: false

func validFamilyName*(s: string): bool =
  ## One relative filename component: `[A-Za-z0-9][A-Za-z0-9._-]*`.
  ## Rejects `/`, `\`, `.`, `..`, absolute paths, empty components, and
  ## any other name that is not that single component. `s` is stripped.
  if s.len == 0: return false
  if s[0] notin {'A'..'Z', 'a'..'z', '0'..'9'}: return false
  for c in s:
    if c notin {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-'}: return false
  true

proc validateSettingValue*(key, value: string): string =
  ## Schema check for one `[settings]` key/value pair: the body of a
  ## `validateConfig` violation (no `path:line:` prefix), shared by the
  ## file parser and `:setting` so both reject the same values with the
  ## same words. Empty values are the caller's check (the file parser's
  ## `current` exception does not apply to `:setting`).
  if key in ["notify", "streaming", "show_reasoning",
      "show-reasoning", "sandbox", "sandbox_enabled",
                  "patient_retry", "patient-retry",
      "sandbox_wall_warn", "auto-update", "tab-title", "verifier",
      "allow-empty-prompt", "allow_empty_prompt",
      "app_attribution", "app-attribution", "computer", "browserfetch"] and
      value.strip.toLowerAscii notin BoolValues:
    return &"bad value '{value}' for '{key}' " &
           "(expected on/off/true/false/yes/no/1/0)"
  if key in ["verifier_model", "verifier-model"]:
    let v = value.strip
    let dot = v.find('.')
    if dot <= 0 or dot == v.len - 1:
      return &"bad value '{v}' for '{key}' " &
             "in [settings] (expected provider.model, e.g. " &
             "openrouter.typesafe/jev-latest)"
  if key in ["max_timeout", "max-timeout",
             "force_timeout", "force-timeout"]:
    try: discard parseInt(value.strip)
    except ValueError:
      return &"bad value '{value}' for '{key}' " &
             "in [settings] (expected a whole number of seconds)"
  if key in ["network-quiet-timeout", "network_quiet_timeout"]:
    var secs = 0
    if not parseNetworkQuietTimeout(value, secs):
      return &"bad value '{value}' for '{key}' " &
             "in [settings] (expected a non-negative whole number of " &
             "seconds whose millisecond form fits in an int; 0 means unlimited)"
  if key in ["banner_lines", "banner-lines"]:
    try:
      if parseInt(value.strip) < 1:
        raise newException(ValueError, "")
    except ValueError:
      return &"bad value '{value}' for '{key}' " &
             "in [settings] (expected a whole number of lines, 1 or more)"
  if key in ["tone", "mode"] and
      value.strip.toLowerAscii notin ColorModes:
    return &"unknown tone '{value}' " &
           "(expected one of: auto, dark, light)"
  if key in ["editing-mode", "editing_mode", "editing"] and
      value.strip.toLowerAscii notin EditingModes:
    return &"unknown editing mode '{value}' " &
           "(expected one of: readline, vim, both)"
  if key == "dirconfig" and
      value.strip.toLowerAscii notin DirConfigValues:
    return &"bad value '{value}' for 'dirconfig' " &
           "in [settings] (expected one of: project, user)"
  if key == "ask_timeout_ms":
    try: discard parseInt(value.strip)
    except ValueError:
      return &"bad value '{value}' for '{key}' " &
             "(expected a whole number of milliseconds)"
  ""

proc validateConfig*(path: string; entries: seq[RawEntry]): string =
  ## Reject unknown sections, bad enum values, empty values, and an
  ## unsafe [provider] `family`. Returns
  ## the first violation as a `path:line:` message, or "" when the config
  ## is schema-clean. The caller decides how to surface it
  ## (`parseConfigFile` passes it to `die` with `ExitConfig`). Unknown keys
  ## are NOT violations: they are skipped here and reported as warnings by
  ## `configWarnings`, so a config written by a newer 3code still boots.
  ## Empty `current`/`key`/`url`/`models` are tolerated here — those are
  ## structural gaps `loadProfile` already diagnoses with its own messages;
  ## this pass is about the schema, not provider completeness.
  for ent in entries:
    if ent.section notin PermittedSections:
      return &"{path}:{ent.line}: unknown section [{ent.section}]"
    if not permittedKey(ent.section, ent.key):
      # Warned-and-ignored (see configWarnings); skipping also keeps the
      # empty-value/value checks below off keys nothing reads anyway.
      continue
    if ent.value.strip == "":
      # Empty key is fine for auth=oauth providers (and is also a structural
      # gap loadProfile diagnoses). Empty current/url/models likewise.
      # Empty [shortcuts] values are explicit unbinds, so they are allowed.
      if not (ent.section == "provider" and ent.key == "key") and
         not (ent.section == "settings" and ent.key == "current") and
         not (ent.section == "params" and ent.key == "model") and
         not (ent.section == "shortcuts"):
        return &"{path}:{ent.line}: empty value for '{ent.key}' in [{ent.section}]"
    case ent.section
    of "search":
      if ent.key == "engine" and
          ent.value.strip.toLowerAscii notin SearchEngines:
        return &"{path}:{ent.line}: unknown search engine '{ent.value}' " &
               "(expected one of: exa, parallel, brave)"
    of "plugins":
      if ent.key in ["tools", "debug"] and
          ent.value.strip.toLowerAscii notin BoolValues:
        return &"{path}:{ent.line}: bad value '{ent.value}' for '{ent.key}' " &
               "(expected on/off/true/false/yes/no/1/0)"
    of "settings":
      let m = validateSettingValue(ent.key, ent.value)
      if m != "": return &"{path}:{ent.line}: {m}"
    of "params":
      # `provider` and `model` are scope keys (plain strings, `model` may
      # be empty for a provider-wide entry); the rest carry typed values
      # checked here.
      case ent.key
      of "temperature":
        try: discard parseFloat(ent.value.strip)
        except ValueError:
          return &"{path}:{ent.line}: bad value '{ent.value}' for 'temperature' " &
                 "in [params] (expected a number like 0.4)"
      of "max-tokens", "max_tokens", "context-window", "context_window":
        try: discard parseInt(ent.value.strip)
        except ValueError:
          return &"{path}:{ent.line}: bad value '{ent.value}' for '{ent.key}' " &
                 "in [params] (expected a whole number of tokens)"
      of "think-back", "think_back":
        if ent.value.strip.toLowerAscii notin ThinkBackValues:
          return &"{path}:{ent.line}: unknown think-back mode '{ent.value}' " &
                 "(expected one of: none, turn, all)"
      of "allow-private", "allow_private", "vision":
        if ent.value.strip.toLowerAscii notin BoolValues:
          return &"{path}:{ent.line}: bad value '{ent.value}' for '{ent.key}' " &
                 "in [params] (expected on or off)"
      else: discard
    of "shortcuts":
      if ent.value.strip != "":
        try:
          discard minline.parseShortcutSpec(ent.value)
        except ValueError:
          return &"{path}:{ent.line}: invalid shortcut value '{ent.value}' for '{ent.key}'"
    of "provider":
      # Empty is the generic empty-value error above and stays unset
      # (no override). A present name must be one relative filename
      # component so `findSystemPromptOverride` cannot escape its
      # directory. Mixed case is accepted here; parse lowercases it.
      if ent.key == "family" and not validFamilyName(ent.value.strip):
        return &"{path}:{ent.line}: bad value '{ent.value}' for 'family' " &
               "in [provider] (expected a single relative filename " &
               "component like local-coding)"
    else: discard
  ""

proc configWarnings*(path: string; entries: seq[RawEntry]): seq[string] =
  ## Every unknown key in a known section, as `path:line:` lines. These are
  ## warnings, not errors: each key is ignored and the rest of the config
  ## loads. Unknown sections stay fatal (`validateConfig`). Collected per
  ## `parseConfigFile` run into `activeConfigWarnings`; startup callers
  ## print them once.
  for ent in entries:
    if ent.section in PermittedSections and
        not permittedKey(ent.section, ent.key):
      result.add &"{path}:{ent.line}: unknown key '{ent.key}' in [{ent.section}] (ignored)"

proc applyPluginConfigDefaults() =
  ## Set every `[settings]` global a plugin registered a default for,
  ## immediately before the user's own entries parse over them. The
  ## precedence ladder is: compiled default < plugin default < the
  ## user's config line < a CLI flag (flags apply after every parse).
  ## Called at every parse start, so the mid-session re-parse in
  ## writeConfigFile lands on the same values the session started with.
  ## Key set and value dialect mirror plugins.nim's registration-time
  ## validation (pluginDefaultCheck); a key that slips past one side is
  ## ignored by the other, never fatal.
  for d in plugins.pluginConfigDefaultsAll():
    if d.section != "settings": continue
    let v = d.value.strip
    case d.key
    of "notify": notifyEnabled = v.toLowerAscii in ["on", "true", "yes", "1"]
    of "streaming": streamingEnabled = v.toLowerAscii in ["on", "true", "yes", "1"]
    of "sandbox", "sandbox_enabled":
      sandboxEnabled = v.toLowerAscii in ["on", "true", "yes", "1"]
    of "patient_retry", "patient-retry":
      patientRetryEnabled = v.toLowerAscii in ["on", "true", "yes", "1"]
    of "sandbox_wall_warn":
      sandboxWallWarn = v.toLowerAscii in ["on", "true", "yes", "1"]
    of "browserfetch":
      browserFetchEnabled = v.toLowerAscii in ["on", "true", "yes", "1"]
    of "allow-empty-prompt", "allow_empty_prompt":
      allowEmptyPromptEnabled = v.toLowerAscii in ["on", "true", "yes", "1"]
    of "tab-title":
      tabTitleEnabled = v.toLowerAscii in ["on", "true", "yes", "1"]
    of "computer":
      if computerUseBuild:
        computerUseEnabled = v.toLowerAscii in ["on", "true", "yes", "1"]
    of "max_timeout", "max-timeout":
      try: maxTimeoutSetting = v.parseInt
      except ValueError: discard
    of "force_timeout", "force-timeout":
      try: forceTimeoutSetting = v.parseInt
      except ValueError: discard
    of "banner_lines", "banner-lines":
      try: bannerLinesSetting = v.parseInt
      except ValueError: discard
    of "tone", "mode":
      case v.toLowerAscii
      of "auto": colorModePref = cmAuto
      of "dark": colorModePref = cmDark
      of "light": colorModePref = cmLight
      else: discard
    of "bash": bashSourcePref = v
    of "bash_path", "bash-path": bashPathOverride = v
    of "user_agent", "user-agent": userAgentTemplate = v
    else: discard

proc parseConfigFile*(path: string, isProjectStore = false): (string, seq[ProviderRec], Table[string, string], Table[string, string], string, Table[string, string]) {.raises: [ValueError, IOError, OSError].} =
  ## Streaming parse so that repeated [provider] and [params] sections
  ## accumulate as lists. Returns
  ## `(current, providers, colors, searchKeys, searchEngine, shortcuts)`;
  ## the parsed `[params]` entries land in `activeParams` as a side
  ## effect (same pattern as the settings toggles above), for
  ## `buildProfile` resolution and `writeConfigFile` persistence.
  ## `searchKeys` maps engine name -> key for each `[search] exa-key` /
  ## `brave-key` set (empty table when none). A legacy bare `[search] key`
  ## is accepted and filed under the active engine for backward compat.
  ## `searchEngine` is the optional `[search] engine` value ("" when absent,
  ## meaning the default `exa`). `colors` is the flat
  ## `[colors]` map (raw keys verbatim, including any `-light` suffix); the
  ## caller routes it through `splitColorOverrides` + `applyColorOverrides`.
  ## Raises `ValueError` (message prefixed `path:line:`) on a malformed
  ## file instead of exiting: `writeConfigFile` re-parses the file
  ## mid-session to merge concurrent instances' edits, and a config that
  ## went bad on disk must surface as a caught error there, not kill the
  ## process. Startup callers (`loadStateOrEmpty`, `loadProfile`) turn the
  ## raise into the same `die` the parser used to do inline.
  ##
  ## `isProjectStore` marks the discovered `.3code/config` layer: its
  ## security switches (`sandbox`, `sandbox_wall_warn`) and `dirconfig`
  ## are NOT applied here. Those keys belong to
  ## `dirsettings.applyDirConfig`, the store overlay
  ## that lets a project store tighten security but never weaken it (and
  ## never relocate the stores). Everything else in the file layers
  ## normally.
  var current = ""
  var searchKeys: Table[string, string]
  var searchEngine = ""
  var providers: seq[ProviderRec]
  var paramList: seq[ParamsRec]
  var colors: Table[string, string]
  var shortcuts: Table[string, string]
  var section = ""
  var prov: ProviderRec
  var inProvider = false
  var paramRec: ParamsRec
  var inParams = false
  var entries: seq[RawEntry]
  verifierExplicitSeen = false
  # Reset every overlay-sourceable global the file may not carry, so a
  # re-parse cannot inherit a store overlay's value as if the user had
  # set it (the overlay re-applies its own keys afterwards).
  providerWhitelist = @[]
  userSettingsRaw.clear()
  settingOverrides.clear()
  activeExtraConf = @[]
  applyPluginConfigDefaults()
  let stream = newFileStream(path, fmRead)
  if stream == nil: raise newException(ValueError, "cannot open " & path)
  var p: CfgParser
  p.open(stream, path)
  proc flushParams() =
    if inParams:
      paramList.add paramRec
      paramRec = ParamsRec()
      inParams = false
  proc flush() =
    if inProvider:
      # Backward compat: old configs wrote `model_prefix = "openai/"` and
      # stored bare names like `"gpt-oss-120b"` in `models`. Expand them
      # to full ids here so the rest of the codebase only ever sees full
      # ids. The prefix is never written back out.
      if prov.modelPrefix != "":
        for i in 0 ..< prov.models.len:
          if not prov.models[i].startsWith(prov.modelPrefix):
            prov.models[i] = prov.modelPrefix & prov.models[i]
        prov.modelPrefix = ""
      # Backward compat: an oauth provider whose `auth = "oauth"` line was
      # lost (written by a binary that dropped the field) reads back as an
      # empty-key API-key provider and fails buildProfile's completeness
      # check, silently disabling the provider. An empty key is only ever
      # meaningful for a subscription login, so re-mark the known
      # subscription twins here instead of asking the user to re-add.
      if prov.auth == "" and prov.key == "" and
         prov.name.toLowerAscii in
           ["supergrok", "chatgpt", "claudecode"]:
        prov.auth = "oauth"
      # A local/LAN provider needs no api key: canonicalize the empty key
      # to the placeholder bearer here so every completeness check below
      # (buildProfile, buildVerifierProfile, loadProfile) sees a complete
      # provider. Remote providers keep their strict key requirement.
      ensureLocalKey(prov)
      # A local/LAN server owns its model ids: two ids that only differ in
      # spelling are two models it serves, so only exact repeats collapse.
      # Remote providers keep the canonical-name collapsing (mistral serves
      # `glm-5-2` and `zai-glm-5-2`: one model, one row).
      prov.models =
        if isLocalUrl(prov.url): dedupModelsExact(prov.models)
        else: dedupModels(prov.models)
      providers.add prov
      prov = ProviderRec()
      inProvider = false
  while true:
    let e = p.next
    case e.kind
    of cfgEof: flush(); flushParams(); break
    of cfgSectionStart:
      flush()
      flushParams()
      section = e.section
      if section == "provider": inProvider = true
      if section == "params": inParams = true
    of cfgKeyValuePair, cfgOption:
      entries.add (section, e.key, e.value, p.getLine())
      let v = e.value
      case section
      of "colors":
        colors[e.key] = v
      of "plugins":
        case e.key
        of "disable":
          pluginsDisabledNames = @[]
          for part in v.split(','):
            let n = part.strip
            if n.len > 0: pluginsDisabledNames.add n
        of "tools":
          case v.toLowerAscii
          of "on", "true", "yes", "1": pluginsToolsEnabled = true
          of "off", "false", "no", "0": pluginsToolsEnabled = false
          else: discard
        of "debug":
          case v.toLowerAscii
          of "on", "true", "yes", "1": pluginTraceOn = true
          of "off", "false", "no", "0": pluginTraceOn = false
          else: discard
        of "lib":
          pluginsLibOverride = v
        of "sync_ms", "tool_ms":
          stashRuntime("plugins", e.key, v)
        else: discard
      of "settings":
        # Shared dialect with the plugin defaults and the directory store
        # overlay (applySettingsValue); `current` and `dirconfig` are the
        # two keys with caller-specific owners and are applied inline.
        # The raw line is recorded (canonical key) so writeConfigFile can
        # serialize the user config's own value while a store overlay is
        # in effect.
        case e.key
        of "current": current = v
        of "dirconfig":
          # A repository-controlled file may not relocate the stores:
          # authority over which files are user-owned follows this
          # switch, so only the user config (or an explicit -c layer)
          # may set it.
          if not isProjectStore:
            let dv = v.strip.toLowerAscii
            if dv in DirConfigValues: dirsettings.dirConfigLocation = dv
        # Runtime knobs ride the runtime.nim store; the file's own line
        # is captured for the writeConfigFile round-trip (a store
        # overlay's value cascades through applySettingsValue without
        # being captured, so it never leaks into the user config).
        # `allow_root` is the one authority-bearing knob: a
        # repository-controlled project layer may not silence the root
        # refusal, the same authority rule `sandbox` follows below.
        of "allow_root":
          if not isProjectStore: stashRuntime("settings", e.key, v)
        of "trace_file", "debug_log", "force_sync_output",
           "termdbg", "ask_timeout_ms", "rpc":
          stashRuntime("settings", e.key, v)
        # The project layer's security switches belong to
        # dirsettings.applyDirConfig, the store overlay: applying them
        # here would bypass the cascade's nearest-wins resolution.
        of "sandbox", "sandbox_enabled", "sandbox_wall_warn":
          if not isProjectStore:
            userSettingsRaw[canonicalSettingsKey(e.key)] = e.value
            applySettingsValue(e.key, e.value)
        else:
          userSettingsRaw[canonicalSettingsKey(e.key)] = e.value
          applySettingsValue(e.key, e.value)
      of "agent-identity":
        # The identity templates: the one place name/title/identifier and
        # the OpenRouter headers are configured. Hyphenated keys only.
        case e.key
        of "name": agentNameSetting = v
        of "title": titleSetting = v
        of "identifier": appIdentifierSetting = v
        of "openrouter-title": openrouterTitleSetting = v
        of "openrouter-categories": openrouterCategoriesSetting = v
        of "user-agent": userAgentTemplate = v
        else: discard
      of "test":
        # Harness hooks (see runtime.nim). Values ride verbatim: the fd
        # keys are integers on POSIX and pipe names on Windows.
        stashRuntime("test", e.key, v)
      of "search":
        case e.key
        of "exa-key": searchKeys["exa"] = v
        of "brave-key": searchKeys["brave"] = v
        of "key":
          # Legacy bare key: file it under the active engine (or exa if no
          # engine was set yet). Keeps old single-key configs working.
          searchKeys[if searchEngine != "": searchEngine else: "exa"] = v
        of "engine": searchEngine = v.strip.toLowerAscii
        else: discard
      of "provider":
        case e.key
        of "name": prov.name = v
        of "url": prov.url = v.strip(chars = {'/', ' '})
        of "key": prov.key = v
        of "model_prefix": prov.modelPrefix = v
        of "family":
          # Lowercase at store time so `findSystemPromptOverride` and
          # the `family = ` line `writeConfigFile` emits share one
          # spelling. Empty (after strip) stays unset: no override.
          prov.family = v.strip.toLowerAscii
        of "models": prov.models = splitModelsExact(v)
        of "reasoning": prov.reasoning = v.strip.toLowerAscii
        of "reasonings": prov.reasonings = splitModels(v).mapIt(it.toLowerAscii)
        of "tier": prov.tier = v.strip.toLowerAscii
        of "tiers": prov.tiers = splitModels(v).mapIt(it.toLowerAscii)
        of "current_model", "current-model":
          prov.currentModel = v.strip
        of "auth": prov.auth = v.strip.toLowerAscii
        else: discard
      of "params":
        # Malformed numbers land here as unset; validateConfig (run at
        # the end of this parse) rejects them with path:line before any
        # caller sees the half-parsed section.
        case e.key
        of "provider": paramRec.provider = v.strip
        of "model": paramRec.model = v.strip
        of "temperature":
          try: paramRec.params.temperature = some(parseFloat(v.strip))
          except ValueError: discard
        of "max-tokens", "max_tokens":
          try: paramRec.params.maxTokens = some(parseInt(v.strip))
          except ValueError: discard
        of "think-back", "think_back":
          paramRec.params.thinkBack = some(parseThinkBackMode(v))
        of "context-window", "context_window":
          try: paramRec.params.contextWindow = some(parseInt(v.strip))
          except ValueError: discard
        of "allow-private", "allow_private":
          case v.strip.toLowerAscii
          of "on", "true", "yes", "1": paramRec.params.allowPrivate = some(true)
          of "off", "false", "no", "0": paramRec.params.allowPrivate = some(false)
          else: discard
        of "vision":
          case v.strip.toLowerAscii
          of "on", "true", "yes", "1": paramRec.params.vision = some(true)
          of "off", "false", "no", "0": paramRec.params.vision = some(false)
          else: discard
        else: discard
      of "shortcuts":
        # Unknown command names are dropped (configWarnings reports them):
        # `applyShortcuts` merges whatever lands here into the dispatch
        # tables, and a bogus command bound to a real key spec would
        # shadow the genuine binding on that key.
        if e.key in minline.ShortcutNames: shortcuts[e.key] = v
      else: discard
    of cfgError:
      raise newException(ValueError, &"{path}: {e.msg}")
  p.close
  # A selected verifier model is an enabled one unless the file says
  # otherwise explicitly (`verifier = off`), whatever the key order.
  if verifierModelSpec != "" and not verifierExplicitSeen:
    verifierEnabled = true
  activeConfigWarnings = configWarnings(path, entries)
  let verr = validateConfig(path, entries)
  if verr != "": raise newException(ValueError, verr)
  # Migration: older configs only kept one global `current`. Seed the
  # active provider's per-provider selection from it so stickiness works
  # (and persists) from the very next config write, not just after the
  # user re-selects a model by hand.
  block:
    let dot = current.find('.')
    if dot > 0:
      let pname = current[0 ..< dot]
      let mname = current[dot + 1 .. ^1]
      for i, pr in providers:
        if pr.name == pname and providers[i].currentModel == "":
          let idx = pr.findModel(mname)
          if idx >= 0: providers[i].currentModel = pr.models[idx]
          break
  activeParams = paramList
  (current, providers, colors, searchKeys, searchEngine, shortcuts)

func quoteVal(s: string): string =
  result = "\""
  for c in s:
    case c
    of '\\': result.add "\\\\"
    of '"': result.add "\\\""
    else: result.add c
  result.add "\""

func sameProvider(a, b: ProviderRec): bool =
  ## Field-by-field equality (ProviderRec has no generated ==). `modelPrefix`
  ## is excluded: it is a transient read-compat field, never written back out.
  a.name == b.name and a.url == b.url and a.key == b.key and
  a.family == b.family and a.auth == b.auth and a.models == b.models and
  a.reasoning == b.reasoning and a.reasonings == b.reasonings and
  a.tier == b.tier and a.tiers == b.tiers and
  a.currentModel == b.currentModel

proc buildProfile*(current: string, providers: seq[ProviderRec],
                   wanted: string): Profile
  ## Forward decl: the floor-keep check below resolves the disk current
  ## through the same path a startup boot would.

proc mergeForeignEdits(path: string; current: var string,
                        providers: var seq[ProviderRec]): bool =
  ## Fold edits made by other 3code instances since this one started into
  ## the values about to be written. `writeConfigFile` serializes the whole
  ## in-memory state, so a long-lived instance that writes for an
  ## unrelated reason (`:model`, `:reasoning`, ...) used to revert any
  ## edit another instance persisted in the meantime — the classic
  ## "I edited a provider and the next restart didn't see it" report.
  ##
  ## Baseline-diff for each provider, keyed by name:
  ## - unchanged since startup (matches baseline AND memory): keep memory;
  ##   if disk differs, another instance touched it — keep disk.
  ## - changed since startup (memory differs from baseline): this
  ##   instance's own edit wins; disk is stale.
  ## - on disk but not in baseline nor memory: another instance added it;
  ##   keep it.
  ## - in baseline but neither in memory nor on disk: another instance
  ##   removed it; stay removed.
  ## The `current` line keeps the disk floor while it resolves (see the
  ## comment at the check below).
  ## Returns false (and the caller skips the write) when the file exists
  ## but cannot be read or parsed: better to leave a broken-but-recoverable
  ## disk copy alone than clobber it with a parse of nothing.
  if not fileExists(path): return true
  # parseConfigFile mutates the settings globals as a side effect; the
  # re-parse here is only to see the disk state, so snapshot and
  # restore them — otherwise a toggle this instance changed in memory
  # (e.g. `:streaming off`) would be reverted by the stale disk value
  # right before the buffer serializes it.
  let (savedNotify, savedStreaming, savedShowReasoning, savedSandbox,
       savedPatient,
       savedWallWarn, savedMaxTimeout, savedForceTimeout, savedColorMode,
       savedBash, savedBashSrc, savedTabTitle, savedVerifierOn,
       savedVerifierSpec, savedUserAgent, savedBannerLines,
       savedDirConfig, savedCommandPrefixes, savedWhitelist,
       savedQuietTimeout, savedAppAttribution, savedName, savedTitle,
       savedIdentifier, savedOpenRouterTitle, savedOpenRouterCategories) =
    (notifyEnabled, streamingEnabled, showReasoningEnabled, sandboxEnabled,
     patientRetryEnabled,
     sandboxWallWarn, maxTimeoutSetting, forceTimeoutSetting, colorModePref,
     bashPathOverride, bashSourcePref, tabTitleEnabled, verifierEnabled,
     verifierModelSpec, userAgentTemplate, bannerLinesSetting,
     dirsettings.dirConfigLocation, commandPrefixes, providerWhitelist,
     networkQuietTimeoutSetting, appAttributionEnabled, agentNameSetting,
     titleSetting, appIdentifierSetting, openrouterTitleSetting,
     openrouterCategoriesSetting)
  let savedParams = activeParams
  let savedWarnings = activeConfigWarnings
  let savedExtraConf = activeExtraConf
  let savedOverrides = settingOverrides
  let savedEditingMode = vim.editingMode
  let savedAllowEmpty = allowEmptyPromptEnabled
  let savedBrowserFetch = browserFetchEnabled
  let savedComputer = computerUseEnabled
  let savedAutoUpdate = autoUpdateSetting
  let savedVerifierSeen = verifierExplicitSeen
  let (diskCurrent, diskProviders, _, _, _, _) =
    try: parseConfigFile(path)
    except CatchableError as e:
      stderr.writeLine("3code config: WARNING: " & path &
        " is unreadable, this session's config changes are not saved: " &
        e.msg)
      return false
  notifyEnabled = savedNotify
  streamingEnabled = savedStreaming
  showReasoningEnabled = savedShowReasoning
  sandboxEnabled = savedSandbox
  patientRetryEnabled = savedPatient
  sandboxWallWarn = savedWallWarn
  maxTimeoutSetting = savedMaxTimeout
  forceTimeoutSetting = savedForceTimeout
  bannerLinesSetting = savedBannerLines
  networkQuietTimeoutSetting = savedQuietTimeout
  appAttributionEnabled = savedAppAttribution
  colorModePref = savedColorMode
  bashPathOverride = savedBash
  bashSourcePref = savedBashSrc
  tabTitleEnabled = savedTabTitle
  verifierEnabled = savedVerifierOn
  verifierModelSpec = savedVerifierSpec
  userAgentTemplate = savedUserAgent
  agentNameSetting = savedName
  titleSetting = savedTitle
  appIdentifierSetting = savedIdentifier
  openrouterTitleSetting = savedOpenRouterTitle
  openrouterCategoriesSetting = savedOpenRouterCategories
  dirsettings.dirConfigLocation = savedDirConfig
  commandPrefixes = savedCommandPrefixes
  providerWhitelist = savedWhitelist
  activeParams = savedParams
  activeConfigWarnings = savedWarnings
  activeExtraConf = savedExtraConf
  settingOverrides = savedOverrides
  vim.editingMode = savedEditingMode
  allowEmptyPromptEnabled = savedAllowEmpty
  browserFetchEnabled = savedBrowserFetch
  computerUseEnabled = savedComputer
  autoUpdateSetting = savedAutoUpdate
  verifierExplicitSeen = savedVerifierSeen
  var diskByName: Table[string, ProviderRec]
  for pr in diskProviders: diskByName[pr.name] = pr
  var baselineByName: Table[string, ProviderRec]
  for pr in baselineProviders: baselineByName[pr.name] = pr
  var merged: seq[ProviderRec]
  for pr in providers:
    let base = baselineByName.getOrDefault(pr.name)
    if sameProvider(pr, base) and not diskByName.hasKey(pr.name):
      # Untouched here, removed there: stay removed.
      continue
    if sameProvider(pr, base) and diskByName.hasKey(pr.name) and
        not sameProvider(pr, diskByName[pr.name]):
      # Untouched here, edited there: keep the disk version.
      merged.add diskByName[pr.name]
    else:
      # This instance's own edit (or nobody's): memory wins.
      merged.add pr
  # Providers another instance added since startup: in neither baseline
  # nor memory, but on disk. Appended after ours, disk order among them.
  for pr in diskProviders:
    if pr.name notin baselineByName and
        not providers.anyIt(it.name == pr.name):
      merged.add pr
  providers = merged
  # The `current` line keeps the disk value while it still resolves
  # against the providers about to be written. Every automatic write
  # carries some directory's current (its sticky, a store switch, a
  # provider-list flush), and none of them may author the global floor:
  # a `:provider` switch sticks in that directory's store and the floor
  # stays for directories without one — otherwise the global kept moving
  # to whichever directory wrote last. A floor that no longer resolves
  # (its provider was removed or edited past recognition) is repaired
  # with the caller's value so store-less directories keep a usable
  # default. The merged list is the right yardstick: the floor's
  # provider may be one only another instance has (added since
  # startup). Fresh configs (no disk file) never reach this point.
  if diskCurrent != "" and
     buildProfile(diskCurrent, providers, "").name.len > 0:
    current = diskCurrent
  true

func normalizedCurrent(current: string; providers: seq[ProviderRec]): string =
  ## `current` may hold a wire-style model id; persist the normalized
  ## spelling when the pair is curated (the known-good table repairs
  ## the wire id back at load time). Custom providers keep the id
  ## verbatim: the normalizer is lossy for ids it can't round-trip
  ## (`qwen3.6:latest` -> `qwen-3.6:latest`), and with no table entry
  ## nothing maps it back, so the mangled id would 404 on the wire.
  ## Only the model part is normalized: running the whole
  ## "provider.model" string through normalizeModelName strips
  ## everything up to the model's last `/`, which drops the provider
  ## name entirely for ids like "baseten.zai-org/GLM-4.7".
  let curDot = current.find('.')
  if curDot < 0: return current
  let provName = current[0 ..< curDot]
  let model = current[curDot + 1 .. ^1]
  for pr in providers:
    if pr.name == provName and
       knownGoodWireModel(pr.name, model) == "":
      return current
  provName & "." & normalizeModelName(model)

proc claimSetting*(key: string) =
  ## An in-session command just set this `[settings]` key by hand
  ## (`:streaming off`, `:verifier on`, ...): drop the store-overlay
  ## bookkeeping so the next `writeConfigFile` serializes the live
  ## global — the user's explicit choice — instead of the user
  ## config's pre-overlay line. The store's value re-applies on the
  ## next startup, the same contract `:sandbox on|off` follows.
  storeOverlayKeys.excl(canonicalSettingsKey(key))

func boolSettingLabel(b: bool): string =
  if b: "on" else: "off"

proc setOverride(canon, value, default: string) =
  ## Record the explicit `:setting` line for a key with no dedicated
  ## `writeConfigFile` serializer. An empty stored value means "explicitly
  ## the default, omit the line": the key stays present so a stale line
  ## from the file is not resurrected on the next write.
  if value == default or value == "": settingOverrides[canon] = ""
  else: settingOverrides[canon] = value

const SettableSettingKeysBase* = [
  "current", "notify", "streaming", "tab-title", "show_reasoning",
  "sandbox", "sandbox_wall_warn", "patient_retry", "browserfetch",
  "max_timeout", "force_timeout", "network-quiet-timeout",
  "banner_lines", "tone", "editing-mode", "bash", "bash_path",
  "limitproviders", "system-command-prefixes", "allow-empty-prompt",
  "app_attribution", "verifier", "verifier_model", "user_agent",
  "dirconfig", "auto-update", "allow_root", "trace_file", "debug_log",
  "force_sync_output", "termdbg", "ask_timeout_ms", "rpc"]

proc settableSettingKeys*(): seq[string] =
  ## The canonical `[settings]` keys `:setting` lists and completes, in
  ## listing order.
  result = @SettableSettingKeysBase
  when computerUseBuild: result.add "computer"

proc settingValue*(key: string): string =
  ## The live value of one `[settings]` key, formatted the way `:setting`
  ## prints it (aliases resolve to their canonical key).
  let canon = canonicalSettingsKey(key)
  case canon
  of "current": activeCurrent
  of "notify": boolSettingLabel(notifyEnabled)
  of "streaming": boolSettingLabel(streamingEnabled)
  of "tab-title": boolSettingLabel(tabTitleEnabled)
  of "show_reasoning": boolSettingLabel(showReasoningEnabled)
  of "sandbox": boolSettingLabel(sandboxEnabled)
  of "sandbox_wall_warn": boolSettingLabel(sandboxWallWarn)
  of "patient_retry": boolSettingLabel(patientRetryEnabled)
  of "browserfetch": boolSettingLabel(browserFetchEnabled)
  of "allow-empty-prompt": boolSettingLabel(allowEmptyPromptEnabled)
  of "app_attribution": boolSettingLabel(appAttributionEnabled)
  of "verifier": boolSettingLabel(verifierEnabled)
  of "computer": boolSettingLabel(computerUseEnabled)
  of "max_timeout": $maxTimeoutSetting
  of "force_timeout": $forceTimeoutSetting
  of "network-quiet-timeout":
    if networkQuietTimeoutSetting < 0: "" else: $networkQuietTimeoutSetting
  of "banner_lines": $bannerLinesSetting
  of "tone":
    case colorModePref
    of cmDark: "dark"
    of cmLight: "light"
    else: "auto"
  of "editing-mode":
    case vim.editingMode
    of vim.emVim: "vim"
    of vim.emBoth: "both"
    else: "readline"
  of "bash":
    if bashSourcePref == "": "auto" else: bashSourcePref
  of "bash_path": bashPathOverride
  of "limitproviders": providerWhitelist.join(", ")
  of "system-command-prefixes": commandPrefixes
  of "verifier_model": verifierModelSpec
  of "user_agent": userAgentTemplate
  of "dirconfig": dirsettings.dirConfigLocation
  of "auto-update": autoUpdateSetting
  else:
    if canon in SettingsRuntimeKeys: runtime.get(canon) else: ""

proc settingValueHints*(key: string): seq[string] =
  ## Static completion candidates for one `[settings]` key's value slot.
  let canon = canonicalSettingsKey(key)
  if canon in ["notify", "streaming", "tab-title", "show_reasoning",
      "sandbox", "sandbox_wall_warn", "patient_retry", "browserfetch",
      "allow-empty-prompt", "app_attribution", "verifier", "computer",
      "auto-update"]:
    return @["on", "off"]
  case canon
  of "tone": @["auto", "dark", "light"]
  of "editing-mode": @["readline", "vim", "both"]
  of "dirconfig": @["project", "user"]
  else: @[]

proc setSetting*(key, raw: string): string =
  ## Apply one in-session `:setting KEY VALUE` live: validate against the
  ## same schema the file parser uses, move the process global, and drop
  ## any directory-store overlay claim so the next `writeConfigFile`
  ## records the user's own value. Returns "" on success or a user-facing
  ## error. `current` is left to the caller (it owns profile resolution)
  ## and persistence stays with the caller's `writeConfigFile`.
  if key notin SettingsKeys:
    return "unknown setting: " & key
  let canon = canonicalSettingsKey(key)
  if canon == "current":
    return "current is chosen with :model or :provider"
  if raw.strip == "":
    return &"empty value for '{key}' in [settings]"
  let err = validateSettingValue(key, raw)
  if err != "": return err
  if canon == "dirconfig":
    dirsettings.dirConfigLocation = raw.strip.toLowerAscii
    claimSetting("dirconfig")
    return ""
  # The directory-store security switches carry extra bookkeeping: the
  # store overlay's claim has to drop too, or writeConfigFile would keep
  # serializing the store's value instead of the one just chosen.
  if canon == "sandbox":
    let on = raw.strip.toLowerAscii in ["on", "true", "yes", "1"]
    sandboxEnabled = on
    dirsettings.globalSandboxEnabled = on
    dirsettings.dirSandboxOverridden = false
    claimSetting("sandbox")
    return ""
  if canon == "sandbox_wall_warn":
    let on = raw.strip.toLowerAscii in ["on", "true", "yes", "1"]
    sandboxWallWarn = on
    dirsettings.globalWallWarn = on
    dirsettings.dirWallWarnOverridden = false
    claimSetting("sandbox_wall_warn")
    return ""
  applySettingsValue(key, raw)
  claimSetting(canon)
  case canon
  of "editing-mode":
    vim.configureEditing(activeShortcuts)
    let label = case vim.editingMode
      of vim.emVim: "vim"
      of vim.emBoth: "both"
      else: "readline"
    setOverride(canon, label, "readline")
  of "bash": setOverride(canon, bashSourcePref, "auto")
  of "bash_path": setOverride(canon, bashPathOverride, "")
  of "limitproviders": setOverride(canon, raw.strip, "")
  of "auto-update": setOverride(canon, autoUpdateSetting, "")
  of "computer": setOverride(canon, boolSettingLabel(computerUseEnabled), "off")
  of "verifier_model":
    # A selected verifier is an enabled one unless an explicit `verifier`
    # line already said otherwise, the same rule the parse applies.
    if not verifierExplicitSeen: verifierEnabled = true
  else:
    if canon in SettingsRuntimeKeys:
      var updated = false
      for i in 0 ..< activeExtraConf.len:
        if activeExtraConf[i].section == "settings" and
            canonicalSettingsKey(activeExtraConf[i].key) == canon:
          activeExtraConf[i].value = raw
          updated = true
          break
      if not updated:
        activeExtraConf.add ("settings", canon, raw)
  ""

proc userSettingBool(key: string; eff, default: bool): bool =
  ## The value `writeConfigFile` should serialize for `key`: the live
  ## global, unless a store overlay supplies the key — then the user
  ## config's own line, or the compiled default when it has none (and
  ## the line is omitted). Values outside the boolean dialect keep the
  ## default, exactly like the parse-time application.
  if canonicalSettingsKey(key) notin storeOverlayKeys: return eff
  let raw = userSettingsRaw.getOrDefault(canonicalSettingsKey(key), "")
  case raw.strip.toLowerAscii
  of "on", "true", "yes", "1": true
  of "off", "false", "no", "0": false
  else: default

proc userSettingInt(key: string; eff, default: int): int =
  ## Integer twin of `userSettingBool`; unparsable user lines keep the
  ## default (schema validation already rejects them at parse time).
  if canonicalSettingsKey(key) notin storeOverlayKeys: return eff
  let raw = userSettingsRaw.getOrDefault(canonicalSettingsKey(key), "")
  try: parseInt(raw.strip)
  except ValueError: default

proc userSettingStr(key, eff, default: string): string =
  ## String twin: the written line round-trips the user's own spelling
  ## (including `$var` templates).
  if canonicalSettingsKey(key) notin storeOverlayKeys: return eff
  let raw = userSettingsRaw.getOrDefault(canonicalSettingsKey(key), "")
  if raw.strip == "": default else: raw

proc userSettingTone(eff: ColorMode): ColorMode =
  ## `tone` twin; the legacy `mode` spelling reads the same canonical
  ## slot (`userSettingsRaw` keys are canonical).
  if "tone" notin storeOverlayKeys: return eff
  let raw = userSettingsRaw.getOrDefault("tone", "")
  case raw.strip.toLowerAscii
  of "dark": cmDark
  of "light", "bright": cmLight
  else: cmAuto

proc userSettingPrefixes(eff: string): string =
  ## `system-command-prefixes` twin, normalized like the parse (each
  ## non-whitespace character one prefix).
  if "system-command-prefixes" notin storeOverlayKeys: return eff
  let norm = normalizeCommandPrefixes(
    userSettingsRaw.getOrDefault("system-command-prefixes", ""))
  if norm != "": norm else: ":"

proc testTrace*(key, msg: string) {.gcsafe.} =
  ## Scratch diagnosis: append to the [test] trace file named by `key`
  ## when a test armed it. No-op everywhere else.
  let path = runtime.get(key)
  if path.len == 0: return
  var f: File
  if f.open(path, fmAppend):
    f.writeLine(msg)
    f.close()

proc cfgTrace*(msg: string) {.gcsafe.} =
  ## Scratch diagnosis: append to [test] config_write_trace when armed.
  testTrace("config_write_trace", msg)

proc writeConfigFile*(path: string, current: string,
                     providers: seq[ProviderRec]) =
  cfgTrace("writeConfigFile: current=" & current & " providers=" &
    $providers.len & " notify=" & $notifyEnabled & " tabtitle=" &
    $tabTitleEnabled)
  createDir(path.parentDir)
  # Models are persisted in normalized form when the pair is curated
  # (the known-good table repairs the wire id back at load time); the
  # wire ids stay untouched in memory. `current` may name a model too.
  # Twin spellings of one model dedup to the first, so the file
  # self-heals lists that were written before they collapsed.
  # Experimental/custom providers keep the id verbatim: the normalizer
  # is lossy for ids it can't round-trip (`qwen3.6:latest` ->
  # `qwen-3.6:latest`), and with no table entry nothing maps it back,
  # so the mangled id would go on the wire and 404.
  var providers = providers
  # Layer-origin filter: a definition that exists only in other layers
  # (a lower `-c` file, the project `.3code/config`) stays in those
  # files — copying it into the target would fork the definition and,
  # for the project layer, leak repo-pinned settings into the user
  # config. A name the target itself defines survives the filter so the
  # disk-keep rule in `mergeForeignEdits` can preserve the target's own
  # version (the merged view may carry a higher layer's edits). The
  # layer files themselves are never written by this path.
  var persisted: seq[ProviderRec]
  for pr in providers:
    let defs = providerOrigins.getOrDefault(pr.name, @[])
    if defs.len == 0 or path in defs:
      persisted.add pr
  providers = persisted
  for pr in providers.mitems:
    let mapped = pr.models.mapIt(
      if knownGoodWireModel(pr.name, it) != "": normalizeModelName(it) else: it)
    # A local/LAN server owns its ids: only exact repeats collapse on the
    # way out either, so `Qwen/Qwen3-8B` and `qwen3-8b` both persist.
    pr.models = if isLocalUrl(pr.url): dedupModelsExact(mapped)
                else: dedupModels(mapped)
  var current = current
  let targetExisted = fileExists(path)
  if not mergeForeignEdits(path, current, providers): return
  # A current naming a provider that is not being persisted (it lives in
  # another layer) must not land in the target: it would never resolve
  # there and the next layer-less start would fall into the wizard.
  # Empty is safe — resolution falls back to the first provider. Only a
  # genuinely layered session (some provider came from another file)
  # rewrites it away; single-file sessions keep the old verbatim write.
  var foreignLayer = false
  for _, defs in providerOrigins:
    for o in defs:
      if o != path: foreignLayer = true
  if foreignLayer and current != "" and
      buildProfile(current, providers, "").name == "":
    current = ""
  let cur = normalizedCurrent(current, providers)
  var buf = "[settings]\n"
  buf.add "current = " & quoteVal(cur) & "\n"
  # Persist the streaming/notify toggles only when off — on is the default,
  # so a user who never changes them keeps a clean config. This also matches
  # the defaults in types.nim. While a directory store overlay supplies a
  # key, the serialized value is the user config's own line (or the default
  # when it has none) so the store's value never leaks into this file.
  if not userSettingBool("streaming", streamingEnabled, true):
    buf.add "streaming = \"off\"\n"
  if not userSettingBool("notify", notifyEnabled, true):
    buf.add "notify = \"off\"\n"
  if not userSettingBool("tab-title", tabTitleEnabled, true):
    buf.add "tab-title = \"off\"\n"
  # A store's security switch must not edit the user config: while an
  # override is in effect (a store set the value), persist the user
  # config's own value instead of the effective one.
  let effSandbox =
    if dirsettings.dirSandboxOverridden: dirsettings.globalSandboxEnabled
    else: sandboxEnabled
  let effWallWarn =
    if dirsettings.dirWallWarnOverridden: dirsettings.globalWallWarn
    else: sandboxWallWarn
  if not effSandbox:
    buf.add "sandbox = \"off\"\n"
  if not userSettingBool("patient_retry", patientRetryEnabled, true):
    buf.add "patient_retry = \"off\"\n"
  if not userSettingBool("allow-empty-prompt", allowEmptyPromptEnabled, true):
    buf.add "allow-empty-prompt = \"off\"\n"
  if not userSettingBool("app_attribution", appAttributionEnabled, true):
    buf.add "app_attribution = \"off\"\n"
  when browserFetchBuild:
    if userSettingBool("browserfetch", browserFetchEnabled, false):
      buf.add "browserfetch = \"on\"\n"
  if userSettingBool("show_reasoning", showReasoningEnabled, false):
    buf.add "show_reasoning = \"on\"\n"
  if not effWallWarn:
    buf.add "sandbox_wall_warn = \"off\"\n"
  # The store location is a user-config decision; persist it whenever it
  # is not the default so a re-written config keeps the user's choice.
  if dirsettings.dirConfigLocation != "project":
    buf.add "dirconfig = " & quoteVal(dirsettings.dirConfigLocation) & "\n"
  # Same non-default rule for the command prefix set: a rewrite must not
  # silently strip the characters that introduce commands.
  let wPrefixes = userSettingPrefixes(commandPrefixes)
  if wPrefixes != ":":
    buf.add "system-command-prefixes = " & quoteVal(wPrefixes) & "\n"
  # Bare number, not a quoted literal: the reader parseInts the raw value.
  let wMaxTimeout = userSettingInt("max_timeout", maxTimeoutSetting, 0)
  if wMaxTimeout > 0 and wMaxTimeout != MaxBashTimeout:
    buf.add "max_timeout = " & $wMaxTimeout & "\n"
  let wForceTimeout = userSettingInt("force_timeout", forceTimeoutSetting, 0)
  if wForceTimeout > 0:
    buf.add "force_timeout = " & $wForceTimeout & "\n"
  # 0 is unlimited and is not the default, so it must round-trip.
  # -1 (unset) omits the key; the effective allowance supplies 300s.
  let wQuiet = userSettingInt("network-quiet-timeout", networkQuietTimeoutSetting, -1)
  if wQuiet >= 0:
    buf.add "network-quiet-timeout = " & $wQuiet & "\n"
  # Verifier selection persists as its own key; the on/off state rides
  # along only when it disagrees with the default (selected = enabled),
  # so an untouched config stays clean either way.
  let wVModel = userSettingStr("verifier_model", verifierModelSpec, "")
  if wVModel != "":
    buf.add "verifier_model = " & quoteVal(wVModel) & "\n"
    if not userSettingBool("verifier", verifierEnabled, true):
      buf.add "verifier = " & quoteVal("off") & "\n"
  elif userSettingBool("verifier", verifierEnabled, false):
    # Explicit `verifier = on` with no model selected (e.g. `:setting
    # verifier on`): otherwise the default off would swallow the choice.
    buf.add "verifier = " & quoteVal("on") & "\n"
  # Same bare-number shape; the default (1) keeps a clean config.
  let wBannerLines = userSettingInt("banner_lines", bannerLinesSetting, 1)
  if wBannerLines != 1:
    buf.add "banner_lines = " & $wBannerLines & "\n"
  # Persist the colour tone only when it differs from `auto` (the default).
  let wTone = userSettingTone(colorModePref)
  if wTone != cmAuto:
    let label = if wTone == cmDark: "dark" else: "light"
    buf.add "tone = " & quoteVal(label) & "\n"
  # Keys with no dedicated serializer above (editing-mode, bash,
  # bash_path, limitproviders, auto-update, computer): an explicit
  # `:setting` value wins; otherwise the write target's own line
  # round-trips (userSettingsRaw was refreshed from `path` by
  # mergeForeignEdits, so a value another layer supplied never leaks
  # into this file). An override of "" means the user reset the key to
  # its default and the line must not come back.
  for key in SettingOverrideKeys:
    let v =
      if settingOverrides.hasKey(key): settingOverrides[key]
      elif targetExisted: userSettingsRaw.getOrDefault(key, "")
      else: ""
    if v != "":
      buf.add key & " = " & quoteVal(v) & "\n"
  # `limitproviders` is never written by 3code on its own (a project
  # layer's whitelist must not leak into the user config); only an
  # explicit `:setting limitproviders ...` persists it.
  if settingOverrides.hasKey("limitproviders") and
      settingOverrides["limitproviders"] != "":
    buf.add "limitproviders = " & quoteVal(settingOverrides["limitproviders"]) &
      "\n"
  # `[agent-identity]`: written only when the user set a key, so the
  # compiled defaults stay out of the file.
  var identity = ""
  for (key, eff) in [("name", agentNameSetting), ("title", titleSetting),
                     ("identifier", appIdentifierSetting),
                     ("openrouter-title", openrouterTitleSetting),
                     ("openrouter-categories", openrouterCategoriesSetting),
                     ("user-agent", userAgentTemplate)]:
    if eff != "":
      identity.add key & " = " & quoteVal(eff) & "\n"
  if identity != "":
    buf.add "\n[agent-identity]\n" & identity
  if activeSearchKeys.len > 0 or activeSearchEngine != "exa":
    buf.add "\n[search]\n"
    if activeSearchEngine != "exa":
      buf.add "engine = " & quoteVal(activeSearchEngine) & "\n"
    for engine in ["exa", "brave"]:
      if activeSearchKeys.hasKey(engine) and activeSearchKeys[engine] != "":
        buf.add engine & "-key = " & quoteVal(activeSearchKeys[engine]) & "\n"
  if activeShortcuts.len > 0:
    buf.add "\n[shortcuts]\n"
    for cmd, spec in activeShortcuts:
      buf.add cmd & " = " & quoteVal(spec) & "\n"
  # Round-trip the runtime-knob lines ([test] harness hooks, the
  # [settings]/[plugins] keys runtime.nim serves) as written, so a
  # mid-session save keeps the frame handshake alive.
  if activeExtraConf.len > 0:
    var lastSection = ""
    for (sec, key, val) in activeExtraConf:
      if sec != lastSection:
        buf.add "\n[" & sec & "]\n"
        lastSection = sec
      buf.add key & " = " & quoteVal(val) & "\n"
  for pr in providers:
    buf.add "\n[provider]\n"
    buf.add "name = " & quoteVal(pr.name) & "\n"
    buf.add "url = " & quoteVal(pr.url) & "\n"
    if pr.key != "" or pr.auth != "oauth":
      buf.add "key = " & quoteVal(pr.key) & "\n"
    if pr.auth != "":
      buf.add "auth = " & quoteVal(pr.auth) & "\n"
    if pr.family != "":
      buf.add "family = " & quoteVal(pr.family) & "\n"
    buf.add "models = " & quoteVal(formatModels(pr.models)) & "\n"
    if pr.currentModel != "":
      # Same curated/verbatim rule as the models list: normalized when
      # the known-good table can repair the wire id back at load time,
      # verbatim for custom providers whose id the normalizer cannot
      # round-trip.
      let cm =
        if knownGoodWireModel(pr.name, pr.currentModel) != "":
          normalizeModelName(pr.currentModel)
        else: pr.currentModel
      buf.add "current_model = " & quoteVal(cm) & "\n"
    if pr.reasoning != "":
      buf.add "reasoning = " & quoteVal(pr.reasoning) & "\n"
    if pr.reasonings.len > 0:
      buf.add "reasonings = " & quoteVal(formatModels(pr.reasonings)) & "\n"
    if pr.tier != "":
      buf.add "tier = " & quoteVal(pr.tier) & "\n"
    if pr.tiers.len > 0:
      buf.add "tiers = " & quoteVal(formatModels(pr.tiers)) & "\n"
  for pm in activeParams:
    buf.add "\n[params]\n"
    buf.add "provider = " & quoteVal(pm.provider) & "\n"
    if pm.model != "":
      buf.add "model = " & quoteVal(pm.model) & "\n"
    if pm.params.temperature.isSome:
      buf.add "temperature = " & quoteVal($pm.params.temperature.get) & "\n"
    if pm.params.maxTokens.isSome:
      buf.add "max-tokens = " & quoteVal($pm.params.maxTokens.get) & "\n"
    if pm.params.thinkBack.isSome:
      buf.add "think-back = " & quoteVal(formatThinkBack(pm.params.thinkBack.get)) & "\n"
    if pm.params.contextWindow.isSome:
      buf.add "context-window = " & quoteVal($pm.params.contextWindow.get) & "\n"
    if pm.params.allowPrivate.isSome:
      buf.add "allow-private = " &
        quoteVal(if pm.params.allowPrivate.get: "true" else: "false") & "\n"
    if pm.params.vision.isSome:
      buf.add "vision = " &
        quoteVal(if pm.params.vision.get: "true" else: "false") & "\n"
  # Atomic replace (temp + rename, same scheme as drafts and the dir
  # sticky-current): a crash or power-off mid-write never leaves a
  # truncated config, which would otherwise look like "no provider
  # configured" on the next start.
  let tmpPath = path & ".tmp"
  writeFile(tmpPath, buf)
  moveFile(tmpPath, path)

var configLayers*: seq[string]
  ## The explicit `-c FILE` / `-C FILE` operands, in command-line
  ## order. Managed exclusively through `addConfigLayer` /
  ## `clearConfigLayers` / `applyConfigFlags` so every parser (main
  ## getopt, the plugin pre-scan, the provider subcommand, headless,
  ## rpc, acp) lands on one stack.
var configCleared*: bool
  ## Any `-C` was seen: the implicit layers (user global, project)
  ## are off for this run; only layers added after the clear are read.
var projectLayer*: string = ""
  ## The discovered `.3code/config` (nearest ancestor of the working
  ## directory), applied last in the read stack. Empty when none was
  ## found or a `-C` cleared it.

proc addConfigLayer*(path: string) =
  ## `-c FILE`: append one layer. The user global drops out as soon as
  ## any explicit layer exists (single-`-c` replace semantics survive).
  if path != "": configLayers.add path

proc clearConfigLayers*(path: string) =
  ## `-C [FILE]`: reset the stack — implicit layers included — then add
  ## `path` as the first layer when given. A bare clear yields the
  ## empty stack (the first-run state).
  configCleared = true
  configLayers = @[]
  if path != "": configLayers.add path

proc configReadPaths*(): seq[string] =
  ## The files to read, lowest layer first; a key set by a later file
  ## wins. Any explicit `-c` replaces the user global; the project layer
  ## always applies last unless a `-C` cleared the implicit stack.
  if configCleared: return configLayers
  if configLayers.len == 0:
    result.add userConfigRoot() / "config"
  else:
    result = configLayers
  if projectLayer != "": result.add projectLayer

proc configPath*(): string =
  ## The WRITE target: the last explicit `-c`/`-C` layer, else the user
  ## global. Reads must not use this — `configReadPaths()` is the read
  ## side (a `-C` run writes the user global while reading nothing).
  if configLayers.len > 0: configLayers[^1]
  else: userConfigRoot() / "config"

proc configCarriesUserContent(path: string): bool =
  ## False only for a config whose every key sits in `[test]`: the tty
  ## harness injects its IPC channel into an otherwise empty config file,
  ## and that must not make a fresh install look configured. An empty or
  ## comments-only file still counts: it exists because someone wrote it.
  var section = ""
  var sawTestKey = false
  let raw = try: readFile(path)
            except OSError: return true
  for line in raw.splitLines:
    let t = line.strip
    if t.len == 0 or t[0] in {';', '#'}: continue
    if t.startsWith('[') and t.endsWith(']'):
      section = t[1 ..< t.len - 1].strip.toLowerAscii
    elif section != "test":
      return true
    else:
      sawTestKey = true
  not sawTestKey

proc firstExistingConfigFile*(): string =
  ## The config file to name when one exists but nothing in it runs: the
  ## first read layer with user content, else the write target (also
  ## under `-C`, which reads none but must not make an existing config
  ## look like a first run). "" when there is no config file anywhere,
  ## which is the only state that counts as a first run.
  for p in configReadPaths():
    if fileExists(p) and configCarriesUserContent(p): return p
  let target = configPath()
  if fileExists(target) and configCarriesUserContent(target): return target
  ""

proc discoverProjectConfig*(startDir: string): string =
  ## The nearest `.3code/config` walking up from `startDir` to the
  ## filesystem root: the project-local config layer, "" when no
  ## ancestor carries one. No git-root bounding in v1 — the walk is
  ## the whole contract. A `-C` in effect skips the walk entirely
  ## (the project layer is implicit, and a clear clears the implicit
  ## stack).
  if configCleared: return ""
  var d = startDir
  if d == "": return ""
  while true:
    let p = d / dirsettings.StoreDirName / dirsettings.StoreConfigFile
    if fileExists(p): return p
    let (head, tail) = splitPath(d)
    if tail.len == 0 or head == d: return ""
    d = head

proc scanConfigFlags*(argv: seq[string]): tuple[layers: seq[string],
    cleared: bool] =
  ## Pure argv scan for the config flags, mirroring the option table's
  ## value shapes: `-c FILE`, `--config FILE`, `--config=FILE`, attached
  ## `-cFILE` / `-c=FILE` / `-c:FILE`, and the same forms for
  ## `-C`/`--config-clear` where the operand is optional (a following
  ## token is the operand unless it starts with `-`). Stops at `--`:
  ## everything after it is prompt text, not flags. Short clusters expand
  ## first, by the rule the parsers use (`expandShortClusters`): the
  ## value belongs to the last option in the stack, so `-cC v` is
  ## `-c -C v`, while an attached value that spells a stack keeps its
  ## separator form (`-c=la`).
  let args = expandShortClusters(argv,
    cliargs.BuiltinValueShortOpts + plugins.pluginCliValueShorts(),
    cliargs.BuiltinFlagShortOpts + plugins.pluginCliFlagShorts())
  var i = 0
  while i < args.len:
    let a = args[i]
    if a == "--": break
    if a == "-c" or a == "--config":
      if i + 1 < args.len:
        result.layers.add args[i + 1]
        inc i
    elif a.startsWith("-c="):
      if a[3 .. ^1] != "": result.layers.add a[3 .. ^1]
    elif a.startsWith("--config="):
      result.layers.add a[9 .. ^1]
    elif a == "-C" or a == "--config-clear":
      # The clear resets everything accumulated so far, implicit layers
      # included; its operand (if any) starts a fresh stack.
      result.cleared = true
      result.layers = @[]
      if i + 1 < args.len and args[i + 1].len > 0 and args[i + 1][0] != '-':
        result.layers.add args[i + 1]
        inc i
    elif a.startsWith("-C="):
      result.cleared = true
      result.layers = @[]
      if a[3 .. ^1] != "": result.layers.add a[3 .. ^1]
    elif a.startsWith("--config-clear="):
      result.cleared = true
      result.layers = @[]
      if a[15 .. ^1] != "": result.layers.add a[15 .. ^1]
    inc i

proc applyConfigFlags*(args: seq[string]) =
  ## Set the layer stack from a full argv. Idempotent: the stack is
  ## rebuilt from the scan every time, so the main entry point can run
  ## it once up front (before any subcommand dispatch) and every later
  ## parser only consumes the tokens without touching the state.
  let s = scanConfigFlags(args)
  configLayers = s.layers
  configCleared = s.cleared

proc resolveSearchKey*(engine: string; keys: Table[string, string]): string =
  ## The engine-specific `[search] exa-key` / `brave-key`. Returns "" when
  ## none is set, which is fine for the keyless engines (exa, parallel) and
  ## surfaces as a runtime error for brave.
  if keys.hasKey(engine): keys[engine]
  else: ""

proc startupTraceFileTarget*(): string =
  ## The `[settings] trace_file` value from the resolved config path, for
  ## -d:startupTrace builds whose first milestone fires before the full
  ## config load. "" (stderr) when the file or the key is absent.
  if not fileExists(configPath()): return ""
  try:
    let stream = newFileStream(configPath(), fmRead)
    if stream == nil: return ""
    var p: CfgParser
    p.open(stream, configPath())
    var section = ""
    while true:
      let e = p.next
      case e.kind
      of cfgEof: break
      of cfgSectionStart: section = e.section
      of cfgKeyValuePair, cfgOption:
        if section == "settings" and e.key == "trace_file":
          result = e.value.strip
          break
      else: discard
    p.close()
  except CatchableError:
    result = ""

proc applyEarlySandboxSettings*(path: string) =
  ## Apply only the two `[settings]` sandbox switches (`sandbox`,
  ## `sandbox_wall_warn`) and the store-location switch (`dirconfig`)
  ## from a tolerant parse of `path`. The pre-prompt
  ## sandbox warnings print before the full `parseConfigFile` run and
  ## must respect `sandbox_wall_warn = off` on the first print; the full
  ## parse later in startup re-applies everything authoritatively. A
  ## missing or malformed file stays silent here: the full parse owns
  ## the loud error.
  if not fileExists(path): return
  let stream = newFileStream(path, fmRead)
  if stream == nil: return
  var p: CfgParser
  p.open(stream, path)
  var section = ""
  while true:
    var e: CfgEvent
    try: e = p.next
    except CatchableError: break
    case e.kind
    of cfgEof: break
    of cfgSectionStart: section = e.section
    of cfgKeyValuePair, cfgOption:
      if section != "settings": continue
      let v = e.value.toLowerAscii
      if e.key == "dirconfig" and v in DirConfigValues:
        dirsettings.dirConfigLocation = v
        continue
      case e.key
      of "sandbox", "sandbox_enabled":
        case v
        of "on", "true", "yes", "1": sandboxEnabled = true
        of "off", "false", "no", "0": sandboxEnabled = false
        else: discard
      of "sandbox_wall_warn":
        case v
        of "on", "true", "yes", "1": sandboxWallWarn = true
        of "off", "false", "no", "0": sandboxWallWarn = false
        else: discard
      else: discard
    else: discard
  # The handle must be closed, not left to the GC's finalizer: an open
  # FileStream holds the config without FILE_SHARE_DELETE, so the atomic
  # replace in `writeConfigFile` (moveFile over the live path) fails with
  # Access Denied on Windows and kills the process through the unhandled
  # OSError. The finalizer never ran in a short session.
  p.close()

proc applyDirSettingsOverlay*(cwd: string) =
  ## The full directory overlay over the user config parse: the two
  ## security switches through `dirsettings.applyDirConfig`, and every other
  ## `[settings]` key nearest-store-wins over the user config's value —
  ## the cascade every setting follows: compiled default < user config
  ## (`~/.config/3code/config`) < the nearest directory store
  ## (`./.3code/config`, or its twin under the config root when the
  ## user config says `dirconfig = "user"`). `current` is owned by the
  ## sticky-current resolver and `dirconfig` by the user config; neither
  ## cascades from a store. Each applied key is registered in
  ## `storeOverlayKeys` so `writeConfigFile` persists the user config's
  ## own line, never the store's value. Idempotent; startup runs it
  ## after the full parse, exactly once the parse has re-applied the
  ## user config's own switches. Marks already recorded by the layered
  ## read (a lower `-c` file, the project layer) survive the rebuild:
  ## this overlay clears nothing, it only adds the store's keys on top.
  dirsettings.applyDirConfig(cwd)
  let savedLayerMarks = storeOverlayKeys
  storeOverlayKeys.clear()
  let t = dirsettings.cascadeStoreSettings(cwd)
  # Sorted for determinism: alias spellings of one key (`mode`/`tone`)
  # in different stores apply in a fixed order, the canonical spelling
  # last, matching the file-order rule the user config follows.
  for k in sorted(toSeq(t.keys)):
    if k in ["current", "dirconfig", "sandbox", "sandbox_enabled",
             "sandbox_wall_warn"]: continue
    applySettingsValue(k, t[k])
    storeOverlayKeys.incl(canonicalSettingsKey(k))
  storeOverlayKeys.incl(savedLayerMarks)
  # Same selected-verifier default as the parse: a store that sets
  # `verifier_model` enables it unless some `verifier` line (user
  # config or store) said otherwise.
  if verifierModelSpec != "" and not verifierExplicitSeen:
    verifierEnabled = true

type SettingsSnapshot* = object
  ## Every process global a `[settings]` value or the directory store
  ## cascade can move, captured so a reversible operation (a working-
  ## directory transition that fails to initialize) can put the previous
  ## settings back exactly — including keys only the directory being left
  ## carried, which re-applying the source overlay alone would leave at
  ## the failed destination's value. Same list `writeConfigFile`
  ## snapshots around its disk-state re-parse, plus the keys the store
  ## overlay applies.
  editingMode: vim.EditingMode
  notifyEnabled, tabTitleEnabled, streamingEnabled, showReasoningEnabled: bool
  verifierEnabled, verifierExplicitSeen: bool
  verifierModelSpec: string
  sandboxEnabled, sandboxWallWarn: bool
  computerUseEnabled, allowEmptyPromptEnabled, appAttributionEnabled: bool
  patientRetryEnabled, browserFetchEnabled: bool
  maxTimeoutSetting, forceTimeoutSetting, bannerLinesSetting: int
  colorModePref: ColorMode
  autoUpdateSetting: string
  settingOverrides: Table[string, string]
  bashPathOverride, bashSourcePref, userAgentTemplate: string
  commandPrefixes: string
  providerWhitelist: seq[string]
  dirSandboxOverridden, dirWallWarnOverridden: bool
  globalSandboxEnabled, globalWallWarn: bool
  projectLayer: string
  storeOverlayKeys: HashSet[string]

proc snapshotSettings*(): SettingsSnapshot =
  ## Capture the settings globals as they stand.
  SettingsSnapshot(
    editingMode: vim.editingMode,
    notifyEnabled: notifyEnabled,
    tabTitleEnabled: tabTitleEnabled,
    streamingEnabled: streamingEnabled,
    showReasoningEnabled: showReasoningEnabled,
    verifierEnabled: verifierEnabled,
    verifierExplicitSeen: verifierExplicitSeen,
    verifierModelSpec: verifierModelSpec,
    sandboxEnabled: sandboxEnabled,
    sandboxWallWarn: sandboxWallWarn,
    computerUseEnabled: computerUseEnabled,
    allowEmptyPromptEnabled: allowEmptyPromptEnabled,
    appAttributionEnabled: appAttributionEnabled,
    patientRetryEnabled: patientRetryEnabled,
    browserFetchEnabled: browserFetchEnabled,
    maxTimeoutSetting: maxTimeoutSetting,
    forceTimeoutSetting: forceTimeoutSetting,
    bannerLinesSetting: bannerLinesSetting,
    colorModePref: colorModePref,
    autoUpdateSetting: autoUpdateSetting,
    settingOverrides: settingOverrides,
    bashPathOverride: bashPathOverride,
    bashSourcePref: bashSourcePref,
    userAgentTemplate: userAgentTemplate,
    commandPrefixes: commandPrefixes,
    providerWhitelist: providerWhitelist,
    dirSandboxOverridden: dirsettings.dirSandboxOverridden,
    dirWallWarnOverridden: dirsettings.dirWallWarnOverridden,
    globalSandboxEnabled: dirsettings.globalSandboxEnabled,
    globalWallWarn: dirsettings.globalWallWarn,
    projectLayer: projectLayer,
    storeOverlayKeys: storeOverlayKeys)

proc restoreSettings*(s: SettingsSnapshot) =
  ## Put a `snapshotSettings` capture back, exactly.
  vim.editingMode = s.editingMode
  notifyEnabled = s.notifyEnabled
  tabTitleEnabled = s.tabTitleEnabled
  streamingEnabled = s.streamingEnabled
  showReasoningEnabled = s.showReasoningEnabled
  verifierEnabled = s.verifierEnabled
  verifierExplicitSeen = s.verifierExplicitSeen
  verifierModelSpec = s.verifierModelSpec
  sandboxEnabled = s.sandboxEnabled
  sandboxWallWarn = s.sandboxWallWarn
  computerUseEnabled = s.computerUseEnabled
  allowEmptyPromptEnabled = s.allowEmptyPromptEnabled
  appAttributionEnabled = s.appAttributionEnabled
  patientRetryEnabled = s.patientRetryEnabled
  browserFetchEnabled = s.browserFetchEnabled
  maxTimeoutSetting = s.maxTimeoutSetting
  forceTimeoutSetting = s.forceTimeoutSetting
  bannerLinesSetting = s.bannerLinesSetting
  colorModePref = s.colorModePref
  autoUpdateSetting = s.autoUpdateSetting
  settingOverrides = s.settingOverrides
  bashPathOverride = s.bashPathOverride
  bashSourcePref = s.bashSourcePref
  userAgentTemplate = s.userAgentTemplate
  commandPrefixes = s.commandPrefixes
  providerWhitelist = s.providerWhitelist
  dirsettings.dirSandboxOverridden = s.dirSandboxOverridden
  dirsettings.dirWallWarnOverridden = s.dirWallWarnOverridden
  dirsettings.globalSandboxEnabled = s.globalSandboxEnabled
  dirsettings.globalWallWarn = s.globalWallWarn
  projectLayer = s.projectLayer
  storeOverlayKeys = s.storeOverlayKeys

proc tryLoadStateOrEmpty*(path: string): tuple[current: string,
    providers: seq[ProviderRec], colors: Table[string, string], err: string] =
  ## Tolerant twin of `loadStateOrEmpty` for callers that must not die on
  ## a malformed config (3code-app's settings server, embedding the
  ## provider ops). Identical side effects and results; a parse failure
  ## comes back as `err` (with current/providers/colors empty) instead of
  ## `die`.
  if not fileExists(path):
    baselineCurrent = ""
    baselineProviders = @[]
    return ("", @[], initTable[string, string](), "")
  let (current, providers, colors, searchKeys, searchEngine, shortcuts) =
    try: parseConfigFile(path)
    except ValueError as e:
      return ("", @[], initTable[string, string](), e.msg)
  baselineCurrent = current
  baselineProviders = providers
  # Also refresh the active globals: interactive callers do this
  # themselves with the returned tuple (threecode.nim), but a
  # non-interactive host that loads and edits through providerops in
  # one step needs the loader to leave the globals consistent on its
  # own — providerops' ops read and write `activeCurrent` /
  # `activeProviders`.
  activeCurrent = current
  activeProviders = providers
  if searchEngine != "": activeSearchEngine = searchEngine
  activeSearchKeys = searchKeys
  activeSearchKey = resolveSearchKey(activeSearchEngine, activeSearchKeys)
  activeShortcuts = shortcuts
  vim.configureEditing(activeShortcuts)
  (current, providers, colors, "")

proc printConfigWarnings*() =
  ## Startup-only surface for `activeConfigWarnings`: one stderr line per
  ## unknown key, prefixed to read as a warning rather than the `die`
  ## format the real errors use.
  for w in activeConfigWarnings:
    stderr.writeLine("3code: warning: " & w)

proc loadStateOrEmpty*(path: string): (string, seq[ProviderRec], Table[string, string]) =
  ## Returns `(current, providers, colors)` and updates `activeSearchKey` /
  ## `activeSearchEngine` / `activeSearchKeys` / `activeShortcuts` as a side
  ## effect when the config sets them. `colors` is the flat `[colors]` map
  ## for the caller to route through the cascade. Missing file is benign.
  ## Also records the startup baseline (`baselineCurrent` /
  ## `baselineProviders`) that `writeConfigFile` diffs against to keep
  ## concurrent instances from clobbering each other's edits.
  let (current, providers, colors, err) = tryLoadStateOrEmpty(path)
  if err != "": die err, ExitConfig
  printConfigWarnings()
  (current, providers, colors)

var currentOriginLayer* = ""
  ## The file that contributed the active `current`, for diagnostics
  ## that must name a layer (the "current but no [provider]" die names
  ## the offending file, not the write target).
proc patchParams(dst: var ModelParams, src: ModelParams)
  ## Forward decl: the layered read merges `[params]` scopes with the
  ## same per-field patch the profile resolver uses (definition below).

proc tryLoadStateLayers*(paths: seq[string]): tuple[current: string,
    providers: seq[ProviderRec], colors: Table[string, string], err: string] =
  ## Layered read of `paths`, lowest first. Merge rules, later layer
  ## winning per key:
  ## - `[settings]` scalars: applied per key by the sequential parses
  ##   (`parseConfigFile` only touches keys a file sets).
  ## - `current`: the highest layer that sets it.
  ## - `[provider]` blocks: by name; a later same-name block replaces the
  ##   earlier one EXCEPT that a missing `key`/`url` is inherited from the
  ##   namesake below — API keys stay out of committed project files
  ##   without duplicating provider definitions.
  ## - `[params]`: by (provider, model) scope, per key.
  ## - `[search]` / `[colors]` / `[shortcuts]`: per key.
  ## Each file runs the full `validateConfig`, so a malformed layer dies
  ## (or returns err here) naming its own `path:line`. Missing files are
  ## skipped, not layers that blank out the ones below them.
  var current = ""
  var providers: seq[ProviderRec]
  var colors: Table[string, string]
  var searchKeys: Table[string, string]
  var searchEngine = ""
  var shortcuts: Table[string, string]
  var params: seq[ParamsRec]
  var origins: Table[string, seq[string]]
  var warnings: seq[string]
  currentOriginLayer = ""
  # Write bookkeeping across the stack: after the loop `userSettingsRaw`
  # must hold the WRITE TARGET's own [settings] lines and
  # `storeOverlayKeys` every key a non-target layer (a lower `-c` file,
  # the project layer) supplies, so `writeConfigFile` persists the
  # target's own value, never a foreign layer's — the dir-store
  # no-leak rule generalized to the whole stack. `activeExtraConf`
  # round-trips only the target's runtime-knob lines for the same
  # reason. `configPath()` is the target because it is the only file
  # this stack ever writes.
  let target = configPath()
  var targetSettings = initTable[string, string]()
  var targetExtra: seq[tuple[section, key, value: string]] = @[]
  storeOverlayKeys.clear()
  for p in paths:
    if not fileExists(p): continue
    let isProject = p != "" and p == projectLayer
    let (cur, provs, cols, skeys, sengine, scuts) =
      try: parseConfigFile(p, isProject)
      except CatchableError as e:
        return ("", @[], initTable[string, string](), e.msg)
    if p == target:
      targetSettings = userSettingsRaw
      targetExtra = activeExtraConf
    else:
      for k in keys(userSettingsRaw): storeOverlayKeys.incl(k)
    if cur != "":
      current = cur
      currentOriginLayer = p
    var fresh: seq[ProviderRec]
    for np in provs:
      origins.mgetOrPut(np.name, @[]).add p
      block merge:
        for i in 0 ..< providers.len:
          if providers[i].name != np.name: continue
          var m = np
          if m.url == "": m.url = providers[i].url
          if m.key == "" and m.auth != "oauth": m.key = providers[i].key
          providers[i] = m
          break merge
        fresh.add np
    providers.add fresh
    for k, v in cols: colors[k] = v
    for k, v in skeys: searchKeys[k] = v
    if sengine != "": searchEngine = sengine
    for k, v in scuts: shortcuts[k] = v
    for e in activeParams:
      block paramsMerge:
        for i in 0 ..< params.len:
          if params[i].provider == e.provider and params[i].model == e.model:
            patchParams(params[i].params, e.params)
            break paramsMerge
        params.add e
    warnings.add activeConfigWarnings
  activeConfigWarnings = warnings
  userSettingsRaw = targetSettings
  activeExtraConf = targetExtra
  baselineCurrent = current
  baselineProviders = providers
  providerOrigins = origins
  activeCurrent = current
  activeProviders = providers
  if searchEngine != "": activeSearchEngine = searchEngine
  activeSearchKeys = searchKeys
  activeSearchKey = resolveSearchKey(activeSearchEngine, activeSearchKeys)
  activeShortcuts = shortcuts
  vim.configureEditing(activeShortcuts)
  activeParams = params
  (current, providers, colors, "")

proc tryLoadStackOrEmpty*(): tuple[current: string,
    providers: seq[ProviderRec], colors: Table[string, string], err: string] =
  ## The startup stack read: `tryLoadStateLayers` over `configReadPaths()`.
  tryLoadStateLayers(configReadPaths())

proc loadStackOrEmpty*(): (string, seq[ProviderRec], Table[string, string]) =
  ## Dying twin of `tryLoadStackOrEmpty` for the full startup read; same
  ## per-file semantics as `loadStateOrEmpty` (a malformed layer dies with
  ## its own `path:line` message; every layer's warnings print once).
  let (current, providers, colors, err) = tryLoadStackOrEmpty()
  if err != "": die err, ExitConfig
  printConfigWarnings()
  (current, providers, colors)

proc resolveFamily*(prov: ProviderRec, prof: Profile): string =
  ## Family is resolved at profile-build time. Decision models never
  ## reach here: `buildVerifierProfile` forces `"jev"` before this call.
  ## 1. Non-empty provider `family` (strip, then lowercase). Wins for
  ##    curated and uncurated models. Not gated on --experimental;
  ##    running an uncurated turn still is (`gateExperimental`).
  ## 2. KnownGoodCombos family when the pair is curated.
  ## 3. google default → "gemini": every model they serve is
  ##    Gemini, so a not-yet-curated id (a brand-new launch before it gets
  ##    a KnownGoodCombos row) rides the right preamble and wire knobs
  ##    instead of the generic default. An id starting with `gemma` → "other".
  ## 4. meta default → "muse": the Meta Model API serves only Muse chat
  ##    models, so an uncurated Muse id picks the Muse preamble. The
  ##    third-party Muse hosts (openrouter, cheaperinference, together,
  ##    deepinfra) get the same default for an uncurated `muse-...` id
  ##    (short name after the last `/`).
  ## 5. default → "other"
  let override = prov.family.strip.toLowerAscii
  if override != "": return override
  let kg = knownGoodFamily(prof)
  if kg != "": return kg
  if canonicalKnownGoodProvider(prov.name) == "google":
    # Gemma shares the google endpoint but has no thinking surface; its
    # curated rows already ride `other`, and an uncurated gemma id must
    # land there too so `applyReasoning` sends no thinking knob.
    return if prof.model.toLowerAscii.startsWith("gemma"): "other" else: "gemini"
  if canonicalKnownGoodProvider(prov.name) == "meta":
    # The image, voice and segmentation ids on that host never run a
    # chat turn, so the family default costs them nothing.
    return "muse"
  if canonicalKnownGoodProvider(prov.name) in ["openrouter",
      "cheaperinference", "together", "deepinfra"] and
     shortModel(prof.model).toLowerAscii.startsWith("muse-"):
    return "muse"
  "other"

func paramsModelMatches*(spec, model: string): bool =
  ## Same lenient matching as `ProviderRec.findModel`: exact id, short
  ## name (after the last `/`), or normalized spelling. Lets a `[params]`
  ## section say `model = "glm-5.2"` against any wire spelling of it.
  spec == model or shortModel(spec) == shortModel(model) or
    normalizeModelName(spec) == normalizeModelName(model)

proc patchParams(dst: var ModelParams, src: ModelParams) =
  ## Merge the fields `src` sets onto `dst`; unset fields pass through.
  if src.temperature.isSome: dst.temperature = src.temperature
  if src.maxTokens.isSome: dst.maxTokens = src.maxTokens
  if src.thinkBack.isSome: dst.thinkBack = src.thinkBack
  if src.contextWindow.isSome: dst.contextWindow = src.contextWindow
  if src.allowPrivate.isSome: dst.allowPrivate = src.allowPrivate
  if src.vision.isSome: dst.vision = src.vision

proc resolveParams*(list: seq[ParamsRec], provider, model: string): ModelParams =
  ## The `[params]` settings that govern this (provider, model), merged
  ## per field: provider-wide entries (`model` empty) apply first, then
  ## model-scoped ones over them, each pass in file order so a later
  ## section wins. A field no matching section sets stays none, which
  ## every lookup treats as "not configured".
  for pass in 0 .. 1:
    for e in list:
      if e.provider != provider: continue
      if pass == 0 and e.model != "": continue
      if pass == 1 and (e.model == "" or
                        not paramsModelMatches(e.model, model)): continue
      patchParams(result, e.params)

proc contextWindowParam*(provider, model: string): int =
  ## The resolved `[params] context-window` for this pair, 0 when unset.
  let w = resolveParams(activeParams, provider, model).contextWindow
  if w.isSome: w.get else: 0

proc recordDetectedContextWindow*(provider, model: string;
    window: int): bool =
  ## Persist a best-effort detected context window as a model-scoped
  ## `[params] context-window` entry. An explicit setting (model-scoped or
  ## provider-wide) always wins and is never overwritten. True when the
  ## entry was stored.
  if window <= 0 or model == "": return false
  if resolveParams(activeParams, provider, model).contextWindow.isSome:
    return false
  for i in 0 ..< activeParams.len:
    if activeParams[i].provider == provider and
        activeParams[i].model == model:
      activeParams[i].params.contextWindow = some(window)
      return true
  activeParams.add ParamsRec(provider: provider, model: model,
    params: ModelParams(contextWindow: some(window)))
  true

proc recordDetectedContextWindows*(provider: string; models: seq[string];
    detected: Table[string, int]): seq[(string, int)] =
  ## Record detected windows for the requested models in their list order.
  ## Returns only the pairs actually stored (explicit settings skipped).
  for m in models:
    let w = detected.getOrDefault(m, 0)
    if w > 0 and recordDetectedContextWindow(provider, m, w):
      result.add (m, w)

proc contextWindowLine*(provider: string; models: seq[string]): string =
  ## One-line summary of the stored context windows for `models`, or ""
  ## when none are set. Shared by the CLI add confirmation and the wizard
  ## hint after best-effort detection.
  var parts: seq[string]
  for m in models:
    let w = contextWindowParam(provider, m)
    if w > 0: parts.add m & "=" & $w
  if parts.len == 0: return ""
  "  context window: " & parts.join(", ")

proc privateAllowed*(p: Profile): bool =
  ## May this profile run under private mode? An explicit `[params]
  ## allow-private` wins (either way, so `allow-private = false` can also
  ## revoke a curated provider); otherwise the known-good table's curated
  ## flag decides; otherwise false. Empty profiles return true; the
  ## no-provider case has its own bail-out path.
  if p.name == "": return true
  if p.params.allowPrivate.isSome: return p.params.allowPrivate.get
  let dot = p.name.find('.')
  if dot < 0: return false
  knownGoodAllowsPrivate(p.name[0 ..< dot], p.model)

proc visionCapable*(p: Profile): bool =
  ## May this profile receive image content? An explicit `[params] vision`
  ## wins (either way, so `vision = false` can also revoke a curated
  ## combo); otherwise the known-good table's curated flag; otherwise
  ## false. Empty profiles return false.
  if p.name == "": return false
  if p.params.vision.isSome: return p.params.vision.get
  let dot = p.name.find('.')
  if dot < 0: return false
  knownGoodVision(p.name[0 ..< dot], p.model)

proc privateGateText*(p: Profile): string =
  ## The private-gate refusal. Magenta styling is applied by the caller's
  ## err path (same convention as `experimentalGateText`).
  let dot = p.name.find('.')
  let provider = if dot < 0: p.name else: p.name[0 ..< dot]
  p.name & " is not allow-private (trust it with :private allow " &
    provider & ", or switch to a zero-training provider; :private lists)"

proc resolveReasoning*(prov: ProviderRec, prof: Profile): string =
  ## Reasoning level resolution at profile-build time:
  ## 1. provider config `reasoning = ...` (user picked / persisted)
  ## 2. KnownGoodCombos default for this (provider, model)
  ## 3. "" — caller treats as "no wire param"
  ##
  ## In experimental mode the known-good default is skipped: reasoning
  ## stays empty (no wire param) unless the user picks one. The effort
  ## level for an uncured model can't be guessed, and an empty value is
  ## the safe default: passing nothing beats passing a wrong knob.
  if prov.reasoning != "": return prov.reasoning
  if not experimentalEnabled:
    let dot = prof.name.find('.')
    if dot >= 0:
      let kg = knownGoodReasoning(prof.name[0 ..< dot], prof.model)
      if kg != "": return kg
  ""

proc availableReasonings*(prov: ProviderRec, family, model: string): seq[string] =
  ## Value set offered by `:reasoning` for the active provider+model. The
  ## per-provider config override wins; otherwise the model-aware default
  ## from the known-good table (glm has per-model value sets).
  ##
  ## In experimental mode the set is empty: the effort level is
  ## free-form (the user types whatever the model's wire surface accepts),
  ## so there is no fixed list to validate or tab-complete against.
  if experimentalEnabled: return @[]
  if prov.reasonings.len > 0: prov.reasonings
  else: defaultReasoningsFor(prov.name, model, family)

proc tierIdResolve(provider: string, fullModel: var string): string =
  ## A provider catalog id that spells a tier (`kimi-k3.1-pro-highspeed`)
  ## is the base model plus that tier: rewrite `fullModel` to the base
  ## wire id and return the tier. "" when the id maps to no tier. Keeps ids
  ## the curated table used to carry as their own rows selectable.
  let (base, tier) = knownGoodTierFromWireId(provider, fullModel)
  if base == "": return ""
  fullModel = base
  tier

proc resolveTier*(prov: ProviderRec, prof: Profile, implied = ""): string =
  ## Tier resolution at profile-build time, mirroring `resolveReasoning`:
  ## 1. provider config `tier = ...` (user picked / persisted)
  ## 2. the tier the selected model id spelled (`kimi-k3.1-pro-highspeed`)
  ## 3. known-good default for this (provider, model)
  ## 4. "" - caller treats as "no tier knob"
  ##
  ## Experimental mode skips the known-good default like reasoning does,
  ## but keeps an implied tier: the id itself carried it.
  if prov.tier != "": return prov.tier
  if implied != "": return implied
  if not experimentalEnabled:
    let dot = prof.name.find('.')
    if dot >= 0:
      let kg = knownGoodTierDefault(prof.name[0 ..< dot], prof.model)
      if kg != "": return kg
  ""

proc availableTiers*(prov: ProviderRec, model: string): seq[string] =
  ## Value set offered by `:tier` for the active provider+model. The
  ## per-provider config override wins; otherwise the known-good table's
  ## per-model lanes. Empty in experimental mode (free-form value).
  if experimentalEnabled: return @[]
  if prov.tiers.len > 0: prov.tiers
  else: knownGoodTiers(prov.name, model)

proc buildProfile*(current: string, providers: seq[ProviderRec],
                  wanted: string): Profile =
  ## Resolve a Profile from in-memory state; empty Profile on failure.
  if providers.len == 0: return Profile()
  var pick = wanted
  if pick == "": pick = current
  if pick == "": pick = providers[0].name
  let dot = pick.find('.')
  let name = if dot < 0: pick else: pick[0 ..< dot]
  var model = if dot < 0: "" else: pick[dot + 1 .. ^1]
  for pr in providers:
    if pr.name == name:
      if pr.url == "" or keyRequired(pr) or pr.models.len == 0:
        return Profile()
      var fullModel =
        if model == "": firstModel(pr)
        else:
          let i = pr.findModel(model)
          if i < 0: return Profile()
          pr.models[i]
      if fullModel == "": return Profile()
      # Config stores normalized ids; the wire needs the full id from
      # the known-good table when the pair is curated.
      let wire = knownGoodWireModel(pr.name, fullModel)
      if wire != "": fullModel = wire
      let impliedTier = tierIdResolve(pr.name, fullModel)
      # An in-memory local provider (never parsed from config) still
      # needs the placeholder bearer on the wire; oauth profiles keep the
      # empty key and vend their token through `subscriptionBearer`.
      let wireKey =
        if pr.key == "" and pr.auth != "oauth": LocalKeyDefault
        else: pr.key
      var prof = Profile(name: pr.name & "." & fullModel, url: pr.url,
                         key: wireKey, model: fullModel)
      prof.family = resolveFamily(pr, prof)
      let (_, ver, vrt) = knownGoodTags(pr.name, fullModel)
      prof.version = ver
      prof.variant = vrt
      prof.reasoning = resolveReasoning(pr, prof)
      prof.tier = resolveTier(pr, prof, impliedTier)
      prof.params = resolveParams(activeParams, pr.name, fullModel)
      prof.vision = visionCapable(prof)
      return prof
  Profile()

proc firstUsableProfile*(current: string;
                         providers: seq[ProviderRec]): Profile =
  ## The last-resort rung of profile resolution: the current provider's
  ## first runnable model when it still has one, else the first provider
  ## in config order that builds. Empty when no configured provider is
  ## usable (no url, no key, no models), which is the caller's diagnosis
  ## to make, never a reason to pretend this is a first run.
  let dot = current.find('.')
  let cur = if dot < 0: current else: current[0 ..< dot]
  for pr in providers:
    if pr.name != cur: continue
    result = buildProfile(pr.name, providers, "")
    if result.name.len > 0: return
  for pr in providers:
    result = buildProfile(pr.name, providers, "")
    if result.name.len > 0: return
  result = Profile()

proc availableVerifiers*(providers: seq[ProviderRec]): seq[string] =
  ## The curated verification-class models whose provider section is
  ## configured, as `provider.model` specs in config order. This is the
  ## `:verifier list` offering and the pool `:verifier on` auto-picks
  ## from — the one place these models are ever listed. Providers the
  ## `limitproviders` whitelist excludes are skipped: a verifier runs
  ## turns of its own, so it follows the same limit.
  for pr in providers:
    if not providerAllowed(pr.name): continue
    for c in VerifierCombos:
      if canonicalKnownGoodProvider(pr.name) == c.provider.toLowerAscii:
        result.add pr.name & "." & c.model

# ---------------------------------------------------------------------------
# Most-used provider: the usage ledger
# ---------------------------------------------------------------------------

proc usageLedgerPath*(): string =
  ## The provider-usage ledger: one `provider.model count` line per
  ## distinct current, highest count first. A heuristic that feeds the
  ## no-`current` default (see `mostUsedCurrent`), never a gate: a
  ## missing or corrupt file reads empty and the fallback chain simply
  ## continues.
  userDataRoot() / "provider-usage"

proc readProviderUsage*(): seq[(string, int)] =
  ## Ledger entries in file order (highest count first as written).
  ## Malformed lines are skipped, not fatal — the file is app-managed
  ## state, and a bad line must not take the default down with it.
  let path = usageLedgerPath()
  if not fileExists(path): return
  for line in readFile(path).splitLines:
    let t = line.strip
    if t.len == 0: continue
    let sp = t.rfind(' ')
    if sp <= 0 or sp == t.len - 1: continue
    try:
      result.add (t[0 ..< sp], parseInt(t[sp + 1 .. ^1]))
    except ValueError: continue

proc bumpProviderUsage*(current: string) =
  ## Count one session started on `current`. Read-modify-write with a
  ## tmp+rename: two instances bumping at once can lose a count, which
  ## costs nothing — the ledger only ranks. The rewrite keeps entries
  ## ordered by count, ties keeping their prior order, so an entry only
  ## moves up by being used MORE, and `mostUsedCurrent` is a straight
  ## first-resolvable-wins scan over the file.
  if current == "": return
  var entries = readProviderUsage()
  var bumped = false
  for i, e in entries:
    if e[0] == current:
      entries[i][1] += 1
      bumped = true
      break
  if not bumped:
    entries.add (current, 1)
  # Stable insertion sort by count, descending. The ledger is small
  # (distinct currents actually run, dozens at most), and staying
  # import-free beats pulling in algorithm for one sort.
  for i in 1 ..< entries.len:
    let e = entries[i]
    var j = i - 1
    while j >= 0 and entries[j][1] < e[1]:
      entries[j + 1] = entries[j]
      dec j
    entries[j + 1] = e
  try:
    createDir(usageLedgerPath().parentDir)
    var outText = ""
    for e in entries:
      outText.add e[0] & " " & $e[1] & "\n"
    let tmp = usageLedgerPath() & ".tmp"
    writeFile(tmp, outText)
    moveFile(tmp, usageLedgerPath())
  except CatchableError: discard

proc mostUsedCurrent*(providers: seq[ProviderRec]): string =
  ## The default for a config that sets no `current` (and a directory
  ## with no store entry): the ledger's highest-count entry that still
  ## resolves against `providers` — the provider the user actually
  ## runs, ahead of the first `[provider]` section's first model.
  ## Stale entries (provider removed, model gone from its list) are
  ## skipped, so deleting a provider demotes it from the default too.
  ## "" when the ledger is empty or nothing in it resolves; callers
  ## then keep the first-section floor.
  for e in readProviderUsage():
    if buildProfile(e[0], providers, "").name.len > 0:
      return e[0]
  ""

proc resolveDefaultCurrent*(cwd, configCurrent: string;
                            providers: seq[ProviderRec]): string =
  ## The startup provider ladder in one place, shared by the CLI main
  ## and library session init. Nothing here may hand back a spec that
  ## does not resolve: a session that cannot run its own provider picks
  ## the next rung down instead of a provider nobody chose.
  ##
  ## 1. the directory cascade — the nearest `.3code/config` store from
  ##    `cwd` up whose `current` still resolves (so a project root's pick
  ##    holds in every subdirectory). A stale pin (provider removed, model
  ##    dropped, key gone) falls through to the next store up rather than
  ##    blocking the parent's pick;
  ## 2. the config file's own `current` — the global default — when it
  ##    still resolves;
  ## 3. the usage ledger's most-used provider (`mostUsedCurrent`), the
  ##    smarter floor for a config that names nothing runnable;
  ## 4. "" — buildProfile's first-[provider]-section floor.
  ##
  ## `configCurrent` is what the loaded config said; the return value is
  ## what the session should run on. Explicit beats automatic at every
  ## rung: a store entry or a config line always wins over the ledger.
  proc resolves(spec: string): bool =
    spec != "" and buildProfile(spec, providers, "").name.len > 0
  for d in dirsettings.ancestorsNearestFirst(cwd):
    let pinned = dirsettings.readStoreSettings(dirsettings.storeDirFor(d))
                   .getOrDefault("current", "").strip
    if resolves(pinned): return pinned
  # The legacy per-directory file predates the store cascade; it names
  # exactly `cwd`, so it sits behind every store rung.
  let legacy = dirsettings.legacyDirCurrentFor(cwd)
  if resolves(legacy): return legacy
  if resolves(configCurrent): return configCurrent
  # Nothing configured to resolve against: hand the config's own value back so
  # the caller can diagnose it ("no [provider] section; add one or remove
  # 'current'") instead of reporting a first run.
  if providers.len == 0: return configCurrent
  let used = mostUsedCurrent(providers)
  if used != "": return used
  ""

proc buildVerifierProfile*(spec: string,
    providers: seq[ProviderRec]): tuple[prof: Profile, err: string] =
  ## Resolve a `provider.model` verifier spec into a Profile for the
  ## goal check. Never exits: an unbuildable verifier is either the
  ## `:verifier` refusal message or the goal check's silent fallback to
  ## the session model. A verification-class model resolves from
  ## `VerifierCombos`, NOT the provider's `models` list — decision models
  ## never run ordinary turns, so they are not listed there — while an
  ## ordinary model must be in the list to serve as the verifier.
  if providers.len == 0:
    return (Profile(), "no provider configured")
  let dot = spec.find('.')
  if dot <= 0 or dot == spec.len - 1:
    return (Profile(), &"expected provider.model, got '{spec}'")
  let name = spec[0 ..< dot]
  let model = spec[dot + 1 .. ^1]
  for pr in providers:
    if pr.name != name: continue
    if not providerAllowed(pr.name):
      return (Profile(), &"provider '{name}' is not allowed here " &
        "(limitproviders)")
    if pr.url == "":
      return (Profile(), &"provider '{name}': url not set")
    if keyRequired(pr):
      return (Profile(), &"provider '{name}': key not set")
    let wire = verifierWireModel(pr.name, model)
    var fullModel =
      if wire != "": wire
      else:
        let i = pr.findModel(model)
        if i < 0:
          return (Profile(), &"provider '{name}': '{model}' is neither a " &
            "verifier model nor in its model list")
        pr.models[i]
    let impliedTier = tierIdResolve(pr.name, fullModel)
    var prof = Profile(name: pr.name & "." & fullModel, url: pr.url,
                       key: pr.key, model: fullModel)
    # Decision models have no family branch to resolve into: they never
    # see a system prompt or tool roster, only the question set.
    prof.family =
      if isDecisionModel(fullModel): "jev" else: resolveFamily(pr, prof)
    let (_, ver, vrt) = knownGoodTags(pr.name, fullModel)
    prof.version = ver
    prof.variant = vrt
    prof.reasoning = resolveReasoning(pr, prof)
    prof.tier = resolveTier(pr, prof, impliedTier)
    prof.params = resolveParams(activeParams, pr.name, fullModel)
    prof.vision = visionCapable(prof)
    return (prof, "")
  (Profile(), &"provider '{name}' is not configured")

proc resolveVerifierSpec*(target: string,
    providers: seq[ProviderRec]): tuple[spec: string, err: string] =
  ## What the user typed at `:verifier <target>` becomes: a dotted spec
  ## validates as-is; a bare name first matches a curated verification-
  ## class model on any configured provider, then an ordinary model on
  ## the current provider (a cheap chat model is a legitimate verifier).
  ## The dotted reading needs the head to name a configured provider:
  ## model ids carry dots of their own (`glm-5.3`), and a bare id must
  ## fall through to the name matching, not split into provider/model.
  let dot = target.find('.')
  if dot > 0 and providers.anyIt(it.name == target[0 ..< dot]):
    let (prof, err) = buildVerifierProfile(target, providers)
    if err != "": return ("", err)
    return (prof.name, "")
  for spec in availableVerifiers(providers):
    if spec.split('.', 1)[1] == target or
        aliasExpansion(spec.split('.', 1)[1]) == aliasExpansion(target):
      return (spec, "")
  let prov = currentProvider()
  let i = prov.findModel(target)
  if i >= 0: return (prov.name & "." & prov.models[i], "")
  (&"", &"unknown verifier: {target} (verifier list: " &
    availableVerifiers(providers).join(" ") & ")")

proc loadProfile*(wanted: string): Profile =
  let path = configPath()
  if not fileExists(path):
    stderr.writeLine "3code: no config at " & path
    stderr.writeLine ""
    stderr.writeLine "create it with at least one [provider] section, e.g.:"
    stderr.writeLine ""
    stderr.writeLine ConfigExample
    quit ExitConfig
  let (current, providers, _, searchKeys, searchEngine, shortcuts) =
    try: parseConfigFile(path)
    except ValueError as e: die e.msg, ExitConfig
  printConfigWarnings()
  # Single-shot runs (`3code -p ...`, subcommands) go through here instead
  # of loadStateOrEmpty; arm the same merge baseline so their writes don't
  # clobber concurrent edits either.
  baselineCurrent = current
  baselineProviders = providers
  if searchEngine != "": activeSearchEngine = searchEngine
  activeSearchKeys = searchKeys
  activeSearchKey = resolveSearchKey(activeSearchEngine, activeSearchKeys)
  activeShortcuts = shortcuts
  vim.configureEditing(activeShortcuts)
  if providers.len == 0:
    die &"no [provider] section in {path}", ExitConfig
  var pick = wanted
  if pick == "": pick = current
  if pick == "": pick = providers[0].name
  if pick == "":
    die &"no current provider set in {path} and first [provider] has no name", ExitConfig
  let dot = pick.find('.')
  let name = if dot < 0: pick else: pick[0 ..< dot]
  var model = if dot < 0: "" else: pick[dot + 1 .. ^1]
  var prov: ProviderRec
  var found = false
  for p in providers:
    if p.name == name:
      prov = p
      found = true
      break
  if not found:
    die &"provider '{name}' not found in {path}", ExitConfig
  if prov.url == "": die &"provider '{name}': url not set in {path}", ExitConfig
  if keyRequired(prov):
    die &"provider '{name}': key not set in {path}", ExitConfig
  if prov.models.len == 0: die &"provider '{name}': models not set in {path}", ExitConfig
  var fullModel =
    if model == "": firstModel(prov)
    else:
      let i = prov.findModel(model)
      if i < 0:
        die &"provider '{name}': model '{model}' not in models list ({prov.models.join(\", \")})", ExitConfig
      prov.models[i]
  if fullModel == "":
    die &"provider '{name}': models list is empty", ExitConfig
  let wire = knownGoodWireModel(prov.name, fullModel)
  if wire != "": fullModel = wire
  let impliedTier = tierIdResolve(prov.name, fullModel)
  var prof = Profile(name: prov.name & "." & fullModel, url: prov.url,
                     key: prov.key, model: fullModel)
  prof.family = resolveFamily(prov, prof)
  let (_, ver, vrt) = knownGoodTags(prov.name, fullModel)
  prof.version = ver
  prof.variant = vrt
  prof.reasoning = resolveReasoning(prov, prof)
  prof.tier = resolveTier(prov, prof, impliedTier)
  prof.params = resolveParams(activeParams, prov.name, fullModel)
  prof.vision = visionCapable(prof)
  prof

const ProviderCatalog*: seq[(string, string)] = @[
  ("aihubmix",    "https://aihubmix.com/v1"),
  ("aki",         "https://aki.io/openai/v1"),
  ("alibabatoken", "https://token-plan.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1"),
  ("alibabatoken-cn", "https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1"),
  # bedrock's OpenAI-compatible endpoint is region-shaped; the catalog
  # pins us-west-2 as the default and the wizard asks for the region
  # (bearer keys are minted per region).
  ("bedrock",     "https://bedrock-runtime.us-west-2.amazonaws.com/openai/v1"),
  ("anthropic",   "https://api.anthropic.com/v1"),
  ("arcee",       "https://conductor.arcee.ai/v1"),
  ("baseten",     "https://inference.baseten.co/v1"),
  ("cerebras",    "https://api.cerebras.ai/v1"),
  ("cheaperinference", "https://api.cheaperinference.com/v1"),
  ("commandcode", "https://api.commandcode.ai/provider/v1"),
  ("cortecs",     "https://api.cortecs.ai/v1"),
  ("darkbloom",   "https://api.darkbloom.dev/v1"),
  ("deepinfra",   "https://api.deepinfra.com/v1/openai"),
  ("deepseek",    "https://api.deepseek.com/v1"),
  ("engy",        "https://api.engy.ai/v1"),
  ("entrim",      "https://api.entrim.ai/v1"),
  ("fireworks",   "https://api.fireworks.ai/inference/v1"),
  ("friendli",    "https://api.friendli.ai/serverless/v1"),
  ("google",      "https://generativelanguage.googleapis.com/v1beta"),
  ("greenpt",     "https://api.greenpt.ai/v1"),
  ("groq",        "https://api.groq.com/openai/v1"),
  ("hetzner",     "https://inference.hetzner.com/v1"),
  ("huggingface", "https://router.huggingface.co/v1"),
  ("hyperbolic",  "https://api.hyperbolic.xyz/v1"),
  ("inceptron",   "https://api.inceptron.io/v1"),
  ("jarvislabs",  "https://models.jarvislabs.net/v1"),
  ("kimi",        "https://api.moonshot.ai/v1"),
  ("kimicode",    "https://api.kimi.com/coding/v1"),
  ("kolibri",     "http://localhost:8000/v1"),
  ("lyceum",      "https://api.lyceum.technology/openai/v1"),
  ("meta",        "https://api.meta.ai/v1"),
  ("minimax",     "https://api.minimax.io/v1"),
  ("minimax-cn",  "https://api.minimaxi.com/v1"),
  ("mistral",     "https://api.mistral.ai/v1"),
  # ("mistralvibe", "https://api.mistral.ai/v1"),  # parked: the Vibe
  # plan shares the one Mistral API key, so plain `mistral` covers it
  ("moonshot",    "https://api.moonshot.ai/v1"),
  ("moonshot-cn", "https://api.moonshot.cn/v1"),
  ("nanogpt",     "https://nano-gpt.com/api/v1"),
  ("nebius",      "https://api.tokenfactory.nebius.com/v1"),
  ("neuralwatt",  "https://api.neuralwatt.com/v1"),
  ("nvidia",      "https://integrate.api.nvidia.com/v1"),
  ("novita",      "https://api.novita.ai/openai"),
  ("openai",      "https://api.openai.com/v1"),
  ("opencode",    "https://opencode.ai/zen/v1"),
  ("opencodego",  "https://opencode.ai/zen/go/v1"),
  ("openrouter",  "https://openrouter.ai/api/v1"),
  ("ovh",         "https://oai.endpoints.kepler.ai.cloud.ovh.net/v1"),
  ("perplexity",  "https://api.perplexity.ai"),
  ("qwen",        "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"),
  ("qwen-cn",     "https://dashscope.aliyuncs.com/compatible-mode/v1"),
  ("qwen-us",     "https://dashscope-us.aliyuncs.com/compatible-mode/v1"),
  ("relace",      "https://models.relace.ai/v1"),
  # sailresearch (Sail Research, api.sailresearch.com/v1): OpenAI-shaped
  # chat surface over reference-weight open models. Keys are plain
  # `sk_...` with no identifying prefix, so the wizard takes the provider
  # by name rather than inferring it from the key. Inference is ZDR by
  # default (ephemeral in memory, never trained on), so its rows carry
  # allowPrivate.
  ("sailresearch", "https://api.sailresearch.com/v1"),
  ("sambanova",   "https://api.sambanova.ai/v1"),
  ("scaleway",    "https://api.scaleway.ai/v1"),
  # sference (EU-sovereign hosting, off-peak pricing on Europe/Berlin
  # hours). The OpenAI-shaped base serves chat, responses and models;
  # keys are plain `sk_...` with no identifying prefix, so the wizard
  # takes the provider by name rather than inferring it from the key.
  ("sference",    "https://api.sference.com/v1"),
  ("tencent",     "https://tokenhub-intl.tencentcloudmaas.com/v1"),
  ("tesseracted", "https://api.tesseracted.com/v1"),
  ("together",    "https://api.together.xyz/v1"),
  ("together-eu", "https://eu.api.together.xyz/v1"),
  ("venice",      "https://api.venice.ai/api/v1"),
  # vercel is parked: every inference call answers 403
  # `customer_verification_required` ("add a credit card") until the
  # account is payment-verified, at any key tier and for every model, so
  # the wizard must not hand it to a first run. The url and its curated
  # rows come back when that changes; `:provider add vercel
  # https://ai-gateway.vercel.sh/v1` still works by hand for an account
  # that already is verified.
  # ("vercel", "https://ai-gateway.vercel.sh/v1"),
  ("volccode",    "https://ark.cn-beijing.volces.com/api/coding/v3"),
  ("xai",         "https://api.x.ai/v1"),
  ("xiaomi",      "https://api.xiaomimimo.com/v1"),
  ("zai",         "https://api.z.ai/api/paas/v4"),
  ("zaicode",     "https://api.z.ai/api/coding/paas/v4"),
]
  ## Routers stay out when they only re-sell providers we already list
  ## (the many OpenRouter clones models.dev catalogues); a router earns a
  ## catalog entry when it adds something the direct list lacks, like
  ## cortecs' EU-sovereign upstreams or aihubmix's free coding tiers.
  ## Anything narrower belongs in user config, not in the catalog.

proc catalogUrl*(name: string): string =
  when defined(providerStub):
    if name == "stub":
      return "stub://provider"
  for (n, u) in ProviderCatalog:
    if n == name: return u
  ""

const KeyPrefixCatalog*: seq[(string, string)] = @[
  # `vck_` is the AI Gateway's shape; parked with the provider entry
  # above (an unverified account 403s before any model runs), so a pasted
  # `vck_` key falls through to the provider prompt like any other key
  # nobody claims.
  # ("vck_", "vercel"),
  ("sk-gateway-", "aihubmix"),
  ("sk-ant-",  "anthropic"),
  ("LLM_",     "meta"),
  ("sk-or-",   "openrouter"),
  ("sk-proj-", "openai"),
  ("gsk_",     "groq"),
  ("xai-",     "xai"),
  ("pplx-",    "perplexity"),
  ("nvapi-",   "nvidia"),
  ("fw_",      "fireworks"),
  ("csk-",     "cerebras"),
  ("sk-db-",   "darkbloom"),
  ("ir_live_", "cheaperinference"),
  ("hit_",     "hetzner"),
  ("tl_live_", "tesseracted"),
  ("tgp_",     "together"),
  ("rlc-",     "relace"),
  ("AIza",     "google"),
  ("VENICE_",  "venice"),
]

proc looksLikeZaiKey*(s: string): bool =
  ## z.ai keys are ``{id}.{secret}`` with hex halves and no stable prefix,
  ## so the prefix catalog cannot catch them. Shape match instead.
  let dot = s.find('.')
  if dot < 8 or s.len - dot - 1 < 8: return false
  if s.count('.') != 1: return false
  for c in s:
    if c notin {'0'..'9', 'a'..'f', 'A'..'F', '.'}: return false
  true

proc inferProvider*(key: string): string =
  ## Returns catalog provider name, or "" if key prefix is not uniquely identifying.
  when defined(providerStub):
    if key == "stub":
      return "stub"
  for (p, n) in KeyPrefixCatalog:
    if key.startsWith(p): return n
  if looksLikeZaiKey(key): return "zaicode"
  ""

proc looksLikeApiKey*(s: string): bool =
  ## Long single-token entry: a secret whose prefix nobody recognizes
  ## rather than a provider name (short words). Routes the wizard's first
  ## field to the provider-for-key prompt instead of an error.
  if s.len < 16: return false
  for c in s:
    if c in Whitespace: return false
  true

proc echoMasksAsKey*(s: string): bool =
  ## Echo-time masking for the wizard's multipurpose first field
  ## (provider name, url, or key). Known key prefixes and the z.ai shape
  ## mask from the first typed character; an unrecognized entry masks once
  ## it outgrows the longest catalog provider name (``cheaperinference``,
  ## 16 chars) plus margin, so a prefixless secret never echoes in full.
  ## Urls stay visible: the field accepts them under --experimental and
  ## they are not secrets. Uses the real prefix catalog, not
  ## ``inferProvider`` (whose providerStub special case would mask the
  ## stub provider name in test builds).
  if s.startsWith("http://") or s.startsWith("https://"): return false
  for (p, _) in KeyPrefixCatalog:
    if s.startsWith(p): return true
  if looksLikeZaiKey(s): return true
  if s.len <= 20: return false
  for c in s:
    if c in Whitespace: return false
  true

proc defaultNameFromUrl*(url: string): string =
  let host = parseUri(url).hostname
  if host == "": return ""
  # Name the first-party Google host for the provider that speaks the
  # pasted base.
  if host == "generativelanguage.googleapis.com": return "google"
  # Provider names live inside `provider.model` dot-joined ids everywhere
  # (config `current`, Profile.name, providerOf's find('.')), so a name
  # containing a dot breaks the split. Dotted-quad hosts therefore mangle
  # to a dash form (127.0.0.1 -> "ip-127-0-0-1", not "0").
  if host.split('.').len == 4 and host.allCharsInSet({'0'..'9', '.'}):
    return "ip-" & host.replace('.', '-')
  let labels = host.split('.')
  if labels.len >= 2: labels[^2]
  else: labels[0]

proc curatedFor*(provider: string): seq[string] =
  ## Full model ids from KnownGoodCombos for the given provider name.
  ## Verification-class models are not curated here: they live in
  ## `VerifierCombos` and `:verifier`, never in the turn-model catalog.
  let p = canonicalKnownGoodProvider(provider)
  for c in KnownGoodCombos:
    if c[0].toLowerAscii == p: result.add c[1]

proc displayFamily(provider, model: string): string =
  ## Family bucket for the wizard's model offer list: the curated `family`
  ## tag when the row is curated, else the heuristic family, else the
  ## leading alpha run of the short name so fetched ids still group by
  ## their model line.
  let (family, _, _) = knownGoodTags(provider, model)
  if family != "": return family.toLowerAscii
  let g = guessFamily(model)
  if g != "": return g
  let s = shortModel(model)
  var i = 0
  while i < s.len and s[i] in {'a'..'z', 'A'..'Z'}: inc i
  if i > 0: s[0 ..< i].toLowerAscii else: s.toLowerAscii

proc sortModelsForDisplay*(provider: string, models: seq[string]): seq[string] =
  ## Wizard list order: alphabetically by family, reverse alphabetically
  ## within each family (newest snapshots first, siblings adjacent). A
  ## long registry table would otherwise bury this release's rows at the
  ## tail, past the visible screen.
  let p = canonicalKnownGoodProvider(provider)
  result = models.sorted(proc (a, b: string): int =
    result = cmp(displayFamily(p, a), displayFamily(p, b))
    if result != 0: return
    result = cmp(shortModel(b), shortModel(a))
    if result != 0: return
    result = cmp(b, a))

proc preferCurated*(provider: string, models: var seq[string]) =
  ## Rewrites entries of `models` that spell a curated known-good model
  ## with extra qualifiers to the curated wire id. Endpoints occasionally
  ## list ids they don't serve on chat/completions (kimicode listed
  ## kimi-k3-256k, then 401'd it with "set model id as k3"), and the
  ## verification ping doesn't catch it: that gateway serves unknown ids
  ## too. The known-good id is the one that actually works, so it wins.
  for m in models.mitems:
    let wire = knownGoodWireModel(provider, m)
    if wire != "": m = wire
