import AppKit
import PulseCore
import QuartzCore
import SwiftUI

struct LightBar: View {
  var source: String
  var count: Int
  var compact = false
  var initialProgram: String? = nil
  var focused = false
  private struct PreviewInput: Equatable {
    let source: String
    let count: Int
    let initialProgram: String?
  }

  @State private var simulator: LEDPreview?
  @State private var start: CFTimeInterval
  @State private var error: String?
  init(
    source: String, count: Int, compact: Bool = false, initialProgram: String? = nil,
    focused: Bool = false
  ) {
    self.source = source
    self.count = count
    self.compact = compact
    self.initialProgram = initialProgram
    self.focused = focused
    _start = State(initialValue: CACurrentMediaTime())
  }
  var minimumFrameInterval: TimeInterval {
    // Keep the grid cheaper than a single live preview; the device engine runs at 60 Hz.
    compact && !focused ? 1.0 / 30 : 1.0 / 60
  }
  var body: some View {
    VStack(alignment: .leading) {
      TimelineView(.animation(minimumInterval: minimumFrameInterval, paused: simulator == nil)) {
        _ in
        let rgb =
          simulator?.frame(milliseconds: Int(max(0, CACurrentMediaTime() - start) * 1000)) ?? []
        HStack(spacing: compact ? 4 : 6) {
          ForEach(0..<count, id: \.self) { index in
            let i = index * 3
            let color =
              rgb.count > i + 2
              ? Color(
                red: Double(rgb[i]) / 255, green: Double(rgb[i + 1]) / 255,
                blue: Double(rgb[i + 2]) / 255) : Color.black
            RoundedRectangle(cornerRadius: compact ? 3 : 5).fill(color)
              .overlay(
                RoundedRectangle(cornerRadius: compact ? 3 : 5).stroke(
                  .white.opacity(0.15), lineWidth: 1)
              )
              .shadow(color: color.opacity(0.55), radius: compact ? 3 : 5)
              .frame(width: compact ? 15 : 28, height: compact ? 11 : 19)
          }
        }.padding(.horizontal, compact ? 10 : 16).padding(.vertical, compact ? 8 : 12).background(
          Color(red: 0.055, green: 0.073, blue: 0.085),
          in: RoundedRectangle(cornerRadius: compact ? 7 : 10))
      }
      if let error { Text(error).font(.caption).foregroundStyle(.red) }
    }.task(id: PreviewInput(source: source, count: count, initialProgram: initialProgram)) {
      do {
        simulator = try LEDPreview(program: source, count: count, initialProgram: initialProgram)
        start = CACurrentMediaTime()
        error = nil
      } catch {
        simulator = nil
        self.error = error.localizedDescription
      }
    }.accessibilityLabel("LED animation preview")
  }
}
