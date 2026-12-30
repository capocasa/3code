## wallproxy: 3code's in-process CONNECT+SOCKS5 wall proxy and host matcher.
##
## Extends sandwall's host-rule model with:
## - `%` as the canonical "all hostnames" target (with `*` accepted as a
##   deprecated alias, normalized to `%` so it stops reading like a file glob);
## - `ask` host rules (`akAsk`), enforced as denied at the proxy like `akDeny`
##   while tagged so 3code's interactive ask gate can prompt the user;
## - silent-by-default deny reporting via a thread-safe per-command capture
##   buffer (never spamming stderr into the live TUI);
## - immediate in-memory policy pushes (`updatePolicy`) alongside mtime reload,
##   eliminating filesystem-timestamp granularity races on immediate retries.

import std/[locks, nativesockets, net, os, strutils, syncio, times]
when defined(posix):
  import std/posix
else:
  import std/winlean except Socket

import sandwall except HostList, HostMatcher, toHostList, allows
when defined(windows):
  from sandwall/wall import FirstProxyPort, LastProxyPort
import sandwall/wall/sockshim

const
  AllHostsTarget* = "%"
    ## Canonical target matching every host (SQL/MySQL host-ACL precedent).
    ## Bare `*` is still accepted on parse as a deprecated alias.
  MaxCapturedHostEvents = 256
  HandshakeTimeoutMs = 30_000
  UpstreamTimeoutMs = 15_000

type
  HostMatcher* = object
    access*: AccessKind
    isWildcard*: bool  ## host began with `*.`; `host` holds the suffix
    isAll*: bool       ## host is `%` or deprecated `*`
    host*: string      ## lowercase literal hostname/IP, or wildcard suffix
    port*: uint16      ## 0 = all ports

  HostList* = object
    matchers*: seq[HostMatcher]
    hasAllow*: bool

  HostConnectEvent* = object
    host*: string
    port*: uint16
    access*: AccessKind
    proto*: string

  ClientArg = ref object
    sh: ptr ProxyShared
    fd: SocketHandle

  ProxyShared = object
    lock: Lock
    list: HostList
    listMtime: float
    policyPath: string
    projectDir: string
    verbose: bool
    logDenies: bool
    capturing: bool
    deniedEvents: seq[HostConnectEvent]
    allowedCount: int
    listeners: seq[SocketHandle]
    running: bool

  ProxyCtx = ref object
    sh: ProxyShared
    acceptThread: Thread[ptr ProxyShared]

  WallProxy* = object
    sock: Socket
    acceptCtx: ProxyCtx
    port*: uint16
    policyPath*: string
    projectDir*: string
    verbose*: bool

# ------------------------------------------------------------- host rules

func isAllHosts*(h: string): bool =
  ## True for the canonical all-hostnames target `%` or its deprecated `*` alias.
  h == AllHostsTarget or h == "*"

func normalizeHostName*(host: string): string =
  ## Comparison form of a requested host: lowercased, one trailing FQDN root
  ## dot stripped, IPv6 brackets removed.
  result = host.toLowerAscii
  if result.endsWith("."):
    result.setLen(result.len - 1)
  if result.startsWith("[") and result.endsWith("]") and result.len > 2:
    result = result[1 .. ^2]

proc parseHostTarget*(rest: string): tuple[host: string, port: uint16] =
  ## Parse a host target (`host`, `host:port`, `[::1]:8080`, `*.example.org`,
  ## `%`, `%:443`, or deprecated `*` / `*:443`). Canonicalizes `*` to `%`.
  let t = rest.strip()
  if t.len == 0:
    raise newException(ValueError, "empty host target")
  var mapped = t
  if mapped == AllHostsTarget:
    mapped = "*"
  elif mapped.startsWith(AllHostsTarget & ":"):
    mapped = "*" & mapped[AllHostsTarget.len .. ^1]
  let (h, p) = sandwall.parseHost(mapped)
  if isAllHosts(h):
    (AllHostsTarget, p)
  else:
    (h, p)

