import AppKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

enum SendMethod: String, CaseIterable, Identifiable {
    case sftp
    case taildrop

    var id: String { rawValue }
    var title: String {
        switch self {
        case .sftp: return "SFTP Folder"
        case .taildrop: return "Taildrop"
        }
    }
}

struct SendDestination: Identifiable, Hashable {
    enum Group: Int {
        case savedServer = 0
        case tailnetServer = 1
        case taildropDevice = 2
    }

    let id: String
    let group: Group
    let name: String
    let sshHost: String?
    let useTailnet: Bool
    let defaultRemotePath: String
    let peer: TailscalePeer?
    let mountConfigID: UUID?
    let isMounted: Bool
    let needsCustomUser: Bool

    var supportsSFTP: Bool { sshHost != nil && group != .taildropDevice }
    var supportsTaildrop: Bool { peer != nil }
    var defaultMethod: SendMethod { supportsTaildrop ? .taildrop : .sftp }
    var isOnline: Bool { peer?.online ?? true }
    var symbolName: String { peer?.symbolName ?? "server.rack" }

    var subtitle: String {
        var parts: [String] = []
        if let ip = peer?.ipv4 { parts.append(ip) }
        else if let sshHost { parts.append(sshHost) }
        if isMounted { parts.append("Mounted") }
        if let peer { parts.append(peer.connectionSummary) }
        return parts.joined(separator: " · ")
    }

    /// Key used to remember recent remote folders for this server.
    var folderHistoryKey: String {
        if let peer { return "peer:" + peer.shortName.lowercased() }
        return "host:" + (sshHost ?? name).lowercased()
    }
}

/// Manages drag-and-drop file staging and active Tailnet upload jobs (SFTP & Taildrop).
@MainActor
final class SendManager: ObservableObject {
    static let shared = SendManager()

    @Published var stagedFiles: [URL] = []
    @Published var preselectedDestinationID: String?
    @Published private(set) var uploads: [UploadJob] = []

    var showSendWindow: ((NSRect?) -> Void)?
    var closeSendWindow: (() -> Void)?
    var showTransfersWindow: (() -> Void)?

    var activeUploads: [UploadJob] { uploads.filter(\.isActive) }

    private static let lastDestKey = "sendLastDestinationID"
    private static let recentFoldersKey = "sendRecentFoldersByTarget"

    var lastDestinationID: String? {
        get { UserDefaults.standard.string(forKey: Self.lastDestKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.lastDestKey) }
    }

    func recentFolders(for key: String) -> [String] {
        let all = UserDefaults.standard.dictionary(forKey: Self.recentFoldersKey) as? [String: [String]] ?? [:]
        return all[key] ?? []
    }

    func recordRecentFolder(_ folder: String, for key: String) {
        let clean = normalizeDisplayPath(folder)
        var all = UserDefaults.standard.dictionary(forKey: Self.recentFoldersKey) as? [String: [String]] ?? [:]
        var list = all[key] ?? []
        list.removeAll { $0 == clean }
        list.insert(clean, at: 0)
        if list.count > 6 { list = Array(list.prefix(6)) }
        all[key] = list
        UserDefaults.standard.set(all, forKey: Self.recentFoldersKey)
    }

    func normalizeDisplayPath(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t == "~" || t == "~/" { return "~" }
        return t
    }

