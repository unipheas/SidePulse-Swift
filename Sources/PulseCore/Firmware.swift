import CryptoKit
import Darwin
import Foundation
import IOKit.pwr_mgt

public enum Firmware {
  static let limit = 4 * 1024 * 1024
  static func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  static func checksums(_ data: Data) throws -> [String: String] {
    var result = [String: String]()
    for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
      let parts = line.split(separator: " ", omittingEmptySubsequences: true)
      guard parts.count == 2,
        parts[0].range(of: #"^[0-9a-fA-F]{64}$"#, options: .regularExpression) != nil,
        result[String(parts[1])] == nil
      else { throw PulseError("Invalid firmware checksum manifest.") }
      result[String(parts[1])] = parts[0].lowercased()
    }
    return result
  }
  static func fetch(_ string: String, session: URLSession = .shared) async throws -> Data {
    var request = URLRequest(url: URL(string: string)!)
    request.timeoutInterval = 30
    request.setValue("SidePulse-Swift", forHTTPHeaderField: "User-Agent")
    let (bytes, response) = try await session.bytes(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= limit
    else { throw PulseError("Firmware download failed.") }
    var data = Data()
    for try await byte in bytes {
      guard data.count < limit else { throw PulseError("Firmware download is oversized.") }
      data.append(byte)
    }
    return data
  }
  typealias Image = (version: String, payload: Data, dotRevision: Int?)

  static func verifyZIP(_ file: URL, device: Device) throws -> Image {
    let name = file.deletingPathExtension().lastPathComponent
    let pattern = "^sidepulse-" + device.model.lowercased() + #"-[0-9]+\.[0-9]+\.[0-9]+-ota$"#
    guard name.range(of: pattern, options: .regularExpression) != nil, file.pathExtension == "zip",
      let length = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, length <= limit
    else {
      throw PulseError("Select an official \(device.model) OTA ZIP (up to 4 MiB).")
    }
    let version = String(name.split(separator: "-")[2])
    let required: Set<String> = [
      "FIRMWARE.BIN", "README.txt", "RELEASE_NOTES.txt", "SHA256SUMS.txt",
    ]
    let names = String(
      decoding: try SystemCommand.run("/usr/bin/unzip", ["-Z1", file.path]), as: UTF8.self
    ).split(whereSeparator: \.isNewline).map(String.init)
    let prefix = Set(names) == required ? "" : name + "/"
    guard names.count == required.count, Set(names) == Set(required.map { prefix + $0 }) else {
      throw PulseError("Unexpected archive layout.")
    }
    var contents = [String: Data]()
    var remaining = limit
    for entry in required {
      let data = try SystemCommand.run(
        "/usr/bin/unzip", ["-p", file.path, prefix + entry], limit: remaining)
      remaining -= data.count
      contents[entry] = data
    }
    let hashes = try checksums(contents["SHA256SUMS.txt"]!)
    let readme = String(decoding: contents["README.txt"]!, as: UTF8.self)
    guard Set(hashes.keys) == required.subtracting(["SHA256SUMS.txt"]),
      hashes.allSatisfy({ digest(contents[$0.key]!) == $0.value }),
      readme.split(whereSeparator: \.isNewline).first == "SidePulse \(device.model) firmware update - version \(version)",
      let payload = contents["FIRMWARE.BIN"], !payload.isEmpty
    else { throw PulseError("Invalid checksum, model or firmware version.") }
    return (
      version, payload,
      device.model == "Dot" ? try requiredDotRevision(version: version, readme: readme) : nil
    )
  }
  static func requiredDotRevision(version: String, readme: String) throws -> Int? {
    let declared = readme.split(whereSeparator: \.isNewline).filter {
      $0.lowercased().contains("hardware revision")
    }
    if version == "1.1.17" { // Manufacturer release notes explicitly restrict this release.
      if declared.isEmpty || declared == ["For Dot hardware revision 2 only."] { return 2 }
    } else if declared.isEmpty {
      // Known older official packages did not specify a board revision.
      if version.compare("1.1.17", options: .numeric) == .orderedAscending { return nil }
    } else if declared.count == 1, let line = declared.first,
      let digit = line.range(of: #"(?<=^For Dot hardware revision )[123](?= only\.$)"#,
                             options: .regularExpression),
      let revision = Int(line[digit])
    {
      return revision
    }
    throw PulseError("The Dot firmware package does not declare a supported hardware revision.")
  }

  static func checkDotRevision(
    _ expected: Int?, device: Device, detect: (Device) -> Int?
  ) throws {
    guard let expected else { return }
    guard let actual = detect(device) else {
      throw PulseError(
        "Firmware package verified, but this Dot does not report its hardware revision. "
          + "This update requires revision \(expected). Nothing was written.")
    }
    guard actual == expected else {
      throw PulseError(
        "Firmware package verified, but this Dot is revision \(actual). "
          + "This update requires revision \(expected). Nothing was written.")
    }
  }
  public static func upgrade(_ device: Device, version: String?, file: String?, dryRun: Bool)
    async throws -> String
  {
    try await upgrade(
      device, version: version, file: file, dryRun: dryRun, fetch: { try await fetch($0) })
  }
  static func upgrade(
    _ device: Device, version: String?, file: String?, dryRun: Bool,
    fetch: (String) async throws -> Data,
    dotRevision: (Device) -> Int? = { DotChannel.firmwareRevision($0) },
    proReceiver: (URL) throws -> ReadChannel.Status = ReadChannel.receiverStatus
  ) async throws -> String {
    guard file == nil || version == nil else { throw PulseError("Choose a version or a file.") }
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Paths.directory(temporary)
    defer { try? FileManager.default.removeItem(at: temporary) }
    var receiver: ReadChannel.Status?
    var skipped: (version: String, size: Int, capacity: UInt32)?
    func fits(_ image: Image) throws -> Bool {
      guard device.model == "Pro",
        device.firmware.compare("1.1.0", options: .numeric) != .orderedAscending,
        image.version.compare(device.firmware, options: .numeric) == .orderedDescending
      else { return true }
      let status = try receiver ?? proReceiver(device.root)
      receiver = status
      let capacity = status.word(40)
      if file == nil, version == nil, status.data[9] != 2, image.payload.count > capacity {
        if skipped == nil { skipped = (image.version, image.payload.count, capacity) }
        return false
      }
      try ReadChannel.checkFirmwareReceiver(status, payloadSize: image.payload.count)
      return true
    }
    var explanation: String {
      guard let skipped else { return "" }
      return " Firmware \(skipped.version) needs \(skipped.size) bytes; this Pro supports "
        + "\(skipped.capacity)."
    }
    let verified: Image
    if let file {
      verified = try verifyZIP(URL(fileURLWithPath: file), device: device)
      _ = try fits(verified)
    } else {
      let valid = #"^[0-9]+\.[0-9]+\.[0-9]+$"#
      let versions: [String]
      if let version {
        guard version.range(of: valid, options: .regularExpression) != nil else {
          throw PulseError("Use X.Y.Z for the version.")
        }
        versions = [version]
      } else {
        let listing = try await fetch(
          "https://api.github.com/repos/inteliwear/sidepulse/contents/firmware?ref=main")
        let entries = try JSONSerialization.jsonObject(with: listing) as? [JSONObject] ?? []
        versions = entries.compactMap { row in
          guard let name = row["name"] as? String, name.hasPrefix("v") else { return nil }
          let v = String(name.dropFirst())
          return v.range(of: valid, options: .regularExpression) != nil ? v : nil
        }.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
      }
      var selected: Image?
      for release in versions {
        let base =
          "https://raw.githubusercontent.com/inteliwear/sidepulse/main/firmware/v" + release
        let name = "sidepulse-\(device.model.lowercased())-\(release)-ota.zip"
        let hashes = try checksums(await fetch(base + "/SHA256SUMS.txt"))
        guard let expected = hashes[name] else { continue }
        let data = try await fetch(base + "/" + name)
        guard digest(data) == expected else { throw PulseError("Firmware ZIP checksum mismatch.") }
        let path = temporary.appendingPathComponent(name)
        try data.write(to: path)
        let image = try verifyZIP(path, device: device)
        if try fits(image) { selected = image; break }
      }
      guard let selected else {
        throw PulseError("No compatible firmware release." + explanation)
      }
      verified = selected
    }
    guard verified.version.compare(device.firmware, options: .numeric) != .orderedAscending else {
      throw PulseError("Firmware downgrade refused.")
    }
    if dryRun {
      if verified.version != device.firmware {
        try checkDotRevision(verified.dotRevision, device: device, detect: dotRevision)
      }
      return "Verified SidePulse \(device.model) firmware \(verified.version) (dry run)." + explanation
    }
    if verified.version == device.firmware {
      return "Firmware \(verified.version) is already installed." + explanation
    }
    var assertion: IOPMAssertionID = 0
    let held = IOPMAssertionCreateWithName(
      kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
      IOPMAssertionLevel(kIOPMAssertionLevelOn), "SidePulse firmware transfer" as CFString,
      &assertion) == kIOReturnSuccess
    defer { if held { IOPMAssertionRelease(assertion) } }
    try transfer(verified.payload, to: device, preflight: {
      try checkDotRevision(verified.dotRevision, device: device, detect: dotRevision)
    })
    return
      "Firmware \(verified.version) transferred. Leave the device connected for at least ten seconds, "
      + "reconnect, then check its firmware version." + explanation
  }

  static func transfer(
    _ payload: Data, to device: Device, preflight: () throws -> Void = {},
    proUpload: ([UInt8], URL) throws -> Void = { try ReadChannel.upload($0, root: $1, firmware: true) }
  ) throws {
    try withLock(device.writeLock) {
      guard try Device.inspect(device.root, fileName: device.programFile) == device else {
        throw PulseError("Device changed during verification.")
      }
      try preflight()
      // The Pro's emulated FAT volume can be smaller than its firmware receiver.
      // Select the control channel before touching FIRMWARE.BIN on supported Pro firmware.
      if device.model == "Pro",
        device.firmware.compare("1.1.0", options: .numeric) != .orderedAscending
      {
        do { try proUpload(Array(payload), device.root) }
        catch {
          throw PulseError(
            "Pro firmware transfer: \(error.localizedDescription) Keep the device connected "
              + "for at least ten seconds, then reconnect and check its version before retrying.")
        }
        return
      }
      let fd = open(
        device.root.appendingPathComponent("FIRMWARE.BIN").path,
        O_WRONLY | O_TRUNC | O_CREAT | O_NOFOLLOW, 0o600)
      guard fd >= 0 else { throw PulseError("Cannot open firmware destination.") }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      try handle.write(contentsOf: payload)
      try handle.synchronize()
      try handle.close()
    }
  }
}
