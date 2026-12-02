## Web helpers: fetch a URL and return readable text, or run a web search
## and return a compact list of hits. Exposed to the agent as native
## `web_search` and `web_fetch` tool calls (dispatched in actions.nim).
##
## No external binaries, no scripting runtimes, pure Nim httpclient + a
## hand-rolled HTML-to-text pass. Three search backends are wired in, each
## a single stateless HTTP call:
##
## - `exa` (default): keyless MCP endpoint, JSON-RPC `tools/call`, reply is
##   one SSE frame whose payload is a text blob we parse.
## - `parallel`: keyless MCP endpoint, same JSON-RPC shape, reply is a JSON
##   object embedded in the text block.
## - `brave`: keyed REST endpoint, plain JSON reply.
##
## There is no automatic failover: the configured engine is used as-is and a
## missing key surfaces as a runtime error for engines that need one.

import std/[httpclient, json, nativesockets, net, streams, strutils, uri, unicode, tables]
import zippy
import util

const UserAgent = "Mozilla/5.0 (X11; Linux x86_64) 3code/web"
const DefaultFetchCap = 20_000
const MaxRawFetchBytes* = 5 * 1024 * 1024
const MaxDecodedFetchBytes* = 10 * 1024 * 1024
const MaxFetchRedirects = 5
const BrowserDebugPort = 9223'u16
const SearchResultCap = 10
const SnippetCap = 500

type
  SearchHit* = object
    title*, url*, snippet*: string

proc newClient(maxRedirects = 5): HttpClient =
  result = newHttpClient(timeout = 20_000, userAgent = UserAgent,
                         maxRedirects = maxRedirects,
                         sslContext = bundledSslContext())
  result.headers = newHttpHeaders({
    "Accept": "text/html,application/xhtml+xml,text/plain;q=0.9,*/*;q=0.8",
    "Accept-Language": "en-US,en;q=0.9",
    # Nim httpclient does not decode content-encoding, so advertise gzip
    # and gunzip in fetchUrl.
    "Accept-Encoding": "gzip"
  })

# ---------- HTML entity decoding ----------

const NamedEntities = {
  "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
  "nbsp": " ", "copy": "©", "reg": "®", "trade": "™",
  "hellip": "…", "mdash": "—", "ndash": "–",
  "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”",
  "laquo": "«", "raquo": "»", "middot": "·", "bull": "•",
  "deg": "°", "plusmn": "±", "times": "×", "divide": "÷",
  "euro": "€", "pound": "£", "yen": "¥", "cent": "¢"
}.toTable

proc decodeEntities*(s: string): string =
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '&':
      let semi = s.find(';', i + 1)
      if semi > 0 and semi - i <= 10:
        let body = s[i+1 ..< semi]
        if body.len > 1 and body[0] == '#':
          try:
            let code =
              if body[1] in {'x', 'X'}: parseHexInt(body[2 .. ^1])
              else: parseInt(body[1 .. ^1])
            if code > 0 and code <= 0x10FFFF:
              result.add $Rune(code)
              i = semi + 1
              continue
          except ValueError: discard
        elif body in NamedEntities:
          result.add NamedEntities[body]
          i = semi + 1
          continue
      result.add s[i]
      inc i
    else:
      result.add s[i]
      inc i

# ---------- HTML to plain text ----------

const BlockTags = [
  "br", "p", "div", "li", "tr", "hr", "h1", "h2", "h3", "h4", "h5", "h6",
  "ul", "ol", "pre", "blockquote", "article", "section", "header", "footer",
  "nav", "aside", "main", "table", "thead", "tbody", "dt", "dd", "dl", "form"
]

proc stripAscii(s: string): string =
  ## `strutils.strip` but byte-based: safe on invalid UTF-8, where
  ## `unicode.strip` crashes (IndexDefect walking rune heads off index 0).
  var a = 0
  var b = s.len - 1
  while a <= b and s[a] in {' ', '\t', '\r', '\n'}: inc a
  while b >= a and s[b] in {' ', '\t', '\r', '\n'}: dec b
  s[a .. b]

