import Foundation
import XCTest

@testable import PulseCore

final class FirmwareTransportTests: IsolatedTests {
  private final class Receiver {
    var time: TimeInterval = 0
    var wire = [Int]()
    var received = [UInt8]()
    var finalFrames = 0
    var capacity: UInt32 = 200_000
    var dropFinalAcknowledgement = false
    var corruptChecksum = false
    var reject = false
    var dropNonfinal = false
    var dropped = false
    var probes = 0
    var probe = true
    var id: UInt32 = 0
    var total: UInt32 = 0
    var state: UInt8 = 0
    var target: UInt8 = 0
    var finalCheck: UInt16 = 0
    var quiet = 0

    func read(_ symbol: Int) throws {
      wire.append(symbol)
      let preamble = ReadChannel.start + [16]
      if wire == preamble {
        wire.removeAll()
        probes += 1
        return
      }
      guard wire.suffix(6).elementsEqual(ReadChannel.end), wire.count > 20 else { return }
      XCTAssertTrue(wire.prefix(6).elementsEqual(ReadChannel.start))
      let nibbles = Array(wire.dropFirst(6).dropLast(6))
      XCTAssertTrue(nibbles.allSatisfy { (0...15).contains($0) })
      let bytes = stride(from: 0, to: nibbles.count, by: 2).map {
        UInt8(nibbles[$0] * 16 + nibbles[$0 + 1])
      }
      wire.removeAll()
      func uint(_ offset: Int, _ count: Int) -> UInt32 {
        bytes[offset..<(offset + count)].reduce(0) { ($0 << 8) | UInt32($1) }
      }
      XCTAssertEqual(bytes[0], 1)
      XCTAssertEqual(bytes[5], 12)
      XCTAssertEqual(String(decoding: bytes[6..<18], as: UTF8.self), "FIRMWARE.BIN")
      XCTAssertEqual(uint(bytes.count - 2, 2), UInt32(ReadChannel.crc(Array(bytes.dropLast(2)))))
      let requestID = uint(1, 4)
      if id == 0 { id = requestID }
      XCTAssertEqual(requestID, id)
      total = uint(18, 4)
      XCTAssertEqual(Int(uint(22, 4)), received.count)
      let length = Int(uint(26, 2))
      XCTAssertTrue((1...512).contains(length))
      if length + received.count < total && dropNonfinal && !dropped {
        dropped = true
        return
      }
      received.append(contentsOf: bytes[28..<(28 + length)])
      target = 2
      state = reject ? 4 : 1
      if received.count == total {
        finalFrames += 1
        if !dropFinalAcknowledgement {
          state = 3
          finalCheck = ReadChannel.crc(received) ^ (corruptChecksum ? 1 : 0)
        }
      }
    }

    func sector() -> [UInt8] {
      var bytes = [UInt8](repeating: 0, count: 64)
      bytes.replaceSubrange(0..<8, with: "READ2ME1".utf8)
      bytes[8] = 1
      bytes[9] = state
      bytes[10] = reject && id != 0 ? 3 : 0
      bytes[11] = target
      func put<T: FixedWidthInteger>(_ value: T, _ offset: Int) {
        let raw = ReadChannel.bytes(value)
        bytes.replaceSubrange(offset..<(offset + raw.count), with: raw)
      }
      put(id, 12)
      put(total, 16)
      put(UInt32(received.count), 20)
      put(UInt32(probe && probes > 0 ? 7 : 0), 32)
      put(capacity, 40)
      put(finalCheck, 44)
      put(UInt32(probe && probes > 0 ? 1 : 0), 50)
      put(ReadChannel.crc(Array(bytes.prefix(62))), 62)
      var sector = [UInt8](repeating: 0, count: 512)
      let encoded = "<!--READ2ME1:" + bytes.map { String(format: "%02x", $0) }.joined() + "-->\n"
      sector.replaceSubrange(256..<(256 + encoded.utf8.count), with: encoded.utf8)
      return sector
    }

