## Browser-backed rendering for `web_fetch` (the `browserfetch` setting).
##
## One headless Chrome per machine, one tab per fetch:
##
## - The browser is a singleton: a dedicated Chrome with its own throwaway
##   profile under the 3code data dir (never the user's real profile),
##   listening on 127.0.0.1:9223. The first 3code that needs it launches
##   the browser in its own process group (`poDaemon`), so it survives that
##   instance and every later 3code reuses it over the debug port.
## - Each fetch creates a tab via `PUT /json/new?url=...` (Chrome creates
##   and navigates in one step), reads `document.body.innerText` over the
##   tab's DevTools websocket until two consecutive reads agree, then
##   closes the tab via `/json/close`. No Page-domain event plumbing.
## - A launch race between two starting instances is benign: the second
##   Chrome exits on the locked profile, and both proceed against the
##   winner once `/json/version` answers.
##
## The tab's DevTools websocket is a plain blocking `std/net` socket with a
## minimal RFC 6455 client (text frames, ping/pong, no TLS: Chrome's debug
## port is loopback-only). Everything here is synchronous and runs on the
## caller's thread; the budget is enforced with socket timeouts.
##
## The whole module is compile-gated (`browserFetchBuild`, types.nim):
## without `-d:browserFetch` nothing here reaches the binary.

import types

