discard """
  action: run
"""
import std/[options, os, strutils, unittest]
import threecode/peers

suite "fleet trust and auto-introduction":
  test "device tokens verify within fleet and fail across fleets or when revoked":
    let root = getTempDir() / ("peers_test_" & $getCurrentProcessId())
    if dirExists(root): removeDir(root)
    createDir(root)
    defer: removeDir(root)

    let fleetA = loadOrCreateFleet(root / "a", "home", "http://127.0.0.1:7337")
    let fleetB = loadOrCreateFleet(root / "b", "foreign", "http://127.0.0.1:7338")
    check fleetA.fleetId != fleetB.fleetId

    let tokPhone = deriveDeviceToken(fleetA.fleetKey, fleetA.fleetId, "phone-1")
    let okA = verifyDeviceToken(fleetA, tokPhone, @[])
    check okA.ok and okA.deviceId == "phone-1"

    # Fleet boundary guard: foreign orchestrator rejects token
    check not verifyDeviceToken(fleetB, tokPhone, @[]).ok

    # Revocation guard
    let revoked = @[RevokedEntry(deviceId: "phone-1", rev: 1)]
    check not verifyDeviceToken(fleetA, tokPhone, revoked).ok

    # Tampered token rejected
    check not verifyDeviceToken(fleetA, tokPhone[0 .. ^2] & (if tokPhone[^1] == '0': "1" else: "0"), @[]).ok

  test "pair URI roundtrip":
    let uri = encodePairUri("http://100.64.0.10:7337", "nonce123", "home server")
    check uri.startsWith("3code://pair?")
    let dec = decodePairUri(uri)
    check dec.isSome
    check dec.get.endpoint == "http://100.64.0.10:7337"
    check dec.get.nonce == "nonce123"
    check dec.get.name == "home server"
    check decodePairUri("https://example.com").isNone

  test "mergePeers is strictly-higher-rev and loop-free":
    var a: seq[PeerEntry] = @[
      PeerEntry(machineId: "m1", name: "home", endpoint: "http://h:7337", rev: 1, status: "active"),
      PeerEntry(machineId: "m2", name: "cloud", endpoint: "http://c:7337", rev: 1, status: "active"),
    ]
    var phone: seq[PeerEntry] = @[]

    # Phone connects to A -> learns home + cloud
    let d1 = mergePeers(phone, a)
    check d1.len == 2
    check phone.len == 2

    # Re-applying the same set produces empty delta -> propagation terminates!
    let d2 = mergePeers(phone, a)
    check d2.len == 0

    # Stale rev ignored, newer tombstone wins
    let stale = @[PeerEntry(machineId: "m2", name: "cloud", endpoint: "http://old:7337", rev: 1, status: "active")]
    check mergePeers(phone, stale).len == 0

    let removed = @[PeerEntry(machineId: "m2", name: "cloud", endpoint: "http://c:7337", rev: 2, status: "removed")]
    let d3 = mergePeers(phone, removed)
    check d3.len == 1
    check phone[1].status == "removed"
    check phone[1].rev == 2

  test "TSV serialization roundtrip":
    let orig = @[
      PeerEntry(machineId: "m1", name: "home\tbox", endpoint: "http://10.0.0.1:7337", rev: 3, status: "active"),
      PeerEntry(machineId: "m2", name: "vps", endpoint: "http://10.0.0.2:7337", rev: 5, status: "removed"),
    ]
    let parsed = parsePeersTsv(formatPeersTsv(orig))
    check parsed == orig