    func upload(_ image: [UInt8]) throws {
      try ReadChannel.uploadFirmware(
        image, read: read, status: { try ReadChannel.Status(self.sector()) }, uptime: { self.time }, wait: { self.time += 0.1 },
        rebootQuiet: { self.quiet += 1 })
    }
  }

  func testProRoutesOversizedFirmwareOutsideTheMountedFile() throws {
    let device = try volume(version: "1.1.0")
    let file = device.root.appendingPathComponent("FIRMWARE.BIN")
    let previous = Data([123])
    try previous.write(to: file)
    let image = Data((0..<147_608).map { UInt8(truncatingIfNeeded: $0) })
    let receiver = Receiver()
    try Firmware.transfer(image, to: device, proUpload: { payload, root in
      XCTAssertEqual(root, device.root)
      try receiver.upload(payload)
    })
    XCTAssertEqual(try Data(contentsOf: file), previous)
    XCTAssertEqual(receiver.received, Array(image))
    XCTAssertEqual(receiver.finalFrames, 1)
    XCTAssertEqual(receiver.quiet, 1)
  }

  func testAmbiguousOrCorruptFinalAcknowledgementIsNotRetried() throws {
    for lost in [true, false] {
      let receiver = Receiver()
      receiver.dropFinalAcknowledgement = lost
      receiver.corruptChecksum = !lost
      XCTAssertThrowsError(try receiver.upload(Array(repeating: 42, count: 700)))
      XCTAssertEqual(receiver.received.count, 700)
      XCTAssertEqual(receiver.finalFrames, 1)
      XCTAssertEqual(receiver.quiet, 1)
    }
  }

  func testReceiverCapacityAndProbeFailBeforeFirmwareIsSent() throws {
    for small in [true, false] {
      let receiver = Receiver()
      if small { receiver.capacity = 511 } else { receiver.probe = false }
      XCTAssertThrowsError(try receiver.upload(Array(repeating: 42, count: 512)))
      XCTAssertTrue(receiver.received.isEmpty)
      XCTAssertEqual(receiver.quiet, 0)
    }
  }

