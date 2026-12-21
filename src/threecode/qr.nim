## Minimal QR Code (Model 2) encoder: byte mode, error correction level L,
## versions 1-10, fixed mask 0. Used by `3code orchestrator pair` to print a
## compact scannable ASCII QR next to the pair URI with zero dependencies.

import std/[options, sequtils, strutils]

const
  MaxVersion = 10

  # Per-version tables for ECC level L (index 0 = version 1).
  TotalCodewords: array[MaxVersion, int] = [
    26, 44, 70, 100, 134, 172, 196, 242, 292, 346]
  DataCodewords: array[MaxVersion, int] = [
    19, 34, 55, 80, 108, 136, 156, 194, 232, 274]
  # Group block layout: (count, data codewords per block).
  Group1Count: array[MaxVersion, int] = [1, 1, 1, 1, 1, 2, 2, 2, 2, 2]
  Group1Data: array[MaxVersion, int] = [19, 34, 55, 80, 108, 68, 78, 97, 116, 68]
  Group2Count: array[MaxVersion, int] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 2]
  Group2Data: array[MaxVersion, int] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 69]

proc gfMul(a, b: int): int =
  var x = a
  var y = b
  var z = 0
  while y != 0:
    if (y and 1) != 0: z = z xor x
    x = x shl 1
    if (x and 0x100) != 0: x = x xor 0x11D
    y = y shr 1
  z

proc rsGenerator(degree: int): seq[int] =
  ## Generator polynomial coefficients, highest degree first.
  result = @[1]
  var root = 1
  for _ in 0 ..< degree:
    var next = newSeq[int](result.len + 1)
    for j in 0 ..< result.len:
      next[j] = next[j] xor result[j]
      next[j + 1] = next[j + 1] xor gfMul(result[j], root)
    result = next
    root = gfMul(root, 2)

proc rsRemainder(data: seq[int]; degree: int): seq[int] =
  let gen = rsGenerator(degree)
  result = newSeq[int](degree)
  for b in data:
    let factor = b xor result[0]
    for i in 0 ..< degree - 1:
      result[i] = result[i + 1]
    result[degree - 1] = 0
    for i in 0 ..< degree:
      result[i] = result[i] xor gfMul(gen[i + 1], factor)

proc appendBits(bits: var seq[int]; value, count: int) =
  for i in countdown(count - 1, 0):
    bits.add ((value shr i) and 1)

proc packBits(bits: seq[int]; totalBytes: int): seq[int] =
  result = newSeq[int](totalBytes)
  for i, b in bits:
    if b != 0:
      result[i shr 3] = result[i shr 3] or (1 shl (7 - (i and 7)))

proc chooseVersion(byteLen: int): int =
  ## Smallest version whose byte-mode capacity fits `byteLen` bytes.
  for v in 1 .. MaxVersion:
    let countBits = if v <= 9: 8 else: 16
    let capBits = DataCodewords[v - 1] * 8 - 4 - countBits
    if byteLen * 8 <= capBits:
      return v
  -1

proc formatBits(eccBits, mask: int): int =
  var data = (eccBits shl 3) or mask
  var rem = data
  for _ in 0 ..< 10:
    rem = (rem shl 1) xor (((rem shr 9) and 1) * 0x537)
  result = ((data shl 10) or (rem and 0x3FF)) xor 0x5412

proc versionBits(version: int): int =
  var rem = version
  for _ in 0 ..< 12:
    rem = (rem shl 1) xor (((rem shr 11) and 1) * 0x1F25)
  result = (version shl 12) or (rem and 0xFFF)

proc alignmentPositions(version: int): seq[int] =
  case version
  of 1: @[]
  of 2: @[6, 18]
  of 3: @[6, 22]
  of 4: @[6, 26]
  of 5: @[6, 30]
  of 6: @[6, 34]
  of 7: @[6, 22, 38]
  of 8: @[6, 24, 42]
  of 9: @[6, 26, 46]
  of 10: @[6, 28, 50]
  else: @[]

proc maskBit(mask, r, c: int): bool =
  case mask
  of 0: (r + c) mod 2 == 0
  of 1: r mod 2 == 0
  of 2: c mod 3 == 0
  of 3: (r + c) mod 3 == 0
  of 4: (r div 2 + c div 3) mod 2 == 0
  of 5: (r * c) mod 2 + (r * c) mod 3 == 0
  of 6: ((r * c) mod 2 + (r * c) mod 3) mod 2 == 0
  else: ((r + c) mod 2 + (r * c) mod 3) mod 2 == 0