    func normalizeRclonePath(_ raw: String) -> String {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if p == "~" || p == "~/" { return "" }
        if p.hasPrefix("~/") { p.removeFirst(2) }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Builds the ordered list of Tailnet destinations (saved mounts, other Tailnet Linux peers,
    /// and non-Linux Taildrop devices like Macs and phones).
    func destinations() -> [SendDestination] {
        let m = MountManager.shared
        let ts = TailscaleManager.shared
        var result: [SendDestination] = []
        var coveredPeerIDs = Set<String>()

        // 1. Saved servers in Remote Mounts
        for c in m.configs {
            let peer = ts.peer(forHost: c.host)
            if let peer { coveredPeerIDs.insert(peer.id) }
            result.append(SendDestination(
                id: "mount:\(c.id.uuidString)",
                group: .savedServer,
                name: c.displayName,
                sshHost: c.host,
                useTailnet: c.useTailnet,
                defaultRemotePath: c.remotePath.isEmpty ? "~" : c.remotePath,
                peer: peer,
                mountConfigID: c.id,
                isMounted: m.status(c.id).isUp,
                needsCustomUser: false
            ))
        }

        // 2. Other Tailnet Linux servers not yet saved as mounts
        for peer in ts.serverPeers where !coveredPeerIDs.contains(peer.id) {
            coveredPeerIDs.insert(peer.id)
            let matchedSSH = ts.sshHost(for: peer)
            let host = matchedSSH?.alias ?? ts.preferredSSHTarget(for: peer)
            result.append(SendDestination(
                id: "peer:\(peer.id)",
                group: .tailnetServer,
                name: matchedSSH?.alias ?? peer.displayName,
                sshHost: host,
                useTailnet: true,
                defaultRemotePath: "~",
                peer: peer,
                mountConfigID: nil,
                isMounted: false,
                needsCustomUser: matchedSSH == nil
            ))
        }

        // 3. Other Tailnet devices (Macs, iOS, Android, Windows) via Taildrop
        for peer in ts.taildropOnlyPeers where !coveredPeerIDs.contains(peer.id) {
            coveredPeerIDs.insert(peer.id)
            result.append(SendDestination(
                id: "peer:\(peer.id)",
                group: .taildropDevice,
                name: peer.displayName,
                sshHost: nil,
                useTailnet: true,
                defaultRemotePath: "",
                peer: peer,
                mountConfigID: nil,
                isMounted: false,
                needsCustomUser: false
            ))
        }

        return result
    }

    func stageFiles(_ urls: [URL], anchor: NSRect? = nil, preselectDestinationID: String? = nil, append: Bool = false) {
        let valid = urls.filter { $0.isFileURL && FileManager.default.fileExists(atPath: $0.path) }
        guard !valid.isEmpty else { return }
        if append {
            var existing = Set(stagedFiles.map(\.standardizedFileURL.path))
            for u in valid {
                let p = u.standardizedFileURL.path
                if existing.insert(p).inserted { stagedFiles.append(u) }
            }
        } else {
            var seen = Set<String>()
            stagedFiles = valid.filter { seen.insert($0.standardizedFileURL.path).inserted }
        }
        if let preselectDestinationID {
            self.preselectedDestinationID = preselectDestinationID
        }
        TailscaleManager.shared.refresh()
        showSendWindow?(anchor)
    }

    func removeStagedFile(_ url: URL) {
        stagedFiles.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
    }

    func clearStaged() {
        stagedFiles.removeAll()
        preselectedDestinationID = nil
    }

    func chooseFilesAndSend(preselectDestinationID: String? = nil, append: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Choose"
        panel.message = "Choose files or folders to send over Tailnet"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            stageFiles(panel.urls, preselectDestinationID: preselectDestinationID, append: append)
        }
    }

    func send(files: [URL], destination: SendDestination, method: SendMethod,
              remotePath: String, customUser: String) {
        guard !files.isEmpty else { return }
        lastDestinationID = destination.id

        var resolvedSSHHost = destination.sshHost
        if method == .sftp, let peer = destination.peer, destination.needsCustomUser {
            let user = customUser.trimmingCharacters(in: .whitespacesAndNewlines)
            if !user.isEmpty {
                TailscaleManager.shared.saveUser(user, for: peer)
                let addr = peer.dnsName.isEmpty ? peer.tailnetAddress : peer.dnsName
                resolvedSSHHost = "\(user)@\(addr)"
            }
        }

        if method == .sftp {
            recordRecentFolder(remotePath, for: destination.folderHistoryKey)
        }

        let job = UploadJob(
            files: files,
            destinationName: destination.name,
            method: method,
            sshHost: resolvedSSHHost,
            useTailnet: destination.useTailnet,
            remotePath: normalizeRclonePath(remotePath),
            displayRemotePath: normalizeDisplayPath(remotePath),
            taildropTarget: destination.peer?.taildropTarget,
            mountConfigID: destination.mountConfigID
        )
        uploads.insert(job, at: 0)
        clearStaged()
        closeSendWindow?()
        showTransfersWindow?()
        job.start()
    }

    func retry(_ job: UploadJob) {
        uploads.removeAll { $0 === job }
        let fresh = UploadJob(
            files: job.files,
            destinationName: job.destinationName,
            method: job.method,
            sshHost: job.sshHost,
            useTailnet: job.useTailnet,
            remotePath: job.remotePath,
            displayRemotePath: job.displayRemotePath,
            taildropTarget: job.taildropTarget,
            mountConfigID: job.mountConfigID
        )
        uploads.insert(fresh, at: 0)
        showTransfersWindow?()
        fresh.start()
    }

    func clearFinished() {
        uploads.removeAll { !$0.isActive }
    }
}

// MARK: - Upload job

@MainActor
final class UploadJob: ObservableObject, Identifiable {
    enum State: Equatable {
        case starting
        case preparing(String)
        case sending
        case done
        case failed(String)
        case cancelled
    }

