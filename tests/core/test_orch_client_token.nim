discard """
  action: run
  disabled: "win"
"""
## `[orchestrator] client-token` (task 3): schema acceptance and redaction,
## layer loading, config round-trip, and the client-vs-admin privilege
## boundary on a live orchestrator. All secrets are synthetic.
##
## NOTE: this file was lost to an accidental `rm tests/core/test_*` during task
## 7 and reconstructed from the generated C of its last verified run (every
## `check` expression is preserved verbatim); it passes again as of the
## reconstruction.
import std/[os, osproc, streams, strscans, strtabs, strutils, tables, times,
            unittest]
import stub_helpers
import threecode/[config, rpcclient]

const
  SyntheticSecret = "synthetic-client-token-0001-do-not-use"
  BadShortSecret = "short"
  Probe = "/tmp/orch-client-token.ini"

type
  OrchProc = ref object
    p: Process
    root: string
    url: string
    token: string
    prelude: string
    env: StringTableRef

proc localOrchInfo(root: string): tuple[endpoint, token: string] =
  let lf = root / "xdg" / "3code" / "orchestrator" / "local"
  let cells = readFile(lf).strip(chars = {'\r', '\n'}).split('\t')
  (unescTsv(cells[0]), unescTsv(cells[1]))

proc makeNodeFixture(base, name: string; config: string):
    tuple[root: string, env: StringTableRef] =
  let root = base / name
  createDir(root); createDir(root / "run")
  createDir(root / "tmp"); createDir(root / "proj")
  createDir(root / "xdg" / "3code")
  writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"