proc buildMatrix(version: int; codewords: seq[int]; mask: int): seq[seq[bool]] =
  let size = 17 + 4 * version
  var mods = newSeqWith(size, newSeq[bool](size))
  var isFunc = newSeqWith(size, newSeq[bool](size))

  proc setFunc(r, c: int; dark: bool) =
    if r >= 0 and r < size and c >= 0 and c < size:
      mods[r][c] = dark
      isFunc[r][c] = true

  proc drawFinder(top, left: int) =
    for dr in -1 .. 7:
      for dc in -1 .. 7:
        let r = top + dr
        let c = left + dc
        if r < 0 or r >= size or c < 0 or c >= size: continue
        let inside = dr >= 0 and dr <= 6 and dc >= 0 and dc <= 6
        let dist = max(abs(dr - 3), abs(dc - 3))
        setFunc(r, c, inside and dist != 2)

  drawFinder(0, 0)
  drawFinder(0, size - 7)
  drawFinder(size - 7, 0)

  for i in 0 ..< size:
    if not isFunc[6][i]: setFunc(6, i, i mod 2 == 0)
    if not isFunc[i][6]: setFunc(i, 6, i mod 2 == 0)

  let pos = alignmentPositions(version)
  for ar in pos:
    for ac in pos:
      if (ar <= 8 and ac <= 8) or (ar <= 8 and ac >= size - 9) or
          (ar >= size - 9 and ac <= 8):
        continue
      for dr in -2 .. 2:
        for dc in -2 .. 2:
          setFunc(ar + dr, ac + dc, max(abs(dr), abs(dc)) != 1)

  # Reserve format info areas and dark module.
  for i in 0 ..< 9:
    if i != 6:
      setFunc(8, i, false)
      setFunc(i, 8, false)
  for i in 0 ..< 8:
    setFunc(8, size - 1 - i, false)
    setFunc(size - 1 - i, 8, false)
  setFunc(size - 8, 8, true)

  # Reserve version info areas (v7+).
  if version >= 7:
    for i in 0 ..< 18:
      let a = size - 11 + i mod 3
      let b = i div 3
      setFunc(b, a, false)
      setFunc(a, b, false)

  let fbits = formatBits(1, mask)  # ECC L = 01
  proc fbit(i: int): bool = ((fbits shr i) and 1) != 0
  for i in 0 ..< 6: setFunc(i, 8, fbit(i))
  setFunc(7, 8, fbit(6))
  setFunc(8, 8, fbit(7))
  setFunc(8, 7, fbit(8))
  for i in 9 ..< 15: setFunc(8, 14 - i, fbit(i))
  for i in 0 ..< 8: setFunc(8, size - 1 - i, fbit(i))
  for i in 8 ..< 15: setFunc(size - 15 + i, 8, fbit(i))

  if version >= 7:
    let vbits = versionBits(version)
    proc vbit(i: int): bool = ((vbits shr i) and 1) != 0
    for i in 0 ..< 18:
      let a = size - 11 + i mod 3
      let b = i div 3
      setFunc(b, a, vbit(i))
      setFunc(a, b, vbit(i))

  # Place data codewords in the two-column zigzag.
  var allBits: seq[int]
  for cw in codewords:
    appendBits(allBits, cw, 8)
  var bitIdx = 0
  var right = size - 1
  while right >= 1:
    if right == 6: right = 5
    let upward = ((right + 1) and 2) == 0
    for vert in 0 ..< size:
      let r = if upward: size - 1 - vert else: vert
      for j in 0 .. 1:
        let c = right - j
        if not isFunc[r][c]:
          var dark = false
          if bitIdx < allBits.len:
            dark = allBits[bitIdx] != 0
            inc bitIdx
          if maskBit(mask, r, c):
            dark = not dark
          mods[r][c] = dark
    right -= 2

  mods