proc preprocessHostPolicyText*(text: string): string =
  ## Rewrite `%` / `%:port` host targets to `*` / `*:port` so sandwall's
  ## parser accepts them, while leaving path rules (`*:\`, `/`, `./`, `~/`)
  ## untouched.
  var lines = text.splitLines()
  if lines.len > 0 and lines[^1].len == 0:
    lines.setLen(lines.len - 1)
  for raw in lines:
    let line = raw.strip(leading = true, trailing = false)
    if line.len == 0 or line[0] == '#':
      result.add raw & "\n"
    else:
      let first = line.split(Whitespace, 1)[0]
      if first in ["allow", "deny", "readonly", "ask"]:
        let rest = line[first.len .. ^1].strip()
        if rest == AllHostsTarget:
          result.add first & " *\n"
        elif rest.startsWith(AllHostsTarget & ":"):
          result.add first & " *" & rest[AllHostsTarget.len .. ^1] & "\n"
        else:
          result.add raw & "\n"
      else:
        result.add raw & "\n"

proc parsePolicyWithHosts*(text, projectDir: string): seq[Rule] =
  ## Parse policy text with `%` (all hostnames) and deprecated `*` both
  ## normalized to `%`.
  result = sandwall.parsePolicy(preprocessHostPolicyText(text), projectDir)
  for i in 0 ..< result.len:
    if result[i].kind == rkHost and isAllHosts(result[i].host):
      result[i].host = AllHostsTarget

proc toHostList*(rules: openArray[Rule]): HostList =
  ## Compile host rules in policy order, keeping `akWritable`, `akDeny`, and
  ## `akAsk` (`akReadOnly` is path-only and skipped).
  for r in rules:
    if r.kind == rkHost and r.access in {akWritable, akDeny, akAsk}:
      var m = HostMatcher(access: r.access, host: r.host.toLowerAscii,
                          port: r.port)
      if isAllHosts(m.host):
        m.isAll = true
        m.host = AllHostsTarget
      elif m.host.startsWith("*."):
        m.isWildcard = true
        m.host = m.host[2 .. ^1]
      if m.access == akWritable:
        result.hasAllow = true
      result.matchers.add m

func matcherCovers(m: HostMatcher; h: string; port: uint16): bool =
  if m.port != 0 and m.port != port:
    return false
  if m.isAll:
    true
  elif m.isWildcard:
    h == m.host or h.endsWith("." & m.host)
  else:
    h == m.host

func checkHost*(l: HostList; host: string; port: uint16): AccessKind =
  ## Last-wins decision for `host:port`. When no rule matches, an allowlist-
  ## shaped policy (any `allow` host rule) defaults to `akDeny`, while a
  ## deny/ask-only policy defaults to `akWritable`.
  result = if l.hasAllow: akDeny else: akWritable
  let h = normalizeHostName(host)
  for m in l.matchers:
    if matcherCovers(m, h, port):
      result = m.access

func allows*(l: HostList; host: string; port: uint16): bool =
  checkHost(l, host, port) == akWritable

func allowsAllHosts*(l: HostList): bool =
  ## True when the host list permits every host and port unconditionally:
  ## either there are no host rules at all, or an unrestricted `allow %`
  ## (port 0) appears with no subsequent `deny` or `ask` host rule.
  if l.matchers.len == 0:
    return true
  for i in countdown(l.matchers.len - 1, 0):
    let m = l.matchers[i]
    if m.access != akWritable:
      return false
    if m.isAll and m.port == 0:
      return true
  false

proc coveringAskHostRule*(rules: openArray[Rule]; host: string;
                          port: uint16): tuple[found: bool, host: string,
                                               port: uint16] =
  ## The last `ask` host rule covering `host:port`, only when the effective
  ## decision for `host:port` is `akAsk`.
  let hl = toHostList(rules)
  if hl.checkHost(host, port) != akAsk:
    return
  let h = normalizeHostName(host)
  for r in rules:
    if r.kind == rkHost and r.access == akAsk:
      var m = HostMatcher(access: akAsk, host: r.host.toLowerAscii, port: r.port)
      if isAllHosts(m.host):
        m.isAll = true
        m.host = AllHostsTarget
      elif m.host.startsWith("*."):
        m.isWildcard = true
        m.host = m.host[2 .. ^1]
      if matcherCovers(m, h, port):
        result = (true, if isAllHosts(r.host): AllHostsTarget else: r.host.toLowerAscii,
                  r.port)