proc stripHtml*(html: string): string =
  var raw = newStringOfCap(html.len)
  var i = 0
  while i < html.len:
    let c = html[i]
    if c == '<':
      if i + 3 < html.len and html[i+1] == '!' and html[i+2] == '-' and html[i+3] == '-':
        let k = html.find("-->", i + 4)
        i = if k < 0: html.len else: k + 3
        continue
      let j = html.find('>', i + 1)
      if j < 0:
        break
      var nameStart = i + 1
      if nameStart < j and html[nameStart] == '/': inc nameStart
      var nameEnd = nameStart
      while nameEnd < j and html[nameEnd] notin {' ', '\t', '\n', '/', '>'}:
        inc nameEnd
      let name = html[nameStart ..< nameEnd].toLowerAscii
      if name == "script" or name == "style":
        let close = "</" & name
        let k = html.find(close, j + 1)
        if k < 0:
          i = html.len
        else:
          let m = html.find('>', k)
          i = if m < 0: html.len else: m + 1
        continue
      if name in BlockTags:
        if raw.len > 0 and raw[^1] != '\n':
          raw.add '\n'
      i = j + 1
    else:
      raw.add c
      inc i
  let decoded = decodeEntities(raw)
  # per-line horizontal whitespace collapse + blank-line collapse.
  # `unicode.strip` (pulled in via `std/strutils`+`std/unicode` re-export)
  # walks runes and crashes with IndexDefect on invalid UTF-8 (lone latin-1
  # bytes from non-UTF-8 pages), so clamp lines to ASCII whitespace by hand
  # instead of calling `strip`.
  var lines: seq[string]
  for ln in decoded.splitLines:
    var buf = newStringOfCap(ln.len)
    var prevSpace = false
    for ch in ln:
      if ch in {' ', '\t'}:
        if buf.len > 0 and not prevSpace:
          buf.add ' '
        prevSpace = true
      else:
        buf.add ch
        prevSpace = false
    lines.add buf.stripAscii
  var out2: seq[string]
  var prevBlank = false
  for ln in lines:
    let blank = ln.len == 0
    if blank and prevBlank: continue
    out2.add ln
    prevBlank = blank
  result = out2.join("\n").stripAscii

# ---------- Fetch ----------

proc isCloudMetadataIp(ip: IpAddress): bool =
  case ip.family
  of IpAddressFamily.IPv4:
    # Link-local / cloud metadata range 169.254.0.0/16 (AWS/GCP/Azure IMDS).
    ip.address_v4[0] == 169'u8 and ip.address_v4[1] == 254'u8
  of IpAddressFamily.IPv6:
    # AWS IMDSv2 IPv6 endpoint fd00:ec2::254 and IPv4-mapped ::ffff:169.254/112.
    let a = ip.address_v6
    if a[0] == 0xfd'u8 and a[1] == 0x00'u8 and a[2] == 0x0e'u8 and a[3] == 0xc2'u8 and
        a[4] == 0 and a[5] == 0 and a[6] == 0 and a[7] == 0 and
        a[8] == 0 and a[9] == 0 and a[10] == 0 and a[11] == 0 and
        a[12] == 0 and a[13] == 0 and a[14] == 0x02'u8 and a[15] == 0x54'u8:
      return true
    if a[0] == 0 and a[1] == 0 and a[2] == 0 and a[3] == 0 and
        a[4] == 0 and a[5] == 0 and a[6] == 0 and a[7] == 0 and
        a[8] == 0 and a[9] == 0 and a[10] == 0xff'u8 and a[11] == 0xff'u8 and
        a[12] == 169'u8 and a[13] == 254'u8:
      return true
    false