    nonisolated let id = UUID()
    let files: [URL]
    let destinationName: String
    let method: SendMethod
    let sshHost: String?
    let useTailnet: Bool
    let remotePath: String
    let displayRemotePath: String
    let taildropTarget: String?
    let mountConfigID: UUID?

    @Published private(set) var state: State = .starting
    @Published private(set) var sent: Int64 = 0
    @Published private(set) var total: Int64 = 0
    @Published private(set) var speed: Double = 0
    @Published private(set) var currentFileName: String?

    private let runner = UploadProcessBox()
    private var speedSamples: [(time: Date, bytes: Int64)] = []

    init(files: [URL], destinationName: String, method: SendMethod, sshHost: String?,
         useTailnet: Bool, remotePath: String, displayRemotePath: String,
         taildropTarget: String?, mountConfigID: UUID?) {
        self.files = files
        self.destinationName = destinationName
        self.method = method
        self.sshHost = sshHost
        self.useTailnet = useTailnet
        self.remotePath = remotePath
        self.displayRemotePath = displayRemotePath
        self.taildropTarget = taildropTarget
        self.mountConfigID = mountConfigID
    }

    var isActive: Bool {
        switch state {
        case .starting, .preparing, .sending: return true
        default: return false
        }
    }

    var displayTitle: String {
        if files.count == 1 { return files[0].lastPathComponent }
        return "\(files.count) items (\(files[0].lastPathComponent), …)"
    }

    var isSingleFolder: Bool {
        guard files.count == 1 else { return false }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: files[0].path, isDirectory: &isDir) && isDir.boolValue
    }

    var destinationSummary: String {
        switch method {
        case .sftp:
            return "\(destinationName):\(displayRemotePath)"
        case .taildrop:
            return "\(destinationName) via Taildrop"
        }
    }

    /// Remote path of the uploaded item(s) for copying into a terminal.
    var copyableRemotePath: String? {
        guard method == .sftp else { return nil }
        let base = displayRemotePath
        if files.count == 1 {
            let name = files[0].lastPathComponent
            if base == "/" { return "/" + name }
            return base + "/" + name
        }
        return base
    }

    var fraction: Double? {
        guard case .sending = state, total > 0 else { return nil }
        return min(1, Double(sent) / Double(total))
    }

    var percent: Int? {
        fraction.map { Int(($0 * 100).rounded()) }
    }

    var secondsLeft: Double? {
        guard case .sending = state, speed > 0, total > sent else { return nil }
        return Double(total - sent) / speed
    }

    private func recordProgress(sent newSent: Int64, reportedSpeed: Double? = nil) {
        let clamped = total > 0 ? min(total, max(sent, newSent)) : max(sent, newSent)
        sent = clamped
        let now = Date()
        speedSamples.append((now, clamped))
        speedSamples.removeAll { now.timeIntervalSince($0.time) > 4 }
        if let reportedSpeed, reportedSpeed > 0 {
            speed = reportedSpeed
        } else if let first = speedSamples.first, now.timeIntervalSince(first.time) > 0.3 {
            let dt = now.timeIntervalSince(first.time)
            let delta = clamped - first.bytes
            if delta > 0 { speed = Double(delta) / dt }
        }
        SendManager.shared.objectWillChange.send()
    }

    func start() {
        Task {
            let totalSize = await Task.detached { Self.measureBytes(self.files) }.value
            self.total = totalSize
            SendManager.shared.objectWillChange.send()

            switch method {
            case .sftp:
                await runSFTP()
            case .taildrop:
                await runTaildrop()
            }
        }
    }

    func cancel() {
        runner.cancel()
        if isActive {
            state = .cancelled
            SendManager.shared.objectWillChange.send()
        }
    }

