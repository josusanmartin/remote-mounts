import AppKit
import Combine
import SwiftUI

/// Manages the menu bar status item with native file drag-and-drop directly onto the menu bar icon,
/// plus the dropdown popover hosting `MenuView`.
@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    static let shared = StatusBarController()

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var cancellables: Set<AnyCancellable> = []
    private var isDragHovering = false

    private override init() {
        super.init()
    }

    func install() {
        guard statusItem == nil else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = NSHostingController(
            rootView: MenuView()
                .environmentObject(MountManager.shared)
        )

        updateIcon()

        if let button = item.button {
            button.toolTip = "Remote Mounts — Click to manage mounts, or drop files here to send via Tailnet"
            let dropView = StatusDropOverlayView(frame: button.bounds)
            dropView.translatesAutoresizingMaskIntoConstraints = false
            dropView.onClick = { [weak self] in self?.togglePopover() }
            dropView.onHoverChange = { [weak self] hovering in
                self?.isDragHovering = hovering
                self?.statusItem?.button?.highlight(hovering)
                self?.updateIcon()
            }
            dropView.onDropFiles = { [weak self] urls in
                self?.closePopover()
                let anchor = self?.statusItemScreenRect()
                SendManager.shared.stageFiles(urls, anchor: anchor)
            }
            button.addSubview(dropView)
            NSLayoutConstraint.activate([
                dropView.leadingAnchor.constraint(equalTo: button.leadingAnchor),
                dropView.trailingAnchor.constraint(equalTo: button.trailingAnchor),
                dropView.topAnchor.constraint(equalTo: button.topAnchor),
                dropView.bottomAnchor.constraint(equalTo: button.bottomAnchor),
            ])
        }

        let refreshIcon: () -> Void = { [weak self] in
            Task { @MainActor in self?.updateIcon() }
        }
        MountManager.shared.objectWillChange.sink { _ in refreshIcon() }.store(in: &cancellables)
        DownloadManager.shared.objectWillChange.sink { _ in refreshIcon() }.store(in: &cancellables)
        SendManager.shared.objectWillChange.sink { _ in refreshIcon() }.store(in: &cancellables)
        TailscaleManager.shared.objectWillChange.sink { _ in refreshIcon() }.store(in: &cancellables)

        updateIcon()
    }

    func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            TailscaleManager.shared.refresh()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func closePopover() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    func statusItemScreenRect() -> NSRect? {
        guard let button = statusItem?.button, let window = button.window else { return nil }
        let inWindow = button.convert(button.bounds, to: nil)
        return window.convertToScreen(inWindow)
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        let symbol = currentSymbolName()
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Remote Mounts")
        img?.isTemplate = true
        button.image = img
    }

    private func currentSymbolName() -> String {
        if isDragHovering { return "arrow.up.circle.fill" }
        if !SendManager.shared.activeUploads.isEmpty { return "arrow.up.circle" }
        if !DownloadManager.shared.active.isEmpty { return "arrow.down.circle" }
        if MountManager.shared.anyFailed { return "externaldrive.badge.exclamationmark" }
        return MountManager.shared.anyMounted ? "externaldrive.fill.badge.checkmark" : "externaldrive"
    }
}

/// Overlay installed on `NSStatusBarButton` that handles both normal clicks and Finder file drops.
private final class StatusDropOverlayView: NSView {
    var onClick: (() -> Void)?
    var onHoverChange: ((Bool) -> Void)?
    var onDropFiles: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onClick?()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard hasFileURLs(sender) else { return [] }
        onHoverChange?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        hasFileURLs(sender) ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onHoverChange?(false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        onHoverChange?(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onHoverChange?(false)
        let urls = extractFileURLs(sender)
        guard !urls.isEmpty else { return false }
        onDropFiles?(urls)
        return true
    }

    private func hasFileURLs(_ info: NSDraggingInfo) -> Bool {
        !extractFileURLs(info).isEmpty
    }

    private func extractFileURLs(_ info: NSDraggingInfo) -> [URL] {
        let objects = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        return objects.filter(\.isFileURL)
    }
}