# ------------------------------------------------------------- policy reload

proc loadList(sh: var ProxyShared) =
  let text = if fileExists(sh.policyPath): readFile(sh.policyPath) else: ""
  let l = parsePolicyWithHosts(text, sh.projectDir).toHostList()
  withLock sh.lock:
    sh.list = l
  sh.listMtime =
    if fileExists(sh.policyPath):
      getLastModificationTime(sh.policyPath).toUnixFloat()
    else: 0.0

proc maybeReload(sh: var ProxyShared) =
  let m = if fileExists(sh.policyPath):
            getLastModificationTime(sh.policyPath).toUnixFloat()
          else: 0.0
  if m != sh.listMtime:
    sh.loadList()

proc decideHost(sh: var ProxyShared; host: string; port: uint16;
                proto: string): AccessKind =
  withLock sh.lock:
    result = sh.list.checkHost(host, port)
    if sh.capturing:
      if result == akWritable:
        inc sh.allowedCount
      elif sh.deniedEvents.len < MaxCapturedHostEvents:
        sh.deniedEvents.add HostConnectEvent(host: host, port: port,
                                             access: result, proto: proto)
  if result != akWritable and sh.logDenies:
    let label = if result == akAsk: "ASK" else: "DENY"
    stderr.writeLine("sandwall proxy: " & label & " " & host & ":" & $port)
  elif result == akWritable and sh.verbose:
    stderr.writeLine("sandwall proxy: allow " & host & ":" & $port)

# ---------------------------------------------------------- raw socket helpers