proc qrMatrix*(text: string): Option[seq[seq[bool]]] =
  let version = chooseVersion(text.len)
  if version < 0:
    return none(seq[seq[bool]])
  let dataCodewords = DataCodewords[version - 1]
  var bits: seq[int]
  appendBits(bits, 4, 4)  # byte mode
  let countBits = if version <= 9: 8 else: 16
  appendBits(bits, text.len, countBits)
  for ch in text:
    appendBits(bits, ord(ch), 8)
  let maxBits = dataCodewords * 8
  let term = min(4, maxBits - bits.len)
  for _ in 0 ..< term: bits.add 0
  while bits.len mod 8 != 0: bits.add 0
  var cw = packBits(bits, bits.len div 8)
  var pad = 0xEC
  while cw.len < dataCodewords:
    cw.add pad
    pad = if pad == 0xEC: 0x11 else: 0xEC

  # Split into blocks, compute ECC, interleave.
  let g1n = Group1Count[version - 1]
  let g1d = Group1Data[version - 1]
  let g2n = Group2Count[version - 1]
  let g2d = Group2Data[version - 1]
  let eccLen = TotalCodewords[version - 1] - DataCodewords[version - 1]
  let eccPerBlock = eccLen div (g1n + g2n)
  var dataBlocks: seq[seq[int]]
  var eccBlocks: seq[seq[int]]
  var pos = 0
  for _ in 0 ..< g1n:
    let blk = cw[pos ..< pos + g1d]
    pos += g1d
    dataBlocks.add blk
    eccBlocks.add rsRemainder(blk, eccPerBlock)
  for _ in 0 ..< g2n:
    let blk = cw[pos ..< pos + g2d]
    pos += g2d
    dataBlocks.add blk
    eccBlocks.add rsRemainder(blk, eccPerBlock)
  var interleaved: seq[int]
  let maxData = max(g1d, g2d)
  for i in 0 ..< maxData:
    for blk in dataBlocks:
      if i < blk.len: interleaved.add blk[i]
  for i in 0 ..< eccPerBlock:
    for blk in eccBlocks:
      interleaved.add blk[i]

  proc penalty(m: seq[seq[bool]]): int =
    let size = m.len
    # Rule 1: runs of >= 5 same-colored modules in row/column.
    for r in 0 ..< size:
      var run = 1
      for c in 1 ..< size:
        if m[r][c] == m[r][c - 1]: inc run
        else:
          if run >= 5: result += run - 3
          run = 1
      if run >= 5: result += run - 3
    for c in 0 ..< size:
      var run = 1
      for r in 1 ..< size:
        if m[r][c] == m[r - 1][c]: inc run
        else:
          if run >= 5: result += run - 3
          run = 1
      if run >= 5: result += run - 3
    # Rule 2: 2x2 blocks of one color.
    for r in 0 ..< size - 1:
      for c in 0 ..< size - 1:
        let v = m[r][c]
        if m[r][c + 1] == v and m[r + 1][c] == v and m[r + 1][c + 1] == v:
          result += 3
    # Rule 3: finder-like 1:1:3:1:1 pattern with 4 light modules beside it.
    const Pat = [true, false, true, true, true, false, true]
    proc matches(s: seq[bool]; start, stride, n: int): bool =
      for k in 0 ..< 7:
        if s[start + k * stride] != Pat[k]: return false
      true
    proc lightRun(s: seq[bool]; start, stride, n, want: int): bool =
      for k in 0 ..< 4:
        let idx = start + k * stride
        if idx < 0 or idx >= n: return false
        if s[idx]: return false
      true
    for r in 0 ..< size:
      for c in 0 ..< size - 6:
        if matches(m[r], c, 1, size):
          if lightRun(m[r], c - 4, 1, size, 4) or
              lightRun(m[r], c + 7, 1, size, 4):
            result += 40
    for c in 0 ..< size:
      var col = newSeq[bool](size)
      for r in 0 ..< size: col[r] = m[r][c]
      for r in 0 ..< size - 6:
        if matches(col, r, 1, size):
          if lightRun(col, r - 4, 1, size, 4) or
              lightRun(col, r + 7, 1, size, 4):
            result += 40
    # Rule 4: deviation from 50% dark.
    var dark = 0
    for r in 0 ..< size:
      for c in 0 ..< size:
        if m[r][c]: inc dark
    let total = size * size
    result += (abs(dark * 100 div total - 50) div 5) * 10

  var bestMask = 0
  var bestPenalty = high(int)
  var bestMatrix: seq[seq[bool]]
  for mask in 0 .. 7:
    let m = buildMatrix(version, interleaved, mask)
    let p = penalty(m)
    if p < bestPenalty:
      bestPenalty = p
      bestMask = mask
      bestMatrix = m
  discard bestMask
  some(bestMatrix)

proc qrAscii*(text: string; quiet = 2): string =
  ## Render the QR as a compact ASCII block (`##` dark, two spaces light).
  let mOpt = qrMatrix(text)
  if mOpt.isNone:
    return ""
  let m = mOpt.get
  let size = m.len
  let width = (size + quiet * 2) * 2
  let blank = repeat(' ', width)
  for _ in 0 ..< quiet:
    result.add blank & "\n"
  for r in 0 ..< size:
    var line = repeat(' ', quiet * 2)
    for c in 0 ..< size:
      line.add(if m[r][c]: "##" else: "  ")
    line.add repeat(' ', quiet * 2)
    result.add line & "\n"
  for _ in 0 ..< quiet:
    result.add blank & "\n"
