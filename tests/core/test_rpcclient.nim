discard """
  action: run
"""
import std/[options, unittest]
import threecode/rpcclient

suite "rpcclient parsing and matching":
  test "TSV escape roundtrip":
    let raw = "hello\tworld\nline2\r\\end"
    check unescTsv(escTsv(raw)) == raw

  test "parseRegistryLine parses legacy 4-col and extended 7-col rows":
    let r1 = parseRegistryLine("12345\t999\t/tmp/proj\t1700000000\n")
    check r1.isSome
    check r1.get.port == 12345
    check r1.get.pid == 999
    check r1.get.cwd == "/tmp/proj"
    check r1.get.token == ""

    let r2 = parseRegistryLine("12345\t999\t/tmp/a\\tb\t1700000000\tsid123\tinteractive\tabcdef\n")
    check r2.isSome
    check r2.get.cwd == "/tmp/a\tb"
    check r2.get.sessionId == "sid123"
    check r2.get.mode == "interactive"
    check r2.get.token == "abcdef"

  test "parseIdRow parses legacy 7-col and extended 10-col rows":
    let i1 = parseIdRow("42\t/proj\tglm-5\t0\t0.10.0\tsid1\t\n")
    check i1.isSome
    check i1.get.pid == 42
    check not i1.get.busy
    check i1.get.state == "idle"
    check i1.get.mode == "headless"

    let i2 = parseIdRow("42\t/proj\tglm-5\t1\t0.10.0\tsid1\t\twaiting_ask\tinteractive\t2\n")
    check i2.isSome
    check i2.get.busy
    check i2.get.state == "waiting_ask"
    check i2.get.mode == "interactive"
    check i2.get.clients == 2

  test "matchSession matches by unique, cwd, prefix, pid, dir, and machine":
    let s1 = LocalSession(
      id: RpcIdentity(pid: 100, cwd: "/home/u/alpha", sessionId: "20261216-aaaa"),
      machine: "",
    )
    let s2 = LocalSession(
      id: RpcIdentity(pid: 200, cwd: "/home/u/beta", sessionId: "20261216-bbbb"),
      machine: "",
    )
    let s3 = LocalSession(
      id: RpcIdentity(pid: 300, cwd: "/srv/gamma", sessionId: "20261216-cccc"),
      machine: "home",
    )
    let all = @[s1, s2, s3]

    # Empty query prefers unique cwd match
    let mCwd = matchSession(all, "", "/home/u/beta")
    check mCwd.kind == smkOne and mCwd.session.id.pid == 200

    # Prefix match
    let mPref = matchSession(all, "20261216-aa", "/tmp")
    check mPref.kind == smkOne and mPref.session.id.pid == 100

    # Ambiguous prefix
    let mAmb = matchSession(all, "20261216-", "/tmp")
    check mAmb.kind == smkMultiple and mAmb.matches.len == 3

    # PID match
    let mPid = matchSession(all, "200", "/tmp")
    check mPid.kind == smkOne and mPid.session.id.sessionId == "20261216-bbbb"

    # Dir basename match
    let mDir = matchSession(all, "alpha", "/tmp")
    check mDir.kind == smkOne and mDir.session.id.pid == 100

    # Machine filter
    let mMach = matchSession(all, "home:", "/tmp")
    check mMach.kind == smkOne and mMach.session.id.pid == 300
    let mMach2 = matchSession(all, "home:gamma", "/tmp")
    check mMach2.kind == smkOne and mMach2.session.id.pid == 300

  test "matchSession treats duplicate PID across machines as ambiguous":
    let a = LocalSession(
      id: RpcIdentity(pid: 1234, cwd: "/srv/a", sessionId: "20261216-1111"),
      machine: "home",
    )
    let b = LocalSession(
      id: RpcIdentity(pid: 1234, cwd: "/srv/b", sessionId: "20261216-2222"),
      machine: "cloud",
    )
    let m = matchSession(@[a, b], "1234", "/tmp")
    check m.kind == smkMultiple and m.matches.len == 2
    let mScoped = matchSession(@[a, b], "cloud:1234", "/tmp")
    check mScoped.kind == smkOne and mScoped.session.id.sessionId == "20261216-2222"
