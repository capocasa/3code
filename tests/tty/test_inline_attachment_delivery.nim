discard """
  disabled: "win"
  disabled: "osx"
  ## POSIX PTY integration for task 14. Drives the production input thread
  ## with real bracketed paste and captures actual HTTP request bodies.
"""
import std/[atomics, base64, json, locks, net, os, strutils, times, unittest]
when defined(posix):
  import posix except SocketHandle
import tty_expect
import threecode/images

type
  ClientWork = ref object
    server: CaptureServer
    client: Socket

  ClientThread = Thread[ClientWork]

  CaptureServer = ref object
    listener: Socket
    port: Port
    thread: Thread[CaptureServer]
    stop: bool
    responseDelayMs: int
    holdFirstResponse: bool
    firstResponseReceived: Atomic[bool]
    releaseFirstResponse: Atomic[bool]
    lock: Lock
    bodies: seq[string]
    workers: seq[ref ClientThread]

proc send(client: Socket; data: string) =
  net.send(client, data, flags = {})

proc setTimeout(sock: Socket; ms: int) =
  when defined(posix):
    var tv: Timeval
    tv.tv_sec = posix.Time(ms div 1000)
    tv.tv_usec = posix.Suseconds((ms mod 1000) * 1000)
    discard setsockopt(sock.getFd(), SOL_SOCKET, SO_RCVTIMEO, addr tv,
      sizeof(tv).SockLen)

proc readHead(client: Socket): int =
  while true:
    let line = try: client.recvLine() except CatchableError: return 0
    let text = line.strip()
    if text.len == 0: return result
    if text.toLowerAscii.startsWith("content-length:"):
      result = try: parseInt(text.split(":")[1].strip) except ValueError: 0

proc readBody(client: Socket; length: int): string =
  if length <= 0: return ""
  result = newString(length)
  var got = 0
  while got < length:
    let count = try: client.recv(addr result[got], length - got)
               except CatchableError: break
    if count <= 0: break
    got += count
  if got < result.len: result.setLen(got)

proc serveClient(server: CaptureServer; client: Socket) =
  try:
    defer:
      try: client.close() except CatchableError: discard
    while not server.stop:
      let length = client.readHead()
      if length <= 0: break
      let body = client.readBody(length)
      if body.len != length: break
      acquire(server.lock)
      try: server.bodies.add(body)
      finally: release(server.lock)
      if server.responseDelayMs > 0: sleep(server.responseDelayMs)
      if server.holdFirstResponse and
          not server.firstResponseReceived.load(moAcquire):
        server.firstResponseReceived.store(true, moRelease)
        let deadline = epochTime() + 10.0
        while not server.releaseFirstResponse.load(moAcquire) and
            epochTime() < deadline:
          sleep(10)
      let response = "{\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"runtime ok\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2,\"total_tokens\":7}}"
      try:
        client.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " &
          $response.len & "\r\nConnection: keep-alive\r\n\r\n" & response)
      except CatchableError:
        break
  except CatchableError:
    discard

proc serveClientThread(work: ClientWork) {.thread.} =
  work.server.serveClient(work.client)

proc serve(server: CaptureServer) {.thread.} =
  {.cast(gcsafe).}:
    while not server.stop:
      var client: Socket
      try:
        server.listener.accept(client)
      except OSError:
        continue
      let worker = new(ClientThread)
      try:
        createThread(worker[], serveClientThread,
          ClientWork(server: server, client: client))
        server.workers.add(worker)
      except CatchableError:
        try: client.close() except CatchableError: discard

proc startCapture(responseDelayMs = 0; holdFirstResponse = false): CaptureServer =
  result = CaptureServer(responseDelayMs: responseDelayMs,
    holdFirstResponse: holdFirstResponse)
  result.lock.initLock()
  result.listener = newSocket(buffered = false)
  result.listener.setSockOpt(OptReuseAddr, true)
  result.listener.bindAddr(Port(0), "127.0.0.1")
  result.listener.listen()
  result.listener.setTimeout(200)
  let (_, port) = result.listener.getLocalAddr()
  result.port = port
  createThread(result.thread, serve, result)

