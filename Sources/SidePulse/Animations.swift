import AppKit
import PulseCore
import SwiftUI

struct Animations: View {
  @EnvironmentObject var model: Dashboard
  var selectImportURL: (NSOpenPanel) -> URL? = { $0.runModal() == .OK ? $0.url : nil }
  var selectExportURL: (NSSavePanel) -> URL? = { $0.runModal() == .OK ? $0.url : nil }
  @State private var count = 8
  @State private var profileName = ""
  @State private var namingProfile = false
  private let states: [Mode] = [
    .working, .tool, .progress, .waiting, .blocked, .done, .idle, .unknown,
  ]
  private var profile: String { model.settings["swift_profile"] as? String ?? "current" }
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 12) {
          Picker(
            "Profile",
            selection: Binding(
              get: { profile },
              set: { model.setProfile($0) }
            )
          ) {
            Text("Current").tag("current")
            let saved = model.settings["agent_animation_profiles"] as? [String: JSONObject] ?? [:]
            ForEach(
              saved.keys.sorted().filter { !["cyan", "ember", "purple"].contains($0) }, id: \.self
            ) { key in
              Text(saved[key]?["name"] as? String ?? key).tag(key)
            }
            ForEach(["cyan", "ember", "purple"], id: \.self) { Text($0.capitalized).tag($0) }
          }.frame(maxWidth: 280).accessibilityIdentifier("animation-profile")
          Spacer(minLength: 8)
          Picker("Preview device", selection: $count) {
            Text("Pro · 8").tag(8)
            Text("Dot · 2").tag(2)
          }.labelsHidden().pickerStyle(.segmented).frame(width: 145)
        }
        HStack(spacing: 10) {
          Text("All eight states").font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button("Import…") { importProfile() }
          Button("Export…") { exportProfile() }
          Button("Save as…") { namingProfile = true }
            .popover(isPresented: $namingProfile) {
              VStack(alignment: .leading, spacing: 12) {
                Text("Save animation profile").font(.headline)
                TextField("New profile name", text: $profileName)
                  .textFieldStyle(.roundedBorder).accessibilityIdentifier("profile-name")
                HStack {
                  Spacer()
                  Button("Cancel") { namingProfile = false }
                  Button("Save profile") {
                    do {
                      try Profiles.save(name: profileName)
                      profileName = ""
                      namingProfile = false
                      model.refresh()
                    } catch { model.problem = error.localizedDescription }
                  }.disabled(profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
                }
              }.padding(18).frame(width: 280)
            }
          Button {
            deleteProfile()
          } label: {
            Image(systemName: "trash")
          }
          .accessibilityLabel("Delete profile").help("Delete this saved profile")
          .disabled(!profile.hasPrefix("profile:"))
        }.controlSize(.small)
        Text("Global animations").font(.headline)
        Text(
          "Outputs use these animations unless assigned a profile below. Save a profile here, then choose it for an output."
        )
        .font(.caption).foregroundStyle(.secondary)
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
          ForEach(states, id: \.self) { AnimationCard(mode: $0, count: count) }
        }
        OutputProfileSettings()
      }.padding(16).frame(maxWidth: 900, alignment: .leading).frame(
        maxWidth: .infinity, alignment: .topLeading)
    }
  }
  private func importProfile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    if let url = selectImportURL(panel) {
      do {
        try Profiles.load(from: url)
        model.refresh()
      } catch { model.problem = error.localizedDescription }
    }
  }
  private func exportProfile() {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "SidePulse Profile.json"
    if let url = selectExportURL(panel) {
      do { try Profiles.export(to: url) } catch { model.problem = error.localizedDescription }
    }
  }
  private func deleteProfile() {
    do {
      try Profiles.delete(profile)
      model.refresh()
    } catch { model.problem = error.localizedDescription }
  }
}

private struct AnimationCard: View {
  @EnvironmentObject var model: Dashboard
  let mode: Mode
  let count: Int
  @State private var editing: Bool
  @State private var draft: String
  @State private var animationName: String
  @State private var libraryID: String?
  init(mode: Mode, count: Int) {
    self.mode = mode
    self.count = count
    _editing = State(initialValue: false)
    _draft = State(initialValue: "")
    _animationName = State(initialValue: "")
  }
  private var program: String {
    Programs.preview { try Programs.program(mode, count: count, settings: model.settings) }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      HStack {
        Text(mode.label).font(.system(size: 13, weight: .semibold)).lineLimit(1)
        Spacer(minLength: 4)
        Button("Edit") {
          draft = program
          let entry = (model.settings["agent_animations"] as? [String: JSONObject])?[mode.rawValue]
          let id = entry?["style"] as? String
          let custom = model.settings["custom_agent_animations"] as? [String: JSONObject] ?? [:]
          libraryID = id.flatMap { custom[$0] == nil ? nil : $0 }
          animationName = libraryID.flatMap { custom[$0]?["name"] as? String } ?? ""
          editing = true
        }
        .buttonStyle(.borderless).font(.caption)
        .accessibilityIdentifier("edit-" + mode.rawValue)
        .popover(isPresented: $editing, arrowEdge: .trailing) {
          VStack(alignment: .leading, spacing: 14) {
            Text(mode.label + " animation").font(.headline)
            ProgramEditor(source: $draft, count: count)
            HStack {
              TextField("Reusable animation name", text: $animationName).textFieldStyle(
                .roundedBorder)
              Button(libraryID == nil ? "Save to library" : "Update library animation") {
                do {
                  libraryID = try Settings.saveAnimation(
                    name: animationName, program: draft, count: count, replacing: libraryID)
                  model.refresh()
                } catch { model.problem = error.localizedDescription }
              }.disabled(animationName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
              if libraryID != nil {
                Button("Save as new") { libraryID = nil }
              }
            }
            HStack {
              Menu("Load preset") {
                let custom =
                  model.settings["custom_agent_animations"] as? [String: JSONObject] ?? [:]
                ForEach(custom.keys.sorted(), id: \.self) { id in
                  Button(custom[id]?["name"] as? String ?? id) {
                    draft = custom[id]?["program"] as? String ?? draft
                    libraryID = id
                    animationName = custom[id]?["name"] as? String ?? id
                  }
                }
                Divider()
                ForEach(Programs.animationNames, id: \.self) { name in
                  Button(name) {
                    draft = Programs.preview(fallback: draft) {
                      try Programs.preset(name, count: count)
                    }
                    libraryID = nil
                    animationName = ""
                  }
                }
              }
              .accessibilityIdentifier("load-animation-preset")
              DevicePreviewMenu(source: draft)
              Spacer()
              Button("Cancel") { editing = false }
              Button("Save animation") {
                do {
                  try Settings.setAnimation(
                    mode, program: draft, count: count, libraryID: libraryID)
                  model.refresh()
                  editing = false
                } catch { model.problem = error.localizedDescription }
              }.keyboardShortcut(.defaultAction)
            }.controlSize(.small)
          }.padding(18).frame(width: 470)
        }
      }
      LightBar(source: editing ? draft : program, count: count, compact: true)
        .accessibilityIdentifier("preview-" + mode.rawValue)
    }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
      .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
      .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.07)))
  }
}

