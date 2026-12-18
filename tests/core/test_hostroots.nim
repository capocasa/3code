when defined(linux):
  import std/[os, sequtils, strutils, tempfiles, unittest]
  import threecode/hostroots
  import threecode/sandbox
  import sandwall

  const
    roDir = {fpUserRead, fpUserExec, fpGroupRead, fpGroupExec,
             fpOthersRead, fpOthersExec}
    rwDir = {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead,
             fpGroupExec, fpOthersRead, fpOthersExec}

  proc makeStore(base: string; mode: set[FilePermission]): string =
    ## A package-store-shaped prefix, the layout a NixOS or Guix host puts
    ## its binaries in: `<base>/store/<hash>-coreutils/bin/true`.
    ## `base` stays world-traversable: the fenced child drops to `nobody`
    ## when the kernel refuses the user namespace, and `createTempDir`
    ## hands back a 0700 tree it could not reach.
    setFilePermissions(base, rwDir)
    let store = base / "store"
    let bin = store / "abc123-coreutils-9.12" / "bin"
    createDir(bin)
    let src = findExe("true")
    if src.len > 0:
      copyFile(src, bin / "true")
      setFilePermissions(bin / "true", roDir)
    setFilePermissions(store, mode)
    store

  proc rmTree(dir: string) =
    ## A read-only store root keeps `removeDir` from descending into it.
    try: setFilePermissions(dir, rwDir) except CatchableError: discard
    for kind, p in walkDir(dir):
      if kind == pcDir: rmTree(p)
    try: removeDir(dir) except CatchableError: discard

  proc withPath(dir: string; body: proc()) =
    let old = getEnv("PATH")
    putEnv("PATH", dir)
    defer: putEnv("PATH", old)
    body()

  suite "host roots":
    test "a read-only package store on PATH is granted":
      let base = createTempDir("3code-hostroots-", "")
      defer: rmTree(base)
      let store = makeStore(base, roDir)
      var roots: seq[string]
      withPath(store / "abc123-coreutils-9.12" / "bin"):
        roots = hostRoots()
      check store in roots

    test "a user-writable prefix on PATH is not granted":
      let base = createTempDir("3code-hostroots-", "")
      defer: rmTree(base)
      let store = makeStore(base, rwDir)
      var roots: seq[string]
      withPath(store / "abc123-coreutils-9.12" / "bin"):
        roots = hostRoots()
      check store notin roots

    test "policy gate grants the store and a file deny still narrows it":
      let base = createTempDir("3code-hostroots-", "")
      defer: rmTree(base)
      let store = makeStore(base, roDir)
      let proj = base / "proj"
      createDir(proj)
      let target = store / "abc123-coreutils-9.12" / "bin" / "true"
      withPath(store / "abc123-coreutils-9.12" / "bin"):
        check checkPath(loadPolicy(proj), target) == akReadOnly
        writeFile(proj / ".sandbox",
                  "ask /\nreadonly /usr\ndeny " & store & "/\n")
        check checkPath(loadPolicy(proj), target) == akDeny

    test "the startup probe passes on a store-only PATH":
      let bin = getCurrentDir() / "3code"
      if not fileExists(bin): skip()
      let base = createTempDir("3code-hostroots-", "")
      defer: rmTree(base)
      let store = makeStore(base, roDir)
      var works = false
      withPath(store / "abc123-coreutils-9.12" / "bin"):
        works = sandbox.backendWorks(bin)
      check works