proc isLoopbackHost(hostLower: string): bool =
  if hostLower in ["localhost", "127.0.0.1", "::1", "0.0.0.0", "::"]:
    return true
  if hostLower.endsWith(".localhost"):
    return true
  try:
    let ip = parseIpAddress(hostLower)
    case ip.family
    of IpAddressFamily.IPv4:
      return ip.address_v4[0] == 127'u8 or
        (ip.address_v4[0] == 0'u8 and ip.address_v4[1] == 0'u8 and
         ip.address_v4[2] == 0'u8 and ip.address_v4[3] == 0'u8)
    of IpAddressFamily.IPv6:
      let a = ip.address_v6
      var allZero = true
      for i in 0 .. 14:
        if a[i] != 0: allZero = false; break
      return allZero and (a[15] == 0'u8 or a[15] == 1'u8)
  except ValueError:
    false

proc validateWebUrl*(url: string): tuple[uri: Uri, port: uint16] =
  ## Validate a model- or redirect-supplied URL for `web_fetch` and
  ## `browse.renderUrl`:
  ## - Only `http://` and `https://` are allowed (blocks `file://`,
  ##   `javascript:`, `data:`, `chrome://`, etc.).
  ## - Rejects malformed or out-of-range ports (no `RangeDefect`).
  ## - Unconditionally blocks cloud metadata endpoints (`169.254.0.0/16`,
  ##   `fd00:ec2::254`, `metadata.google.internal`, `metadata.goog`) and
  ##   3code's own headless Chrome DevTools port (`127.0.0.1:9223`).
  let u = parseUri(url)
  let scheme = u.scheme.toLowerAscii
  if scheme notin ["http", "https"]:
    raise newException(IOError, "blocked URL scheme: '" & u.scheme &
      "' (only http and https are allowed)")
  var host = u.hostname.strip
  if host.startsWith("[") and host.endsWith("]") and host.len > 2:
    host = host[1 .. ^2]
  if host.len == 0:
    raise newException(IOError, "URL has no host: " & url)
  let hostLower = host.toLowerAscii
  var port: uint16 = if scheme == "https": 443'u16 else: 80'u16
  if u.port.len > 0:
    var p = -1
    try: p = parseInt(u.port)
    except ValueError:
      raise newException(IOError, "invalid URL port: " & u.port)
    if p < 1 or p > 65535:
      raise newException(IOError, "invalid URL port: " & u.port)
    port = uint16(p)
  if hostLower in ["metadata.google.internal", "metadata.goog",
                   "metadata.aws.internal", "instance-data"]:
    raise newException(IOError, "blocked metadata host: " & host)
  try:
    let ip = parseIpAddress(hostLower)
    if isCloudMetadataIp(ip):
      raise newException(IOError, "blocked cloud metadata IP: " & host)
  except ValueError:
    # Check DNS resolution if available so hostnames pointing at metadata
    # IPs are caught before connecting. Ignore resolution failures here
    # so normal network errors surface from the HTTP client.
    try:
      let info = getHostByName(hostLower)
      for addrStr in info.addrList:
        try:
          if isCloudMetadataIp(parseIpAddress(addrStr)):
            raise newException(IOError, "blocked cloud metadata IP for host: " & host)
        except ValueError: discard
    except CatchableError as e:
      if "blocked cloud metadata" in e.msg: raise
  if port == BrowserDebugPort and isLoopbackHost(hostLower):
    raise newException(IOError, "blocked internal browser debug endpoint: " & host & ":" & $port)
  (u, port)

proc readBoundedBody(s: Stream; maxBytes: int): string =
  if s == nil: return ""
  result = newStringOfCap(min(maxBytes, 65536))
  var buf = newString(16384)
  while true:
    let n = s.readData(addr buf[0], buf.len)
    if n <= 0: break
    if result.len + n > maxBytes:
      raise newException(IOError,
        "response body exceeds " & $(maxBytes div (1024 * 1024)) & " MiB limit")
    let oldLen = result.len
    result.setLen(oldLen + n)
    copyMem(addr result[oldLen], addr buf[0], n)

