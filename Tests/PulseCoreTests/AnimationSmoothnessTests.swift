import XCTest

@testable import PulseCore

final class AnimationSmoothnessTests: XCTestCase {
  func testIdlePresetsBreatheAcrossLoopBoundaryOnBothLEDCounts() throws {
    for profile in ["cyan", "ember", "purple"] {
      for count in [2, 8] {
        let source = try Programs.program(.idle, count: count, settings: [:]) {
          try Programs.profile(profile)
        }
        let preview = try LEDPreview(program: source, count: count)
        var maxima = [Int]()
        var largestStep = 0
        var previous: [UInt8]?
        // Sample at a physical 60 Hz across two exact four-second loops.
        for frame in 0...480 {
          let rgb = preview.frame(milliseconds: frame * 1000 / 60)
          XCTAssertEqual(rgb.count, count * 3)
          maxima.append(Int(rgb.max() ?? 0))
          if let previous {
            largestStep = max(
              largestStep, zip(previous, rgb).map { abs(Int($0) - Int($1)) }.max() ?? 0)
          }
          previous = rgb
        }
        let label = "\(profile) / \(count) LEDs"

        XCTAssertLessThanOrEqual(largestStep, 8, label)
        // The second loop reaches the original peak and fades through intermediate colors to black.
        XCTAssertGreaterThan(maxima[240], 90, label)
        XCTAssertEqual(maxima[300], maxima[240] / 2, accuracy: 2, label)
        XCTAssertLessThanOrEqual(maxima[360], 1, label)
      }
    }
  }

  func testHybridChaseCrossfadesWithoutChangingTheBatteryLED() throws {
    let battery = Battery(percent: 75, charging: false, plugged: false, watts: 0)
    for mode in [Mode.working, .tool, .progress] {
      let program = Programs.brightness(
        HybridDisplay.program(mode: mode, battery: battery), level: 128)
      let preview = try LEDPreview(program: program, count: 8)
      var previous = preview.frame(milliseconds: 1000)
      var largestStep = 0
      var litPairs = 0
      for frame in 61...180 {
        let rgb = preview.frame(milliseconds: frame * 1000 / 60)
        XCTAssertEqual(Array(rgb.prefix(3)), [0, 92, 85])
        largestStep = max(
          largestStep,
          zip(previous.dropFirst(3), rgb.dropFirst(3)).map {
            abs(Int($0) - Int($1))
          }.max() ?? 0)
        if (1...7).filter({ rgb[$0 * 3 + 2] > 16 }).count == 2 { litPairs += 1 }
        previous = rgb
      }
      print("Hybrid chase \(mode): maximum frame delta \(largestStep)/255 at 50% brightness")
      XCTAssertLessThanOrEqual(largestStep, 24)
      XCTAssertGreaterThan(litPairs, 30)
    }
  }
}
