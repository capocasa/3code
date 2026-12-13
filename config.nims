import std/[os, strutils, hashes]

switch("path", "src")
switch("path", "tests")  # test helpers (tty_expect, stub_helpers, minline_testutils)
switch("d", "ssl")

when defined(staticSsl):
  # Distribution policy: single binary plus OS. Link dynamically
  # against whatever the target OS commonly ships (distro openssl and
  # libc on Linux, UCRT on Windows); bake in only what it never ships
  # (OpenSSL on Windows - and on macOS the system libssl is LibreSSL,
  # a legacy compat fork without the OpenSSL 1.1/3 ABI, so it counts
  # as not shipped). Fully-static builds are unwanted.
  #
  # CI packaging builds (macOS/Windows): link the OpenSSL built by
  # tests/tools/fetch_openssl.sh straight into the binary instead of
  # shipping dylibs/DLLs. Dev and Linux builds stay dynamic (dlopen of
  # the system/bundled libs), which is what they want: distro-patched
  # openssl on Linux, no staging hassle for devs.
  #
  # The three dynlibOverride keys cover Nim's DLL-name canonization
  # (compiler canonDynlibName strips a leading "lib" and truncates at
  # the first '(' or '.'): "ssl"/"crypto" match the libssl.so/dylib
  # spellings, but the Windows alternation names like
  # "(libssl-1_1-x64|...).dll" canonize to the empty string, and the
  # only override key that matches those is one that also canonizes
  # empty ("("). With only --dynlibOverride:ssl the Windows (and the
  # libcrypto half of every) build silently keeps runtime LoadLibrary
  # stubs and links the archives in as dead weight.
  switch("dynlibOverride", "ssl")
  switch("dynlibOverride", "crypto")
  switch("dynlibOverride", "(")
  switch("define", "useOpenssl3")
  let osslDir = getEnv("OPENSSL_STATIC", "openssl-static")
  switch("passL", osslDir & "/lib/libssl.a")
  switch("passL", osslDir & "/lib/libcrypto.a")
  when defined(windows):
    # libcrypto's bss_conn/e_capi objects reference winsock and the cert
    # store; nim's own -l flags come before the archives in the link
    # line, so they must be repeated after them.
    switch("passL", "-lws2_32")
    switch("passL", "-lcrypt32")
    switch("passL", "-ladvapi32")

when defined(linux) and not defined(android):
  # Sandbox deny shim: a tiny LD_PRELOAD library interposed into the
  # sandboxed command (see src/threecode/sandbox_denyshim.c). Built at
  # compile time and embedded via staticRead, following the
  # embeddedCaCert pattern. staticRead resolves the define relative to
  # sandbox.nim (src/threecode), hence the ../../ prefix. Linux only:
  # macOS reads Seatbelt's log instead, Windows has no preload, and an
  # Android cross-build on x86_64 must not embed a glibc .so.
  let shimRoot = currentSourcePath().parentDir
  let shimDir = shimRoot / "build" / "denyshim"
  let shimFile = "libthreecode_denyshim.so"
  let shimOut = shimDir / shimFile
  let shimSrc = shimRoot / "src" / "threecode" / "sandbox_denyshim.c"
  # Nim's own C compiler choice is not exposed to nimscript; the shim
  # only needs any C99 compiler, so honor CC like make does. Compile
  # via a temp name and rename, and skip when up to date: parallel
  # test builds would otherwise race and truncate the shared output.
  let ccExe = getEnv("CC", "cc")
  exec("sh -c 'mkdir -p \"$1\" && if [ ! -f \"$2\" ] || [ \"$3\" -nt \"$2\" ]; then tmp=\"$2.$$\"; \"$4\" -O2 -fPIC -shared -o \"$tmp\" \"$3\" -ldl && mv -f \"$tmp\" \"$2\"; fi' _ " &
    quoteShell(shimDir) & " " & quoteShell(shimOut) & " " &
    quoteShell(shimSrc) & " " & quoteShell(ccExe))
  switch("define", "embeddedDenyShimPath=../../build/denyshim/" & shimFile)