struct ProgramEditor: View {
  @Binding var source: String
  let count: Int
  var initialProgram: String? = nil
  @State private var replay: UUID
  init(source: Binding<String>, count: Int, initialProgram: String? = nil) {
    _source = source
    self.count = count
    self.initialProgram = initialProgram
    _replay = State(initialValue: UUID())
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        LightBar(
          source: source, count: count, compact: true, initialProgram: initialProgram, focused: true
        ).id(replay)
        Spacer()
        Button {
          replay = UUID()
        } label: {
          Label("Replay", systemImage: "arrow.clockwise")
        }
        .buttonStyle(.borderless).font(.caption)
      }
      TextEditor(text: $source).font(.system(size: 12, design: .monospaced))
        .scrollContentBackground(.hidden).padding(6).frame(height: 120)
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.1)))
        .accessibilityIdentifier("animation-program")
      Text("\(source.utf8.count) / 512 bytes").font(.caption2).monospacedDigit()
        .foregroundStyle(source.utf8.count > 512 ? .red : .secondary)
    }
  }
}

struct DevicePreviewMenu: View {
  @EnvironmentObject var model: Dashboard
  let source: String
  var body: some View {
    let phones = (try? Bridge.phones()) ?? []
    Menu("Show on device") {
      ForEach(model.devices) { device in
        Button(device.name) { model.preview(source, on: device) }
      }
      ForEach(phones, id: \.id) { phone in
        Button(phone.name) { Task { await model.preview(source, on: phone) } }
      }
    }.disabled(
      (model.devices.isEmpty && phones.isEmpty)
        || (model.legacy && !model.serviceRunning))
  }
}

/// Profile assignment is separate from the global editor, so choosing an output never changes it.
struct OutputProfileSettings: View {
  @EnvironmentObject var model: Dashboard
  var body: some View {
    GroupBox("Output profiles") {
      VStack(alignment: .leading, spacing: 12) {
        ForEach(OutputProfiles.Target.allCases) { target in
          OutputProfilePicker(target: target)
        }
        Toggle(
          "Show Notch only when attention is needed",
          isOn: Binding(
            get: { model.settings["notch_attention_only"] as? Bool ?? false },
            set: { value in model.change { $0["notch_attention_only"] = value } }
          )
        ).accessibilityIdentifier("notch-attention-only")
        Text(
          "Needs input and Blocked show the Notch. Other states hide it, including battery previews. Manual display stays hidden."
        )
        .font(.caption).foregroundStyle(.secondary)
      }.padding(6)
    }
  }
}

struct OutputProfilePicker: View {
  @EnvironmentObject var model: Dashboard
  let target: OutputProfiles.Target
  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      Picker(
        target.rawValue,
        selection: Binding(
          get: { OutputProfiles.selection(for: target, settings: model.settings) },
          set: { selection in
            do {
              try OutputProfiles.select(selection, for: target)
              model.refresh()
            } catch { model.problem = error.localizedDescription }
          }
        )
      ) {
        Text("Use global animations").tag("global")
        ForEach(["cyan", "ember", "purple"], id: \.self) { Text($0.capitalized).tag($0) }
        let saved = model.settings["agent_animation_profiles"] as? [String: JSONObject] ?? [:]
        ForEach(
          saved.keys.sorted().filter { !["cyan", "ember", "purple"].contains($0) }, id: \.self
        ) { id in
          Text(saved[id]?["name"] as? String ?? id).tag(id)
        }
        let selection = OutputProfiles.selection(for: target, settings: model.settings)
        if selection != "global" && !["cyan", "ember", "purple"].contains(selection)
          && saved[selection] == nil
        {
          Text("Unavailable profile (using fallback)").tag(selection)
        }
      }.accessibilityIdentifier("output-profile-" + target.id)
      Text(target.detail).font(.caption).foregroundStyle(.secondary)
    }
  }
}
