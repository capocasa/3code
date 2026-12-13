when defined(posix):
  import std/[os, osproc, posix, streams, strformat, strutils, unittest]
  import threecode/defaults

  ## Unix sockets under the sandbox, end to end through the real
  ## `3code sandbox` binary (gh #55): build tools bind AF_UNIX sockets
  ## under the writable paths - dotnet's diagnostic server and
  ## MSBuild's worker nodes in the temp dir, tsx/VS Code IPC in the
  ## project dir. Landlock always granted that (MAKE_SOCK rides the
  ## writable rule); seatbelt needed the profile grants that ship
  ## with sandwall 0.5.12, so both backends now answer the same. The
  ## python probe pins the contract on every POSIX host with python3;
  ## the dotnet build runs the issue's own scenario when an SDK is
  ## installed. Both self-skip when their tool is missing - CI
  ## runners without dotnet stay green.

  const binName = "3code"
  proc binPath(): string = getCurrentDir() / binName

  var backendCache = -1

  proc sandboxBackendWorks(): bool =
    ## Landlock needs prctl(NO_NEW_PRIVS), which some container seccomp
    ## profiles deny outright (EPERM, seen on the arm64 CI image): there
    ## the restrict machinery cannot engage at all, and both legs would
    ## fail on the machinery instead of the contract under test.
    if backendCache >= 0: return backendCache == 1
    backendCache =
      if execCmdEx(binPath().quoteShell & " sandbox restrict " &
          getTempDir().quoteShell & " -- true").exitCode == 0: 1 else: 0
    backendCache == 1

  proc runSandboxed(policy, workDir: string; cmd: openArray[string]):
      tuple[output: string, exitCode: int] =
    let p = startProcess(binPath(), args = @["sandbox", "--policy", policy,
      "restrict", "--"] & @cmd, options = {poStdErrToStdOut},
      workingDir = workDir)
    result.output = p.outputStream().readAll()
    result.exitCode = p.waitForExit()
    p.close()

  proc isSocket(path: string): bool =
    var st: Stat
    if posix.stat(path.cstring, st) != 0: return false
    (st.st_mode.Mode and Mode(S_IFMT)) == Mode(S_IFSOCK)

  suite "sandbox unix sockets":
    test "writable path grants bind, connect, and accept":
      let py = findExe("python3")
      if py.len == 0 or not sandboxBackendWorks():
        skip()
      else:
        let dir = getTempDir() / ("3code-unixsock-" & $getCurrentProcessId())
        createDir(dir)
        defer: removeDir(dir)
        let pol = dir / "policy"
        writeFile(pol, &"deny /\n{baselinePolicyText}allow {dir}\nallow *\n")
        # One process, the three syscalls the fence must let through:
        # bind+listen on a socket in the writable dir, connect to it,
        # accept the connection. `allow *` mirrors the default
        # policy's open-network posture.
        let r = runSandboxed(pol, dir, [py, "-c", """
import socket, sys
p = sys.argv[1]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(p)
s.listen(1)
c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
c.connect(p)
a, _ = s.accept()
c.send(b'ping')
assert a.recv(4) == b'ping'
print('SOCKET-OK')
""", dir / "s.sock"])
        check r.exitCode == 0
        check "SOCKET-OK" in r.output
        # python exited without unlinking: the socket node the
        # sandbox let it create is still there
        check isSocket(dir / "s.sock")

    test "dotnet build runs under the sandbox recipe":
      # gh #55 verbatim: MSBuild worker nodes and the dotnet
      # diagnostic server bind sockets in the temp dir, and NuGet is
      # fatal on an unreadable config. The policy is the manual's
      # dotnet recipe (NuGet cache writable, NuGet config readable).
      let dn = findExe("dotnet")
      if dn.len == 0 or not sandboxBackendWorks():
        skip()
      else:
        # target whatever major.minor the installed SDK is, so the
        # csproj builds on any runner that has dotnet at all
        let ver = execCmdEx(dn & " --version").output.strip
        var tfm = "net8.0"
        let mnp = ver.split('-')[0].split('.')
        if mnp.len >= 2 and mnp[0].len > 0 and mnp[0][0].isdigit:
          tfm = "net" & mnp[0] & "." & mnp[1]
        let dir = getTempDir() / ("3code-dotnet-" & $getCurrentProcessId())
        createDir(dir)
        defer: removeDir(dir)
        writeFile(dir / "app.csproj", &"""
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>{tfm}</TargetFramework>
  </PropertyGroup>
</Project>
""")
        # A project-local config clearing every source: restore of the
        # zero-package project then never dials out, and under the
        # fenced network (DNS is dead inside the netns) the build is
        # deterministic instead of hanging on connect timeouts.
        writeFile(dir / "NuGet.Config", "<?xml version=\"1.0\" " &
          "encoding=\"utf-8\"?>\n<configuration>\n  <packageSources>\n" &
          "    <clear />\n  </packageSources>\n</configuration>\n")
        writeFile(dir / "Program.cs", "System.Console.WriteLine(\"built\");\n")
        let pol = dir / "policy"
        # getTempDir, not a hardcoded /tmp: TMPDIR is where dotnet
        # binds its diagnostic and MSBuild node sockets, and on macOS
        # runners that is /var/folders, not /tmp.
        writeFile(pol, &"deny /\n{baselinePolicyText}allow {getTempDir()}\nallow {dir}\n" &
          "allow ~/.nuget/packages\nreadonly ~/.nuget/NuGet\n" &
          "allow ~/.dotnet\nallow *\n")
        # dotnet's first-run NuGet migrations take their named mutex via
        # mkdtemp in $XDG_RUNTIME_DIR: on CI that is /run/user/<uid>,
        # outside the fence, and the build dies with EACCES before the
        # sentinel is ever consulted. Point it at the granted work dir,
        # as the manual's recipe says.
        let savedRt = getEnv("XDG_RUNTIME_DIR")
        createDir(dir / "rt")
        putEnv("XDG_RUNTIME_DIR", dir / "rt")
        defer: putEnv("XDG_RUNTIME_DIR", savedRt)
        # Landlock grants attach to paths that exist, and first-run
        # dotnet also needs to CREATE its default NuGet.Config - which
        # the recipe's readonly grant refuses. On a fresh runner the
        # dots appear only inside the fence and die on the deny floor,
        # so materialize them (plus an empty config) beforehand, the
        # way any fresh machine must (see the manual's recipe).
        createDir(getHomeDir() / ".nuget" / "NuGet")
        createDir(getHomeDir() / ".nuget" / "packages")
        let nugetCfg = getHomeDir() / ".nuget" / "NuGet" / "NuGet.Config"
        if not fileExists(nugetCfg):
          writeFile(nugetCfg,
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n" &
            "<configuration></configuration>\n")
        # First-use configure still runs before every build and does real
        # work (migrations mutex, notice, telemetry) even with everything
        # above in place; under the fenced network that work crawls and
        # tips the per-test watchdog. Skip it: this test pins the build
        # under the recipe, not the first-run experience.
        let savedHome = getEnv("DOTNET_CLI_HOME")
        let savedSkip = getEnv("DOTNET_SKIP_FIRST_TIME_EXPERIENCE")
        let savedLogo = getEnv("DOTNET_NOLOGO")
        let savedTele = getEnv("DOTNET_CLI_TELEMETRY_OPTOUT")
        putEnv("DOTNET_CLI_HOME", getHomeDir())
        putEnv("DOTNET_SKIP_FIRST_TIME_EXPERIENCE", "true")
        putEnv("DOTNET_NOLOGO", "1")
        putEnv("DOTNET_CLI_TELEMETRY_OPTOUT", "1")
        defer:
          putEnv("DOTNET_CLI_HOME", savedHome)
          putEnv("DOTNET_SKIP_FIRST_TIME_EXPERIENCE", savedSkip)
          putEnv("DOTNET_NOLOGO", savedLogo)
          putEnv("DOTNET_CLI_TELEMETRY_OPTOUT", savedTele)
        # UseSharedCompilation=false and /nr:false: the Roslyn compiler
        # server (VBCSCompiler) and reused MSBuild nodes OUTLIVE the build
        # by design, keep the inherited stdout pipe open, and the harness
        # reads to EOF - without these flags the build succeeds, dotnet
        # exits, and readAll still waits on the lingering server forever.
        # SourceLink's git targets read the worktree metadata, and the
        # recipe's `deny /` fence refuses that read when the fixture lives
        # inside a repo. The contract here is the build under the fence,
        # not provenance, so the query is turned off.
        let r = runSandboxed(pol, dir,
          [dn, "build", "-nologo", "/nr:false", "/p:UseSharedCompilation=false",
           "/p:EnableSourceControlManagerQueries=false"])
        check r.exitCode == 0
        check "Build succeeded" in r.output
        check "Permission denied" notin r.output
else:
  import std/unittest
  # Windows fences via a separate user, not seatbelt/landlock; the
  # unix-socket contract is POSIX-only there.
  suite "sandbox unix sockets":
    test "posix-only":
      skip()
