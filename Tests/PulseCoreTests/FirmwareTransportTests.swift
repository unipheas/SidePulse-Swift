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
      received.append(contentsOf: bytes[28..<(28 + length)])
      target = 2
      state = 1
      if received.count == total {
        finalFrames += 1
        if !dropFinalAcknowledgement {
          state = 3
          finalCheck = ReadChannel.crc(received) ^ (corruptChecksum ? 1 : 0)
        }
      }
    }

    func status() throws -> ReadChannel.Status {
      var bytes = [UInt8](repeating: 0, count: 64)
      bytes.replaceSubrange(0..<8, with: "READ2ME1".utf8)
      bytes[8] = 1
      bytes[9] = state
      bytes[11] = target
      func put<T: FixedWidthInteger>(_ value: T, _ offset: Int) {
        let raw = ReadChannel.bytes(value)
        bytes.replaceSubrange(offset..<(offset + raw.count), with: raw)
      }
      put(id, 12)
      put(total, 16)
      put(UInt32(received.count), 20)
      put(UInt32(probe && time > 0 ? 7 : 0), 32)
      put(capacity, 40)
      put(finalCheck, 44)
      put(UInt32(probe && time > 0 ? 1 : 0), 50)
      put(ReadChannel.crc(Array(bytes.prefix(62))), 62)
      var sector = [UInt8](repeating: 0, count: 512)
      let encoded = "<!--READ2ME1:" + bytes.map { String(format: "%02x", $0) }.joined() + "-->\n"
      sector.replaceSubrange(256..<(256 + encoded.utf8.count), with: encoded.utf8)
      return try ReadChannel.Status(sector)
    }

    func upload(_ image: [UInt8]) throws {
      try ReadChannel.uploadFirmware(
        image, read: read, status: status, uptime: { self.time }, wait: { self.time += 0.1 },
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
    try Firmware.transfer(image, to: device) { payload, root in
      XCTAssertEqual(root, device.root)
      try receiver.upload(payload)
    }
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
}