    private func runSFTP() async {
        guard let host = sshHost, !host.isEmpty else {
            finish(.failure("No SSH host for \(destinationName)"))
            return
        }
        guard let rclone = System.rclonePath else {
            finish(.failure("rclone isn't installed — run “brew install rclone” in Terminal"))
            return
        }
        state = .preparing("Checking SSH key…")
        guard await MountManager.shared.ensureUnlocked(host: host) else {
            finish(.failure("Your SSH key is locked — unlock it to send files"))
            return
        }
        if runner.isCancelled { finish(.cancelled); return }

        let files = self.files
        let remoteBase = self.remotePath
        let useTailnet = self.useTailnet
        let runner = self.runner

        state = .sending
        SendManager.shared.objectWillChange.send()

        let outcome: UploadOutcome = await Task.detached {
            var completedBytes: Int64 = 0
            let sshCmd = System.sftpSSHCommand(host: host, useTailnet: useTailnet)

            for fileURL in files {
                if runner.isCancelled { return .cancelled }
                let itemSize = Self.measureBytes([fileURL])
                var isDir: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir)
                guard exists else { return .failure("“\(fileURL.lastPathComponent)” no longer exists") }

                let name = fileURL.lastPathComponent
                let dest: String
                if isDir.boolValue {
                    if remoteBase.isEmpty {
                        dest = ":sftp:\(name)"
                    } else if remoteBase == "/" {
                        dest = ":sftp:/\(name)"
                    } else {
                        dest = ":sftp:\(remoteBase)/\(name)"
                    }
                } else {
                    dest = ":sftp:\(remoteBase)"
                }

                await MainActor.run {
                    self.currentFileName = name
                    SendManager.shared.objectWillChange.send()
                }

                let args = [
                    "copy", fileURL.path, dest,
                    "--sftp-ssh", sshCmd,
                    "--sftp-shell-type", "unix",
                    "--sftp-md5sum-command", "none",
                    "--sftp-sha1sum-command", "none",
                    "--sftp-connections", "8",
                    "--sftp-chunk-size", "255k",
                    "--use-json-log",
                    "--stats", "400ms",
                    "--stats-log-level", "NOTICE",
                ]

                let baseBytes = completedBytes
                let (code, lastError) = Self.runRclone(rclone: rclone, args: args, runner: runner) { bytes, speed in
                    let totalSent = baseBytes + bytes
                    Task { @MainActor in
                        self.recordProgress(sent: totalSent, reportedSpeed: speed)
                    }
                }

                if runner.isCancelled { return .cancelled }
                if code != 0 {
                    let friendly = lastError.flatMap { System.friendlyError($0, host: host) }
                        ?? lastError
                        ?? "rclone exited with code \(code)"
                    return .failure(friendly)
                }
                completedBytes += itemSize
                let doneBytes = completedBytes
                await MainActor.run {
                    self.recordProgress(sent: doneBytes)
                }
            }
            return .success
        }.value

