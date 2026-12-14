import AppKit
import BeigeBoxCore

@MainActor
final class MediaPatchesMenu: NSObject, NSMenuItemValidation {
    private var busy = false
    private let attach: (URL) -> Void
    private let releaseInput: () -> Void
    private let catalog: URL

    init(releaseInput: @escaping () -> Void, attach: @escaping (URL) -> Void) {
        self.releaseInput = releaseInput
        self.attach = attach
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("patches")
        if let bundled, FileManager.default.fileExists(atPath: bundled.path) {
            catalog = bundled
        } else {
            catalog = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("patches")
        }
        super.init()
    }

    func makeMenu() -> NSMenuItem {
        let holder = NSMenuItem(title: "Media Patches", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: holder.title)
        do {
            let urls = try FileManager.default.contentsOfDirectory(at: catalog, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            guard !urls.isEmpty else { throw MediaPatch.Failure.invalid("No patch manifests found") }
            for url in urls {
                let patch = try MediaPatch.load(url)
                let item = NSMenuItem(title: patch.title + "…", action: #selector(selectPatch(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = url
                menu.addItem(item)
            }
        } catch {
            let item = NSMenuItem(title: "Catalog unavailable: \(error.localizedDescription)", action: nil, keyEquivalent: "")
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let help = NSMenuItem(title: "Patch Guide…", action: #selector(showGuide), keyEquivalent: "")
        help.target = self
        menu.addItem(help)
        holder.submenu = menu
        return holder
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { !busy }

    @objc private func showGuide() {
        releaseInput()
        NSWorkspace.shared.open(catalog.appendingPathComponent("README.md"))
    }

    @objc private func selectPatch(_ sender: NSMenuItem) {
        guard !busy, let manifest = sender.representedObject as? URL else { return }
        releaseInput()
        do {
            let patch = try MediaPatch.load(manifest)
            let prerequisites = try FileManager.default.contentsOfDirectory(at: catalog, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
                .compactMap { try? MediaPatch.load($0) }
                .filter { $0.result == patch.source }.map(\.title)
            let alert = NSAlert()
            alert.messageText = patch.title
            alert.informativeText = (patch.description.map { $0 + "\n\n" } ?? "")
                + patch.status + "\n\n"
                + (prerequisites.isEmpty ? "Source: original installation image.\n" : "Apply first: \(prerequisites.joined(separator: ", ")).\n")
                + "Required source: \(patch.source.size) bytes\nSHA-256: \(patch.source.sha256)\n\n"
                + "Saves a new image and verifies its SHA-256. Existing images are never overwritten. The running guest is not changed."
            alert.addButton(withTitle: "Choose Source…")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let sourcePanel = NSOpenPanel()
            sourcePanel.message = "Choose the source image for \(patch.title)"
            sourcePanel.canChooseDirectories = false
            sourcePanel.allowsMultipleSelection = false
            guard sourcePanel.runModal() == .OK, let source = sourcePanel.url else { return }
            let save = NSSavePanel()
            save.message = "Save a new patched copy (existing files cannot be replaced)"
            save.directoryURL = source.deletingLastPathComponent()
            save.nameFieldStringValue = source.deletingPathExtension().lastPathComponent + "-" + patch.id + ".iso"
            guard save.runModal() == .OK, let destination = save.url else { return }
            busy = true
            let progress = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 100),
                                   styleMask: [.titled], backing: .buffered, defer: false)
            progress.title = "Applying Media Patch"
            progress.isReleasedWhenClosed = false
            let label = NSTextField(labelWithString: "Verifying source image…")
            label.frame = NSRect(x: 20, y: 52, width: 400, height: 24)
            let spinner = NSProgressIndicator(frame: NSRect(x: 20, y: 20, width: 400, height: 16))
            spinner.isIndeterminate = true
            spinner.style = .bar
            spinner.startAnimation(nil)
            progress.contentView?.addSubview(label)
            progress.contentView?.addSubview(spinner)
            progress.center()
            progress.makeKeyAndOrderFront(nil)
            let catalog = self.catalog
            Task {
                let result = await Task.detached {
                    Result {
                        try patch.apply(source: source, destination: destination, catalog: catalog) { message in
                            Task { @MainActor in label.stringValue = message }
                        }
                    }
                }.value
                progress.close()
                self.busy = false
                switch result {
                case .success:
                    let complete = NSAlert()
                    complete.messageText = "Patched Image Verified"
                    complete.informativeText = "\(destination.path)\n\nSHA-256: \(patch.result.sha256)\n\nInsert it as the guest CD/DVD only when you are ready to change media."
                    complete.addButton(withTitle: "Done")
                    complete.addButton(withTitle: "Show in Finder")
                    complete.addButton(withTitle: "Insert CD/DVD")
                    switch complete.runModal() {
                    case .alertSecondButtonReturn: NSWorkspace.shared.activateFileViewerSelecting([destination])
                    case .alertThirdButtonReturn: self.attach(destination)
                    default: break
                    }
                case .failure(let error): self.showError(error)
                }
            }
        } catch { showError(error) }
    }

    private func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Media Patch Not Applied"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }
}