when browserFetchBuild:
  import std/[base64, httpclient, json, nativesockets, net, os, osproc, posix, random,
              strutils, times, uri]
  import libsha/sha1
  import util, web

  const
    BrowserPort = 9223
      ## Fixed debug port shared by every 3code on the machine. Off Chrome's
      ## customary 9222 so a dev-driven browser there never collides.
    BootWaitMs = 15_000
      ## How long to wait for a just-launched Chrome to answer /json/version.
    FetchBudgetMs = 20_000
      ## Wall-clock cap for one tab conversation (connect + settle + read).
    SettlePollMs = 350
    SettleTries = 24
      ## JS-heavy pages keep mutating after load: poll innerText until two
      ## consecutive reads agree (~8s worst case, FetchBudgetMs bounds it).
    ShellSuspectChars* = 200
      ## A plain fetch whose surviving text is shorter than this is presumed
      ## a JS shell (SPA markup with no server-rendered content) and is
      ## redone here when `browserfetch` is on. The ladder lives in
      ## actions.nim.

  proc debugBase(): string = "http://127.0.0.1:" & $BrowserPort

  proc browserAlive(): bool =
    let client = newHttpClient(timeout = 1500)
    defer: client.close()
    try:
      client.getContent(debugBase() & "/json/version").len > 0
    except CatchableError:
      false

  proc chromePath(): string =
    ## First Chrome/Chromium binary found, by platform convention. Raises
    ## IOError listing what was tried so a missing browser is actionable.
    var tried: seq[string]
    when defined(windows):
      tried = @[getEnv("PROGRAMFILES(X86)") / r"Google\Chrome\Application\chrome.exe",
                getEnv("PROGRAMFILES") / r"Google\Chrome\Application\chrome.exe",
                getEnv("LOCALAPPDATA") / r"Google\Chrome\Application\chrome.exe"]
      for p in tried:
        if p.len > 0 and fileExists(p): return p
    elif defined(macosx):
      tried = @["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                expandTilde(
                  "~/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
                "/Applications/Chromium.app/Contents/MacOS/Chromium"]
      for p in tried:
        if p.len > 0 and fileExists(p): return p
    else:
      for name in ["google-chrome-stable", "google-chrome",
                   "chromium-browser", "chromium"]:
        let p = findExe(name)
        if p.len > 0: return p
        tried.add name
    raise newException(IOError,
      "no Chrome/Chromium found for browserfetch (tried: " &
      tried.join(", ") & ")")

  proc ensureBrowser() =
    ## Launch the shared browser if it is not up yet; return once the debug
    ## port answers. Safe to call from any 3code instance at any time.
    if browserAlive(): return
    let profile = userDataRoot() / "browser"
    createDir(profile)
    let bin = chromePath()
    let args = @[
      "--headless=new",
      "--remote-debugging-port=" & $BrowserPort,
      "--user-data-dir=" & profile,
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-gpu",
      "--disable-logging",
      "--log-level=3",
      # headless Chrome stamps "HeadlessChrome" into the UA, which is an
      # instant bot flag for the sites this tier exists for.
      "--user-agent=Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 " &
      "(KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36",
    ]
    let p = startProcess(bin, args = args, options = {poDaemon})
    p.close()
    let deadline = getTime() + initDuration(milliseconds = BootWaitMs)
    while getTime() < deadline:
      if browserAlive(): return
      sleep 200
    raise newException(IOError,
      "headless browser did not answer on 127.0.0.1:" & $BrowserPort &
      " within " & $(BootWaitMs div 1000) & "s (launched " & bin & ")")

  # Minimal blocking RFC 6455 websocket client, just enough for CDP.

  type Cdp* = object
    sock: Socket

  proc recvAll(sock: Socket; n: int): string =
    # Byte-at-a-time: the string recv overloads have no start offset, and
    # their third parameter is a timeout, not an index. Frame sizes here are
    # CDP evaluate results, so this is not hot.
    result = newString(n)
    for i in 0 ..< n:
      var one = " "
      let k = sock.recv(one, 1)
      if k <= 0:
        raise newException(IOError, "browser websocket closed mid-frame")
      result[i] = one[0]

  proc maskKey(): array[4, byte] =
    for i in 0 ..< 4: result[i] = byte random.rand(255)

  proc frameOut(payload: string; opcode: byte): string =
    ## One masked client frame (FIN + opcode).
    let mask = maskKey()
    var hdr = @[byte 0x80 or opcode]
    let n = payload.len
    if n <= 125:
      hdr.add(byte 0x80 or byte n)
    elif n <= 0xffff:
      hdr.add(byte 0x80 or 126)
      hdr.add(byte(n shr 8)); hdr.add(byte(n and 0xff))
    else:
      hdr.add(byte 0x80 or 127)
      let v = uint64(n)
      for i in countdown(7, 0): hdr.add(byte((v shr (8 * i)) and 0xff))
    for b in mask: hdr.add(b)
    result = newString(hdr.len + n)
    for i in 0 ..< hdr.len: result[i] = char hdr[i]
    for i in 0 ..< n:
      result[hdr.len + i] = char(byte(payload[i]) xor mask[i mod 4])

  proc openCdp*(wsUrl: string): Cdp =
    ## ws://host:port/path -> connect, upgrade, return the raw socket.
    let rest = wsUrl[5 ..^ 1]  # always ws://, Chrome's debug port does no TLS
    let slash = rest.find('/')
    if slash < 0:
      raise newException(IOError, "bad browser websocket url: " & wsUrl)
    let colon = rest.rfind(':')
    let host = rest[0 ..< colon]
    let portPart = rest[colon + 1 ..< slash]
    let path = rest[slash ..^ 1]
    let sock = newSocket()
    sock.connect(host, Port(parseInt(portPart)), timeout = 3000)
    when defined(windows):
      const
        SolSocket = 0xffff
        SoRcvTimeo = 0x1006
        SoSndTimeo = 0x1005
      nativesockets.setSockOptInt(sock.getFd(), SolSocket, SoRcvTimeo, FetchBudgetMs)
      nativesockets.setSockOptInt(sock.getFd(), SolSocket, SoSndTimeo, FetchBudgetMs)
    else:
      var tv = Timeval(tv_sec: posix.Time(FetchBudgetMs div 1000), tv_usec: 0)
      discard sock.getFd().setsockopt(SOL_SOCKET, SO_RCVTIMEO, addr tv, sizeof(tv).SockLen)
      discard sock.getFd().setsockopt(SOL_SOCKET, SO_SNDTIMEO, addr tv, sizeof(tv).SockLen)
    var nonce = newString(16)
    for i in 0 ..< 16: nonce[i] = char random.rand(255)
    let key = base64.encode(nonce)
    sock.send("GET " & path & " HTTP/1.1\r\n" &
      "Host: " & host & ":" & portPart & "\r\n" &
      "Upgrade: websocket\r\nConnection: Upgrade\r\n" &
      "Sec-WebSocket-Key: " & key & "\r\nSec-WebSocket-Version: 13\r\n\r\n")
    # Read the 101 response headers (headers end at \r\n\r\n).
    var head = ""
    while not head.endsWith("\r\n\r\n"):
      var one = " "
      let k = sock.recv(one, 1)
      if k <= 0:
        raise newException(IOError, "browser websocket handshake failed")
      head.add one
    if not head.startsWith("HTTP/1.1 101"):
      raise newException(IOError, "browser websocket upgrade refused: " &
        head.splitLines()[0])
    # RFC 6455 accept check: base64(sha1(key + GUID)).
    let accept = base64.encode(
      block:
        let h = sha1hexdigest(key & "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
        var raw = newString(20)
        for i in 0 ..< 20:
          raw[i] = chr(parseHexInt(h[2*i ..< 2*i+2]))
        raw)
    if not head.toLowerAscii.contains("sec-websocket-accept: " &
        accept.toLowerAscii):
      raise newException(IOError, "browser websocket accept mismatch")
    result = Cdp(sock: sock)

  proc closeCdp*(c: var Cdp) =
    ## Send a close frame and drop the socket; best effort.
    try:
      c.sock.send(frameOut("", 0x8))
    except CatchableError:
      discard
    try: c.sock.close()
    except CatchableError: discard

  proc sendText*(c: Cdp; payload: string) =
    c.sock.send(frameOut(payload, 0x1))

  proc recvFrame*(c: Cdp): tuple[opcode: byte, data: string] =
    let h = c.sock.recvAll(2)
    let opcode = (byte h[0]) and 0x0f
    let masked = ((byte h[1]) and 0x80) != 0
    var n = int((byte h[1]) and 0x7f)
    if n == 126:
      let e = c.sock.recvAll(2)
      n = (int byte e[0]) shl 8 or int byte e[1]
    elif n == 127:
      let e = c.sock.recvAll(8)
      n = 0
      for b in e: n = (n shl 8) or int byte b
    var mask: array[4, byte]
    if masked:
      for i in 0 ..< 4: mask[i] = byte c.sock.recvAll(1)[0]
    var data = c.sock.recvAll(n)
    if masked:
      for i in 0 ..< n:
        data[i] = char((byte data[i]) xor mask[i mod 4])
    (opcode, data)

  proc recvText*(c: Cdp): string =
    ## Next complete text message; pings answered with pongs, close raises.
    while true:
      let (op, data) = recvFrame(c)
      case op
      of 0x1: return data      # CDP text is never fragmented in practice
      of 0x9: c.sock.send(frameOut(data, 0xa))  # ping -> pong
      of 0xa: discard           # pong
      of 0x8:
        raise newException(IOError, "browser websocket closed by peer")
      else: discard

  proc rpc*(c: Cdp; id: int; methd: string; params: JsonNode): JsonNode =
    ## One CDP command and its response. Frames that are not our response
    ## (events, pings) are skipped.
    sendText(c, $ %*{"id": id, "method": methd, "params": params})
    while true:
      let data = recvText(c)
      let m = parseJson(data)
      if m.hasKey("id") and m["id"].getInt == id:
        return m

  const ReadyExpr =
    "(function(){if(location.href==='about:blank'||" &
    "document.readyState!=='complete')return '';" &
    "var b=document.body;return b?b.innerText:''})()"
    ## Empty until the navigated page finished loading (about:blank is the
    ## pre-navigation state and never counts), then its rendered text.

  proc renderUrl*(url: string): string =
    ## Fetch `url` in a fresh tab of the shared browser and return the
    ## rendered text. Raises IOError (blocked URL/scheme, no browser,
    ## boot/step timeout, tab-creation failure, page that never renders
    ## text).
    discard validateWebUrl(url)
    ensureBrowser()
    let client = newHttpClient(timeout = 3000)
    defer: client.close()
    let resp = client.request(debugBase() & "/json/new", HttpPut)
    if resp.code.int div 100 != 2:
      raise newException(IOError, "HTTP " & $resp.code & " creating browser tab")
    let info = parseJson(resp.body)
    let tabId = info{"id"}.getStr
    let wsUrl = info{"webSocketDebuggerUrl"}.getStr
    if tabId.len == 0 or wsUrl.len == 0:
      raise newException(IOError, "browser tab response missing id/websocket url")
    let hardDeadline = getTime() + initDuration(milliseconds = FetchBudgetMs)
    var c = openCdp(wsUrl)
    try:
      # /json/new only creates the tab (its ?url= form mangles non-trivial
      # URLs); the navigation itself is the standard Page.navigate call.
      let nav = c.rpc(1, "Page.navigate", %*{"url": url})
      let navErr = nav{"error"}{"data"}.getStr
      if navErr.len > 0:
        raise newException(IOError, "navigation failed: " & navErr)
      let navErrText = nav{"result"}{"errorText"}.getStr
      if navErrText.len > 0:
        raise newException(IOError, "navigation failed: " & navErrText)
      var prev = ""
      for i in 2 .. SettleTries + 1:
        if getTime() >= hardDeadline: break
        let m = c.rpc(i, "Runtime.evaluate",
                      %*{"expression": ReadyExpr,
                         "returnByValue": true})
        let exc = m{"result", "exceptionDetails"}
        if exc != nil and exc.kind != JNull:
          raise newException(IOError, "browser evaluate failed: " & $exc)
        let txt = m{"result", "result", "value"}.getStr("")
        if txt.len > 0:
          if txt == prev: break
          prev = txt
        if getTime() + initDuration(
            milliseconds = SettlePollMs) >= hardDeadline: break
        sleep(SettlePollMs)
      if prev.len == 0:
        raise newException(IOError, "page rendered no text (empty body)")
      result = prev
    finally:
      # The tab must die with the fetch even when the conversation failed;
      # closing the target also tears the websocket down from Chrome's side.
      closeCdp(c)
      try:
        discard client.request(debugBase() & "/json/close/" & tabId, HttpPut)
      except CatchableError:
        discard
