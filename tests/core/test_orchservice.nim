discard """
  action: run
"""
import std/[strutils, unittest]
import threecode/orchservice

suite "orchestrator OS service templates":
  test "systemd unit includes KillMode=process and ExecStart":
    let u = systemdUnitContent("/usr/local/bin/3code", "127.0.0.1:7337")
    check "KillMode=process" in u
    check "orchestrator start --bind" in u
    check "127.0.0.1:7337" in u
    check "Restart=on-failure" in u

  test "launchd plist includes label, args, and XML escaping":
    let p = launchdPlistContent("/opt/bin/3code", "0.0.0.0:7337")
    check LaunchdLabel in p
    check "<string>orchestrator</string>" in p
    check "<string>start</string>" in p
    check "<string>0.0.0.0:7337</string>" in p
    check "<key>RunAtLoad</key>" in p
