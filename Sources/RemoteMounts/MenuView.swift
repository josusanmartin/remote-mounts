import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The panel that drops down from the menu bar icon.
struct MenuView: View {
    @EnvironmentObject var m: MountManager
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var sends = SendManager.shared
    @ObservedObject private var ts = TailscaleManager.shared
    @State private var dropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if m.configs.isEmpty {
                emptyState
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(m.configs) { c in MenuMountRow(config: c) }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 380)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            dropZoneRow
            if !sends.activeUploads.isEmpty {
                Divider()
                uploadsRow
            }
            if !downloads.active.isEmpty {
                Divider()
                downloadsRow
            }
            Divider()
            footer
        }
        .frame(width: 380)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(Color.accentColor.opacity(0.06))
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            SendFilesView.loadDroppedURLs(from: providers) { urls in
                let anchor = StatusBarController.shared.statusItemScreenRect()
                sends.stageFiles(urls, anchor: anchor)
            }
            return true
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Remote Mounts").font(.system(size: 13, weight: .semibold))
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            tailnetBadge
            HoverIconButton(systemImage: "plus", help: "Add a server") {
                m.showAddSheet = true
                m.showManagerWindow?()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var tailnetBadge: some View {
        if ts.isRunning {
            HStack(spacing: 4) {
                Circle().fill(Color.green).frame(width: 6, height: 6)
                Text("Tailnet · \(ts.onlinePeerCount)")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
            .help(ts.magicDNSSuffix.map { "Tailnet: \($0) (\(ts.onlinePeerCount) devices online)" } ?? "Tailnet connected")
        } else if ts.installed {
            Button {
                ts.openTailscaleApp()
            } label: {
                HStack(spacing: 4) {
                    Circle().fill(Color.orange).frame(width: 6, height: 6)
                    Text("Tailnet off")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.orange.opacity(0.12)))
            }
            .buttonStyle(.plain)
            .help("Tailscale is disconnected — click to open Tailscale")
        }
    }

    private var summary: String {
        let total = m.configs.count
        let failed = m.configs.filter { m.status($0.id).isFailed }.count
        let pending = m.totalPendingUploads
        var parts: [String] = []
        if total == 0 { return "No servers yet" }
        parts.append(m.mountedCount == 0 ? "Nothing mounted" : "\(m.mountedCount) of \(total) mounted")
        if failed > 0 { parts.append("\(failed) with problems") }
        if pending > 0 { parts.append("↑ \(pending) uploading") }
        return parts.joined(separator: " · ")
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.plus")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text("Mount a Tailnet server").font(.headline)
            Text("Pick any server from your Tailnet or SSH config and browse it in Finder like local files.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Add a Server…") {
                m.showAddSheet = true
                m.showManagerWindow?()
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
    }

    private var dropZoneRow: some View {
        Button {
            StatusBarController.shared.closePopover()
            sends.chooseFilesAndSend()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "paperplane.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(dropTargeted ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Send Files via Tailnet")
                        .font(.system(size: 12, weight: .medium))
                    Text("Drop files here or on the menu bar icon")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("Choose…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(dropTargeted ? Color.accentColor.opacity(0.1) : Color.primary.opacity(0.02))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func confirmRelaunchFinder() {
        let alert = NSAlert()
        alert.messageText = "Relaunch Finder?"
        alert.informativeText = "This clears stale copies of your servers that Finder can show after an unmount. "
            + "Finder reopens its windows, but a copy Finder is in the middle of will stop."
        alert.addButton(withTitle: "Relaunch Finder")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            DispatchQueue.global().async { System.relaunchFinder() }
        }
    }

    private var uploadsRow: some View {
        let active = sends.activeUploads
        let total = active.reduce(Int64(0)) { $0 + $1.total }
        let sent = active.reduce(Int64(0)) { $0 + $1.sent }
        let speed = active.reduce(0) { $0 + $1.speed }
        return Button { sends.showTransfersWindow?() } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 20)).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 3) {
                    Text(active.count == 1
                         ? "Sending \(active[0].displayTitle) → \(active[0].destinationName)"
                         : "Sending \(active.count) transfers via Tailnet")
                        .font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    if total > 0 {
                        let frac = min(1, Double(sent) / Double(total))
                        ProgressView(value: frac).controlSize(.small)
                        Text("\(Int((frac * 100).rounded()))% · \(Format.bytes(sent)) of \(Format.bytes(total))"
                             + (speed > 0 ? " · " + Format.speed(speed) : ""))
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    } else {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                        Text("Sending…")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Overall progress of downloads in flight; click for the Transfers window.
    private var downloadsRow: some View {
        let active = downloads.active
        let total = active.reduce(Int64(0)) { $0 + $1.total }
        let copied = active.reduce(Int64(0)) { $0 + $1.copied }
        let speed = active.reduce(0) { $0 + $1.speed }
        return Button { downloads.showWindow?() } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 20)).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 3) {
                    Text(active.count == 1 ? "Downloading \(active[0].name)" : "Downloading \(active.count) items")
                        .font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    if total > 0 {
                        ProgressView(value: min(1, Double(copied) / Double(total))).controlSize(.small)
                    }
                    Text("\(Format.bytes(copied)) of \(Format.bytes(total))" + (speed > 0 ? " · " + Format.speed(speed) : ""))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Button("Mount All") { m.mountAll() }.disabled(m.configs.isEmpty)
            Button("Unmount All") { m.unmountAll() }.disabled(m.wanted.isEmpty && m.mountedCount == 0)
            Spacer()
            Menu {
                Button("Manage Servers…") { m.showManagerWindow?() }
                Button("Add Server…") {
                    m.showAddSheet = true
                    m.showManagerWindow?()
                }
                Button("Send Files via Tailnet…") {
                    StatusBarController.shared.closePopover()
                    sends.chooseFilesAndSend()
                }
                Button("Transfers…") { sends.showTransfersWindow?() }
                Button("Relaunch Finder…") { confirmRelaunchFinder() }
                Button("Settings…") { m.showSettingsWindow?() }
                Divider()
                Button("Quit Remote Mounts") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

struct MenuMountRow: View {
    @EnvironmentObject var m: MountManager
    @ObservedObject private var ts = TailscaleManager.shared
    let config: MountConfig
    @State private var hovering = false
    @State private var rowDropTargeted = false

    private var peer: TailscalePeer? { ts.peer(forHost: config.host) }

    var body: some View {
        let id = config.id
        let status = m.status(id)
        rowContent(id: id, status: status)
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(rowBackground)
            .overlay(rowDropOverlay)
            .contentShape(Rectangle())
            .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
            .onTapGesture { m.mountAndOpen(id) }
            .onDrop(of: [.fileURL], isTargeted: $rowDropTargeted) { providers in
                SendFilesView.loadDroppedURLs(from: providers) { urls in
                    let anchor = StatusBarController.shared.statusItemScreenRect()
                    SendManager.shared.stageFiles(urls, anchor: anchor,
                                                  preselectDestinationID: "mount:\(id.uuidString)")
                }
                return true
            }
            .contextMenu { MountActions(id: id) }
            .help(status.isUp ? "Click to open \(config.displayMountPoint) in Finder, or drop files to send"
                              : "Click to mount and open, or drop files to send")
    }

    private func rowContent(id: UUID, status: MountStatus) -> some View {
        HStack(spacing: 10) {
            ServerIcon(status: status, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(config.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if let peer, config.useTailnet {
                        Text(peer.connectionSummary)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(peer.online ? Color.secondary : Color.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.06)))
                    }
                }
                subtitle(status)
            }
            Spacer(minLength: 6)
            if hovering {
                hoverButtons(id: id)
                    .transition(.opacity)
            }
            Toggle("", isOn: Binding(
                get: { m.isWanted(id) || status.isUp },
                set: { $0 ? m.mount(id) : m.unmount(id) }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .help(m.isWanted(id) ? "Unmount" : "Mount")
        }
    }

    private func hoverButtons(id: UUID) -> some View {
        HStack(spacing: 4) {
            HoverIconButton(systemImage: "paperplane", help: "Send files to \(config.displayName)") {
                StatusBarController.shared.closePopover()
                SendManager.shared.chooseFilesAndSend(preselectDestinationID: "mount:\(id.uuidString)")
            }
            HoverIconButton(systemImage: "folder", help: "Open in Finder") { m.mountAndOpen(id) }
            HoverIconButton(systemImage: "terminal", help: "Open in Terminal") { m.openTerminal(id) }
            Menu { MountActions(id: id) } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.primary.opacity(0.06)))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private var rowBackground: some View {
        let fill: Color = rowDropTargeted
            ? Color.accentColor.opacity(0.16)
            : (hovering ? Color.primary.opacity(0.07) : .clear)
        return RoundedRectangle(cornerRadius: 8, style: .continuous).fill(fill)
    }

    @ViewBuilder
    private var rowDropOverlay: some View {
        if rowDropTargeted {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.accentColor, lineWidth: 1.5)
        }
    }

    @ViewBuilder
    private func subtitle(_ status: MountStatus) -> some View {
        let id = config.id
        switch status {
        case .failed(let msg):
            VStack(alignment: .leading, spacing: 3) {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    if m.isWanted(id) { Button(m.lockedMounts.contains(id) ? "Unlock…" : "Retry Now") { m.mount(id) } }
                    Button("Show Log") { m.showLog(id) }
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        case .mounting:
            Text(m.isWaitingForUnlock(id) ? "Waiting for your SSH key's passphrase…" : "Connecting to \(config.host)…")
                .font(.caption).foregroundStyle(.secondary)
        case .unmounting, .finishingUploads:
            Text(status.label).font(.caption).foregroundStyle(.orange).lineLimit(2)
        case .mounted:
            VStack(alignment: .leading, spacing: 2) {
                if let activity = activitySummary(m.stats[id]) {
                    Text(activity).font(.caption).foregroundStyle(.blue)
                } else {
                    Text(config.displayMountPoint).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                if m.needsRemount(id) {
                    Button("Settings changed — Remount") { m.remount(id) }
                        .buttonStyle(.link).font(.caption)
                }
            }
        case .unmounted:
            Text(config.remoteDescription).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
        }
    }
}