proc stopCapture(server: CaptureServer) =
  server.stop = true
  server.releaseFirstResponse.store(true, moRelease)
  try: server.listener.close() except CatchableError: discard
  joinThread(server.thread)
  for worker in server.workers:
    joinThread(worker[])
  server.lock.deinitLock()

proc url(server: CaptureServer): string =
  "http://127.0.0.1:" & $server.port.uint16

proc bodies(server: CaptureServer): seq[string] =
  acquire(server.lock)
  try: result = server.bodies
  finally: release(server.lock)

proc releaseFirst(server: CaptureServer) =
  server.releaseFirstResponse.store(true, moRelease)

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  createDir(result / "data")
  createDir(result / "run")

proc writeProvider(root, url: string; vision = "on") =
  createDir(root / "xdg" / "3code")
  writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "mock.glm"
streaming = "off"

[provider]
name = "mock"
url = "$#"
key = "mock"
family = "glm"
models = "glm"

[params]
provider = "mock"
model = "glm"
vision = "$#"
""" % [url, vision])

proc env(root: string): seq[EnvVar] =
  createDir(root / "tmp")
  @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "data"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
    (key: "settings.debug_log", val: root / "debug.log"),
  ]

proc sendBytes(tty: TtySession; bytes: string) =
  when defined(posix):
    if bytes.len > 0:
      discard posix.write(tty.masterFd, unsafeAddr bytes[0], bytes.len)
    tty.drain(40)
  else:
    tty.send(bytes)

proc pastePath(tty: TtySession; path: string) =
  sendBytes(tty, "\x1b[200~\"" & path & "\"\x1b[201~")

proc waitBodies(tty: TtySession; server: CaptureServer; count: int;
    timeoutMs = 20_000): seq[string] =
  let deadline = epochTime() + timeoutMs.float / 1000
  while epochTime() < deadline:
    result = server.bodies()
    if result.len >= count: return
    discard tty.pollOnce(25, recordIdleFrame = false)
  result = server.bodies()
  doAssert result.len >= count, "expected " & $count & " requests, got " & $result.len

proc waitTurn(tty: TtySession) =
  let deadline = epochTime() + 10.0
  while epochTime() < deadline:
    if tty.turnIdle and "runtime ok" in tty.rows().join("\n"):
      return
    discard tty.pollOnce(25, recordIdleFrame = false)
  doAssert false, "turn did not become idle\n" & tty.dumpFramesAround("runtime ok")

proc userContent(body: string): JsonNode =
  let request = parseJson(body)
  let messages = request{"messages"}
  doAssert messages != nil and messages.kind == JArray
  for i in countdown(messages.len - 1, 0):
    if messages[i]{"role"}.getStr("") == "user":
      return messages[i]{"content"}
  doAssert false, "request has no user message: " & body

proc imageBlocks(content: JsonNode): seq[JsonNode] =
  doAssert content.kind == JArray, "user content is not an array: " & $content
  for contentBlock in content:
    if contentBlock{"type"}.getStr("") == "image_url": result.add(contentBlock)

proc decodedImage(contentBlock: JsonNode): tuple[mime, data: string] =
  let uri = contentBlock{"image_url"}{"url"}.getStr("")
  let comma = uri.find(',')
  doAssert uri.startsWith("data:image/") and comma > 0
  result.mime = uri[5 ..< uri.find(';')]
  result.data = decode(uri[comma + 1 ..^ 1])

suite "interactive inline attachment delivery":
  test "image-only, mixed, deleted, and command-caption submissions reach HTTP intact":
    let server = startCapture()
    defer: stopCapture(server)
    let root = newFixture("inline_attachment_delivery")
    var completed = false
    defer:
      if completed:
        removeDir(root)
      else:
        echo "runtime fixture retained at ", root
    writeProvider(root, server.url())
    let fixture = root / "private image.png"
    copyFile(getCurrentDir() / "testdata/images/tiny.png", fixture)
    let other = root / "other.gif"
    copyFile(getCurrentDir() / "testdata/images/tiny.gif", other)
    let mentioned = root / "run" / "mentioned.jpg"
    copyFile(getCurrentDir() / "testdata/images/tiny.jpg", mentioned)
    let binary = getEnv("THREECODE_TASK14_BINARY")
    doAssert binary.len > 0 and fileExists(binary), "set THREECODE_TASK14_BINARY to the isolated runtime binary"
    let tty = newTtySession(binary, args = ["-x", "-i"], cwd = root / "run",
      env = env(root), cols = 120, rows = 40)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()
      if not completed and fileExists(root / "debug.log"):
        let debug = readFile(root / "debug.log")
        if debug.len > 0:
          echo "child debug tail:\n", debug[^min(4000, debug.len) ..^ 1]
    tty.expect "❯"

    # Image-only bracketed paste followed by a separate real Enter.
    pastePath(tty, fixture)
    tty.expect "[Image #1]"
    sendBytes(tty, "\r")
    var requests = waitBodies(tty, server, 1)
    var content = userContent(requests[0])
    check content[0]{"type"}.getStr("") == "text"
    check "[Image #1]" notin content[0]{"text"}.getStr("")
    check fixture notin requests[0]
    check "3code-draft-" notin requests[0]
    var images = imageBlocks(content)
    check images.len == 1
    let first = decodedImage(images[0])
    check first.mime.len > 0
    check first.data.len > 0
    check imageDimensionsFromData(first.data) != (0, 0)

    # Mixed text, two drafts, and an @file image share one content array.
    waitTurn(tty)
    tty.expect "❯"
    for ch in "compare ": tty.send($ch)
    pastePath(tty, fixture)
    for ch in " with ": tty.send($ch)
    pastePath(tty, other)
    for ch in " and @mentioned.jpg": tty.send($ch)
    tty.expect "[Image #1]"
    tty.expect "[Image #2]"
    sendBytes(tty, "\r")
    requests = waitBodies(tty, server, 2)
    content = userContent(requests[1])
    images = imageBlocks(content)
    check images.len == 3
    check "compare  with  and @mentioned.jpg" in content[0]{"text"}.getStr("")
    check "[Image #1]" notin content[0]{"text"}.getStr("")
    check "[Image #2]" notin content[0]{"text"}.getStr("")
    check fixture notin requests[1]
    check other notin requests[1]
    check "3code-draft-" notin requests[1]
    # Existing pipeline order: @file first, then drafts in editor order.
    let expectedMention = encodeForVision(mentioned,
      root / "expected", 1)
    let expectedSecond = encodeForVision(other, root / "expected", 2)
    check expectedMention.err == ""
    check expectedSecond.err == ""
    check decodedImage(images[0]).data == readFile(expectedMention.info.path)
    check decodedImage(images[1]).data == first.data
    check decodedImage(images[2]).data == readFile(expectedSecond.info.path)

    # Delete the only attachment before Enter: no image may be delivered.
    waitTurn(tty)
    tty.expect "❯"
    pastePath(tty, fixture)
    tty.expect "[Image #1]"
    sendBytes(tty, "\x7f")
    for ch in "plain after delete": tty.send($ch)
    tty.expectTypedAtPrompt("plain after delete")
    sendBytes(tty, "\r")
    requests = waitBodies(tty, server, 3)
    content = userContent(requests[2])
    check content.kind == JString
    check "plain after delete" in content.getStr("")
    check fixture notin requests[2]

    # A command-looking caption with an image remains a prompt, not :q.
    waitTurn(tty)
    tty.expect "❯"
    for ch in ":q": tty.send($ch)
    pastePath(tty, fixture)
    sendBytes(tty, "\r")
    requests = waitBodies(tty, server, 4)
    content = userContent(requests[3])
    images = imageBlocks(content)
    check images.len == 1
    check ":q" in content[0]{"text"}.getStr("")
    check not tty.exited
    completed = true

  test "a prompt queued during an active turn delivers its image":
    let server = startCapture(holdFirstResponse = true)
    defer: stopCapture(server)
    let root = newFixture("inline_attachment_queued_delivery")
    var completed = false
    defer:
      if completed: removeDir(root)
      else: echo "queued runtime fixture retained at ", root
    writeProvider(root, server.url())
    let fixture = root / "queued.png"
    copyFile(getCurrentDir() / "testdata/images/tiny.png", fixture)
    let binary = getEnv("THREECODE_TASK14_BINARY")
    doAssert binary.len > 0 and fileExists(binary)
    let tty = newTtySession(binary, args = ["-x", "-i", "-D"], cwd = root / "run",
      env = env(root), cols = 120, rows = 40)
    defer:
      tty.close()
      if not completed and fileExists(root / "debug.log"):
        let debug = readFile(root / "debug.log")
        if debug.len > 0: echo "queued child debug:\n", debug[^min(12000, debug.len) ..^ 1]
    tty.expect "❯"

    for ch in "hold turn": tty.send($ch)
    sendBytes(tty, "\r")
    discard waitBodies(tty, server, 1)  # request received; response is held
    for ch in "queued ": tty.send($ch)
    pastePath(tty, fixture)
    tty.expect "[Image #1]"
    when defined(posix):
      let enter = '\r'
      discard posix.write(tty.masterFd, unsafeAddr enter, 1)
    else:
      tty.send("\r")
    server.releaseFirst()

    let requests = waitBodies(tty, server, 2)
    let content = userContent(requests[1])
    check "queued " in content[0]{"text"}.getStr("")
    check "[Image #1]" notin content[0]{"text"}.getStr("")
    check fixture notin requests[1]
    check "3code-draft-" notin requests[1]
    check imageBlocks(content).len == 1
    waitTurn(tty)
    check not tty.exited
    for ch in ":q": tty.send($ch)
    sendBytes(tty, "\r")
    completed = true

  test "a refused submission keeps the draft and says why":
    let server = startCapture()
    defer: stopCapture(server)
    let root = newFixture("inline_attachment_refused")
    var completed = false
    defer:
      if completed: removeDir(root)
      else: echo "refused runtime fixture retained at ", root
    writeProvider(root, server.url(), vision = "off")
    let fixture = root / "text only model.png"
    copyFile(getCurrentDir() / "testdata/images/tiny.png", fixture)
    let binary = getEnv("THREECODE_TASK14_BINARY")
    doAssert binary.len > 0 and fileExists(binary)
    let tty = newTtySession(binary, args = ["-x", "-i"], cwd = root / "run",
      env = env(root), cols = 120, rows = 40)
    defer:
      tty.close()
      if not completed and fileExists(root / "debug.log"):
        let debug = readFile(root / "debug.log")
        if debug.len > 0: echo "refused child debug:\n", debug[^min(12000, debug.len) ..^ 1]
    tty.expect "❯"

    for ch in "no vision ": tty.send($ch)
    pastePath(tty, fixture)
    tty.expect "[Image #1]"
    sendBytes(tty, "\r")
    # Nothing reaches the provider, and the status line names the reason.
    tty.expect "this model cannot see images"
    sleep(300)
    discard tty.pollOnce(25, recordIdleFrame = false)
    check server.bodies().len == 0
    # The editable draft survived the refusal: text and attachment both stay.
    let screen = tty.rows().join("\n")
    check "no vision [Image #1]" in screen
    tty.expect "[Image #1]"
    # The prompt still responds: typing appends to the restored draft.
    for ch in "!" : tty.send($ch)
    tty.expect "no vision [Image #1]!"
    # The brief status line erases itself.
    let deadline = epochTime() + 8.0
    while epochTime() < deadline and "this model cannot see images" in tty.rows().join("\n"):
      discard tty.pollOnce(25, recordIdleFrame = false)
    check "this model cannot see images" notin tty.rows().join("\n")
    check not tty.exited
    for ch in ":q": tty.send($ch)
    sendBytes(tty, "\r")
    completed = true

  test "a refused queued submission returns its draft to the prompt":
    let server = startCapture(holdFirstResponse = true)
    defer: stopCapture(server)
    let root = newFixture("inline_attachment_queued_refused")
    var completed = false
    defer:
      if completed: removeDir(root)
      else: echo "queued refused fixture retained at ", root
    writeProvider(root, server.url(), vision = "off")
    let fixture = root / "queued-refused.png"
    copyFile(getCurrentDir() / "testdata/images/tiny.png", fixture)
    let binary = getEnv("THREECODE_TASK14_BINARY")
    doAssert binary.len > 0 and fileExists(binary)
    let tty = newTtySession(binary, args = ["-x", "-i", "-D"], cwd = root / "run",
      env = env(root), cols = 120, rows = 40)
    defer:
      tty.close()
      if not completed and fileExists(root / "debug.log"):
        let debug = readFile(root / "debug.log")
        if debug.len > 0: echo "queued refused debug:\n", debug[^min(12000, debug.len) ..^ 1]
    tty.expect "❯"

    for ch in "hold turn": tty.send($ch)
    sendBytes(tty, "\r")
    discard waitBodies(tty, server, 1)
    for ch in "queued ": tty.send($ch)
    pastePath(tty, fixture)
    tty.expect "[Image #1]"
    sendBytes(tty, "\r")
    server.releaseFirst()
    # The refusal happens at the turn-boundary drain, not at queue time.
    tty.expect "this model cannot see images"
    sleep(300)
    discard tty.pollOnce(25, recordIdleFrame = false)
    check server.bodies().len == 1
    # The queued item came back as an editable draft with its attachment.
    tty.expect "queued [Image #1]"
    for ch in "!" : tty.send($ch)
    tty.expect "queued [Image #1]!"
    check not tty.exited
    for ch in ":q": tty.send($ch)
    sendBytes(tty, "\r")
    completed = true

  test "recalling a submitted image prompt yields plain text":
    let server = startCapture()
    defer: stopCapture(server)
    let root = newFixture("inline_attachment_history")
    var completed = false
    defer:
      if completed: removeDir(root)
      else: echo "history fixture retained at ", root
    writeProvider(root, server.url())
    let fixture = root / "recalled.png"
    copyFile(getCurrentDir() / "testdata/images/tiny.png", fixture)
    let binary = getEnv("THREECODE_TASK14_BINARY")
    doAssert binary.len > 0 and fileExists(binary)
    let tty = newTtySession(binary, args = ["-x", "-i"], cwd = root / "run",
      env = env(root), cols = 120, rows = 40)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()
    tty.expect "❯"

    for ch in "look": tty.send($ch)
    pastePath(tty, fixture)
    tty.expect "[Image #1]"
    sendBytes(tty, "\r")
    var requests = waitBodies(tty, server, 1)
    var content = userContent(requests[0])
    check imageBlocks(content).len == 1
    check "look" in content[0]{"text"}.getStr("")
    waitTurn(tty)
    tty.expect "❯"

    # Up recalls the submitted prompt from history. The metadata-owned label
    # was never written there, so the recalled line is the typed words alone.
    sendBytes(tty, "\x1b[A")
    tty.expectTypedAtPrompt "look"
    tty.drain(120)
    var promptRow = ""
    for row in tty.rows():
      if "❯" in row: promptRow = row
    check "look" in promptRow
    check "[Image #" notin promptRow

    # Submitting the recalled line sends text only: no image is re-delivered.
    sendBytes(tty, "\r")
    requests = waitBodies(tty, server, 2)
    content = userContent(requests[1])
    check content.kind == JString
    check content.getStr("") == "look"
    completed = true

  test "an interrupted image turn retries with the same image":
    let server = startCapture(holdFirstResponse = true)
    defer: stopCapture(server)
    let root = newFixture("inline_attachment_retry")
    var completed = false
    defer:
      if completed: removeDir(root)
      else: echo "retry fixture retained at ", root
    writeProvider(root, server.url())
    let fixture = root / "interrupted.png"
    copyFile(getCurrentDir() / "testdata/images/tiny.png", fixture)
    let binary = getEnv("THREECODE_TASK14_BINARY")
    doAssert binary.len > 0 and fileExists(binary)
    let tty = newTtySession(binary, args = ["-x", "-i"], cwd = root / "run",
      env = env(root), cols = 120, rows = 40)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()
    tty.expect "❯"

    for ch in "hold": tty.send($ch)
    pastePath(tty, fixture)
    tty.expect "[Image #1]"
    sendBytes(tty, "\r")
    var requests = waitBodies(tty, server, 1)
    let sent = imageBlocks(userContent(requests[0]))
    check sent.len == 1
    let delivered = decodedImage(sent[0])
    check delivered.data.len > 0

    # Interrupt the generation; the delivered image stays in the conversation.
    tty.ctrlC()
    tty.expect "interrupted by user"
    tty.expectIdleCaret()
    tty.expectAlive()

    # `:retry` runs a turn on the conversation as it stands: the image the
    # user message carried goes out again, byte for byte.
    for ch in ":retry": tty.send($ch)
    sendBytes(tty, "\r")
    requests = waitBodies(tty, server, 2)
    let retried = imageBlocks(userContent(requests[1]))
    check retried.len == 1
    check decodedImage(retried[0]) == delivered

    # The session keeps the delivered image after the draft is long gone.
    waitTurn(tty)
    var imgDirFiles = 0
    var logs = ""
    let sessions = root / "data" / "3code" / "sessions"
    if dirExists(sessions):
      for kind, path in walkDir(sessions):
        if kind == pcFile and path.endsWith(".3log"):
          logs.add readFile(path)
        elif kind == pcDir and path.endsWith(".img"):
          for f in walkFiles(path / "*"): inc imgDirFiles
    check "image path=" in logs
    check "sha1=" in logs
    check "3code-draft-" notin logs
    check imgDirFiles >= 1
    check not tty.exited
    for ch in ":q": tty.send($ch)
    sendBytes(tty, "\r")
    completed = true

  test "an unsent image draft leaves no attachment token in the sidecar":
    let server = startCapture()
    defer: stopCapture(server)
    let root = newFixture("inline_attachment_unsent_draft")
    var completed = false
    defer:
      if completed: removeDir(root)
      else: echo "unsent draft fixture retained at ", root
    writeProvider(root, server.url())
    let fixture = root / "unsent.png"
    copyFile(getCurrentDir() / "testdata/images/tiny.png", fixture)
    let binary = getEnv("THREECODE_TASK14_BINARY")
    doAssert binary.len > 0 and fileExists(binary)
    let tty = newTtySession(binary, args = ["-x", "-i"], cwd = root / "run",
      env = env(root), cols = 120, rows = 40)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()
    tty.expect "❯"

    for ch in "unsent words": tty.send($ch)
    pastePath(tty, fixture)
    tty.expect "[Image #1]"
    # Process exit with the image still in the editor. The draft sidecar is
    # plain text, so it can only carry the words: a recalled draft must not
    # advertise an attachment whose image data the restart cannot restore.
    when defined(posix):
      discard posix.kill(tty.pid, posix.SIGTERM)
    tty.expectExit(143, timeoutMs = 8000)
    var sidecar = ""
    for scope in [root / "data" / "3code" / "drafts" / "pending",
                  root / "data" / "3code" / "drafts"]:
      if not dirExists(scope): continue
      for kind, path in walkDir(scope):
        if kind == pcFile and path.endsWith(".prompt"):
          sidecar = readFile(path)
    check sidecar == "unsent words"
    check "[Image #" notin sidecar
    completed = true

