import AppKit
import SwiftUI
import LeylineModel

@MainActor
final class ResidentSettingsPanel {
    private var panel: NSPanel?
    func show() {
        if let panel, panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
        } else {
            let host = NSHostingController(rootView: ResidentSettingsView())
            let window = NSPanel(contentViewController: host)
            window.styleMask = [.titled, .closable]
            window.title = "Leyline Settings"
            window.hidesOnDeactivate = false
            window.isReleasedWhenClosed = false
            window.center()
            panel = window
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct ResidentSettingsView: View {
    @State private var input = InputPreferences()
    @State private var original: JSONObject?
    @State private var borders: JSONObject?
    @State private var palette = BorderPalette.configurationDefaults
    @State private var appearance = false
    @State private var message = ""
    private let inputPath = ResidentLayout.preferences(config: ResidentPaths.config())
    private let borderPath = ResidentLayout.borders(config: ResidentPaths.config())

    var body: some View {
        VStack(spacing: 12) {
            Picker("Settings", selection: $appearance) {
                Text("Shortcuts & Behavior").tag(false)
                Text("Appearance").tag(true)
            }.labelsHidden().pickerStyle(.segmented).frame(width: 320)
            Group {
                if appearance { colors }
                else { shortcuts }
            }.formStyle(.grouped)
            HStack {
                Button("Defaults") {
                    if appearance { palette = BorderPalette.configurationDefaults }
                    else { input = InputPreferences() }
                    message = "Apply to save defaults."
                }
                Spacer()
                Text(feedback).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                Button("Revert") { reload() }
                Button("Apply") { apply() }.keyboardShortcut(.defaultAction)
                    .disabled(appearance ? borders == nil : original == nil || !input.valid)
            }.padding(.horizontal, 18)
        }
        .padding(.vertical, 16).frame(width: 560, height: 610)
        .onAppear { reload(false); reload(true) }
        .onChange(of: appearance) { message = "" }
    }

    private var feedback: String {
        if appearance && borders == nil { return "Check borders.json, then click Revert." }
        if !appearance && original == nil { return "Check preferences.json, then click Revert." }
        if !appearance && !input.valid { return "Use a different letter for each shortcut." }
        return message
    }

    private var shortcuts: some View {
        Form {
            Section("Window edges") {
                Toggle("Tile neighbors while dragging", isOn: $input.tile)
                Toggle("Learn minimum sizes when pushing past a limit", isOn: $input.learn)
                    .disabled(!input.tile)
            }
            Section {
                Picker("Shortcut modifiers", selection: $input.modifier) {
                    ForEach(InputPreferences.names.indices, id: \.self) { i in
                        Text(InputPreferences.names[i]).tag(i)
                    }
                }
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 9) {
                    ForEach(InputPreferences.roles.indices, id: \.self) { i in
                        HStack {
                            Text(InputPreferences.roles[i])
                            Spacer()
                            if i == 10 { Text("⌃⌥").foregroundStyle(.secondary) }
                            Picker(InputPreferences.roles[i], selection: $input.keys[i]) {
                                ForEach(InputPreferences.alphabet, id: \.self) { key in
                                    Text(key.uppercased()).tag(key)
                                }
                            }.labelsHidden().frame(width: 60)
                        }.padding(.horizontal, 6)
                    }
                }
            } header: { Text("Shortcuts") } footer: {
                Text("Uses US key positions. Restart always uses Control and Option. Unmodified keys in Move and Resize stay the same.")
            }
        }
    }

    private func tint(_ role: BorderRole) -> Binding<Color> {
        Binding(get: {
            let hex = BorderPalette.color(role, store: .object(palette))
            let value = UInt32(hex.dropFirst(2), radix: 16) ?? 0
            func channel(_ shift: Int) -> Double { Double(value >> shift & 255) / 255 }
            return Color(.sRGB, red: channel(16), green: channel(8), blue: channel(0), opacity: channel(24))
        }, set: { color in
            guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
            var map = palette["colors"]?.objectValue ?? [:]
            let components = [rgb.alphaComponent, rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
            map[role.rawValue] = .string("0x" + components.map {
                String(format: "%02x", Int((min(1, max(0, $0)) * 255).rounded()))
            }.joined())
            palette["colors"] = .object(map)
        })
    }

    private var colors: some View {
        let radius = Binding(get: { BorderPalette.radius(store: .object(palette)) },
                             set: { palette["border_radius"] = .int(Int64($0)) })
        return Form {
            Section {
                HStack {
                    RoundedRectangle(cornerRadius: CGFloat(radius.wrappedValue))
                        .strokeBorder(tint(.focus).wrappedValue, lineWidth: 1)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: CGFloat(radius.wrappedValue)))
                        .frame(width: 96, height: 62).accessibilityLabel("Focus border preview")
                    Stepper("Corner radius  \(radius.wrappedValue) pt", value: radius, in: 0...512)
                }
            }
            Section("Border colors") {
                ColorPicker("Focused window", selection: tint(.focus))
                ColorPicker("Resize", selection: tint(.resizing))
                ColorPicker("Moving window", selection: tint(.moved))
                ColorPicker("Move destination", selection: tint(.moveTo))
                ColorPicker("Drop edge", selection: tint(.dropEdge))
            }
        }
    }

    private func reload(_ tab: Bool? = nil) {
        message = ""
        if tab ?? appearance {
            borders = PreferenceFile.read(borderPath)
            palette = borders ?? BorderPalette.configurationDefaults
            if let radius = palette["border_radius"], !(radius.intValue.map { (0...512).contains($0) } ?? false) {
                palette["border_radius"] = .int(Int64(BorderPalette.defaultRadius))
                message = "Invalid radius. Apply to repair."
            }
        } else {
            original = PreferenceFile.read(inputPath)
            if let parsed = original.flatMap({ InputPreferences($0) }) { input = parsed }
            else { original = nil }
        }
    }

    private func apply() {
        do {
            if appearance, let borders {
                let current = borders["colors"]?.objectValue ?? [:]
                let values = current.merging(palette["colors"]?.objectValue ?? [:])
                let updated = borders.merging(["colors": .object(values),
                    "border_radius": .int(Int64(BorderPalette.radius(store: .object(palette))))])
                try PreferenceFile.save(updated, over: borders, at: borderPath)
                self.borders = updated
            } else if !appearance, let original, input.valid {
                let updated = original.merging(input.fields)
                try PreferenceFile.save(updated, over: original, at: inputPath)
                self.original = updated
            } else { return }
            message = "Saved"
        } catch { message = "File changed or unavailable. Revert to reload." }
    }
}
