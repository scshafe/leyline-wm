// In-process AppKit status items. This surface is a revision projection and a
// command source; no world reads, subprocesses, or recurring state poll exist.
import AppKit
import Foundation
import LeylineModel

/// @canonical resident_controls -- one window-manager icon opens the menu for
/// focused-Space management. Global recovery is in that mouse-reachable
/// menu, independent of whether input, observers, or projections are running.
@MainActor
final class ResidentControls: NSObject, NSMenuDelegate {
    private let onToggleSpace: @Sendable (ResidentSpaceTarget) -> Void
    private let onLifecycle: @Sendable (ResidentLifecycleAction) -> Void
    private let onAction: @Sendable (ResidentMenuAction) -> Void
    private var state = ResidentControlsState()
    private let setup: ResidentSetup
    private var menuItem: NSStatusItem?
    private var displayedIcon: ResidentStatusIconState?
    private let preferences = ResidentSettingsPanel()
    private let menu = NSMenu(title: "Leyline")
    private let spaceMenuRow = NSMenuItem(title: "Space unavailable", action: nil, keyEquivalent: "")
    private let healthRow = NSMenuItem(title: "Starting", action: nil, keyEquivalent: "")
    private let setAsideRow = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let windowsRow = NSMenuItem(title: "Windows", action: nil, keyEquivalent: "")
    private let windowsMenu = NSMenu(title: "Windows")
    private var displayedWindows: [ResidentWindowMenuEntry] = []
    private let faultNotice = ResidentInputFaultNoticePresenter(makeSurface: { ResidentInputFaultPanel() })

