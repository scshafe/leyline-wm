import AppKit
import SwiftUI
import LeylineModel

extension Notification.Name {
    static let leylineAppearanceChanged = Notification.Name("LeylineAppearanceChanged")
}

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
        .onReceive(NotificationCenter.default.publisher(for: .leylineAppearanceChanged)) { _ in
            if borders == nil || borders == palette { reload(true) }
            else if PreferenceFile.read(borderPath) != borders { message = "File changed. Revert to reload." }
        }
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

    private func points(_ field: BorderGeometry.Field) -> Binding<Int> {
        Binding(get: { Int(palette[field.rawValue]?.intValue ?? 1) },
                set: { palette[field.rawValue] = .int(Int64($0)) })
    }

    private func adjustment(_ title: String, _ field: BorderGeometry.Field) -> some View {
        let value = points(field)
        return HStack {
            Text(title).frame(width: 132, alignment: .leading)
            Slider(value: Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Int($0.rounded()) }),
                   in: 0...Double(field.range.upperBound), step: 1)
                .accessibilityLabel(title).accessibilityValue("\(value.wrappedValue) points")
            Text("\(value.wrappedValue) pt").monospacedDigit().frame(width: 54, alignment: .trailing)
            Stepper(title, value: value, in: field.range).labelsHidden()
        }
    }

    private var preview: some View {
        let geometry = BorderGeometry(store: .object(palette)) ?? .defaults
        let focusColor = tint(.focus).wrappedValue
        let radius = CGFloat(BorderPalette.radius(store: .object(palette)))
        return Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            context.fill(Path(bounds), with: .linearGradient(Gradient(colors: [
                Color(red: 0.09, green: 0.22, blue: 0.38), Color(red: 0.14, green: 0.50, blue: 0.53)
            ]), startPoint: .zero, endPoint: CGPoint(x: size.width, y: size.height)))
            let scale = min(1, size.height / CGFloat(2 * geometry.margin + 60))
            context.scaleBy(x: scale, y: scale)
            let screen = Frame(x: 0, y: 0, w: size.width / scale, h: size.height / scale)
            guard let canvas = Geometry.inset(screen, by: Double(geometry.margin)) else { return }
            for i in 0...1 {
                let half = Frame(x: canvas.x + Double(i) * canvas.w / 2, y: canvas.y, w: canvas.w / 2, h: canvas.h)
                let tile = Arrangement.insetInterior(half, canvas, Double(geometry.gap))
                let rect = CGRect(x: tile.x, y: tile.y, width: tile.w, height: tile.h)
                context.fill(Path(roundedRect: rect, cornerRadius: radius), with: .color(.white.opacity(i == 0 ? 0.96 : 0.72)))
                if i == 0 && geometry.thickness > 0 {
                    let frame = geometry.envelope(for: tile, on: screen)
                    let width = CGFloat(geometry.thickness)
                    let path = CGRect(x: frame.x, y: frame.y, width: frame.w, height: frame.h)
                        .insetBy(dx: width / 2, dy: width / 2)
                    context.stroke(Path(roundedRect: path, cornerRadius: radius), with: .color(focusColor), lineWidth: width)
                }
            }
        }.frame(height: 90).clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("Two tiles with the left window focused")
        .accessibilityValue("Border \(geometry.thickness), window spacing \(geometry.gap), screen edges \(geometry.margin) points")
    }

    private var colors: some View {
        let radius = Binding(get: { BorderPalette.radius(store: .object(palette)) },
                             set: { palette["border_radius"] = .int(Int64($0)) })
        return Form {
            Section {
                preview
                adjustment("Border thickness", .thickness)
                adjustment("Window spacing", .gap)
                adjustment("Screen edges", .margin)
                Stepper("Corner radius  \(radius.wrappedValue) pt", value: radius, in: 0...512)
            } header: {
                HStack {
                    Text("Window layout")
                    Spacer()
                    Button("Island preset") {
                        points(.thickness).wrappedValue = 2
                        points(.gap).wrappedValue = 12
                        points(.margin).wrappedValue = 12
                        message = "Apply to use this layout."
                    }.buttonStyle(.link)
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
            for field in BorderGeometry.Field.allCases {
                if let raw = palette[field.rawValue], !(raw.intValue.map { field.range.contains(Int($0)) } ?? false) {
                    palette[field.rawValue] = BorderGeometry.defaults.fields[field.rawValue]
                    message = "Invalid spacing. Apply to repair."
                }
            }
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
                guard let geometry = BorderGeometry(store: .object(palette)) else { return }
                let updated = borders.merging(geometry.fields).merging(["colors": .object(values),
                    "border_radius": .int(Int64(BorderPalette.radius(store: .object(palette))))])
                try PreferenceFile.save(updated, over: borders, at: borderPath)
                self.borders = updated
                palette = updated
            } else if !appearance, let original, input.valid {
                let updated = original.merging(input.fields)
                try PreferenceFile.save(updated, over: original, at: inputPath)
                self.original = updated
            } else { return }
            message = "Saved"
        } catch { message = "File changed or unavailable. Revert to reload." }
    }
}
