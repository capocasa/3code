## OS user-service installation for `3code orchestrator`.
##
## - Linux: `~/.config/systemd/user/3code-orchestrator.service` with
##   `KillMode=process` so `systemctl --user restart` never kills detached
##   `3code` session processes. Checks `loginctl show-user` and prints a
##   `loginctl enable-linger` hint when linger is off.
## - macOS: `~/Library/LaunchAgents/dev.capocasa.3code.orchestrator.plist`.

import std/[os, osproc, strformat, strutils]

const
  SystemdUnitName* = "3code-orchestrator.service"
  LaunchdLabel* = "dev.capocasa.3code.orchestrator"

proc systemdUnitPath*(): string =
  let xdgCfg = getEnv("XDG_CONFIG_HOME")
  let base = if xdgCfg.len > 0: xdgCfg else: getHomeDir() / ".config"
  base / "systemd" / "user" / SystemdUnitName

proc launchdPlistPath*(): string =
  getHomeDir() / "Library" / "LaunchAgents" / (LaunchdLabel & ".plist")

func xmlEscape(s: string): string =
  s.multiReplace(
    ("&", "&amp;"),
    ("<", "&lt;"),
    (">", "&gt;"),
    ("\"", "&quot;"),
    ("'", "&apos;"),
  )

func systemdUnitContent*(binPath, bindAddr: string): string =
  ## Generate a `systemd --user` service unit. `KillMode=process` guarantees
  ## stopping or restarting the orchestrator never kills detached `3code` agents.
  let execLine =
    if bindAddr.len > 0:
      &"{quoteShell(binPath)} orchestrator start --bind {quoteShell(bindAddr)}"
    else:
      &"{quoteShell(binPath)} orchestrator start"
  &"""[Unit]
Description=3code session orchestrator
After=network-online.target

[Service]
Type=simple
ExecStart={execLine}
Restart=on-failure
RestartSec=2
KillMode=process

[Install]
WantedBy=default.target
"""

func launchdPlistContent*(binPath, bindAddr: string): string =
  var argsXml = &"""    <string>{xmlEscape(binPath)}</string>
    <string>orchestrator</string>
    <string>start</string>"""
  if bindAddr.len > 0:
    argsXml.add &"""
    <string>--bind</string>
    <string>{xmlEscape(bindAddr)}</string>"""
  &"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>{LaunchdLabel}</string>
  <key>ProgramArguments</key>
  <array>
{argsXml}
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
  </dict>
</dict>
</plist>
"""

proc installService*(binPath, bindAddr: string;
                     dryRun = false): tuple[ok: bool, msg: string] =
  when defined(linux) and not defined(android):
    let path = systemdUnitPath()
    let content = systemdUnitContent(binPath, bindAddr)
    if dryRun:
      return (true, "would write " & path & "\n" & content)
    try:
      createDir(path.parentDir)
      writeFile(path, content)
    except CatchableError as e:
      return (false, "failed to write unit: " & e.msg)
    var msg = "installed " & path
    if findExe("systemctl").len > 0:
      let r1 = execCmdEx("systemctl --user daemon-reload")
      let r2 = execCmdEx("systemctl --user enable --now " & SystemdUnitName)
      if r1.exitCode == 0 and r2.exitCode == 0:
        msg.add "\nenabled and started via systemctl --user"
      else:
        msg.add "\nrun: systemctl --user daemon-reload && systemctl --user enable --now " & SystemdUnitName
    if findExe("loginctl").len > 0:
      let user = getEnv("USER")
      if user.len > 0:
        let lr = execCmdEx("loginctl show-user " & quoteShell(user) & " -p Linger")
        if lr.exitCode == 0 and "Linger=no" in lr.output:
          msg.add "\ntip: to survive reboots without logging in, run: loginctl enable-linger " & user
    (true, msg)
  elif defined(macosx):
    let path = launchdPlistPath()
    let content = launchdPlistContent(binPath, bindAddr)
    if dryRun:
      return (true, "would write " & path & "\n" & content)
    try:
      createDir(path.parentDir)
      writeFile(path, content)
    except CatchableError as e:
      return (false, "failed to write plist: " & e.msg)
    var msg = "installed " & path
    if findExe("launchctl").len > 0:
      let uid = getEnv("UID")
      let dom = if uid.len > 0: "gui/" & uid else: "gui/$(id -u)"
      let r = execCmdEx("launchctl bootstrap " & dom & " " & quoteShell(path))
      if r.exitCode == 0:
        msg.add "\nloaded via launchctl"
      else:
        msg.add "\nrun: launchctl load -w " & quoteShell(path)
    (true, msg)
  else:
    (false, "automatic service install is supported on Linux (systemd --user) and macOS (launchd); run `" &
      binPath & " orchestrator start` under your service manager")

proc uninstallService*(): tuple[ok: bool, msg: string] =
  when defined(linux) and not defined(android):
    let path = systemdUnitPath()
    if findExe("systemctl").len > 0:
      discard execCmdEx("systemctl --user disable --now " & SystemdUnitName)
    if fileExists(path):
      try: removeFile(path)
      except OSError as e:
        return (false, "failed to remove " & path & ": " & e.msg)
    if findExe("systemctl").len > 0:
      discard execCmdEx("systemctl --user daemon-reload")
    (true, "removed " & path)
  elif defined(macosx):
    let path = launchdPlistPath()
    if findExe("launchctl").len > 0 and fileExists(path):
      let uid = getEnv("UID")
      let dom = if uid.len > 0: "gui/" & uid else: "gui/$(id -u)"
      let r = execCmdEx("launchctl bootout " & dom & " " & quoteShell(path))
      if r.exitCode != 0:
        discard execCmdEx("launchctl unload -w " & quoteShell(path))
    if fileExists(path):
      try: removeFile(path)
      except OSError as e:
        return (false, "failed to remove " & path & ": " & e.msg)
    (true, "removed " & path)
  else:
    (false, "automatic service uninstall is supported on Linux and macOS")
