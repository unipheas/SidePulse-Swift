import Darwin
import Foundation

/// SidePulse Pro READ2ME v1: addresses encode nibbles; ordinary buffered reads do not.
enum ReadChannel {
  static let start = [16, 16, 1, 2, 3, 4], end = [17, 17, 4, 3, 2, 1]
  static func crc(_ data: [UInt8]) -> UInt16 {
    var value: UInt16 = 0xffff
    for byte in data {
      value ^= UInt16(byte) << 8
      for _ in 0..<8 { value = value & 0x8000 == 0 ? value << 1 : (value << 1) ^ 0x1021 }
    }
    return value
  }
  static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
    withUnsafeBytes(of: value.bigEndian, Array.init)
  }
  static func frame(
    id: UInt32, payload: [UInt8], total: Int? = nil, offset: Int = 0, firmware: Bool = false
  ) -> [Int] {
    let name = Array((firmware ? "FIRMWARE.BIN" : "LEDS.LED").utf8)
    var packet: [UInt8] = [1]
    packet += bytes(id)
    packet += [UInt8(name.count)] + name
    packet += bytes(UInt32(total ?? payload.count))
    packet += bytes(UInt32(offset))
    packet += bytes(UInt16(payload.count))
    packet += payload
    packet += bytes(crc(packet))
    return start + packet.flatMap { [Int($0 >> 4), Int($0 & 15)] } + end
  }
  struct Status {
    let data: [UInt8]
    func word(_ offset: Int, _ size: Int = 4) -> UInt32 {
      data[offset..<(offset + size)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }
    init(_ sector: [UInt8]) throws {
      let prefix = Array("<!--READ2ME1:".utf8)
      let offset = 256 + prefix.count
      guard sector.count == 512, sector[256..<offset].elementsEqual(prefix),
        sector[(offset + 128)..<(offset + 132)].elementsEqual("-->\n".utf8)
      else { throw PulseError("Missing READ2ME status envelope.") }
      var decoded = [UInt8]()
      for i in stride(from: offset, to: offset + 128, by: 2) {
        guard let byte = UInt8(String(decoding: sector[i..<i + 2], as: UTF8.self), radix: 16) else {
          throw PulseError("Invalid status encoding.")
        }
        decoded.append(byte)
      }
      data = decoded
      guard decoded.prefix(8).elementsEqual("READ2ME1".utf8), decoded[8] == 1, decoded[9] <= 4,
        decoded[10] <= 8, decoded[11] <= 3,
        UInt32(ReadChannel.crc(Array(decoded.prefix(62)))) == word(62, 2)
      else { throw PulseError("Invalid READ2ME status checksum or version.") }
    }
  }
  static func receiverStatus(_ root: URL) throws -> Status {
    try withChannel(root) { _, status in try status() }
  }

  static func withChannel<T>(
    _ root: URL,
    allocate: (UnsafeMutablePointer<UnsafeMutableRawPointer?>, Int, Int) -> Int32 = posix_memalign,
    readBytes: @escaping (Int32, UnsafeMutableRawPointer, Int, off_t) -> Int = { pread($0, $1, $2, $3) },
    operation: ((Int) throws -> Void, () throws -> Status) throws -> T
  ) throws -> T {
    let file = root.appendingPathComponent("setup.html")
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { throw PulseError("Cannot open the Pro read channel.") }
    defer { close(fd) }
    let size = 19 * 512
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_size == size,
      fcntl(fd, F_NOCACHE, 1) == 0, fcntl(fd, F_RDAHEAD, 0) == 0,
      let map = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED
    else { throw PulseError("Cannot configure uncached reads.") }
    defer { munmap(map, size) }
    var buffer: UnsafeMutableRawPointer?
    guard allocate(&buffer, Int(getpagesize()), Int(getpagesize())) == 0, let buffer else {
      throw PulseError("Cannot allocate aligned buffer.")
    }
    defer { free(buffer) }
    func read(_ sector: Int) throws {
      guard msync(map, size, MS_INVALIDATE) == 0,
        readBytes(fd, buffer, 512, off_t(sector * 512)) == 512
      else { throw PulseError("Incomplete control-sector read.") }
    }
    func status() throws -> Status {
      // A status sector can be torn while the receiver updates it.
      for _ in 0..<10 {
        try read(18)
        if let sample = try? Status(Array(UnsafeRawBufferPointer(start: buffer, count: 512))) {
          return sample
        }
        usleep(10_000)
      }
      try read(18)
      return try Status(Array(UnsafeRawBufferPointer(start: buffer, count: 512)))
    }
    return try operation(read, status)
  }
  static func upload(
    _ payload: [UInt8], root: URL, firmware: Bool = false,
    allocate: (UnsafeMutablePointer<UnsafeMutableRawPointer?>, Int, Int) -> Int32 = posix_memalign,
    readBytes: @escaping (Int32, UnsafeMutableRawPointer, Int, off_t) -> Int = { pread($0, $1, $2, $3) },
    rebootQuiet: () -> Void = { Thread.sleep(forTimeInterval: 5) }
  ) throws {
    try withChannel(root, allocate: allocate, readBytes: readBytes) { read, status in
      if firmware {
        try uploadFirmware(
          payload, read: read, status: status, wait: { usleep(10_000) }, rebootQuiet: rebootQuiet)
      } else {
        try upload(payload, read: read, status: status)
      }
    }
  }
  static func upload(
    _ payload: [UInt8], read: (Int) throws -> Void, status: () throws -> Status,
    uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    wait: () -> Void = { usleep(10000) }
  ) throws {
    let initial = try status()
    guard initial.data[9] != 2, !payload.isEmpty, payload.count <= 512,
      payload.count <= Int(initial.word(40))
    else { throw PulseError("Pro is busy or its read channel has insufficient capacity.") }
    try probe(initial, read: read, status: status, uptime: uptime, wait: wait)
    var id = UInt32.random(in: 1...UInt32.max)
    while id == initial.word(12) { id = UInt32.random(in: 1...UInt32.max) }
    for symbol in frame(id: id, payload: payload) { try read(symbol) }
    let deadline = uptime() + 3
    repeat {
      let ack = try status()
      if ack.word(12) == id, ack.data[11] == 0, ack.data[9] == 3, ack.data[10] == 0,
        ack.word(16) == payload.count, ack.word(20) == payload.count,
        ack.word(44, 2) == UInt32(crc(payload))
      {
        return
      }
      wait()
    } while uptime() < deadline
    throw PulseError("The Pro did not acknowledge the LED program.")
  }

  static func probe(
    _ initial: Status, read: (Int) throws -> Void, status: () throws -> Status,
    uptime: () -> TimeInterval, wait: () -> Void
  ) throws {
    for symbol in start + [16] { try read(symbol) }
    let deadline = uptime() + 1
    while true {
      let check = try status()
      let delta = check.word(32) &- initial.word(32)
      if delta == 7 && check.word(50) != initial.word(50) { break }
      guard delta <= 7, uptime() < deadline else {
        throw PulseError("Control-sector probe failed.")
      }
      wait()
    }
  }

  static func checkFirmwareReceiver(_ status: Status, payloadSize: Int) throws {
    guard status.data[9] != 2 else { throw PulseError("The Pro is validating another transfer.") }
    guard payloadSize > 0, payloadSize <= Int(status.word(40)) else {
      throw PulseError(
        "Firmware image requires \(payloadSize) bytes, but this Pro receiver supports "
          + "\(status.word(40)) bytes. Nothing was written.")
    }
  }

  static func uploadFirmware(
    _ payload: [UInt8], read: (Int) throws -> Void, status: () throws -> Status,
    uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    wait: () -> Void, rebootQuiet: () -> Void
  ) throws {
    let initial = try status()
    try checkFirmwareReceiver(initial, payloadSize: payload.count)
    try probe(initial, read: read, status: status, uptime: uptime, wait: wait)
    var id = UInt32.random(in: 1...UInt32.max)
    while id == initial.word(12) { id = UInt32.random(in: 1...UInt32.max) }
    func matches(_ ack: Status) -> Bool {
      ack.word(12) == id && ack.word(16) == payload.count && ack.data[11] == 2
    }
    var sentFinal = false
    defer { if sentFinal { rebootQuiet() } }
    for offset in stride(from: 0, to: payload.count, by: 512) {
      let end = min(offset + 512, payload.count)
      let symbols = frame(
        id: id, payload: Array(payload[offset..<end]), total: payload.count, offset: offset,
        firmware: true)
      sentFinal = end == payload.count
      // Do not replay the final frame: a lost acknowledgement can mean the Pro is rebooting.
      let attempts = sentFinal ? 1 : 4
      var acknowledged = false
      for _ in 0..<attempts {
        for symbol in symbols { try read(symbol) }
        let deadline = uptime() + (sentFinal ? 30 : 2)
        repeat {
          let ack = try status()
          if matches(ack) {
            guard ack.data[9] != 4 else {
              throw PulseError("Pro rejected the firmware (receiver error \(ack.data[10])).")
            }
            if sentFinal {
              if ack.data[9] == 3 {
                guard ack.data[10] == 0, ack.word(20) == payload.count,
                  ack.word(44, 2) == UInt32(crc(payload))
                else { throw PulseError("Pro firmware acknowledgement did not match the image.") }
                acknowledged = true
                break
              }
            } else if ack.data[10] == 0, ack.word(20) >= end {
              acknowledged = true
              break
            }
          }
          wait()
        } while uptime() < deadline
        if acknowledged { break }
      }
      guard acknowledged else { throw PulseError("Pro did not acknowledge firmware at byte \(offset).") }
    }
  }
}
