## Best-effort context-window detection for local/LAN models.
## A loopback HTTP server (real transport, `-d:testPlainHttp`) drives the
## OpenAI `/models`, LM Studio `/api/v0/models`, llama.cpp `/props`, and
## Ollama `/api/ps` + `/api/show` metadata routes; the config side pins
## that detected values land as model-scoped [params] entries and never
## override an explicit `context-window`.

import std/[json, locks, options, os, sequtils, strutils, tables, unittest]
import std/net except send
when defined(posix):
  import std/posix except SocketHandle
import threecode/[api, config, prompts, types]

proc send(client: Socket; data: string) =
  net.send(client, data, flags = {})

type
  CtxRoute = object
    verb: string
    path: string
    match: string
    code: int
    body: string

  CtxServer = ref object
    listener: Socket
    port: int
    routes: seq[CtxRoute]
    seen: seq[string]
    lock: Lock
    stop: bool
    thread: Thread[CtxServer]

proc setSocketTimeoutMs(sock: Socket; ms: int) =
  when defined(posix):
    var tv: Timeval
    tv.tv_sec = Time(ms div 1000)
    tv.tv_usec = Suseconds((ms mod 1000) * 1000)
    discard setsockopt(sock.getFd(), SOL_SOCKET, SO_RCVTIMEO,
                       addr tv, sizeof(tv).SockLen)

proc readRequest(client: Socket): tuple[verb, path, body: string] =
  client.setSocketTimeoutMs(2000)
  var raw = ""
  while "\r\n\r\n" notin raw and raw.len < 16384:
    let chunk = try: client.recv(4096) except CatchableError: ""
    if chunk.len == 0: break
    raw.add chunk
  let sep = raw.find("\r\n\r\n")
  if sep < 0: return ("", "", "")
  let head = raw[0 ..< sep]
  var reqBody = if raw.len > sep + 4: raw[sep + 4 .. ^1] else: ""
  var contentLen = 0
  let lines = head.split("\r\n")
  if lines.len > 0:
    let parts = lines[0].split(' ')
    if parts.len >= 2:
      result.verb = parts[0]
      result.path = parts[1]
  for i in 1 ..< lines.len:
    let lower = lines[i].toLowerAscii
    if lower.startsWith("content-length:"):
      let colon = lines[i].find(':')
      if colon >= 0:
        try: contentLen = parseInt(lines[i][colon + 1 .. ^1].strip)
        except ValueError: contentLen = 0
  while reqBody.len < contentLen:
    let chunk = try: client.recv(4096) except CatchableError: ""
    if chunk.len == 0: break
    reqBody.add chunk
  result.body = reqBody

proc ctxLoop(s: CtxServer) {.thread.} =
  {.cast(gcsafe).}:
    try:
      while not s.stop:
        var client: Socket
        try:
          s.listener.accept(client)
        except OSError:
          continue
        defer:
          try: client.close() except CatchableError: discard
        let req = readRequest(client)
        if req.path == "": continue
        withLock s.lock:
          s.seen.add req.verb & " " & req.path
        var code = 404
        var body = """{"error":"not found"}"""
        for r in s.routes:
          if r.verb == req.verb and r.path == req.path and
              (r.match == "" or r.match in req.body):
            code = r.code
            body = r.body
            break
        let status =
          if code == 200: "200 OK"
          elif code == 400: "400 Bad Request"
          else: $code & " Not Found"
        try:
          client.send("HTTP/1.1 " & status & "\r\n" &
            "Content-Type: application/json\r\n" &
            "Connection: close\r\n" &
            "Content-Length: " & $body.len & "\r\n\r\n" & body)
        except CatchableError:
          discard
    except CatchableError:
      discard

proc newCtxServer(routes: seq[CtxRoute]): CtxServer =
  result = CtxServer(routes: routes)
  initLock(result.lock)
  result.listener = newSocket(buffered = false)
  result.listener.setSockOpt(OptReuseAddr, true)
  result.listener.bindAddr(Port(0), "127.0.0.1")
  result.listener.listen()
  result.listener.setSocketTimeoutMs(200)
  let (_, port) = result.listener.getLocalAddr()
  result.port = port.int
  result.stop = false
  createThread(result.thread, ctxLoop, result)

proc stop(s: CtxServer) =
  s.stop = true
  try: s.listener.close() except CatchableError: discard
  joinThread(s.thread)

proc seenRequests(s: CtxServer): seq[string] =
  withLock s.lock:
    result = s.seen

proc baseUrl(s: CtxServer): string =
  "http://127.0.0.1:" & $s.port & "/v1"