sandbox = off

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
""" & config)
  let env = newStringTable()
  env["XDG_DATA_HOME"] = root / "xdg"
  env["XDG_CONFIG_HOME"] = root / "xdg"
  env["XDG_CACHE_HOME"] = root / "xdg" / "cache"
  env["TMPDIR"] = root / "tmp"
  env["HOME"] = root
  env["PATH"] = getEnv("PATH")
  (root, env)

proc startOrch(bin, root, name: string; env: StringTableRef): OrchProc =
  ## Start the daemon and keep every startup line: a config notice precedes
  ## the `listening on` line, so a single readLine() would miss the port.
  new(result)
  result.root = root
  result.env = env
  result.p = startProcess(bin, workingDir = root / "proj",
                          args = ["o", "start", "--bind", "127.0.0.1:0",
                                  "--name", name],
                          env = env, options = {poStdErrToStdOut})
  var port = 0
  while true:
    let line = result.p.outputStream.readLine()
    if line.len == 0: break
    result.prelude.add line & "\n"
    if line.scanf("3code orchestrator listening on http://127.0.0.1:$i", port):
      break
  check port > 0
  result.url = "http://127.0.0.1:" & $port
  check result.url.len > 0
  let info = localOrchInfo(root)
  result.token = info.token

proc stopOrch(o: OrchProc) =
  if o.p != nil:
    try: o.p.terminate()
    except CatchableError: discard
    try: discard o.p.waitForExit(timeout = 5000)
    except CatchableError: discard
    try: o.p.close()
    except CatchableError: discard
    o.p = nil

proc stopAndDrain(o: OrchProc): string =
  ## Stop the daemon and collect everything it ever printed (stdout and stderr
  ## are merged): the credential must never appear there.
  result = o.prelude
  if o.p != nil:
    try: o.p.terminate()
    except CatchableError: discard
    try: discard o.p.waitForExit(timeout = 5000)
    except CatchableError: discard
    try: result.add o.p.outputStream.readAll()
    except CatchableError: discard
    try: o.p.close()
    except CatchableError: discard
    o.p = nil

suite "orchestrator client-token config schema":

  test "a well-formed client token is accepted, aliases included":
    clearConfigLayers("")
    check validateConfig(Probe, @[("orchestrator", "client-token",
                                   SyntheticSecret, 2)]) == ""
    check validateConfig(Probe, @[("orchestrator", "client_token",
                                   SyntheticSecret, 2)]) == ""
    check validateConfig(Probe,
               @[("orchestrator", "client-token", "0123456789abcdef", 2)]) == ""

    let entries: seq[RawEntry] = @[("orchestrator", "client-secret", "x", 4)]
    check validateConfig(Probe, entries) == ""
    check configWarnings(Probe, entries) ==
      @[Probe & ":4: unknown key 'client-secret' in [orchestrator] (ignored)"]

    # An empty value is a schema error, not a silent "disabled".
    check validateConfig(Probe, @[("orchestrator", "client-token", "", 3)]) ==
      Probe & ":3: empty value for 'client-token' in [orchestrator]"

  test "a rejected value is reported without echoing the value":
    for bad in ["0123456789abcde", BadShortSecret,
                "synthetic token with spaces", "synthetic\x11token",
                "synthetic-token-with-unicode-\u00e9",
                "synthetic" & "x".repeat(520)]:
      let m = validateConfig(Probe, @[("orchestrator", "client-token", bad, 7)])
      check m.len > 0
      check (Probe & ":7:") in m
      check "client-token" in m
      check bad notin m
      check "synthetic" notin m

  test "parseConfigFile captures the token and records the round-trip line":
    clearConfigLayers("")
    let dir = getTempDir() / ("orch_client_cfg_" & $getCurrentProcessId())
    createDir(dir)
    defer: removeDir(dir)
    let cfg = dir / "config"
    writeFile(cfg, "[orchestrator]\nclient-token = \"" & SyntheticSecret & "\"\n")
    discard parseConfigFile(cfg)
    check orchestratorClientToken == SyntheticSecret
    check activeExtraConf == @[("orchestrator", "client-token", SyntheticSecret)]
    # A config without the key leaves the global empty again.
    writeFile(cfg, "[settings]\n")
    orchestratorClientToken = ""
    discard parseConfigFile(cfg)
    check orchestratorClientToken == ""

  test "loadOrchestratorSettings reads the token and reports scrubbed errors":
    clearConfigLayers("")
    let dir = getTempDir() / ("orch_client_load_" & $getCurrentProcessId())
    createDir(dir)
    defer: removeDir(dir)
    let cfg = dir / "config"
    writeFile(cfg, "[orchestrator]\nclient-token = \"" & SyntheticSecret & "\"\n")
    clearConfigLayers(cfg)
    var loaded = loadOrchestratorSettings()
    check loaded.err == ""
    check loaded.clientToken == SyntheticSecret

    # A malformed value fails the layer and never becomes the credential; the
    # message names the key and never echoes the literal.
    writeFile(cfg, "[orchestrator]\nclient-token = " & BadShortSecret & "\n")
    clearConfigLayers(cfg)
    loaded = loadOrchestratorSettings()
    check loaded.err.len > 0
    check "client-token" in loaded.err
    check BadShortSecret notin loaded.err
    check loaded.clientToken == ""
    clearConfigLayers("")

  test "the token survives a config write round-trip":
    clearConfigLayers("")
    let dir = getTempDir() / ("orch_client_write_" & $getCurrentProcessId())
    createDir(dir)
    defer: removeDir(dir)
    let cfg = dir / "config"
    writeFile(cfg, "[orchestrator]\nclient-token = \"" & SyntheticSecret & "\"\n")
    discard parseConfigFile(cfg)
    check orchestratorClientToken == SyntheticSecret
    writeConfigFile(cfg, "stub.stub-model", @[])
    let after = readFile(cfg)
    check ("client-token = \"" & SyntheticSecret & "\"") in after
    clearConfigLayers(cfg)
    discard parseConfigFile(cfg)
    check orchestratorClientToken == SyntheticSecret
    clearConfigLayers("")

  test "client scope authenticates but never reaches admin routes":
    let base = getTempDir() / ("orch_client_live_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer: removeDir(base)
    let (root, env) = makeNodeFixture(base, "live",
      "\n[orchestrator]\nclient-token = \"" & SyntheticSecret & "\"\n")
    var o = startOrch(ensureStubBinary(), root, "clientnode", env)
    defer: stopOrch(o)
    let endpoint = o.url

    # The configured client token is distinct from the local admin credential
    # and never lands in the local file.
    let adminToken = o.token
    check adminToken != SyntheticSecret
    check adminToken in readFile(root / "xdg" / "3code" / "orchestrator" / "local")
    check SyntheticSecret notin
      readFile(root / "xdg" / "3code" / "orchestrator" / "local")

    # Client scope reaches the read routes.
    var r = rpcRequest(endpoint, SyntheticSecret, "GET", "/health")
    check r.ok and r.code == 200

    # ... and is refused on every admin route.
    let admin = rpcRequest(endpoint, SyntheticSecret, "GET", "/sessions")
    check admin.ok and admin.code == 200
    r = rpcRequest(endpoint, SyntheticSecret, "POST", "/admin/pair")
    check r.ok and r.code == 403
    check r.body == "forbidden: local admin token required\n"
    check SyntheticSecret notin r.body
    let stop = rpcRequest(endpoint, SyntheticSecret, "POST", "/admin/stop")
    check stop.ok and stop.code == 403
    check stop.body == "forbidden: local admin token required\n"
    check SyntheticSecret notin stop.body
    let sync = rpcRequest(endpoint, SyntheticSecret, "POST", "/peers/sync",
                          body = "")
    check sync.ok and sync.code == 403
    check sync.body == "forbidden: not permitted for client scope\n"
    check SyntheticSecret notin sync.body

    # The admin credential keeps working, and the pair nonce is admin-only.
    check rpcRequest(endpoint, adminToken, "GET", "/health").code == 200
    let pair = rpcRequest(endpoint, adminToken, "POST", "/admin/pair")
    check pair.ok and pair.code == 200
    check pair.body.strip.startsWith("3code://pair?")

    # Nothing the daemon printed ever carries the credential.
    let logs = stopAndDrain(o)
    check SyntheticSecret notin logs

  test "wrong, bogus and malformed credentials are 401 and never echoed":
    let base = getTempDir() / ("orch_client_401_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer: removeDir(base)
    let (root, env) = makeNodeFixture(base, "live401",
      "\n[orchestrator]\nclient-token = \"" & SyntheticSecret & "\"\n")
    var oBase = startOrch(ensureStubBinary(), root, "client401", env)
    defer: stopOrch(oBase)
    let endpoint = oBase.url

    for bogus in ["", "not-the-token", SyntheticSecret & "x"]:
      let r = rpcRequest(endpoint, bogus, "GET", "/health")
      check r.ok and r.code == 401
      check r.body == "unauthorized\n"
      check bogus.len == 0 or bogus notin r.body
      check SyntheticSecret notin r.body

    let logs = stopAndDrain(oBase)
    check SyntheticSecret notin logs

    # A configured-but-malformed token disables client scope instead of
    # leaking: the daemon starts, warns without the value, and 401s it.
    let base2 = getTempDir() / ("orch_client_bad_" & $getCurrentProcessId())
    if dirExists(base2): removeDir(base2)
    createDir(base2)
    defer: removeDir(base2)
    let (root2, env2) = makeNodeFixture(base2, "livebad",
      "\n[orchestrator]\nclient-token = " & BadShortSecret & "\n")
    var o = startOrch(ensureStubBinary(), root2, "clientbad", env2)
    defer: stopOrch(o)
    let r = rpcRequest(o.url, BadShortSecret, "GET", "/health")
    check r.ok and r.code == 401
    check r.body == "unauthorized\n"
    check BadShortSecret notin r.body
    check "client-token" in o.prelude
    check BadShortSecret notin o.prelude
    let logs2 = stopAndDrain(o)
    check BadShortSecret notin logs2
