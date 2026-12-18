import AppKit

/// A machine saved under a name, as ../MacXT's My Machines: the ROM, disks, NVRAM file and
/// every setting of the menus and toolbar (`LaunchSettings`). Machine ▸ My Machines lists
/// them; choosing one makes it the set-up for the next Start.
struct SavedMachine: Codable, Equatable {
    var name: String
    var settings: LaunchSettings

    /// What the machine is, for the Manage Machines list.
    var summary: String {
        let disk = settings.disk.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "no hard disk"
        let card = settings.other["--video-card"] ?? "mach64"
        return "\(disk) · \(card) · \(settings.cpuSpeed)× · \(settings.ramMiB) MB"
    }
}

/// The saved machines and which of them is in use, in the user defaults.
enum MachineStore {
    private static let machinesKey = "Machines", currentKey = "CurrentMachine"

    static var machines: [SavedMachine] {
        get {
            UserDefaults.standard.data(forKey: machinesKey)
                .flatMap { try? JSONDecoder().decode([SavedMachine].self, from: $0) } ?? []
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: machinesKey) }
        }
    }

    /// The name of the saved machine last chosen or saved, until another setting is changed.
    static var current: String? {
        get { UserDefaults.standard.string(forKey: currentKey) }
        set { UserDefaults.standard.set(newValue, forKey: currentKey) }
    }

    static func tidy(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Save `settings` as `name`, replacing a machine of that name.
    static func save(_ settings: LaunchSettings, as raw: String) {
        guard let name = tidy(raw) else { return }
        let entry = SavedMachine(name: name, settings: settings.absolutePaths)
        var all = machines
        if let slot = all.firstIndex(where: { $0.name == name }) { all[slot] = entry } else { all.append(entry) }
        machines = all
        current = name
    }

    /// False if the new name is empty or taken.
    @discardableResult
    static func rename(_ old: String, to raw: String) -> Bool {
        guard let name = tidy(raw), name == old || machines.allSatisfy({ $0.name != name }),
              let slot = machines.firstIndex(where: { $0.name == old }) else { return false }
        var all = machines
        all[slot].name = name
        machines = all
        if current == old { current = name }
        return true
    }

    static func delete(_ name: String) {
        machines.removeAll { $0.name == name }
        if current == name { current = nil }
    }
}

/// Machine ▸ Manage Machines…: rename (Return in the name field) and delete saved machines.
@MainActor
final class MachineManager: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private let rows = NSStackView()
    /// Called after a rename or a delete, so the menus show the change.
    var changed: () -> Void = {}

    func show() {
        if panel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 200),
                                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            panel.title = "My Machines"
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            rows.orientation = .vertical
            rows.alignment = .leading
            rows.spacing = 8
            let hint = NSTextField(labelWithString: "Press Return in a name to rename it. Choosing a machine in Machine ▸ My Machines applies it on the next Start.")
            hint.textColor = .secondaryLabelColor
            hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            hint.lineBreakMode = .byWordWrapping
            hint.preferredMaxLayoutWidth = 520
            let done = NSButton(title: "Done", target: self, action: #selector(close))
            done.keyEquivalent = "\u{1b}"
            let footer = NSStackView(views: [hint, done])
            footer.alignment = .top
            let content = NSStackView(views: [rows, footer])
            content.orientation = .vertical
            content.alignment = .leading
            content.spacing = 14
            content.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
            panel.contentView = content
            self.panel = panel
        }
        reload()
        panel?.center()
        panel?.makeKeyAndOrderFront(nil)
    }

    private func reload() {
        rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let machines = MachineStore.machines
        if machines.isEmpty {
            let none = NSTextField(labelWithString: "No machines are saved. Use Machine ▸ My Machines ▸ Save Current as….")
            none.textColor = .secondaryLabelColor
            rows.addArrangedSubview(none)
        }
        for machine in machines {
            let name = NSTextField(string: machine.name)
            name.identifier = NSUserInterfaceItemIdentifier(machine.name)
            name.target = self
            name.action = #selector(rename(_:))
            name.widthAnchor.constraint(equalToConstant: 200).isActive = true
            let summary = NSTextField(labelWithString: machine.summary)
            summary.textColor = .secondaryLabelColor
            summary.lineBreakMode = .byTruncatingMiddle
            summary.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
            let delete = NSButton(title: "Delete", target: self, action: #selector(delete(_:)))
            delete.identifier = NSUserInterfaceItemIdentifier(machine.name)
            rows.addArrangedSubview(NSStackView(views: [name, summary, delete]))
        }
        panel?.setContentSize(panel?.contentView?.fittingSize ?? .zero)
    }

    @objc private func rename(_ sender: NSTextField) {
        guard let old = sender.identifier?.rawValue else { return }
        if MachineStore.rename(old, to: sender.stringValue) {
            changed()
            reload()
        } else {
            NSSound.beep()
            sender.stringValue = old
        }
    }

    @objc private func delete(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue else { return }
        let alert = NSAlert()
        alert.messageText = "Delete “\(name)”?"
        alert.informativeText = "Only the saved settings are deleted. Its disk, NVRAM and ROM files are left where they are."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        MachineStore.delete(name)
        changed()
        reload()
    }

    @objc private func close() { panel?.close() }
}