proc decodeBody*(cenc, body: string; maxBytes = MaxDecodedFetchBytes): string =
  ## Undo HTTP content-encoding with decompression-bomb bounds. Nim
  ## httpclient does not decode it, and some servers (Amazon) gzip even
  ## when not asked; we asked anyway.
  if "gzip" in cenc or "deflate" in cenc:
    if body.len > MaxRawFetchBytes:
      raise newException(IOError, "compressed response exceeds size limit")
    # Gzip streams carry a 4-byte little-endian ISIZE trailer: reject
    # obvious bombs before allocating decompression buffers.
    if body.len >= 18 and body[0] == '\x1f' and body[1] == '\x8b':
      let isize = uint32(body[^4].ord) or
                  (uint32(body[^3].ord) shl 8) or
                  (uint32(body[^2].ord) shl 16) or
                  (uint32(body[^1].ord) shl 24)
      if isize > uint32(maxBytes):
        raise newException(IOError,
          "decompressed response exceeds " & $(maxBytes div (1024 * 1024)) & " MiB limit")
    result = zippy.uncompress(body)
    if result.len > maxBytes:
      raise newException(IOError,
        "decompressed response exceeds " & $(maxBytes div (1024 * 1024)) & " MiB limit")
  elif "br" in cenc:
    raise newException(IOError, "unsupported content-encoding: " & cenc)
  else:
    if body.len > maxBytes:
      raise newException(IOError,
        "response body exceeds " & $(maxBytes div (1024 * 1024)) & " MiB limit")
    result = body

proc fetchUrl*(url: string;
               hostGate: proc(host: string; port: uint16) {.closure.} = nil): string =
  let client = newClient(maxRedirects = 0)
  defer: client.close()
  var curUrl = url
  var resp: Response
  for hop in 0 .. MaxFetchRedirects:
    let (u, port) = validateWebUrl(curUrl)
    if hostGate != nil:
      hostGate(u.hostname, port)
    resp = guardedHttp(client.request(curUrl, HttpGet), IOError,
                       "fetching " & curUrl)
    let code = resp.code.int
    if code in [301, 302, 303, 307, 308]:
      let loc = resp.headers.getOrDefault("location").toString.strip
      if loc.len == 0:
        raise newException(IOError, "HTTP " & $resp.code & " redirect missing Location")
      if hop == MaxFetchRedirects:
        raise newException(IOError, "too many redirects fetching " & url)
      curUrl = $combine(u, parseUri(loc))
      continue
    break
  if resp.code.int div 100 != 2:
    raise newException(IOError, "HTTP " & $resp.code & " fetching " & curUrl)
  let rawBody =
    if resp.bodyStream != nil: readBoundedBody(resp.bodyStream, MaxRawFetchBytes)
    else:
      let b = resp.body
      if b.len > MaxRawFetchBytes:
        raise newException(IOError,
          "response body exceeds " & $(MaxRawFetchBytes div (1024 * 1024)) & " MiB limit")
      b
  let body = decodeBody(
    resp.headers.getOrDefault("content-encoding").toString.toLowerAscii,
    rawBody)
  let ctype = resp.headers.getOrDefault("content-type").toString.toLowerAscii
  if "html" in ctype or "xml" in ctype:
    stripHtml(body)
  elif ctype.startsWith("text/") or ctype.startsWith("application/json") or
       ctype.startsWith("application/javascript") or ctype == "":
    body
  else:
    raise newException(IOError, "unsupported content-type: " & ctype)

proc capText*(s: string, cap = DefaultFetchCap): string =
  if s.len <= cap: return s
  let half = cap div 2
  s[0 ..< half] & "\n... [truncated " & $(s.len - cap) & " chars] ...\n" & s[^half .. ^1]

# ---------- Exa search ----------

proc extractSseData*(body: string): string =
  ## Return the substring after the first `data: ` line of an SSE stream.
  ## If there is no `data:` line, return the body unchanged (defensive
  ## against a future plain-JSON response).
  for ln in body.splitLines:
    if ln.startsWith("data: "):
      return ln[6 .. ^1]
    if ln.startsWith("data:"):
      return ln[5 .. ^1]
  body

