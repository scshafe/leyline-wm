import AppKit
import ApplicationServices
import LeylineModel
#if LEYLINE_UPDATER
import Sparkle
#endif

/// @canonical resident_setup -- only the resident checks its own grants. Opening
/// System Settings is explicit. This window never grants access or records titles.
@MainActor
final class ResidentSetup: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private let access = NSTextField(labelWithString: "")
    private let input = NSTextField(labelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private var latestState = ResidentControlsState()
    private let advice = NSTextField(wrappingLabelWithString: "")
    private var presented = false
    private var reason: String?
    private var lastStatus = "Starting"
    private var lastRevision: UInt64 = 0
    private var tapReady = false
    private let restart: @Sendable (ResidentLifecycleAction) -> Void
    #if LEYLINE_UPDATER
    private var updates: SPUStandardUpdaterController?
    #endif

    init(restart: @escaping @Sendable (ResidentLifecycleAction) -> Void) {
        self.restart = restart
    }

    func addMenuItems(to menu: NSMenu) {
        func add(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Support"))
        add("Permissions and Diagnostics…", #selector(show))
        menu.items.last?.image = NSImage(systemSymbolName: "stethoscope", accessibilityDescription: nil)
        #if LEYLINE_UPDATER
        if Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil {
            updates = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
            add("Check for Updates…", #selector(check))
            add("Automatically Check for Updates", #selector(toggleUpdates))
        }
        #endif
        if FileManager.default.fileExists(atPath: recovery.path) { add("Open Leyline Recovery", #selector(openRecovery)) }
    }

    private var recovery: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Leyline Recovery.app")
    }

    @objc private func openRecovery() { NSWorkspace.shared.open(recovery) }

    #if LEYLINE_UPDATER
    @objc private func check(_ sender: NSMenuItem) { updates?.checkForUpdates(sender) }
    @objc private func toggleUpdates(_ sender: NSMenuItem) {
        updates?.updater.automaticallyChecksForUpdates.toggle()
        refreshMenu(sender.menu)
    }
    #endif

    func refreshMenu(_ menu: NSMenu?) {
        #if LEYLINE_UPDATER
        guard let updates else { return }
        menu?.items.first { $0.action == #selector(check) }?.isEnabled = updates.updater.canCheckForUpdates
        menu?.items.first { $0.action == #selector(toggleUpdates) }?.state =
            updates.updater.automaticallyChecksForUpdates ? .on : .off
        #endif
    }

    nonisolated static func needsHelp(_ reason: String?) -> Bool {
        guard let reason else { return false }
        return ["resident_input_unavailable", "input_monitoring_permission_or_tap_unavailable",
                "ax_untrusted", "accessibility_permission_denied", "ax_trust_unavailable"].contains(reason)
    }

    func receive(state: ResidentControlsState, inputReady: Bool) {
        latestState = state
        lastRevision = state.revision
        reason = state.unavailableReason
        lastStatus = state.status
        tapReady = inputReady
        if !presented, state.desiredRunning == true, Self.needsHelp(reason),
           !UserDefaults.standard.bool(forKey: "LeylineSetupPresented") {
            UserDefaults.standard.set(true, forKey: "LeylineSetupPresented")
            show()
        } else if panel?.isVisible == true { refresh() }
    }

    @objc private func show() {
        presented = true
        if panel == nil { panel = makePanel() }
        refresh()
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowDidBecomeKey(_ notification: Notification) { refresh() }

    @objc private func refresh() {
        advice.stringValue = latestState.tilingAdvice
        let trusted = AXIsProcessTrusted()
        access.stringValue = trusted ? "Allowed" : "Needs access"
        access.textColor = trusted ? .systemGreen : .labelColor
        input.stringValue = tapReady ? "Active" : CGPreflightListenEventAccess() ? "Check again after restart" : "Needs access"
        input.textColor = tapReady ? .systemGreen : .labelColor
        status.stringValue = [lastStatus, reason.map(ResidentControlsState.humanReason)].compactMap { $0 }.joined(separator: " · ")
    }

    @objc private func openSettings(_ sender: NSButton) {
        let pane = sender.tag == 0 ? "Privacy_Accessibility" : "Privacy_ListenEvent"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) {
            NSWorkspace.shared.open(url)
        }
    }
    @objc private func reveal() { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
    @objc private func restartNow() { restart(.restart) }
    @objc private func copyReport() {
        refresh()
        let report = ["Leyline " + ResidentVersion.current, ProcessInfo.processInfo.operatingSystemVersionString,
            status.stringValue, "Accessibility " + access.stringValue, "Input Monitoring " + input.stringValue,
            "Revision " + String(lastRevision)].joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
    }

    private func makePanel() -> NSPanel {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Leyline " + ResidentVersion.current
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 13
        func text(_ message: String, bold: Bool = false) {
            let field = NSTextField(wrappingLabelWithString: message)
            field.preferredMaxLayoutWidth = 460
            field.font = bold ? .boldSystemFont(ofSize: 19) : .systemFont(ofSize: 13)
            field.textColor = bold ? .labelColor : .secondaryLabelColor
            stack.addArrangedSubview(field)
            field.widthAnchor.constraint(equalToConstant: 460).isActive = true
        }
        text("Window management", bold: true)
        status.preferredMaxLayoutWidth = 460
        stack.addArrangedSubview(status)
        advice.preferredMaxLayoutWidth = 460
        advice.textColor = .secondaryLabelColor
        stack.addArrangedSubview(advice)
        advice.widthAnchor.constraint(equalToConstant: 460).isActive = true
        advice.heightAnchor.constraint(equalToConstant: 96).isActive = true
        advice.maximumNumberOfLines = 6
        text("Permissions", bold: true)
        for (tag, title, detail, label) in [(0, "Accessibility", "Read, move and resize windows on enabled Spaces.", access),
            (1, "Input Monitoring", "Recognize keyboard shortcuts and window edge drags.", input)] {
            let button = NSButton(title: "Open " + title, target: self, action: #selector(openSettings))
            button.tag = tag
            let row = NSStackView(views: [button, label])
            row.spacing = 12
            stack.addArrangedSubview(row)
            text(detail)
        }
        text("Enable Leyline in both lists. If a previous copy is still listed, remove it and add this copy. Return here to check access.")
        let buttons = NSStackView(views: [NSButton(title: "Show in Finder", target: self, action: #selector(reveal)),
            NSButton(title: "Copy Diagnostics", target: self, action: #selector(copyReport)),
            NSButton(title: "Restart Leyline", target: self, action: #selector(restartNow))])
        stack.addArrangedSubview(buttons)
        text("Diagnostics omit window titles, user names and file paths.")
        let content = window.contentView!
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 26),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -26)])
        window.setContentSize(NSSize(width: 512, height: stack.fittingSize.height + 48))
        window.center()
        return window
    }
}

@MainActor
func launchResidentApplication() -> Int32 {
    let app = Bundle.main.bundleURL
    func alert(_ title: String, _ message: String, confirm: Bool = false) -> Bool {
        let application = NSApplication.shared
        application.activate(ignoringOtherApps: true)
        let dialog = NSAlert()
        dialog.messageText = title
        dialog.informativeText = message
        dialog.addButton(withTitle: confirm ? "Update and Start" : "OK")
        if confirm { dialog.addButton(withTitle: "Cancel") }
        return dialog.runModal() == .alertFirstButtonReturn
    }
    if Bundle.main.bundleIdentifier == "org.leyline.preview" {
        _ = alert("Leyline Preview", "This test build cannot install the background service.")
        return 0
    }
    if app.path.contains("/AppTranslocation/") || (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true {
        _ = alert("Move Leyline to Applications", "Drag Leyline into Applications, then open the installed copy.")
        return ResidentExitCode.refused
    }
    do {
        var options = try ResidentInstallation.parse(["install", "--start"])
        do {
            _ = try ResidentInstallation.perform(options)
        } catch let error as ResidentInstallationError where error.code == "INSTALL.UPDATE_REQUIRED" {
            guard alert("Switch to this copy of Leyline?", "Use " + app.path + " at login. Your settings and saved layouts will be preserved.", confirm: true) else { return 0 }
            options.update = true
            _ = try ResidentInstallation.perform(options)
        }
        return 0
    } catch {
        _ = alert("Leyline couldn’t start", (error as? ResidentInstallationError)?.message ?? error.localizedDescription)
        return ResidentExitCode.refused
    }
}