  func testRealDescriptorRouteRetriesTornStatusAndUsesFirmwareTarget() throws {
    let receiver = Receiver()
    let control = root.appendingPathComponent("setup.html")
    try Data(count: 19 * 512).write(to: control)
    var first = true
    var delayedProbe = false
    let start = ProcessInfo.processInfo.systemUptime
    try ReadChannel.upload(
      [1, 2, 3], root: root, firmware: true,
      readBytes: { _, buffer, count, offset in
        let symbol = Int(offset / 512)
        if symbol == 18 {
          if receiver.probes > 0 && !delayedProbe {
            receiver.probe = false
            delayedProbe = true
          } else {
            receiver.probe = true
          }
          let data = first ? [UInt8](repeating: 0, count: 512) : receiver.sector()
          first = false
          data.withUnsafeBytes { buffer.copyMemory(from: $0.baseAddress!, byteCount: count) }
        } else {
          do { try receiver.read(symbol) } catch { XCTFail("Fixture error: \(error)"); return -1 }
        }
        return count
      })
    XCTAssertEqual(receiver.received, [1, 2, 3])
    XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - start, 5)
  }

  func testNonfinalRetryAndDeviceRejection() throws {
    let receiver = Receiver()
    receiver.dropNonfinal = true
    try receiver.upload([UInt8](repeating: 12, count: 513))
    XCTAssertTrue(receiver.dropped)
    XCTAssertEqual(receiver.received.count, 513)
    XCTAssertEqual(receiver.finalFrames, 1)
    let rejecting = Receiver()
    rejecting.reject = true
    XCTAssertThrowsError(try rejecting.upload([UInt8](repeating: 12, count: 513))) {
      XCTAssertTrue($0.localizedDescription.contains("receiver error 3"))
    }
    XCTAssertEqual(rejecting.finalFrames, 0)
  }

  func testProFailureDoesNotFallBackToWritingDrive() throws {
    let device = try volume(version: "1.1.0")
    let target = device.root.appendingPathComponent("FIRMWARE.BIN")
    XCTAssertThrowsError(try Firmware.transfer(Data([123]), to: device, proUpload: { _, _ in
      throw PulseError("fixture")
    })) {
      XCTAssertTrue($0.localizedDescription.contains("check its version before retrying"))
    }
    XCTAssertThrowsError(try Firmware.transfer(Data([123]), to: device)) {
      XCTAssertTrue($0.localizedDescription.contains("Cannot open the Pro read channel"))
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
  }


  func testEveryDotUpdateSourceBlocksUnknownOrMismatchedRevisionBeforeWriting() async throws {
    let device = try volume("Dot", version: "1.1.14")
    let payload = Data([9, 8, 7])
    let contents = [
      "FIRMWARE.BIN": payload,
      "README.txt": Data(("SidePulse Dot firmware update - version 1.1.17\n"
        + "For Dot hardware revision 2 only.\n").utf8),
      "RELEASE_NOTES.txt": Data("Fixture".utf8),
    ]
    let sums = contents.keys.sorted().map { "\(Firmware.digest(contents[$0]!))  \($0)" }
    for (name, data) in contents { try data.write(to: root.appendingPathComponent(name)) }
    try Data(sums.joined(separator: "\n").utf8)
      .write(to: root.appendingPathComponent("SHA256SUMS.txt"))
    let zip = root.appendingPathComponent("sidepulse-dot-1.1.17-ota.zip")
    try SystemCommand.run("/usr/bin/zip", ["-jq", zip.path] +
      (Array(contents.keys) + ["SHA256SUMS.txt"]).map { root.appendingPathComponent($0).path })
    let archive = try Data(contentsOf: zip)
    let destination = device.root.appendingPathComponent("FIRMWARE.BIN")
    let before = Data([0x42])
    try before.write(to: destination)
    func fetch(_ address: String) throws -> Data {
      if address.contains("api.github.com") { return Data(#"[{"name":"v1.1.17"}]"#.utf8) }
      if address.hasSuffix("SHA256SUMS.txt") {
        return Data("\(Firmware.digest(archive))  \(zip.lastPathComponent)".utf8)
      }
      return archive
    }
    for (version, file): (String?, String?) in [(nil, nil), ("1.1.17", nil), (nil, zip.path)] {
      for revision: Int? in [nil, 1, 3] {
        for dry in [false, true] {
          do {
            _ = try await Firmware.upgrade(
              device, version: version, file: file, dryRun: dry, fetch: fetch,
              dotRevision: { _ in revision })
            XCTFail("Unexpected approval for \(String(describing: revision))")
          } catch { XCTAssertTrue(error.localizedDescription.contains("Nothing was written")) }
          XCTAssertEqual(try Data(contentsOf: destination), before)
        }
      }
    }
    do {
      _ = try await Firmware.upgrade(device, version: nil, file: zip.path, dryRun: true)
      XCTFail("A fixture volume cannot provide a hardware revision")
    } catch { XCTAssertTrue(error.localizedDescription.contains("does not report")) }
    _ = try await Firmware.upgrade(
      device, version: nil, file: zip.path, dryRun: false, fetch: fetch, dotRevision: { _ in 2 })
    XCTAssertEqual(try Data(contentsOf: destination), payload)
  }

  func testDotRevisionPolicyRejectsAmbiguousDeclarations() throws {
    XCTAssertNil(try Firmware.requiredDotRevision(version: "1.1.14", readme: "Old image"))
    XCTAssertEqual(try Firmware.requiredDotRevision(version: "1.1.17", readme: ""), 2)
    XCTAssertEqual(
      try Firmware.requiredDotRevision(version: "1.1.19", readme: "For Dot hardware revision 3 only."), 3)
    for (version, docs) in [
      ("1.1.17", "For Dot hardware revision 1 only."),
      ("1.1.19", ""),
      ("1.1.19", "Hardware revision is uncertain"),
    ] {
      XCTAssertThrowsError(try Firmware.requiredDotRevision(version: version, readme: docs))
    }
  }


  func testProSelectsNewestImageThatFitsItsRealReceiverLimit() async throws {
    let device = try volume(version: "1.1.0")
    let receiver = Receiver()
    receiver.capacity = 147_456
    let control = device.root.appendingPathComponent("setup.html")
    let simulatedControlFile = Data(count: 18 * 512) + Data(receiver.sector())
    try simulatedControlFile.write(to: control)
    var archives = [String: Data]()
    for (version, size) in [("1.1.18", 147_608), ("1.1.17", 146_240)] {
      let folder = root.appendingPathComponent(version)
      try Paths.directory(folder)
      let documents = [
        "FIRMWARE.BIN": Data(repeating: 42, count: size),
        "README.txt": Data("SidePulse Pro firmware update - version \(version)\n".utf8),
        "RELEASE_NOTES.txt": Data("fixture".utf8),
      ]
      let manifest = documents.keys.sorted().map { "\(Firmware.digest(documents[$0]!))  \($0)" }
      for (name, data) in documents { try data.write(to: folder.appendingPathComponent(name)) }
      try Data(manifest.joined(separator: "\n").utf8)
        .write(to: folder.appendingPathComponent("SHA256SUMS.txt"))
      let name = "sidepulse-pro-\(version)-ota.zip"
      let zip = folder.appendingPathComponent(name)
      try SystemCommand.run("/usr/bin/zip", ["-jq", zip.path] +
        (Array(documents.keys) + ["SHA256SUMS.txt"]).map { folder.appendingPathComponent($0).path })
      archives[version] = try Data(contentsOf: zip)
    }
    func download(_ address: String) throws -> Data {
      if address.contains("api.github.com") {
        return Data(#"[{"name":"v1.1.18"},{"name":"v1.1.17"}]"#.utf8)
      }
      let version = address.contains("v1.1.18/") ? "1.1.18" : "1.1.17"
      let archive = try XCTUnwrap(archives[version])
      if address.hasSuffix("SHA256SUMS.txt") {
        return Data("\(Firmware.digest(archive))  sidepulse-pro-\(version)-ota.zip".utf8)
      }
      return archive
    }
    let plan = try await Firmware.upgrade(device, version: nil, file: nil, dryRun: true, fetch: download)
    XCTAssertTrue(plan.contains("firmware 1.1.17"))
    XCTAssertTrue(plan.contains("1.1.18 needs 147608 bytes"))
    for (version, file): (String?, String?) in [
      ("1.1.18", nil), (nil, root.appendingPathComponent("1.1.18/sidepulse-pro-1.1.18-ota.zip").path),
    ] {
      do {
        _ = try await Firmware.upgrade(device, version: version, file: file, dryRun: false, fetch: download)
        XCTFail("Unexpected write for an image that does not fit")
      } catch { XCTAssertTrue(error.localizedDescription.contains("147608 bytes")) }
    }
    receiver.capacity = 146_239
    try (Data(count: 18 * 512) + Data(receiver.sector())).write(to: control)
    do {
      _ = try await Firmware.upgrade(device, version: nil, file: nil, dryRun: true, fetch: download)
      XCTFail("Neither image fits")
    } catch { XCTAssertTrue(error.localizedDescription.contains("No compatible firmware")) }
    receiver.state = 2
    try (Data(count: 18 * 512) + Data(receiver.sector())).write(to: control)
    do {
      _ = try await Firmware.upgrade(device, version: nil, file: nil, dryRun: true, fetch: download)
      XCTFail("Busy Pro must not skip to a smaller image")
    } catch { XCTAssertTrue(error.localizedDescription.contains("validating another transfer")) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: device.root.appendingPathComponent("FIRMWARE.BIN").path))
  }

}