        if case .success = outcome {
            MountManager.shared.forgetCachedFolders(forHost: host)
        }
        finish(outcome)
    }

    private func runTaildrop() async {
        guard let bin = TailscaleCLI.binaryPath else {
            finish(.failure("Tailscale isn't installed"))
            return
        }
        guard let target = taildropTarget, !target.isEmpty else {
            finish(.failure("No Taildrop target for \(destinationName)"))
            return
        }

        let files = self.files
        let runner = self.runner

        let outcome: UploadOutcome = await Task.detached {
            let fm = FileManager.default
            var tempDir: URL?
            defer {
                if let tempDir { try? fm.removeItem(at: tempDir) }
            }

            var toSend: [String] = []
            for url in files {
                if runner.isCancelled { return .cancelled }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                    return .failure("“\(url.lastPathComponent)” no longer exists")
                }
                if isDir.boolValue {
                    await MainActor.run {
                        self.state = .preparing("Zipping \(url.lastPathComponent)…")
                        SendManager.shared.objectWillChange.send()
                    }
                    let dir = tempDir ?? fm.temporaryDirectory.appendingPathComponent("rm-taildrop-\(UUID().uuidString)")
                    if tempDir == nil {
                        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                        tempDir = dir
                    }
                    let zipURL = dir.appendingPathComponent(url.lastPathComponent + ".zip")
                    let (zcode, zout) = System.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent",
                                                                      url.path, zipURL.path], timeout: 300)
                    guard zcode == 0 else {
                        return .failure("Couldn't zip “\(url.lastPathComponent)”: \(zout.prefix(120))")
                    }
                    toSend.append(zipURL.path)
                } else {
                    toSend.append(url.path)
                }
            }

            if runner.isCancelled { return .cancelled }
            let sendTotal = Self.measureBytes(toSend.map { URL(fileURLWithPath: $0) })
            await MainActor.run {
                self.total = sendTotal
                self.state = .sending
                SendManager.shared.objectWillChange.send()
            }

            var completedBytes: Int64 = 0
            for path in toSend {
                if runner.isCancelled { return .cancelled }
                let itemURL = URL(fileURLWithPath: path)
                let itemSize = Self.measureBytes([itemURL])
                let itemName = itemURL.lastPathComponent
                await MainActor.run {
                    self.currentFileName = itemName
                    SendManager.shared.objectWillChange.send()
                }

                let baseBytes = completedBytes
                let (code, outputText) = Self.runTaildropPTY(
                    bin: bin,
                    args: ["file", "cp", "--update-interval=150ms", "--verbose", path, "\(target):"],
                    runner: runner
                ) { pct in
                    guard itemSize > 0 else { return }
                    let fileBytes = Int64((Double(itemSize) * min(100.0, max(0.0, pct))) / 100.0)
                    let totalSent = baseBytes + fileBytes
                    Task { @MainActor in
                        self.recordProgress(sent: totalSent)
                    }
                }

                if runner.isCancelled { return .cancelled }
                if code != 0 {
                    let err = outputText.split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .last(where: { !$0.isEmpty })
                        ?? "Taildrop failed (code \(code))"
                    return .failure(err.count > 160 ? String(err.prefix(160)) + "…" : err)
                }

                completedBytes += itemSize
                let doneBytes = completedBytes
                await MainActor.run {
                    self.recordProgress(sent: doneBytes)
                }
            }
            return .success
        }.value

        finish(outcome)
    }

    private func finish(_ outcome: UploadOutcome) {
        switch outcome {
        case .success:
            sent = total
            speed = 0
            state = .done
            notifyDone()
        case .cancelled:
            speed = 0
            state = .cancelled
        case .failure(let msg):
            speed = 0
            state = .failed(msg)
        }
        SendManager.shared.objectWillChange.send()
    }

    private func notifyDone() {
        guard MountManager.shared.notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = "Sent to \(destinationName)"
        content.body = files.count == 1
            ? "\(files[0].lastPathComponent) → \(destinationSummary)"
            : "\(files.count) items → \(destinationSummary)"
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    private enum UploadOutcome: Sendable {
        case success
        case cancelled
        case failure(String)
    }

    private nonisolated static func parsePercent(_ text: String) -> Double? {
        guard let r = text.range(of: #"(\d+(?:\.\d+)?)%"#, options: [.regularExpression, .backwards]) else { return nil }
        let num = text[r].dropLast()
        return Double(num)
    }

    /// Runs `tailscale file cp` attached to a PTY so `isatty(stderr)` is true and Tailscale
    /// emits live percentage updates (e.g. `42.50%`) every `--update-interval`.
    private nonisolated static func runTaildropPTY(
        bin: String,
        args: [String],
        runner: UploadProcessBox,
        onPercent: @escaping @Sendable (Double) -> Void
    ) -> (Int32, String) {
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        var ws = winsize(ws_row: 24, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&masterFD, &slaveFD, nil, nil, &ws) == 0 else {
            return (-1, "Couldn't allocate PTY for Taildrop progress")
        }
        defer {
            if masterFD >= 0 { Darwin.close(masterFD) }
            if slaveFD >= 0 { Darwin.close(slaveFD) }
        }

        let slaveHandle = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = slaveHandle
        p.standardError = slaveHandle
        runner.setProcess(p)
        do {
            try p.run()
        } catch {
            runner.clearProcess()
            return (-1, "Couldn't run tailscale: \(error.localizedDescription)")
        }

        // Close our copy of the slave end so reading from master gets EOF/EIO when the child exits.
        Darwin.close(slaveFD)
        slaveFD = -1

        var outputText = ""
        var recentTail = ""
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(masterFD, &buf, buf.count)
            if n > 0 {
                let chunk = String(decoding: buf[0..<n], as: UTF8.self)
                outputText += chunk
                let window = recentTail + chunk
                if let pct = Self.parsePercent(window) {
                    onPercent(pct)
                }
                recentTail = String(window.suffix(64))
            } else if n == 0 {
                break
            } else {
                if errno == EINTR { continue }
                break
            }
        }
        p.waitUntilExit()
        runner.clearProcess()
        return (p.terminationStatus, outputText)
    }

    private nonisolated static func measureBytes(_ urls: [URL]) -> Int64 {
        let fm = FileManager.default
        var sum: Int64 = 0
        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if let e = fm.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
                    for case let child as URL in e {
                        if let vals = try? child.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                           vals.isRegularFile == true {
                            sum += Int64(vals.fileSize ?? 0)
                        }
                    }
                }
            } else if let vals = try? u.resourceValues(forKeys: [.fileSizeKey]) {
                sum += Int64(vals.fileSize ?? 0)
            }
        }
        return sum
    }

    private nonisolated static func runRclone(
        rclone: String,
        args: [String],
        runner: UploadProcessBox,
        onStats: @escaping @Sendable (Int64, Double) -> Void
    ) -> (Int32, String?) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: rclone)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        runner.setProcess(p)
        do {
            try p.run()
        } catch {
            return (-1, error.localizedDescription)
        }

        var buffer = Data()
        var lastError: String?
        let handle = pipe.fileHandleForReading
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                if let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] {
                    if let level = obj["level"] as? String, (level == "error" || level == "critical"),
                       let msg = obj["msg"] as? String, !msg.isEmpty {
                        lastError = msg
                    }
                    if let stats = obj["stats"] as? [String: Any] {
                        let bytes = (stats["bytes"] as? NSNumber)?.int64Value ?? 0
                        let speed = (stats["speed"] as? NSNumber)?.doubleValue ?? 0
                        onStats(bytes, speed)
                    }
                } else {
                    let text = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty && (text.lowercased().contains("error") || text.lowercased().contains("failed")) {
                        lastError = text
                    }
                }
            }
        }
        p.waitUntilExit()
        runner.clearProcess()
        return (p.terminationStatus, lastError)
    }
}