suite "api: local context-window detection":
  var
    savedFetch: FetchModelsHook
    savedContext: LocalContextWindowHook

  setup:
    savedFetch = fetchModelsHook
    savedContext = localContextWindowHook
    fetchModelsHook = nil
    localContextWindowHook = nil

  teardown:
    fetchModelsHook = savedFetch
    localContextWindowHook = savedContext

  test "detects vLLM max_model_len from /models in one request":
    let srv = newCtxServer(@[
      CtxRoute(verb: "GET", path: "/v1/models", code: 200,
        body: """{"data":[{"id":"llama3","max_model_len":32768},{"id":"qwen","max_model_len":8192}]}""")])
    defer: srv.stop()
    let got = fetchLocalContextWindows(srv.baseUrl(), "local",
      @["llama3", "qwen"])
    check got.len == 2
    check got["llama3"] == 32768
    check got["qwen"] == 8192
    check srv.seenRequests() == @["GET /v1/models"]

  test "detects llama.cpp meta.n_ctx_train from /models":
    let srv = newCtxServer(@[
      CtxRoute(verb: "GET", path: "/v1/models", code: 200,
        body: """{"data":[{"id":"qwen3-gguf","meta":{"n_ctx_train":65536}}]}""")])
    defer: srv.stop()
    let got = fetchLocalContextWindows(srv.baseUrl(), "local",
      @["qwen3-gguf"])
    check got.len == 1
    check got["qwen3-gguf"] == 65536
    check srv.seenRequests() == @["GET /v1/models"]

  test "falls back to LM Studio /api/v0/models max_context_length":
    let srv = newCtxServer(@[
      CtxRoute(verb: "GET", path: "/v1/models", code: 200,
        body: """{"data":[{"id":"lm-model"}]}"""),
      CtxRoute(verb: "GET", path: "/api/v0/models", code: 200,
        body: """{"data":[{"id":"lm-model","max_context_length":16384}]}""")])
    defer: srv.stop()
    let got = fetchLocalContextWindows(srv.baseUrl(), "local",
      @["lm-model"])
    check got.len == 1
    check got["lm-model"] == 16384
    check srv.seenRequests() == @["GET /v1/models", "GET /api/v0/models"]

  test "falls back to llama.cpp /props n_ctx for a single model":
    let srv = newCtxServer(@[
      CtxRoute(verb: "GET", path: "/props", code: 200,
        body: """{"default_generation_settings":{"n_ctx":8192}}""")])
    defer: srv.stop()
    let got = fetchLocalContextWindows(srv.baseUrl(), "local",
      @["only-model"])
    check got.len == 1
    check got["only-model"] == 8192
    check srv.seenRequests() ==
      @["GET /v1/models", "GET /api/v0/models", "GET /props"]

  test "detects Ollama model_info context_length via /api/show":
    let srv = newCtxServer(@[
      CtxRoute(verb: "GET", path: "/api/tags", code: 200,
        body: """{"models":[{"name":"llama3.2:latest"},{"name":"qwen2.5:7b"}]}"""),
      CtxRoute(verb: "GET", path: "/api/ps", code: 200,
        body: """{"models":[]}"""),
      CtxRoute(verb: "POST", path: "/api/show", match: "llama3.2:latest",
        code: 200,
        body: """{"model_info":{"general.architecture":"llama","llama.context_length":131072}}"""),
      CtxRoute(verb: "POST", path: "/api/show", match: "qwen2.5:7b",
        code: 200,
        body: """{"model_info":{"general.architecture":"qwen2","qwen2.context_length":32768,"llama.context_length":4096}}""")])
    defer: srv.stop()
    let got = fetchLocalContextWindows(srv.baseUrl(), "local",
      @["llama3.2:latest", "qwen2.5:7b"])
    check got.len == 2
    check got["llama3.2:latest"] == 131072
    check got["qwen2.5:7b"] == 32768
    let seen = srv.seenRequests()
    check "GET /api/tags" in seen
    check "GET /api/ps" in seen
    check seen.count("POST /api/show") == 2

  test "Ollama /api/ps loaded context wins and num_ctx is read from /api/show":
    let srv = newCtxServer(@[
      CtxRoute(verb: "GET", path: "/api/tags", code: 200,
        body: """{"models":[{"name":"loaded"},{"name":"modelfile"}]}"""),
      CtxRoute(verb: "GET", path: "/api/ps", code: 200,
        body: """{"models":[{"name":"loaded","context_length":16384}]}"""),
      CtxRoute(verb: "POST", path: "/api/show", match: "modelfile",
        code: 200,
        body: """{"parameters":"num_ctx 4096\n","model_info":{"general.architecture":"llama","llama.context_length":131072}}""")])
    defer: srv.stop()
    let got = fetchLocalContextWindows(srv.baseUrl(), "local",
      @["loaded", "modelfile"])
    check got.len == 2
    check got["loaded"] == 16384
    check got["modelfile"] == 4096

  test "malformed metadata is ignored without raising":
    let srv = newCtxServer(@[
      CtxRoute(verb: "GET", path: "/v1/models", code: 200,
        body: "not json"),
      CtxRoute(verb: "GET", path: "/api/v0/models", code: 200,
        body: """{"data":"oops"}""")])
    defer: srv.stop()
    let got = fetchLocalContextWindows(srv.baseUrl(), "local",
      @["llama3"])
    check got.len == 0

  test "an unreachable server returns an empty table":
    let got = fetchLocalContextWindows("http://127.0.0.1:9/v1", "local",
      @["llama3"])
    check got.len == 0

  test "non-local urls are never probed":
    let got = fetchLocalContextWindows("https://api.acme.test/v1", "sk-x",
      @["llama3"])
    check got.len == 0

  test "the context hook wins and performs no network calls":
    localContextWindowHook = proc(url, key, model: string): int =
      if model == "a": 4096 else: 0
    let srv = newCtxServer(@[
      CtxRoute(verb: "GET", path: "/v1/models", code: 200,
        body: """{"data":[{"id":"a","max_model_len":999}]}""")])
    defer: srv.stop()
    let got = fetchLocalContextWindows(srv.baseUrl(), "local",
      @["a", "b"])
    check got.len == 1
    check got["a"] == 4096
    check srv.seenRequests().len == 0

  test "a fetchModelsHook stub suppresses live metadata probing":
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["a"], "")
    let srv = newCtxServer(@[
      CtxRoute(verb: "GET", path: "/v1/models", code: 200,
        body: """{"data":[{"id":"a","max_model_len":999}]}""")])
    defer: srv.stop()
    let got = fetchLocalContextWindows(srv.baseUrl(), "local", @["a"])
    check got.len == 0
    check srv.seenRequests().len == 0

