discard """
  disabled: "win"
  ## The loopback server below is POSIX-socket only; the production
  ## transport is exercised elsewhere on Windows.
"""
## End-to-end local category: a real (non-stub) binary talks to a
## loopback OpenAI-compatible server with NO `--experimental` flag.
## Covers the two flows the second category promises:
##   - loopback setup: the first-run wizard accepts a local url, discovers
##     the server's models live (`/v1/models`, or the Ollama `/api/tags`
##     fallback), needs no api key, and writes a keyless local provider;
##   - ungated turn: a keyless local config runs a turn against the
##     loopback transport, including an ad-hoc `-m` pick that is not the
##     config's current (the path a non-known-good remote profile refuses).
import std/[locks, os, strutils, unittest]
import std/net except send
when defined(posix):
  import std/posix except SocketHandle
import tty_expect
import stub_helpers

proc send(client: Socket; data: string) =
  net.send(client, data, flags = {})

type
  LocalServer = ref object
    listener: Socket
    port: int
    ollamaOnly: bool
    seen: seq[string]
    lock: Lock
    stop: bool
    thread: Thread[LocalServer]

const
  OpenAiModels = """{"data":[{"id":"qwen3-8b"},{"id":"llama3.2:latest"}]}"""
  OllamaTags = """{"models":[{"name":"llama3.2:latest"},{"model":"qwen2.5:7b"}]}"""
  ChatReply = "local reply ok"
  ChatSseChunk = """{"choices":[{"delta":{"content":"local reply ok"},"finish_reason":""}],"usage":{"prompt_tokens":5,"completion_tokens":3,"total_tokens":8,"cached_tokens":0}}"""

proc setSocketTimeoutMs(sock: Socket; ms: int) =
  when defined(posix):
    var tv: Timeval
    tv.tv_sec = Time(ms div 1000)
    tv.tv_usec = Suseconds((ms mod 1000) * 1000)
    discard setsockopt(sock.getFd(), SOL_SOCKET, SO_RCVTIMEO,
                       addr tv, sizeof(tv).SockLen)

proc readRequest(client: Socket): tuple[httpMethod, path: string] =
  client.setSocketTimeoutMs(2000)
  var head = ""
  while "\r\n\r\n" notin head and head.len < 65536:
    let chunk = try: client.recv(4096) except CatchableError: ""
    if chunk.len == 0: break
    head.add chunk
  let headerEnd = head.find("\r\n\r\n")
  let headerBlock = if headerEnd >= 0: head[0 ..< headerEnd] else: head
  let lines = headerBlock.splitLines()
  if lines.len == 0: return
  let parts = lines[0].split(' ')
  if parts.len >= 2:
    result.httpMethod = parts[0]
    result.path = parts[1]
  var contentLength = 0
  for i in 1 ..< lines.len:
    let line = lines[i]
    let colon = line.find(':')
    if colon <= 0 or colon + 1 >= line.len: continue
    if line[0 ..< colon].strip().toLowerAscii == "content-length":
      try: contentLength = parseInt(line[colon + 1 .. ^1].strip())
      except ValueError: discard
  # Drain the request body so closing the socket after the reply does not
  # reset the connection under the client still writing.
  var have = if headerEnd >= 0: head.len - (headerEnd + 4) else: 0
  while have < contentLength:
    let chunk = try: client.recv(min(4096, contentLength - have))
                except CatchableError: ""
    if chunk.len == 0: break
    have += chunk.len

proc sseChunk(payload: string): string =
  "data: " & payload & "\n\n"

proc localLoop(s: LocalServer) {.thread.} =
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
        let req = client.readRequest()
        withLock s.lock:
          s.seen.add req.httpMethod & " " & req.path
        var code = 404
        var body = """{"error":"not found"}"""
        var contentType = "application/json"
        var sse = false
        if req.httpMethod == "GET" and req.path == "/v1/models" and
            not s.ollamaOnly:
          code = 200
          body = OpenAiModels
        elif req.httpMethod == "GET" and req.path == "/api/tags" and
            s.ollamaOnly:
          code = 200
          body = OllamaTags
        elif req.httpMethod == "POST" and req.path == "/v1/chat/completions":
          code = 200
          contentType = "text/event-stream"
          sse = true
        try:
          if sse:
            client.send("HTTP/1.1 200 OK\r\n" &
              "Content-Type: " & contentType & "\r\n" &
              "Transfer-Encoding: chunked\r\n" &
              "Connection: close\r\n\r\n")
            let chunk = sseChunk(ChatSseChunk)
            client.send(chunk.len.toHex(8) & "\r\n" & chunk & "\r\n")
            let doneChunk = sseChunk("[DONE]")
            client.send(doneChunk.len.toHex(8) & "\r\n" & doneChunk & "\r\n")
            client.send("0\r\n\r\n")
          else:
            let status = if code == 200: "200 OK" else: $code & " Error"
            client.send("HTTP/1.1 " & status & "\r\n" &
              "Content-Type: " & contentType & "\r\n" &
              "Connection: close\r\n" &
              "Content-Length: " & $body.len & "\r\n\r\n" & body)
        except CatchableError:
          discard
    except CatchableError:
      discard

proc newLocalServer(ollamaOnly = false): LocalServer =
  result = LocalServer(ollamaOnly: ollamaOnly)
  initLock(result.lock)
  result.listener = newSocket(buffered = false)
  result.listener.setSockOpt(OptReuseAddr, true)
  result.listener.bindAddr(Port(0), "127.0.0.1")
  result.listener.listen()
  result.listener.setSocketTimeoutMs(200)
  let (_, port) = result.listener.getLocalAddr()
  result.port = port.int
  result.stop = false
  createThread(result.thread, localLoop, result)

