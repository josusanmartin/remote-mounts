import AppKit
import SwiftUI
import UserNotifications

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
            AboutSettings()
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 480)
    }
}

private struct GeneralSettings: View {
    @EnvironmentObject var m: MountManager
    @AppStorage("connectionNotifications") private var notifications = false
    @AppStorage("showInDock") private var showInDock = true
    @AppStorage("clickAction") private var clickAction = "ask"
    @State private var notificationsDenied = false
    @State private var nfsDownDelay = System.nfsInitialDownDelay()
    @State private var nfsStatusMsg: String?
    @State private var itermEnabled = ITermIntegration.isEnabled
    @State private var itermPendingRestart = false

    var body: some View {
        Form {
            Section {
                Toggle("Open Remote Mounts at login", isOn: $m.loginItemEnabled)
                Text("Servers set to mount automatically come up as soon as you log in.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Keep Remote Mounts in the Dock", isOn: $showInDock)
                    .onChange(of: showInDock) {
                        let windowOpen = NSApp.windows.contains { $0.isVisible && $0.title == "Remote Mounts" }
                        NSApp.setActivationPolicy(showInDock || windowOpen ? .regular : .accessory)
                    }
                Text("Drag any file or folder onto the Remote Mounts Dock icon to send it over your Tailnet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Notify me when a server disconnects or fails", isOn: $notifications)
                Text("When off, connection issues stay silent in the menu bar while Remote Mounts retries in the background.")
                    .font(.caption).foregroundStyle(.secondary)
                if notificationsDenied && notifications {
                    HStack {
                        Text("Notifications are turned off for Remote Mounts in System Settings.")
                            .font(.caption).foregroundStyle(.orange)
                        Spacer()
                        Button("Open…") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                        }
                        .controlSize(.small)
                    }
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("macOS “Server connections interrupted” dialog")
                        Text(nfsDownDelay >= 3600
                             ? "Silenced in /etc/nfs.conf (macOS won't pop up NFS disconnect alerts)."
                             : "macOS currently pops up a system alert after \(nfsDownDelay) s of NFS lag.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if nfsDownDelay >= 3600 {
                        Label("Silenced", systemImage: "checkmark.circle.fill")
                            .font(.caption).foregroundStyle(.green)
                    } else {
                        Button("Silence…") {
                            Task {
                                let res = await Task.detached { System.silenceMacOSNFSPopups() }.value
                                nfsDownDelay = System.nfsInitialDownDelay()
                                nfsStatusMsg = res.ok ? nil : res.message
                                if res.ok {
                                    // Existing mounts keep the old initialdowndelay until remounted
                                    for c in m.configs where m.status(c.id).isUp { m.remount(c.id) }
                                }
                            }
                        }
                        .controlSize(.small)
                    }
                }
                if let nfsStatusMsg {
                    Text(nfsStatusMsg).font(.caption).foregroundStyle(.orange)
                }
            }
            if ITermIntegration.isInstalled {
                Section {
                    Toggle("Open server paths with ⌘-click", isOn: Binding(get: { itermEnabled }, set: { on in
                        ITermIntegration.setEnabled(on)
                        itermEnabled = ITermIntegration.isEnabled
                        itermPendingRestart = ITermIntegration.isRunning
                    }))
                    Text("⌘-click /home/you/report/chart.png in an SSH session and it opens from the mounted folder. Links and files on this Mac open as usual.")
                        .font(.caption).foregroundStyle(.secondary)
                    if itermPendingRestart {
                        Label("Quit and reopen iTerm2 to apply this.", systemImage: "arrow.clockwise")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Picker("When you ⌘-click a server file", selection: $clickAction) {
                        Text("Ask what to do").tag("ask")
                        Text("Open it").tag("open")
                        Text("Download it").tag("download")
                    }
                    .disabled(!itermEnabled)
                    Text("Downloads are copied to your Downloads folder. Files on this Mac always open.")
                        .font(.caption).foregroundStyle(.secondary)
                } header: {
                    Text("iTerm2")
                }
            }
            Section {
                LabeledContent("Quitting") {
                    Text("Unmounts every server, after pending uploads finish")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            notificationsDenied = settings.authorizationStatus == .denied
        }
    }
}

private struct AboutSettings: View {
    @ObservedObject private var ts = TailscaleManager.shared
    @State private var rcloneVersion: String?

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 84, height: 84)
            VStack(spacing: 3) {
                Text("Remote Mounts").font(.title2.weight(.semibold))
                Text("Version \(appVersion)").foregroundStyle(.secondary)
            }
            Text("Mounts Tailnet & SSH servers as folders on your Mac, and sends files over Tailnet.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            VStack(spacing: 4) {
                if System.rclonePath == nil {
                    Label("rclone isn't installed — run “brew install rclone”", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else {
                    Text("rclone \(rcloneVersion ?? "…")").foregroundStyle(.secondary)
                }
                if ts.isRunning {
                    Text("Tailnet: \(ts.magicDNSSuffix ?? "connected") · \(ts.onlinePeerCount) online")
                        .foregroundStyle(.secondary)
                } else if ts.installed {
                    Text("Tailscale is not connected").foregroundStyle(.orange)
                }
            }
            .font(.callout)
            HStack {
                Button("Config Folder") { reveal(MountManager.supportDir) }
                Button("Logs Folder") { reveal(MountManager.logDir) }
                Button("GitHub") {
                    NSWorkspace.shared.open(URL(string: "https://github.com/josusanmartin/remote-mounts")!)
                }
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity)
        .task {
            rcloneVersion = await Task.detached { System.rcloneVersion() }.value
        }
    }

    private func reveal(_ path: String) {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }
}