proc parseExaText*(text: string): seq[SearchHit] =
  ## Exa returns `result.content[0].text` as a block of records separated by
  ## `\n---\n`. Each record begins with `Title: <t>` and `URL: <u>` lines,
  ## optionally has `Published:` / `Author:` lines, and then a `Highlights:`
  ## header followed by the body. We only rely on the `Title:` / `URL:` /
  ## `Highlights:` prefixes and the `---` separators.
  let records = text.split("\n---\n")
  for rec in records:
    if result.len >= SearchResultCap: break
    var hit: SearchHit
    var seenHigh = false
    var bodyLines: seq[string]
    for ln in rec.splitLines:
      if ln.startsWith("Title: "):
        hit.title = ln[7 .. ^1].stripAscii
      elif ln.startsWith("URL: "):
        hit.url = ln[5 .. ^1].stripAscii
      elif ln.stripAscii == "Highlights:":
        seenHigh = true
      elif seenHigh:
        if ln.stripAscii.len > 0: bodyLines.add ln.stripAscii
    if hit.title.len == 0 and hit.url.len == 0: continue
    if bodyLines.len > 0:
      hit.snippet = bodyLines.join(" ")
    result.add hit

proc webSearchExa(query: string; key: string): seq[SearchHit] =
  ## POST a single JSON-RPC `tools/call` for `web_search_exa` to Exa's hosted
  ## MCP endpoint. Keyless by default; pass `key` to use a paid tier (it goes
  ## on the URL as `exaApiKey`). Raises `IOError` on non-2xx so callers
  ## wrapping us in `except CatchableError` keep working.
  let base =
    if key.len > 0:
      "https://mcp.exa.ai/mcp?exaApiKey=" & encodeUrl(key)
    else:
      "https://mcp.exa.ai/mcp"
  let body = $(%*{
    "jsonrpc": "2.0",
    "id": 1,
    "method": "tools/call",
    "params": {
      "name": "web_search_exa",
      "arguments": {
        "query": query,
        "numResults": SearchResultCap,
        "type": "auto"
      }
    }
  })
  let client = newHttpClient(timeout = 30_000, userAgent = UserAgent,
                             sslContext = bundledSslContext())
  defer: client.close()
  client.headers = newHttpHeaders({
    "Content-Type": "application/json",
    "Accept": "application/json, text/event-stream"
  })
  let resp = guardedHttp(client.post(base, body), IOError, "searching")
  if resp.code.int div 100 != 2:
    raise newException(IOError, "HTTP " & $resp.code & " searching")
  let data = extractSseData(resp.body)
  let j = try: parseJson(data) except CatchableError: nil
  if j == nil: return
  let txt = j{"result"}{"content"}{0}{"text"}.getStr("")
  if txt.len == 0: return
  parseExaText(txt)

proc parseParallelResults*(text: string): seq[SearchHit] =
  ## Parallel's MCP returns `result.content[0].text` as a JSON string shaped
  ## `{"results":[{"url","title","excerpts":["..."]}]}`. Each result's
  ## `excerpts` array is joined into the snippet. Robust to a missing
  ## `excerpts` array or `title`.
  let j = try: parseJson(text) except CatchableError: nil
  if j == nil: return
  let arr = j{"results"}
  if arr == nil or arr.kind != JArray: return
  for r in arr:
    if result.len >= SearchResultCap: break
    var hit: SearchHit
    hit.title = r{"title"}.getStr("")
    hit.url = r{"url"}.getStr("")
    var snips: seq[string]
    let exc = r{"excerpts"}
    if exc != nil and exc.kind == JArray:
      for ex in exc:
        let s = ex.getStr("").stripAscii
        if s.len > 0: snips.add s
    hit.snippet = snips.join(" ")
    if hit.title.len == 0 and hit.url.len == 0: continue
    result.add hit

