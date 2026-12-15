import AppKit
import BeigeBoxCore

@MainActor
final class MediaPatchesMenu: NSObject, NSMenuItemValidation {
    private var busy = false
    private let attach: (URL) -> Void
    /// Sets the CD image and the patch's boot options (`MediaPatch.launch`) for the next Start.
    private let useForStart: (URL, [String: String]) -> Void
    private let releaseInput: () -> Void
    private let catalog: URL

    init(releaseInput: @escaping () -> Void, attach: @escaping (URL) -> Void,
         useForStart: @escaping (URL, [String: String]) -> Void) {
        self.releaseInput = releaseInput
        self.attach = attach
        self.useForStart = useForStart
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
                + (patch.launch.map { "\n\nBoots with: " + Self.describe($0) } ?? "")
            alert.addButton(withTitle: "Choose Source…")
            alert.addButton(withTitle: "Cancel")
            if patch.launch != nil { alert.addButton(withTitle: "Use Patched Image…") }
            let choice = alert.runModal()
            if choice == .alertThirdButtonReturn { useExisting(patch); return }
            guard choice == .alertFirstButtonReturn else { return }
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
                    self.offerUse(patch, destination, title: "Patched Image Verified")
                case .failure(let error): self.showError(error)
                }
            }
        } catch { showError(error) }
    }

    /// The patch's output made earlier: check its SHA-256, then offer it like a new one.
    private func useExisting(_ patch: MediaPatch) {
        let panel = NSOpenPanel()
        panel.message = "Choose an image already made by \(patch.title)"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let image = panel.url else { return }
        busy = true
        Task {
            let fingerprint = await Task.detached { try? MediaPatch.fingerprint(image) }.value
            self.busy = false
            guard fingerprint == patch.result else {
                self.showError(MediaPatch.Failure.invalid("\(image.lastPathComponent) is not the output of this patch (size or SHA-256 differs)."))
                return
            }
            self.offerUse(patch, image, title: "Patched Image Matches")
        }
    }

    private func offerUse(_ patch: MediaPatch, _ image: URL, title: String) {
        let complete = NSAlert()
        complete.messageText = title
        complete.informativeText = "\(image.path)\n\nSHA-256: \(patch.result.sha256)\n\n"
            + (patch.launch.map { "Use for Next Start inserts it as the CD and sets: " + Self.describe($0) + ". Click Start to boot it." }
               ?? "Insert it as the guest CD/DVD only when you are ready to change media.")
        complete.addButton(withTitle: "Done")
        complete.addButton(withTitle: "Show in Finder")
        complete.addButton(withTitle: patch.launch == nil ? "Insert CD/DVD" : "Use for Next Start")
        switch complete.runModal() {
        case .alertSecondButtonReturn: NSWorkspace.shared.activateFileViewerSelecting([image])
        case .alertThirdButtonReturn:
            if let launch = patch.launch { useForStart(image, launch) } else { attach(image) }
        default: break
        }
    }

    private static func describe(_ options: [String: String]) -> String {
        options.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
    }

    private func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Media Patch Not Applied"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }
}