    init(onToggleSpace: @escaping @Sendable (ResidentSpaceTarget) -> Void,
         onLifecycle: @escaping @Sendable (ResidentLifecycleAction) -> Void,
         onAction: @escaping @Sendable (ResidentMenuAction) -> Void = { _ in }) {
        self.onToggleSpace = onToggleSpace
        self.onLifecycle = onLifecycle
        setup = ResidentSetup(restart: onLifecycle)
        self.onAction = onAction
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(healthRow)
        setAsideRow.isEnabled = false; setAsideRow.isHidden = true
        spaceMenuRow.image = NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: nil)
        windowsRow.image = NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: nil)
        menu.addItem(setAsideRow)
        spaceMenuRow.target = self
        spaceMenuRow.action = #selector(toggleSpace)
        menu.addItem(spaceMenuRow)
        windowsMenu.autoenablesItems = false
        windowsRow.submenu = windowsMenu
        menu.addItem(windowsRow)
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Window management"))
        for (title, selector) in [("Start Leyline", #selector(startLeyline)),
                                  ("Stop Leyline", #selector(stopLeyline)),
                                  ("Restart Leyline", #selector(restartLeyline)),
                                  ("Reset Saved Layouts…", #selector(hardResetLeyline))] {
            let row = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            row.target = self
            menu.addItem(row)
        }
    }

    func start() {
        guard menuItem == nil else { return }
        let entry = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        entry.button?.title = ""
        entry.button?.setAccessibilityLabel("Open Leyline menu")
        entry.menu = menu
        setup.addMenuItems(to: menu)
        menuItem = entry
        render()
    }

    func receive(revision: UInt64, world: JSONValue, inputReady: Bool = false) {
        state.receive(revision: revision, world: world)
        if menuItem != nil { setup.receive(state: state, inputReady: inputReady) }
        render()
    }

    func receiveFaultRelease(_ event: ResidentInputFaultRelease, currentInputEpoch: String,
                             currentInputGeneration: UInt64) {
        faultNotice.receive(event, currentInputEpoch: currentInputEpoch, currentInputGeneration: currentInputGeneration)
    }

    func health() -> JSONObject {
        ["mounted": .bool(menuItem != nil), "revision": .int(Int64(state.revision)),
         "menu_tracking": .bool(state.menuTracking),
         "space_identity_available": .bool(state.currentTarget != nil),
         "window_entry_count": .int(Int64(state.windowEntries.count)),
         "menu_space_key": state.toggleTarget.map { .string($0.spaceKey) } ?? .null,
         "icon_state": .string(state.iconState.rawValue),
         "desired_running": state.desiredRunning.map(JSONValue.bool) ?? .null,
         "status_tooltip_enabled": .bool(menuItem?.button?.toolTip != nil),
         "status_item_count": .int(menuItem == nil ? 0 : 1),
         "unavailable_reason": state.unavailableReason.map(JSONValue.string) ?? .null,
         "set_aside_window_count": .int(Int64(state.setAsideWindows.count)),
         "global_recovery_reachable": .bool(menuItem != nil), "fault_notice": .object(faultNotice.health)]
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        state.menuWillOpen(); render()
        setup.refreshMenu(menu)
    }
    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        state.menuDidClose(); render()
    }

    @objc private func toggleSpace() {
        guard let target = state.toggleTarget else { NSSound.beep(); return }
        onToggleSpace(target)
    }
    @objc private func startLeyline() { onLifecycle(.start) }
    @objc private func stopLeyline() { onLifecycle(.stop) }
    @objc private func restartLeyline() { onLifecycle(.restart) }
    @objc private func showSettings() { preferences.show() }
    @objc private func hardResetLeyline() {
        let alert = NSAlert()
        alert.messageText = "Reset saved layouts?"
        alert.informativeText = "Leyline will archive its current layout history and rebuild the layout from open windows."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Reset Layouts").hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn { onLifecycle(.hardReset) }
    }
    @objc private func selectWindow(_ sender: NSMenuItem) {
        guard let id = (sender.representedObject as? NSNumber)?.int64Value,
              let action = state.selectionAction(windowID: id) else { NSSound.beep(); return }
        onAction(action)
    }
    private func render() {
        let target = state.toggleTarget
        let enabled = state.toggleManagementEnabled
        // Re-registering a status tooltip during focus changes can leave
        // AppKit's floating tooltip over the newly focused window.
        if let button = menuItem?.button, displayedIcon != state.iconState {
            displayedIcon = state.iconState
            button.image = ResidentStatusIcon.make(state.iconState)
            button.setAccessibilityLabel("Open Leyline menu, " + state.iconState.rawValue)
        }
        // Menu entries are frozen at open. Revalidate them only while
        // tracking and again at selection, never on unrelated closed frames.
        guard state.menuTracking else { return }
        let running = state.desiredRunning ?? state.globallyRunning
        menu.items.first { $0.action == #selector(startLeyline) }?.isHidden = running && state.globallyRunning
        menu.items.first { $0.action == #selector(stopLeyline) }?.isHidden = !running && !state.globallyRunning
        healthRow.image = NSImage(systemSymbolName: state.unavailableReason == nil ? "circle.fill" : "exclamationmark.triangle",
                                  accessibilityDescription: nil)
        healthRow.title = state.unavailableReason.map(ResidentControlsState.humanReason) ?? state.status
        healthRow.isEnabled = false
        setAsideRow.title = state.setAsideSummary ?? ""
        setAsideRow.isHidden = state.setAsideSummary == nil
        spaceMenuRow.title = target.map { _ in "Turn management \(enabled == true ? "off" : "on") on this Space" } ?? "Space unavailable"
        spaceMenuRow.isEnabled = target != nil
        if displayedWindows != state.windowEntries {
            displayedWindows = state.windowEntries
            windowsMenu.removeAllItems()
            for entry in displayedWindows {
                let row = NSMenuItem(title: entry.title + (entry.obscured ? " (obscured)" : ""),
                    action: #selector(selectWindow(_:)), keyEquivalent: "")
                row.target = self
                row.representedObject = NSNumber(value: entry.windowID)
                row.setAccessibilityLabel("Select " + entry.title + (entry.obscured ? ", obscured window" : ""))
                windowsMenu.addItem(row)
            }
            if displayedWindows.isEmpty {
                let row = NSMenuItem(title: "No managed windows on this Space", action: nil, keyEquivalent: "")
                row.isEnabled = false
                windowsMenu.addItem(row)
            }
        }
        for (index, entry) in displayedWindows.enumerated() {
            windowsMenu.item(at: index)?.isEnabled = state.selectionAction(windowID: entry.windowID) != nil
        }
        windowsRow.isEnabled = !displayedWindows.isEmpty
    }
}