suite "config: detected context windows":
  var savedParams: seq[ParamsRec]

  setup:
    savedParams = activeParams
    activeParams = @[]

  teardown:
    activeParams = savedParams

  test "a detected window lands in [params] and drives the profile":
    let rec = ProviderRec(name: "ollama",
      url: "http://localhost:11434/v1", key: LocalKeyDefault,
      models: @["llama3"])
    check recordDetectedContextWindow("ollama", "llama3", 32768)
    check contextWindowParam("ollama", "llama3") == 32768
    let prof = buildProfile("ollama.llama3", @[rec], "")
    check effectiveContextWindow(prof) == 32768
    check effectiveMaxOutputTokens(prof) == 8192

  test "a small detected window clamps the default output budget":
    let rec = ProviderRec(name: "ollama",
      url: "http://localhost:11434/v1", key: LocalKeyDefault,
      models: @["tiny"])
    check recordDetectedContextWindow("ollama", "tiny", 4096)
    let prof = buildProfile("ollama.tiny", @[rec], "")
    check effectiveContextWindow(prof) == 4096
    check effectiveMaxOutputTokens(prof) == 4096

  test "an explicit [params] context-window is never overwritten":
    activeParams = @[ParamsRec(provider: "ollama", model: "",
      params: ModelParams(contextWindow: some(8192)))]
    check not recordDetectedContextWindow("ollama", "llama3", 32768)
    check contextWindowParam("ollama", "llama3") == 8192
    check activeParams.len == 1

  test "an explicit model-scoped window is never overwritten":
    activeParams = @[ParamsRec(provider: "ollama", model: "llama3",
      params: ModelParams(contextWindow: some(4096)))]
    check not recordDetectedContextWindow("ollama", "llama3", 32768)
    check contextWindowParam("ollama", "llama3") == 4096

  test "batch recording returns stored pairs in model order":
    var detected = initTable[string, int]()
    detected["a"] = 4096
    detected["b"] = 2048
    detected["zero"] = 0
    let recorded = recordDetectedContextWindows("ollama",
      @["a", "b", "missing", "zero"], detected)
    check recorded.len == 2
    check recorded[0] == ("a", 4096)
    check recorded[1] == ("b", 2048)
    check contextWindowLine("ollama", @["a", "b"]) ==
      "  context window: a=4096, b=2048"