proc stop(s: LocalServer) =
  s.stop = true
  try: s.listener.close() except CatchableError: discard
  joinThread(s.thread)

proc baseUrl(s: LocalServer): string =
  "http://127.0.0.1:" & $s.port & "/v1"

proc seenPaths(s: LocalServer): seq[string] =
  withLock s.lock:
    result = s.seen

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  createDir(result / "data")
  createDir(result / "run")

proc env(root: string): seq[EnvVar] =
  createDir(root / "tmp")
  @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "XDG_DATA_HOME", val: root / "data"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "HOME", val: root),
  ]

let realBin = buildBinary("-d:ssl -d:testPlainHttp --threads:on", "3code_real")

suite "local turn and loopback setup end to end":
  test "first-run wizard sets up a loopback server and runs an ungated turn":
    let root = newFixture("local_loopback_first_run")
    let srv = newLocalServer()
    defer: srv.stop()
    let tty = newTtySession(realBin,
                            args = ["-i"],
                            cwd = root / "run",
                            env = env(root),
                            cols = 200, rows = 60)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    # No config file: the bootstrap wizard opens on the first-run path.
    tty.expect "let's add one"
    tty.expect "provider or api key:"
    tty.send srv.baseUrl()
    tty.send "\r"
    tty.expect "name ["
    tty.send "lanbox"
    tty.send "\r"

    # Live discovery from the loopback server's /v1/models, ungated.
    tty.expect "2 available"
    tty.expect "qwen3-8b"
    tty.expect "llama3.2:latest"
    tty.expect "models"
    tty.send "qwen3-8b"
    tty.send "\r"
    tty.expect "family [other]"
    tty.expect "local defaults:"
    tty.send "\r"
    tty.expect "saved to"
    tty.drain(300)
    tty.expectNo "--experimental"
    tty.expectNo "api key              :"

    # The freshly set-up local provider runs a real turn with no -x.
    tty.expect "❯"
    for ch in "hello":
      tty.send $ch
      tty.drain(8)
    tty.send "\r"
    tty.expectInHistory ChatReply
    tty.drain(500)
    tty.expectNo "experimental"
    tty.expectAlive()

    let cfg = readFile(root / "xdg" / "3code" / "config")
    check cfg.contains(srv.baseUrl())
    check cfg.contains("key = \"local\"")
    check cfg.contains("qwen3-8b")
    check "GET /v1/models" in srv.seenPaths()
    check "POST /v1/chat/completions" in srv.seenPaths()

    tty.send ":q"
    tty.send "\r"
    tty.drain(300)
    tty.expectExit(0, timeoutMs = 5000)

  test "existing keyless local config runs an ungated ad-hoc -m turn":
    let root = newFixture("local_keyless_turn")
    createDir(root / "xdg" / "3code")
    let srv = newLocalServer()
    defer: srv.stop()
    # No key line: a local/LAN provider is keyless by category. The ad-hoc
    # `-m` pick is not the config current, the path a non-known-good remote
    # profile refuses at the experimental gate.
    writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "lanbox.qwen3-8b"

[provider]
name = "lanbox"
url = "$#"
models = "qwen3-8b other-model"
""" % srv.baseUrl())
    let tty = newTtySession(realBin,
                            args = ["-i", "-m", "lanbox.other-model"],
                            cwd = root / "run",
                            env = env(root),
                            cols = 200, rows = 60)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    for ch in "hello":
      tty.send $ch
      tty.drain(8)
    tty.send "\r"
    tty.expectInHistory ChatReply
    tty.expectIdleCaret(10000)
    tty.expectNo "experimental"
    tty.expectAlive()
    check "POST /v1/chat/completions" in srv.seenPaths()

    tty.send ":q"
    tty.send "\r"
    tty.drain(300)
    tty.expectExit(0, timeoutMs = 5000)

  test "first-run wizard discovers an Ollama-only loopback server":
    let root = newFixture("local_loopback_ollama")
    let srv = newLocalServer(ollamaOnly = true)
    defer: srv.stop()
    let tty = newTtySession(realBin,
                            args = ["-i"],
                            cwd = root / "run",
                            env = env(root),
                            cols = 200, rows = 60)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "let's add one"
    tty.expect "provider or api key:"
    tty.send srv.baseUrl()
    tty.send "\r"
    tty.expect "name ["
    tty.send "lanbox"
    tty.send "\r"

    # /v1/models is missing, so discovery falls back to GET /api/tags.
    tty.expect "2 available"
    tty.expect "llama3.2:latest"
    tty.expect "qwen2.5:7b"
    tty.expect "models"
    tty.send "qwen2.5:7b"
    tty.send "\r"
    tty.expect "family [other]"
    tty.send "\r"
    tty.expect "saved to"
    tty.drain(300)
    tty.expectNo "--experimental"
    tty.expectNo "api key              :"

    let cfg = readFile(root / "xdg" / "3code" / "config")
    check cfg.contains("qwen2.5:7b")
    check cfg.contains("key = \"local\"")
    check "GET /v1/models" in srv.seenPaths()
    check "GET /api/tags" in srv.seenPaths()

    tty.send ":q"
    tty.send "\r"
    tty.drain(300)
    tty.expectExit(0, timeoutMs = 5000)