proc webSearchParallel(query: string; key: string): seq[SearchHit] =
  ## POST a single stateless JSON-RPC `tools/call` for `web_search` to
  ## Parallel's hosted MCP endpoint. Keyless by default; pass `key` to unlock
  ## higher rate limits (it goes on the `Authorization` header as a Bearer
  ## token). Raises `IOError` on non-2xx.
  let body = $(%*{
    "jsonrpc": "2.0",
    "id": 1,
    "method": "tools/call",
    "params": {
      "name": "web_search",
      "arguments": {
        "objective": query,
        "search_queries": [query],
        "count": SearchResultCap
      }
    }
  })
  let client = newHttpClient(timeout = 30_000, userAgent = UserAgent,
                             sslContext = bundledSslContext())
  defer: client.close()
  var hdrs = @[("Content-Type", "application/json"),
               ("Accept", "application/json, text/event-stream")]
  if key.len > 0:
    hdrs.add ("Authorization", "Bearer " & key)
  client.headers = newHttpHeaders(hdrs)
  let resp = guardedHttp(client.post("https://search.parallel.ai/mcp", body),
                          IOError, "searching")
  if resp.code.int div 100 != 2:
    raise newException(IOError, "HTTP " & $resp.code & " searching")
  let data = extractSseData(resp.body)
  let j = try: parseJson(data) except CatchableError: nil
  if j == nil: return
  let txt = j{"result"}{"content"}{0}{"text"}.getStr("")
  if txt.len == 0: return
  parseParallelResults(txt)

proc parseBraveResults*(body: string): seq[SearchHit] =
  ## Brave's web search API returns `{"web":{"results":[{"title","url",
  ## "description"}]}}`. `description` is optional. Robust to a missing
  ## `web` object or empty results array.
  let j = try: parseJson(body) except CatchableError: nil
  if j == nil: return
  let arr = j{"web"}{"results"}
  if arr == nil or arr.kind != JArray: return
  for r in arr:
    if result.len >= SearchResultCap: break
    var hit: SearchHit
    hit.title = r{"title"}.getStr("")
    hit.url = r{"url"}.getStr("")
    hit.snippet = r{"description"}.getStr("").stripAscii
    if hit.title.len == 0 and hit.url.len == 0: continue
    result.add hit

proc webSearchBrave(query: string; key: string): seq[SearchHit] =
  ## GET the Brave Search REST endpoint. Requires a key (the
  ## `X-Subscription-Token` header); raises `IOError` if none is set. Raises
  ## `IOError` on non-2xx.
  if key.len == 0:
    raise newException(IOError, "brave search requires a key " &
      "(set [search] brave-key)")
  let url = "https://api.search.brave.com/res/v1/web/search?q=" &
            encodeUrl(query) & "&count=" & $SearchResultCap
  let client = newHttpClient(timeout = 30_000, userAgent = UserAgent,
                             sslContext = bundledSslContext())
  defer: client.close()
  client.headers = newHttpHeaders({
    "Accept": "application/json",
    "X-Subscription-Token": key
  })
  let resp = guardedHttp(client.get(url), IOError, "searching")
  if resp.code.int div 100 != 2:
    raise newException(IOError, "HTTP " & $resp.code & " searching")
  parseBraveResults(resp.body)

proc webSearch*(query: string; key = ""; engine = "exa"): seq[SearchHit] =
  ## Dispatch to the configured search backend. `engine` is "exa" (default),
  ## "parallel", or "brave". There is no automatic failover: the chosen
  ## engine is used as-is. Raises `IOError` on transport failure or, for
  ## brave, when no key is configured.
  case engine.strip.toLowerAscii
  of "exa": webSearchExa(query, key)
  of "parallel": webSearchParallel(query, key)
  of "brave": webSearchBrave(query, key)
  else: raise newException(IOError, "unknown search engine: " & engine &
    " (expected exa, parallel, or brave)")

proc formatHits*(hits: seq[SearchHit]): string =
  if hits.len == 0: return "no results"
  var buf = ""
  for i, h in hits:
    buf.add $(i + 1) & ". " & h.title & "\n"
    if h.url.len > 0: buf.add "   " & h.url & "\n"
    if h.snippet.len > 0:
      var snip = h.snippet
      if snip.len > SnippetCap:
        snip = snip[0 ..< SnippetCap].stripAscii & " ... [truncated]"
      buf.add "   " & snip & "\n"
    buf.add "\n"
  buf.stripAscii
