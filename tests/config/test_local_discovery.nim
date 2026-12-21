## Live model discovery against a local server (`api.fetchModels`).
## The local/LAN category falls back to Ollama's native listing when the
## OpenAI-compatible `/models` route is missing or empty; remote providers
## keep the single `/models` call. A loopback HTTP server (real transport,
## `-d:testPlainHttp`) drives the success, fallback, empty and failure
## paths and records which routes were actually hit.

import std/[locks, os, strutils, unittest, json]
import std/net except send
when defined(posix):
  import std/posix except SocketHandle
import threecode/[api, config, types]

proc send(client: Socket; data: string) =
  net.send(client, data, flags = {})

type
  DiscoveryRoute = object
    path: string
    code: int
    body: string

  DiscoveryServer = ref object
    listener: Socket
    port: int
    routes: seq[DiscoveryRoute]
    seen: seq[string]
    lock: Lock
    stop: bool
    thread: Thread[DiscoveryServer]

proc setSocketTimeoutMs(sock: Socket; ms: int) =
  when defined(posix):
    var tv: Timeval
    tv.tv_sec = Time(ms div 1000)
    tv.tv_usec = Suseconds((ms mod 1000) * 1000)
    discard setsockopt(sock.getFd(), SOL_SOCKET, SO_RCVTIMEO,
                       addr tv, sizeof(tv).SockLen)

proc requestPath(client: Socket): string =
  ## First request line of the head: "GET /v1/models HTTP/1.1".
  client.setSocketTimeoutMs(2000)
  var head = ""
  while "\r\n\r\n" notin head and head.len < 8192:
    let chunk = try: client.recv(4096) except CatchableError: ""
    if chunk.len == 0: break
    head.add chunk
  let lineEnd = head.find("\r\n")
  let line = if lineEnd >= 0: head[0 ..< lineEnd] else: head
  let parts = line.split(' ')
  if parts.len >= 2: parts[1] else: ""

proc discoveryLoop(s: DiscoveryServer) {.thread.} =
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
        let path = client.requestPath()
        withLock s.lock:
          s.seen.add path
        var code = 404
        var body = """{"error":"not found"}"""
        for r in s.routes:
          if r.path == path:
            code = r.code
            body = r.body
            break
        let status = if code == 200: "200 OK" else: $code & " Error"
        try:
          client.send("HTTP/1.1 " & status & "\r\n" &
            "Content-Type: application/json\r\n" &
            "Connection: close\r\n" &
            "Content-Length: " & $body.len & "\r\n\r\n" & body)
        except CatchableError:
          discard
    except CatchableError:
      discard

proc newDiscoveryServer(routes: seq[DiscoveryRoute]): DiscoveryServer =
  result = DiscoveryServer(routes: routes)
  initLock(result.lock)
  result.listener = newSocket(buffered = false)
  result.listener.setSockOpt(OptReuseAddr, true)
  result.listener.bindAddr(Port(0), "127.0.0.1")
  result.listener.listen()
  result.listener.setSocketTimeoutMs(200)
  let (_, port) = result.listener.getLocalAddr()
  result.port = port.int
  result.stop = false
  createThread(result.thread, discoveryLoop, result)

proc stop(s: DiscoveryServer) =
  s.stop = true
  try: s.listener.close() except CatchableError: discard
  joinThread(s.thread)

proc seenPaths(s: DiscoveryServer): seq[string] =
  withLock s.lock:
    result = s.seen

proc baseUrl(s: DiscoveryServer): string =
  "http://127.0.0.1:" & $s.port & "/v1"

const
  OpenAiModels = """{"data":[{"id":"gpt-oss:20b"}]}"""
  OllamaTags = """{"models":[{"name":"llama3.2:latest"},{"model":"qwen2.5:7b"}]}"""

suite "config: local model discovery":
  test "the OpenAI /models route wins when the server serves it":
    let srv = newDiscoveryServer(@[
      DiscoveryRoute(path: "/v1/models", code: 200, body: OpenAiModels)])
    defer: srv.stop()
    let (models, err) = fetchModels(srv.baseUrl(), "local")
    check err == ""
    check models == @["gpt-oss:20b"]
    # The native listing is only a fallback: a working /models ends the
    # discovery, so /api/tags is never probed.
    check srv.seenPaths() == @["/v1/models"]

  test "a missing /models falls back to Ollama's /api/tags":
    let srv = newDiscoveryServer(@[
      DiscoveryRoute(path: "/v1/models", code: 404, body: "not found"),
      DiscoveryRoute(path: "/api/tags", code: 200, body: OllamaTags)])
    defer: srv.stop()
    let (models, err) = fetchModels(srv.baseUrl(), "local")
    check err == ""
    check models == @["llama3.2:latest", "qwen2.5:7b"]
    check srv.seenPaths() == @["/v1/models", "/api/tags"]

  test "an empty /models listing still falls back to /api/tags":
    let srv = newDiscoveryServer(@[
      DiscoveryRoute(path: "/v1/models", code: 200, body: """{"data":[]}"""),
      DiscoveryRoute(path: "/api/tags", code: 200, body: OllamaTags)])
    defer: srv.stop()
    let (models, err) = fetchModels(srv.baseUrl(), "local")
    check err == ""
    check models == @["llama3.2:latest", "qwen2.5:7b"]

  test "a base without /v1 hits /models and /api/tags at the root":
    let srv = newDiscoveryServer(@[
      DiscoveryRoute(path: "/api/tags", code: 200, body: OllamaTags)])
    defer: srv.stop()
    let (models, err) = fetchModels("http://127.0.0.1:" & $srv.port, "local")
    check err == ""
    check models == @["llama3.2:latest", "qwen2.5:7b"]
    check srv.seenPaths() == @["/models", "/api/tags"]

  test "both routes failing keeps the /models error":
    let srv = newDiscoveryServer(@[])
    defer: srv.stop()
    let (models, err) = fetchModels(srv.baseUrl(), "local")
    check models.len == 0
    check err.startsWith("HTTP 404")
    check "/v1/models" in srv.seenPaths()
    check "/api/tags" in srv.seenPaths()

  test "the fetchModels hook still wins over live discovery":
    let srv = newDiscoveryServer(@[
      DiscoveryRoute(path: "/v1/models", code: 200, body: OpenAiModels)])
    defer: srv.stop()
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["hooked-model"], "")
    defer: fetchModelsHook = nil
    let (models, err) = fetchModels(srv.baseUrl(), "local")
    check err == ""
    check models == @["hooked-model"]
    check srv.seenPaths().len == 0

  test "model ids from discovery are stored verbatim (no normalizing)":
    # The server decides what it serves: an Ollama-style tag with a colon
    # and a quant suffix is kept exactly as discovered, never rewritten.
    let srv = newDiscoveryServer(@[
      DiscoveryRoute(path: "/v1/models", code: 200,
        body: """{"data":[{"id":"hf.co/bartowski/Qwen2.5-7B-Instruct-GGUF:Q4_K_M"}]}""")])
    defer: srv.stop()
    let (models, err) = fetchModels(srv.baseUrl(), "local")
    check err == ""
    check models == @["hf.co/bartowski/Qwen2.5-7B-Instruct-GGUF:Q4_K_M"]
    let prov = ProviderRec(name: "ollama", url: srv.baseUrl(), key: "local")
    check isLocalProvider(prov)