private final class UploadProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    func setProcess(_ p: Process) {
        let shouldTerminate: Bool = lock.withLock {
            process = p
            return cancelled
        }
        if shouldTerminate { p.terminate() }
    }

    func clearProcess() {
        lock.withLock { process = nil }
    }

    func cancel() {
        let p: Process? = lock.withLock {
            cancelled = true
            return process
        }
        p?.terminate()
    }
}

// MARK: - Send Files Picker View

struct SendFilesView: View {
    @ObservedObject var sm = SendManager.shared
    @ObservedObject var ts = TailscaleManager.shared
    @ObservedObject var m = MountManager.shared

    @State private var search = ""
    @State private var selectedID: String?
    @State private var method: SendMethod = .taildrop
    @State private var remotePath = "~"
    @State private var customUser = NSUserName()
    @State private var browsing = false
    @State private var dropHighlight = false

    private var allDestinations: [SendDestination] { sm.destinations() }

    private var filtered: [SendDestination] {
        guard !search.isEmpty else { return allDestinations }
        return allDestinations.filter {
            $0.name.localizedCaseInsensitiveContains(search)
                || ($0.peer?.shortName.localizedCaseInsensitiveContains(search) ?? false)
                || ($0.peer?.ipv4?.localizedCaseInsensitiveContains(search) ?? false)
                || ($0.sshHost?.localizedCaseInsensitiveContains(search) ?? false)
        }
    }

    private var selectedDestination: SendDestination? {
        allDestinations.first { $0.id == selectedID }
    }