proc recvFd(fd: SocketHandle; buf: pointer; len: int; timeoutMs = -1): int =
  var off = 0
  let deadline = if timeoutMs >= 0: epochTime() + timeoutMs / 1000
                 else: 0.0
  while off < len:
    if timeoutMs >= 0:
      let remain = int((deadline - epochTime()) * 1000)
      if remain <= 0:
        return -1
      when defined(posix):
        var pfd = TPollfd(fd: fd.cint, events: POLLIN)
        let r = poll(addr pfd, 1, remain.cint)
        if r <= 0:
          return -1
        if (pfd.revents and (POLLERR or POLLNVAL)) != 0:
          return -1
        if (pfd.revents and POLLIN) == 0:
          return -1
      else:
        var pfd = TPollfdW(fd: fd, events: POLLIN_W)
        let r = pollW(addr pfd, 1, remain.cint)
        if r <= 0:
          return -1
        if (pfd.revents and (POLLERR_W or POLLNVAL_W)) != 0:
          return -1
        if (pfd.revents and POLLIN_W) == 0:
          return -1
    when defined(posix):
      let n = posix.recv(fd, cast[pointer](cast[int](buf) + off),
                         (len - off).cint, 0'i32).int
    else:
      let n = wsaRecv(fd, cast[pointer](cast[int](buf) + off),
                      (len - off).cint, 0).int
    if n <= 0:
      return -1
    off.inc n
  len

proc sendFd(fd: SocketHandle; data: string): bool =
  if data.len == 0:
    return true
  sendAll(fd, addr data[0], data.len)

proc dialUp(host: string; port: uint16): SocketHandle =
  var hints: AddrInfo
  hints.ai_family = nativesockets.toInt(Domain.AF_UNSPEC)
  hints.ai_socktype = nativesockets.toInt(SockType.SOCK_STREAM)
  hints.ai_protocol = nativesockets.toInt(Protocol.IPPROTO_TCP)
  var aiList: ptr AddrInfo
  let portStr = $port
  if getaddrinfo(host, portStr.cstring, addr hints, aiList) != 0:
    return osInvalidSocket
  defer: freeAddrInfo(aiList)
  let deadline = epochTime() + UpstreamTimeoutMs / 1000
  var it = aiList
  while it != nil:
    when defined(posix):
      let fd = posix.socket(it.ai_family, it.ai_socktype, it.ai_protocol)
    else:
      let fd = wsaSocket(it.ai_family, it.ai_socktype, it.ai_protocol)
    if fd != osInvalidSocket:
      when defined(posix):
        let nb = fcntl(fd, F_GETFL, 0)
        if nb >= 0:
          discard fcntl(fd, F_SETFL, nb or O_NONBLOCK)
          if posix.connect(fd, it.ai_addr, it.ai_addrlen) < 0:
            let err = osLastError().cint
            if err == EINPROGRESS:
              let remain = int((deadline - epochTime()) * 1000)
              if remain > 0:
                var pfd = TPollfd(fd: fd.cint, events: POLLOUT)
                if poll(addr pfd, 1, remain.cint) > 0 and
                   (pfd.revents and POLLOUT) != 0:
                  var soerr: cint
                  var slen = SockLen(sizeof(soerr))
                  if getsockopt(fd, SOL_SOCKET, SO_ERROR, addr soerr,
                                addr slen) == 0 and soerr == 0:
                    discard fcntl(fd, F_SETFL, nb)
                    return fd
            elif err == EINTR:
              discard fcntl(fd, F_SETFL, nb)
              return fd
          else:
            discard fcntl(fd, F_SETFL, nb)
            return fd
        discard posix.close(fd)
      else:
        var nbMode: culong = 1
        if wsaIoctl(fd, FIONBIO_W, addr nbMode) == 0:
          if wsaConnect(fd, it.ai_addr, it.ai_addrlen.cint) < 0:
            let err = osLastError().cint
            if err == WSAEWOULDBLOCK:
              let remain = int((deadline - epochTime()) * 1000)
              if remain > 0:
                var pfd = TPollfdW(fd: fd, events: POLLOUT_W)
                if pollW(addr pfd, 1, remain.cint) > 0 and
                   (pfd.revents and POLLOUT_W) != 0:
                  var soerr: cint
                  var slen = SockLen(sizeof(soerr))
                  if getsockopt(fd, SOL_SOCKET, SO_ERROR, addr soerr,
                                addr slen) == 0 and soerr == 0:
                    nbMode = 0
                    discard wsaIoctl(fd, FIONBIO_W, addr nbMode)
                    return fd
            elif err == WSAEINTR:
              nbMode = 0
              discard wsaIoctl(fd, FIONBIO_W, addr nbMode)
              return fd
          else:
            nbMode = 0
            discard wsaIoctl(fd, FIONBIO_W, addr nbMode)
            return fd
        sockshim.closeSock(fd)
    it = it.ai_next
  osInvalidSocket

# ----------------------------------------------------------- protocols

proc parseHostPort(target: string): tuple[host: string, port: uint16] =
  if target.startsWith("["):
    let c = target.find(']')
    if c < 0 or c + 2 > target.len:
      raise newException(ValueError, "bad target")
    result.host = target[1 .. c - 1]
    result.port = uint16(parseUInt(target[c + 2 .. ^1]))
  else:
    let c = target.rfind(':')
    if c < 0:
      raise newException(ValueError, "bad target")
    result.host = target[0 .. c - 1]
    result.port = uint16(parseUInt(target[c + 1 .. ^1]))

proc readHttpHead(fd: SocketHandle; first: char): string =
  result = $first
  let deadline = epochTime() + HandshakeTimeoutMs / 1000
  var b: array[1, char]
  while true:
    if result.len > 32 * 1024:
      raise newException(ValueError, "header too large")
    let remain = int((deadline - epochTime()) * 1000)
    if remain <= 0 or recvFd(fd, addr b[0], 1, remain) != 1:
      raise newException(ValueError, "header read timeout")
    result.add b[0]
    if result.endsWith("\c\L\c\L") or result.endsWith("\L\L"):
      return

proc serveConnect(sh: var ProxyShared; fd: SocketHandle; first: char) =
  let head = readHttpHead(fd, first)
  let line = head.splitLines()[0]
  let parts = line.splitWhitespace()
  if parts.len < 2:
    discard sendFd(fd, "HTTP/1.1 400 Bad Request\c\L\c\L")
    return
  var host: string
  var port: uint16
  if parts[0] == "CONNECT":
    try:
      (host, port) = parseHostPort(parts[1])
    except ValueError:
      discard sendFd(fd, "HTTP/1.1 400 Bad Request\c\L\c\L")
      return
    if sh.decideHost(host, port, "connect") != akWritable:
      discard sendFd(fd, "HTTP/1.1 403 Forbidden\c\L\c\L")
      return
    let up = dialUp(host, port)
    if up == osInvalidSocket:
      discard sendFd(fd, "HTTP/1.1 502 Bad Gateway\c\L\c\L")
      return
    if not sendFd(fd, "HTTP/1.1 200 Connection Established\c\L\c\L"):
      closeSock(up)
      return
    splice(fd, up)
    closeSock(up)
  else:
    let uri = parts[1]
    if not uri.toLowerAscii.startsWith("http://"):
      discard sendFd(fd, "HTTP/1.1 400 Bad Request\c\L" &
        "sandwall: absolute http:// URI required\c\L\c\L")
      return
    let authority = uri[7 .. ^1].split('/', 1)[0]
    try:
      (host, port) = parseHostPort(authority)
    except ValueError:
      host = authority
      port = 80
    let path = if uri.len > 7 + authority.len: uri[7 + authority.len .. ^1]
               else: "/"
    if sh.decideHost(host, port, "http") != akWritable:
      discard sendFd(fd, "HTTP/1.1 403 Forbidden\c\L\c\L")
      return
    let up = dialUp(host, port)
    if up == osInvalidSocket:
      discard sendFd(fd, "HTTP/1.1 502 Bad Gateway\c\L\c\L")
      return
    let crlf = head.find("\c\L\c\L") >= 0
    let nl = if crlf: "\c\L" else: "\L"
    let splitAt = if crlf: head.find("\c\L\c\L") else: head.find("\L\L")
    var fwd = parts[0] & " " & path
    if parts.len > 2:
      fwd.add " " & parts[2]
    fwd.add nl & head[line.len + nl.len ..< splitAt] & nl & nl
    if not sendFd(up, fwd):
      closeSock(up)
      return
    splice(fd, up)
    closeSock(up)

proc ip4String(a: array[4, char]): string =
  $uint8(a[0]) & "." & $uint8(a[1]) & "." & $uint8(a[2]) & "." & $uint8(a[3])

proc ip6String(a: array[16, char]): string =
  when defined(posix):
    var in6: In6Addr
    copyMem(addr in6, unsafeAddr a[0], 16)
    result = newString(64)
    let r = inet_ntop(AF_INET6.cint, addr in6, result.cstring, 64)
    if r == nil:
      raise newException(ValueError, "bad IPv6 address")
    result.setLen(r.len)
  else:
    var buf = newWideCString("", 64)
    let r = inetNtopW(23, unsafeAddr a[0], buf, 64)
    if r == nil:
      raise newException(ValueError, "bad IPv6 address")
    result = $buf

proc socksReply(fd: SocketHandle; code: char) =
  discard sendFd(fd, "\x05" & code & "\x00\x01\x00\x00\x00\x00\x00\x00")

proc serveSocks5(sh: var ProxyShared; fd: SocketHandle; first: char) =
  var head: array[2, char]
  head[0] = first
  if recvFd(fd, addr head[1], 1, HandshakeTimeoutMs) != 1:
    raise newException(ValueError, "socks greeting truncated")
  let nmethods = int(head[1])
  var methods = newString(nmethods)
  if nmethods > 0 and
     recvFd(fd, addr methods[0], nmethods, HandshakeTimeoutMs) != nmethods:
    raise newException(ValueError, "socks methods truncated")
  if not sendFd(fd, "\x05\x00"):
    return
  var req: array[4, char]
  if recvFd(fd, addr req[0], 4, HandshakeTimeoutMs) != 4:
    raise newException(ValueError, "socks request truncated")
  if req[0] != '\x05':
    raise newException(ValueError, "bad socks version")
  if req[1] != '\x01':
    socksReply(fd, '\x07')
    return
  var host: string
  case req[3]
  of '\x01':
    var a: array[4, char]
    if recvFd(fd, addr a[0], 4, HandshakeTimeoutMs) != 4:
      raise newException(ValueError, "socks ipv4 truncated")
    host = ip4String(a)
  of '\x03':
    var ln: array[1, char]
    if recvFd(fd, addr ln[0], 1, HandshakeTimeoutMs) != 1:
      raise newException(ValueError, "socks domain truncated")
    let n = int(ln[0])
    var d = newString(n)
    if recvFd(fd, addr d[0], n, HandshakeTimeoutMs) != n:
      raise newException(ValueError, "socks domain truncated")
    host = d
  of '\x04':
    var a: array[16, char]
    if recvFd(fd, addr a[0], 16, HandshakeTimeoutMs) != 16:
      raise newException(ValueError, "socks ipv6 truncated")
    host = ip6String(a)
  else:
    socksReply(fd, '\x08')
    return
  var pb: array[2, char]
  if recvFd(fd, addr pb[0], 2, HandshakeTimeoutMs) != 2:
    raise newException(ValueError, "socks port truncated")
  let port = (uint16(uint8(pb[0])) shl 8) or uint16(uint8(pb[1]))
  if sh.decideHost(host, port, "socks5") != akWritable:
    socksReply(fd, '\x02')
    return
  let up = dialUp(host, port)
  if up == osInvalidSocket:
    socksReply(fd, '\x05')
    return
  if not sendFd(fd, "\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00"):
    closeSock(up)
    return
  splice(fd, up)
  closeSock(up)

proc serveClient(sh: var ProxyShared; fd: SocketHandle) =
  try:
    var b: array[1, char]
    if recvFd(fd, addr b[0], 1, HandshakeTimeoutMs) != 1:
      return
    if b[0] == '\x05':
      serveSocks5(sh, fd, b[0])
    else:
      serveConnect(sh, fd, b[0])
  except CatchableError:
    discard
  finally:
    closeSock(fd)

proc clientThread(ca: ClientArg) {.thread.} =
  ca.sh[].serveClient(ca.fd)

proc serveAsync(sh: ptr ProxyShared; fd: SocketHandle) =
  let t = cast[ptr Thread[ClientArg]](allocShared0(sizeof(Thread[ClientArg])))
  try:
    createThread(cast[var Thread[ClientArg]](t), clientThread,
                 ClientArg(sh: sh, fd: fd))
    when defined(posix):
      discard pthread_detach(cast[Pthread](t.sys))
  except ResourceExhaustedError:
    deallocShared(t)
    sh[].serveClient(fd)

proc acceptThread(sh: ptr ProxyShared) {.thread.} =
  while sh.running:
    var listener = osInvalidSocket
    when defined(posix):
      var pfds = newSeq[TPollfd](sh.listeners.len)
      for i, l in sh.listeners:
        pfds[i] = TPollfd(fd: l.cint, events: POLLIN)
      if poll(addr pfds[0], pfds.len.Tnfds, 200) > 0:
        for pfd in pfds:
          if (pfd.revents and POLLIN) != 0:
            listener = SocketHandle(pfd.fd)
            break
    else:
      var pfds = newSeq[TPollfdW](sh.listeners.len)
      for i, l in sh.listeners:
        pfds[i] = TPollfdW(fd: l, events: POLLIN_W)
      if pollW(addr pfds[0], pfds.len, 200) > 0:
        for pfd in pfds:
          if (pfd.revents and POLLIN_W) != 0:
            listener = pfd.fd
            break
    if listener != osInvalidSocket:
      let fd = when defined(posix): posix.accept(listener, nil, nil)
               else: wsaAccept(listener, nil, nil)
      if fd == osInvalidSocket:
        let isIntr = when defined(posix): osLastError().cint == EINTR
                     else: interruptedW()
        if not isIntr:
          if not sh.running:
            break
          sleep(10)
      else:
        sh[].maybeReload()
        sh.serveAsync(fd)

# ------------------------------------------------------------- public lifecycle

when defined(posix):
  proc listenUnix(path: string): SocketHandle =
    result = posix.socket(AF_UNIX, SOCK_STREAM, 0)
    if result == osInvalidSocket:
      raiseOSError(osLastError())
    var sa: Sockaddr_un
    sa.sun_family = TSa_Family(AF_UNIX)
    if path.len >= sa.sun_path.len:
      raise newException(ValueError, "wall proxy: unix socket path too long: " & path)
    copyMem(addr sa.sun_path[0], cstring(path), path.len + 1)
    try:
      removeFile(path)
    except OSError:
      discard
    if bindSocket(result, cast[ptr SockAddr](addr sa), SockLen(sizeof(sa))) != 0:
      raiseOSError(osLastError())
    if nativesockets.listen(result) != 0:
      raiseOSError(osLastError())
    discard chmod(path, 0o777)

proc startProxyListeners(policyPath, projectDir: string; port: uint16;
                         unixSockPath: string; verbose, logDenies: bool): WallProxy =
  let sock = newSocket(buffered = false)
  sock.setSockOpt(OptReuseAddr, true)
  sock.bindAddr(Port(port), "127.0.0.1")
  sock.listen()
  let p = ProxyCtx(sh: ProxyShared(policyPath: policyPath,
                                   projectDir: projectDir,
                                   verbose: verbose,
                                   logDenies: logDenies,
                                   running: true))
  p.sh.listeners.add(sock.getFd())
  when defined(posix):
    if unixSockPath.len > 0:
      p.sh.listeners.add(listenUnix(unixSockPath))
  initLock(p.sh.lock)
  p.sh.loadList()
  createThread(p.acceptThread, acceptThread, addr p.sh)
  result.sock = sock
  result.acceptCtx = p
  result.port = uint16(sock.getLocalAddr()[1])
  result.policyPath = policyPath
  result.projectDir = projectDir
  result.verbose = verbose

proc startWallProxy*(policyPath, projectDir: string;
                     unixSockPath = ""; port: uint16 = 0;
                     verbose = false; logDenies = false): WallProxy =
  when defined(windows):
    if port != 0:
      return startProxyListeners(policyPath, projectDir, port, "", verbose,
                                 logDenies)
    for p in FirstProxyPort .. LastProxyPort:
      try:
        return startProxyListeners(policyPath, projectDir, p, "", verbose,
                                   logDenies)
      except CatchableError:
        discard
    raise newException(OSError,
      "wall proxy: no free port in the fence range " &
      $FirstProxyPort & "-" & $LastProxyPort)
  else:
    startProxyListeners(policyPath, projectDir, port, unixSockPath, verbose,
                        logDenies)

proc updatePolicy*(p: var WallProxy; rules: openArray[Rule]) =
  ## Push updated host rules directly into the running proxy without waiting
  ## for a policy-file mtime change.
  if p.acceptCtx == nil:
    return
  let hl = toHostList(rules)
  withLock p.acceptCtx.sh.lock:
    p.acceptCtx.sh.list = hl

proc beginCapture*(p: var WallProxy) =
  ## Start recording denied/ask host connections for the next bash command.
  if p.acceptCtx == nil:
    return
  withLock p.acceptCtx.sh.lock:
    p.acceptCtx.sh.deniedEvents.setLen(0)
    p.acceptCtx.sh.allowedCount = 0
    p.acceptCtx.sh.capturing = true

proc endCapture*(p: var WallProxy): tuple[events: seq[HostConnectEvent],
                                          allowedCount: int] =
  ## Stop recording and return the host denials and allowed-connect count
  ## observed since `beginCapture`.
  if p.acceptCtx == nil:
    return
  withLock p.acceptCtx.sh.lock:
    p.acceptCtx.sh.capturing = false
    result.events = p.acceptCtx.sh.deniedEvents
    result.allowedCount = p.acceptCtx.sh.allowedCount
    p.acceptCtx.sh.deniedEvents.setLen(0)
    p.acceptCtx.sh.allowedCount = 0

proc cancelCapture*(p: var WallProxy) =
  if p.acceptCtx == nil:
    return
  withLock p.acceptCtx.sh.lock:
    p.acceptCtx.sh.capturing = false
    p.acceptCtx.sh.deniedEvents.setLen(0)
    p.acceptCtx.sh.allowedCount = 0

proc stopWallProxy*(p: var WallProxy) =
  if p.sock == nil:
    return
  let ctx = p.acceptCtx
  if ctx != nil:
    ctx.sh.running = false
    joinThread(ctx.acceptThread)
    when defined(posix):
      for i in 1 ..< ctx.sh.listeners.len:
        discard posix.close(ctx.sh.listeners[i])
  when defined(posix):
    p.sock.close()
  else:
    closeSock(p.sock.getFd())
  p.sock = nil
  if ctx != nil:
    deinitLock(ctx.sh.lock)
  p.acceptCtx = nil