when defined(windows):
  # Windows sandbox relay: tiny zero-DLL launcher (~22 KB) run as the
  # `sandwall` user to apply CreateRestrictedToken(WRITE_RESTRICTED +
  # SidsToDisable) before spawning bash/tools. Built at compile time and
  # embedded via staticRead (mirroring embeddedDenyShimPath on Linux).
  let relayRoot = currentSourcePath().parentDir
  let relayDir = relayRoot / "build" / "winrelay"
  let relayFile = "sandwall-relay.exe"
  let relayOut = relayDir / relayFile
  let relaySrc = relayRoot / "src" / "threecode" / "sandbox_winrelay.c"
  if getEnv("OS") == "Windows_NT":
    mkDir(relayDir)
    if not fileExists(relayOut):
      let ccExe = getEnv("CC", "gcc")
      let tmpOut = relayOut & "." & $hash(commandLineParams().join(" ")) & ".tmp"
      exec(ccExe & " -O2 -s -municode -o " & quoteShell(tmpOut) & " " &
        quoteShell(relaySrc) & " -ladvapi32")
      if not fileExists(relayOut):
        try: mvFile(tmpOut, relayOut)
        except CatchableError: discard
      if fileExists(tmpOut):
        try: rmFile(tmpOut)
        except CatchableError: discard
  else:
    let ccExe = getEnv("WIN_CC", "x86_64-w64-mingw32-gcc")
    let rDir = relayDir.replace('\\', '/')
    let rOut = relayOut.replace('\\', '/')
    let rSrc = relaySrc.replace('\\', '/')
    exec("sh -c 'mkdir -p \"$1\" && if [ ! -f \"$2\" ] || [ \"$3\" -nt \"$2\" ]; then tmp=\"$2.$$\"; \"$4\" -O2 -s -municode -o \"$tmp\" \"$3\" -ladvapi32 && mv -f \"$tmp\" \"$2\"; fi' _ " &
      quoteShell(rDir) & " " & quoteShell(rOut) & " " &
      quoteShell(rSrc) & " " & quoteShell(ccExe))
  switch("define", "embeddedWinRelayPath=../../build/winrelay/" & relayFile)

# Plain http is accepted for local/LAN hosts (see util.plainHttpHost);
# non-local HTTP stays forbidden so keys never cross a public network in
# cleartext. Historical define name kept for the transport tests.
switch("d", "testPlainHttp")

when defined(android):
  # Termux: Nim's openssl wrapper dlopens libssl.so.3/libcrypto.so.3 at
  # module init, but Android's linker only searches the system lib dirs
  # and the binary's own DT_RUNPATH for dlopen'd libs, never Termux's
  # $PREFIX/lib (Termux packages get a runpath from their clang; the
  # NDK cross toolchain doesn't add one). Bake the Termux lib dir in as
  # RUNPATH so dlopen finds the openssl package's libs. The path is a
  # link-time constant; the linker doesn't check it exists.
  switch("passL", "-Wl,-rpath,/data/data/com.termux/files/usr/lib")

when withDir(thisDir(), system.fileExists("config.local.nims")):
  include "config.local.nims"

# begin Nimble config (version 2)
# A generated `nimble.paths` pins the dependency tree (CI and `nimble setup`
# trees). A checkout without one (a fresh `git archive`, a harness that
# copies tracked files only) adds the installed nimble packages directly, so
# it still builds instead of failing at `import streamhttp`.
when withDir(thisDir(), system.fileExists("nimble.paths")):
  --noNimblePath
  include "nimble.paths"
else:
  for base in [getHomeDir() / ".nimble" / "pkgs2",
               getHomeDir() / ".nimble" / "pkgs"]:
    if dirExists(base):
      for kind, pkg in walkDir(base):
        if kind == pcDir:
          switch("path", pkg)
# end Nimble config