    private var totalBytes: Int64 {
        var sum: Int64 = 0
        for u in sm.stagedFiles {
            if let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]), v.isDirectory != true {
                sum += Int64(v.fileSize ?? 0)
            }
        }
        return sum
    }

    private var hasDirectory: Bool {
        sm.stagedFiles.contains { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            filesHeader
            Divider()
            destinationPicker
            Divider()
            destinationOptions
            Divider()
            actionBar
        }
        .frame(width: 470, height: 540)
        .overlay {
            if dropHighlight {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [6, 4]))
                    .background(Color.accentColor.opacity(0.06))
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropHighlight) { providers in
            Self.loadDroppedURLs(from: providers) { urls in
                sm.stageFiles(urls, append: true)
            }
            return true
        }
        .sheet(isPresented: $browsing) {
            if let dest = selectedDestination, let host = effectiveSSHHost(for: dest) {
                RemoteFolderBrowser(host: host, start: sm.normalizeRclonePath(remotePath),
                                    useTailnet: dest.useTailnet) { chosen in
                    remotePath = chosen.isEmpty ? "~" : chosen
                }
            }
        }
        .onAppear { syncSelection() }
        .onChange(of: sm.preselectedDestinationID) { syncSelection() }
        .onChange(of: selectedID) { applyDefaultsForSelection() }
    }

    private var filesHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "paperplane.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Send via Tailnet")
                        .font(.system(size: 14, weight: .semibold))
                    Text(filesSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Add Files…") {
                    sm.chooseFilesAndSend(append: true)
                }
                .controlSize(.small)
            }

            if sm.stagedFiles.isEmpty {
                HStack {
                    Image(systemName: "arrow.down.doc")
                        .foregroundStyle(.secondary)
                    Text("Drop files or folders here, or click Add Files…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(sm.stagedFiles, id: \.self) { url in
                            HStack(spacing: 8) {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                                    .resizable()
                                    .frame(width: 18, height: 18)
                                Text(url.lastPathComponent)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button {
                                    sm.removeStagedFile(url)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Remove")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
                        }
                    }
                }
                .frame(maxHeight: 88)
            }
        }
        .padding(14)
    }

    private var filesSummary: String {
        let count = sm.stagedFiles.count
        if count == 0 { return "Drop files anywhere on this panel or the menu bar icon" }
        var s = count == 1 ? "1 item" : "\(count) items"
        if !hasDirectory && totalBytes > 0 { s += " · " + Format.bytes(totalBytes) }
        return s
    }

    private var destinationPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search Tailnet devices", text: $search)
                        .textFieldStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))

                Button { ts.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh Tailnet devices")
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)

            if !ts.isRunning && ts.installed {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Tailscale isn't connected — connect to see live Tailnet devices.")
                        .font(.caption)
                    Spacer()
                    Button("Open Tailscale") { ts.openTailscaleApp() }
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
            }

            List(selection: $selectedID) {
                destinationSection("Saved Servers", group: .savedServer)
                destinationSection("Tailnet Servers", group: .tailnetServer)
                destinationSection("Tailnet Devices (Taildrop)", group: .taildropDevice)
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
        }
    }

    @ViewBuilder
    private func destinationSection(_ title: String, group: SendDestination.Group) -> some View {
        let items = filtered.filter { $0.group == group }
        if !items.isEmpty {
            Section(title) {
                ForEach(items) { d in
                    HStack(spacing: 10) {
                        ZStack(alignment: .bottomTrailing) {
                            Image(systemName: d.symbolName)
                                .font(.system(size: 14, weight: .medium))
                                .frame(width: 24, height: 24)
                                .foregroundStyle(d.isOnline ? .primary : .secondary)
                            Circle()
                                .fill(d.isOnline ? Color.green : Color.secondary.opacity(0.45))
                                .frame(width: 7, height: 7)
                                .offset(x: 2, y: 2)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(d.name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(d.isOnline ? .primary : .secondary)
                            Text(d.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if d.group == .taildropDevice {
                            Text("Taildrop")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.secondary.opacity(0.14)))
                                .foregroundStyle(.secondary)
                        } else if d.isMounted {
                            Text("Mounted")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.green.opacity(0.15)))
                                .foregroundStyle(.green)
                        }
                    }
                    .padding(.vertical, 2)
                    .tag(d.id)
                }
            }
        }
    }

    @ViewBuilder
    private var destinationOptions: some View {
        if let dest = selectedDestination {
            VStack(alignment: .leading, spacing: 10) {
                if dest.supportsSFTP && dest.supportsTaildrop {
                    HStack {
                        Text("Send via").font(.callout).foregroundStyle(.secondary)
                        Picker("", selection: $method) {
                            Text("Taildrop").tag(SendMethod.taildrop)
                            Text("SFTP Folder").tag(SendMethod.sftp)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 200)
                        Spacer()
                    }
                }

                if method == .sftp && dest.supportsSFTP {
                    if dest.needsCustomUser {
                        HStack(spacing: 8) {
                            Text("SSH user").font(.callout).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
                            TextField("username", text: $customUser)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 180)
                            Spacer()
                        }
                    }

                    HStack(spacing: 8) {
                        Text("Remote folder").font(.callout).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
                        TextField("~", text: $remotePath)
                            .textFieldStyle(.roundedBorder)
                        Button("Browse…") { browsing = true }
                            .disabled(effectiveSSHHost(for: dest) == nil)
                    }

                    let chips = folderChips(for: dest)
                    if !chips.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(chips, id: \.self) { path in
                                    Button {
                                        remotePath = path
                                    } label: {
                                        Text(path)
                                            .font(.caption)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(
                                                remotePath == path ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06)
                                            ))
                                            .foregroundStyle(remotePath == path ? Color.accentColor : .secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle")
                            .foregroundStyle(.secondary)
                        Text(taildropHint(for: dest))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(14)
        } else {
            Text("Select a Tailnet server or device above.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(14)
        }
    }

    private var actionBar: some View {
        HStack {
            Button("Cancel") {
                sm.clearStaged()
                sm.closeSendWindow?()
            }
            .keyboardShortcut(.cancelAction)
            Spacer()
            Button(sendButtonLabel) {
                guard let dest = selectedDestination else { return }
                let chosenMethod: SendMethod
                if method == .taildrop && dest.supportsTaildrop {
                    chosenMethod = .taildrop
                } else if dest.supportsSFTP {
                    chosenMethod = .sftp
                } else {
                    chosenMethod = .taildrop
                }
                sm.send(files: sm.stagedFiles, destination: dest, method: chosenMethod,
                        remotePath: remotePath, customUser: customUser)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(sm.stagedFiles.isEmpty || selectedDestination == nil)
        }
        .padding(14)
    }

    private func taildropHint(for dest: SendDestination) -> String {
        let zipNote = hasDirectory ? " Folders are zipped automatically." : ""
        if dest.peer?.isLinuxServer == true {
            return "Sends via Taildrop to \(dest.name) (receive on the server with `tailscale file get <dir>`, or switch to SFTP Folder).\(zipNote)"
        }
        return "Sends straight to \(dest.name)'s Taildrop inbox via Tailscale.\(zipNote)"
    }

    private var sendButtonLabel: String {
        guard let dest = selectedDestination else { return "Send" }
        let n = sm.stagedFiles.count
        if n <= 1 { return "Send to \(dest.name)" }
        return "Send \(n) Items to \(dest.name)"
    }

    private func effectiveSSHHost(for dest: SendDestination) -> String? {
        guard dest.supportsSFTP else { return nil }
        if dest.needsCustomUser, let peer = dest.peer {
            let u = customUser.trimmingCharacters(in: .whitespacesAndNewlines)
            let addr = peer.dnsName.isEmpty ? peer.tailnetAddress : peer.dnsName
            return u.isEmpty ? addr : "\(u)@\(addr)"
        }
        return dest.sshHost
    }

    private func folderChips(for dest: SendDestination) -> [String] {
        var list: [String] = []
        let candidates = sm.recentFolders(for: dest.folderHistoryKey) + [dest.defaultRemotePath, "~", "~/Downloads", "/tmp"]
        for c in candidates {
            let norm = sm.normalizeDisplayPath(c)
            if !list.contains(norm) { list.append(norm) }
        }
        return Array(list.prefix(6))
    }

    private func syncSelection() {
        let dests = allDestinations
        if let pre = sm.preselectedDestinationID, dests.contains(where: { $0.id == pre }) {
            selectedID = pre
        } else if let current = selectedID, dests.contains(where: { $0.id == current }) {
            // keep current
        } else if let last = sm.lastDestinationID, dests.contains(where: { $0.id == last }) {
            selectedID = last
        } else {
            selectedID = dests.first?.id
        }
        applyDefaultsForSelection()
    }

    private func applyDefaultsForSelection() {
        guard let dest = selectedDestination else { return }
        method = dest.defaultMethod
        if let recent = sm.recentFolders(for: dest.folderHistoryKey).first {
            remotePath = recent
        } else {
            remotePath = dest.defaultRemotePath.isEmpty ? "~" : dest.defaultRemotePath
        }
        if let peer = dest.peer, dest.needsCustomUser {
            customUser = ts.savedUser(for: peer) ?? NSUserName()
        }
    }

    static func loadDroppedURLs(from providers: [NSItemProvider], completion: @escaping @MainActor ([URL]) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    lock.withLock { urls.append(url) }
                } else if let url = item as? URL {
                    lock.withLock { urls.append(url) }
                } else if let str = item as? String, let url = URL(string: str) {
                    lock.withLock { urls.append(url) }
                }
            }
        }
        group.notify(queue: .main) {
            Task { @MainActor in completion(urls) }
        }
    }
}
