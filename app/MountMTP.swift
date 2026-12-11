// Mount MTP: a macOS menu-bar app that mounts any USB Android or MTP device as a
// Finder drive via the bundled mtpfs helper (macFUSE FSKit backend + libmtp) and
// provides a native Transfer & Sync GUI backed by the bundled mtp-sync helper.
// MIT licensed. See LICENSE.
import SwiftUI
import AppKit
import Foundation

let settingsPath = "System Settings > General > Login Items & Extensions > File System Extensions > macFUSE"
let logURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/MountMTP.log")
let androidHelpText = "Plug in your Android phone or Kindle, unlock it, and tap the USB notification to choose File Transfer / MTP."

/// Redact Kindle-style serial numbers (word boundary + 'G' + 9+ [0-9A-Z] containing at least one digit)
/// without redacting Android brand/model names like GALAXY, GOOGLE, or SM-G991B.
func redact(_ s: String) -> String {
    s.replacingOccurrences(
        of: "(?<![A-Za-z0-9])G(?=[0-9A-Z]*[0-9])[0-9A-Z]{9,}",
        with: "GR…(redacted)",
        options: .regularExpression
    )
}

func appendLog(_ s: String) {
    let line = redact(s.hasSuffix("\n") ? s : s + "\n")
    let df = ISO8601DateFormatter()
    df.timeZone = .current
    let stamped = line.split(separator: "\n", omittingEmptySubsequences: false)
        .filter { !$0.isEmpty }
        .map { "\(df.string(from: Date())) \($0)\n" }
        .joined()
    guard !stamped.isEmpty else { return }
    try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile()
        if let data = stamped.data(using: .utf8) { h.write(data) }
        try? h.close()
    } else {
        try? stamped.write(to: logURL, atomically: true, encoding: .utf8)
    }
}

/// Run a short command synchronously and return (exit code, combined output).
@discardableResult
func run(_ path: String, _ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do {
        try p.run()
    } catch {
        return (-1, "\(error)")
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

func isMounted(at path: String) -> Bool {
    guard !path.isEmpty else { return false }
    return run("/sbin/mount", []).1.contains(" on \(path) ")
}

func macFUSEInstalled() -> Bool {
    FileManager.default.fileExists(atPath: "/Library/Filesystems/macfuse.fs")
        && FileManager.default.fileExists(atPath: "/usr/local/lib/libfuse3.4.dylib")
}

/// Sanitize a device name for use as a /Volumes/<Name> directory name and Finder volume name.
func sanitizeVolumeName(_ raw: String) -> String {
    var s = raw
        .replacingOccurrences(of: "/", with: "-")
        .replacingOccurrences(of: ":", with: "-")
        .replacingOccurrences(of: "\0", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    while s.hasPrefix(".") { s.removeFirst() }
    s = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty { return "MTP Device" }
    return String(s.prefix(64))
}

/// Detect apps known to hold exclusive USB access to MTP devices.
/// Returns the display name of the conflicting app, or nil if none are running.
func detectConflictingApp() -> String? {
    let running = NSWorkspace.shared.runningApplications
    for app in running {
        let bid = (app.bundleIdentifier ?? "").lowercased()
        let file = (app.bundleURL?.lastPathComponent ?? "").lowercased()
        let name = (app.localizedName ?? "").lowercased()
        if bid.contains("android.mtpviewer")
            || file == "android file transfer.app"
            || file == "android file transfer agent.app"
            || name.contains("android file transfer") {
            return "Android File Transfer"
        }
        if bid.contains("openmtp") || file == "openmtp.app" || name == "openmtp" {
            return "OpenMTP"
        }
        if bid.contains("kovidgoyal.calibre") || file == "calibre.app" {
            return "Calibre"
        }
    }
    if run("/usr/bin/pgrep", ["-f", "Android File Transfer Agent"]).0 == 0
        || run("/usr/bin/pgrep", ["-f", "/Android File Transfer.app/"]).0 == 0 {
        return "Android File Transfer"
    }
    if run("/usr/bin/pgrep", ["-f", "/OpenMTP.app/"]).0 == 0 {
        return "OpenMTP"
    }
    if run("/usr/bin/pgrep", ["-f", "/calibre.app/"]).0 == 0 {
        return "Calibre"
    }
    return nil
}

/// Thread-safe holder for the currently mounted path (used on app termination).
final class MountPathTracker {
    static let shared = MountPathTracker()
    private let lock = NSLock()
    private var path: String?

    func set(_ newPath: String?) {
        lock.lock()
        path = newPath
        lock.unlock()
    }

    func get() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return path
    }
}

struct MTPDevice: Identifiable, Hashable {
    let index: Int
    let vidPid: String
    let name: String

    var id: String { "\(index):\(vidPid)" }
    var volumeName: String { sanitizeVolumeName(name) }
    var mountPoint: String { "/Volumes/\(volumeName)" }
}

func parseDeviceList(_ output: String) -> [MTPDevice] {
    var result: [MTPDevice] = []
    for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
        let parts = rawLine.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let idx = Int(parts[0].trimmingCharacters(in: .whitespaces)) else {
            continue
        }
        let vidPid = String(parts[1]).trimmingCharacters(in: .whitespaces)
        let name = String(parts[2]).trimmingCharacters(in: .whitespaces)
        guard !vidPid.isEmpty else { continue }
        result.append(MTPDevice(index: idx, vidPid: vidPid, name: name.isEmpty ? "MTP Device" : name))
    }
    return result
}

enum Phase: Equatable { case idle, mounting, mounted, unmounting }

@MainActor
final class Model: ObservableObject {
    @Published var phase: Phase = .idle
    @Published var status = "Not mounted"
    @Published var message: String? = nil
    @Published var devices: [MTPDevice] = []
    @Published var selectedDeviceID: String? = nil
    @Published var activeMountPoint: String = "/Volumes/MTP Device"
    @Published var activeDeviceName: String? = nil
    @Published var readOnly = UserDefaults.standard.bool(forKey: "readOnly") {
        didSet { UserDefaults.standard.set(readOnly, forKey: "readOnly") }
    }

    private var helper: Process?
    private var helperOutput = ""
    private var timer: Timer?
    private var isDiscovering = false

    var onOpenSyncWindow: (() -> Void)?

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    var helperPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/mtpfs").path
    }

    var selectedDevice: MTPDevice? {
        if let id = selectedDeviceID, let match = devices.first(where: { $0.id == id }) {
            return match
        }
        return devices.first
    }

    func setStatus(_ s: String, message m: String? = nil) {
        status = s
        message = m
        appendLog("status: \(s)" + (m.map { " | \($0)" } ?? ""))
    }

    func refresh() {
        guard phase == .idle || phase == .mounted else { return }
        if phase == .mounted {
            let mp = activeMountPoint
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let stillMounted = isMounted(at: mp)
                Task { @MainActor in
                    guard let self, self.phase == .mounted, self.activeMountPoint == mp else { return }
                    if !stillMounted {
                        self.phase = .idle
                        self.helper = nil
                        self.activeDeviceName = nil
                        MountPathTracker.shared.set(nil)
                        self.status = "Not mounted"
                        self.discoverDevices()
                    }
                }
            }
            return
        }
        discoverDevices()
    }

    func discoverDevices() {
        guard phase == .idle, !isDiscovering else { return }
        let path = helperPath
        guard FileManager.default.isExecutableFile(atPath: path) else { return }
        isDiscovering = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let res = run(path, ["--list"])
            let found = parseDeviceList(res.1)
            Task { @MainActor in
                guard let self else { return }
                self.isDiscovering = false
                guard self.phase == .idle else { return }
                self.devices = found
                if let current = self.selectedDeviceID, found.contains(where: { $0.id == current }) {
                    // keep existing selection
                } else {
                    self.selectedDeviceID = found.first?.id
                }
            }
        }
    }

    func openSyncWindow() {
        onOpenSyncWindow?()
    }

    func mount() {
        guard phase == .idle else { return }
        if !macFUSEInstalled() {
            setStatus("macFUSE is missing",
                      message: "Install macFUSE 5 from https://macfuse.github.io/ (approve it when macOS asks), then try again.")
            return
        }
        if let conflict = detectConflictingApp() {
            setStatus("\(conflict) is running",
                      message: "Quit \(conflict) first. Only one app can use an MTP device at a time.")
            return
        }
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            setStatus("App is damaged", message: "The bundled mtpfs helper is missing. Download the app again.")
            return
        }

        // Refresh device list synchronously if empty so a freshly plugged-in device is picked up immediately.
        if devices.isEmpty {
            let listRes = run(helperPath, ["--list"])
            devices = parseDeviceList(listRes.1)
            selectedDeviceID = devices.first?.id
        }

        guard let dev = selectedDevice else {
            setStatus("No MTP device found", message: androidHelpText)
            return
        }

        let targetMount = dev.mountPoint
        if isMounted(at: targetMount) {
            activeMountPoint = targetMount
            activeDeviceName = dev.name
            MountPathTracker.shared.set(targetMount)
            phase = .mounted
            setStatus("Mounted \(dev.name) at \(targetMount)")
            return
        }

        activeMountPoint = targetMount
        activeDeviceName = dev.name
        MountPathTracker.shared.set(targetMount)
        phase = .mounting
        setStatus("Mounting \(dev.name)…")
        helperOutput = ""

        var args: [String] = ["--device", String(dev.index), "--volname", dev.volumeName]
        if readOnly { args.append("--ro") }
        args.append(targetMount)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: helperPath)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else {
                h.readabilityHandler = nil
                return
            }
            let s = redact(String(decoding: d, as: UTF8.self))
            appendLog(s)
            Task { @MainActor in self?.helperOutput += s }
        }
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            // Allow final pipe chunks to arrive before classifying the exit.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                Task { @MainActor in self?.helperExited(code) }
            }
        }
        do {
            try p.run()
        } catch {
            phase = .idle
            MountPathTracker.shared.set(nil)
            setStatus("Couldn't start the helper", message: "\(error)")
            return
        }
        helper = p
        appendLog("started mtpfs pid \(p.processIdentifier) device=\(dev.index) (\(dev.vidPid)) \(readOnly ? "read-only" : "read-write") -> \(targetMount)")
        waitForMount(targetMount: targetMount, deviceName: dev.name, deadline: Date().addingTimeInterval(90))
    }

    private func waitForMount(targetMount: String, deviceName: String, deadline: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            Task { @MainActor in
                guard let self, self.phase == .mounting else { return }
                if isMounted(at: targetMount) {
                    self.phase = .mounted
                    self.setStatus("Mounted \(deviceName) at \(targetMount)" + (self.readOnly ? " (read-only)" : ""))
                } else if Date() > deadline {
                    self.setStatus("Still mounting after 90 s",
                                   message: "Check ~/Library/Logs/MountMTP.log. Use Unmount to stop.")
                    self.phase = .mounted // lets Unmount stop the helper
                } else {
                    self.waitForMount(targetMount: targetMount, deviceName: deviceName, deadline: deadline)
                }
            }
        }
    }

    private func helperExited(_ code: Int32) {
        helper = nil
        let out = helperOutput
        appendLog("mtpfs exited (\(code))")
        if phase == .unmounting || phase == .mounted {
            phase = .idle
            activeDeviceName = nil
            MountPathTracker.shared.set(nil)
            setStatus("Not mounted. Device released.", message: message)
            discoverDevices()
            return
        }
        phase = .idle
        activeDeviceName = nil
        MountPathTracker.shared.set(nil)

        if out.contains("extension not enabled") || out.contains("requires approval") {
            setStatus("File system extension is off",
                      message: "Turn it on once in \(settingsPath) (switch on), then Mount again. Don't enable kernel extensions in Recovery Mode; that isn't needed.")
        } else if out.contains("probably busy") || out.contains("LIBUSB_ERROR_BUSY") || out.contains("LIBUSB_ERROR_ACCESS") {
            let conflictNote = detectConflictingApp().map { "Quit \($0) first." }
                ?? "Quit Android File Transfer, OpenMTP, Calibre, or any other MTP app."
            setStatus("Device is busy", message: "Another app is using the device. \(conflictNote) Then try again.")
        } else if out.contains("no storage accessible") {
            setStatus("No storage accessible", message: androidHelpText)
        } else if out.contains("no MTP device") || out.contains("not found") {
            setStatus("No MTP device found", message: androidHelpText)
        } else {
            let tail = out.split(separator: "\n").suffix(3).joined(separator: "\n")
            setStatus("Mount failed", message: tail.isEmpty ? "exit code \(code)" : tail)
        }
        discoverDevices()
    }

    func unmount(then done: (() -> Void)? = nil) {
        guard phase == .mounted || phase == .mounting else {
            done?()
            return
        }
        phase = .unmounting
        setStatus("Unmounting…")
        let p = helper
        let mp = activeMountPoint
        DispatchQueue.global().async { [weak self] in
            var r = run("/sbin/umount", [mp])
            if r.0 != 0 && isMounted(at: mp) {
                r = run("/usr/sbin/diskutil", ["unmount", mp])
            }
            if let p = p {
                for _ in 0..<30 where p.isRunning { Thread.sleep(forTimeInterval: 0.5) }
                if p.isRunning {
                    p.terminate()
                    for _ in 0..<20 where p.isRunning { Thread.sleep(forTimeInterval: 0.5) }
                }
            }
            let still = isMounted(at: mp)
            let out = redact(r.1)
            Task { @MainActor in
                guard let self else {
                    done?()
                    return
                }
                if still {
                    self.phase = .mounted
                    self.setStatus("Couldn't unmount",
                                   message: "Close any Finder windows or apps using the device and try again. " + out)
                } else {
                    self.phase = .idle
                    self.helper = nil
                    self.activeDeviceName = nil
                    MountPathTracker.shared.set(nil)
                    self.setStatus("Not mounted. Device released.")
                    self.discoverDevices()
                }
                done?()
            }
        }
    }

    func openInFinder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: activeMountPoint))
    }

    func quit() {
        if phase == .mounted || phase == .mounting {
            unmount { NSApp.terminate(nil) }
        } else {
            NSApp.terminate(nil)
        }
    }
}

// MARK: - Transfer & Sync Engine Model

enum SyncDirection: String, CaseIterable, Identifiable {
    case push
    case pull
    case bisync

    var id: String { rawValue }
    var label: String {
        switch self {
        case .push: return "Mac → Device"
        case .pull: return "Device → Mac"
        case .bisync: return "Two-Way Sync"
        }
    }
}

enum ConflictPolicy: String, CaseIterable, Identifiable {
    case both
    case newer
    case left
    case right
    case skip

    var id: String { rawValue }
    var label: String {
        switch self {
        case .both: return "Keep both (safe)"
        case .newer: return "Keep newer"
        case .left: return "Prefer Mac"
        case .right: return "Prefer Device"
        case .skip: return "Skip"
        }
    }
}

struct SyncJob: Identifiable, Decodable {
    let jobId: String
    let state: String
    let mode: String
    let src: String
    let dst: String
    let doneFiles: Int
    let totalFiles: Int
    let doneBytes: Int64
    let totalBytes: Int64
    let updatedAt: String

    var id: String { jobId }
    var isIncomplete: Bool { state != "completed" }

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case state, mode, src, dst
        case doneFiles = "done_files"
        case totalFiles = "total_files"
        case doneBytes = "done_bytes"
        case totalBytes = "total_bytes"
        case updatedAt = "updated_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        jobId = try c.decode(String.self, forKey: .jobId)
        state = (try? c.decode(String.self, forKey: .state)) ?? "unknown"
        mode = (try? c.decode(String.self, forKey: .mode)) ?? "?"
        src = (try? c.decode(String.self, forKey: .src)) ?? ""
        dst = (try? c.decode(String.self, forKey: .dst)) ?? ""
        doneFiles = (try? c.decode(Int.self, forKey: .doneFiles)) ?? 0
        totalFiles = (try? c.decode(Int.self, forKey: .totalFiles)) ?? 0
        doneBytes = (try? c.decode(Int64.self, forKey: .doneBytes)) ?? 0
        totalBytes = (try? c.decode(Int64.self, forKey: .totalBytes)) ?? 0
        updatedAt = (try? c.decode(String.self, forKey: .updatedAt)) ?? ""
    }
}

@MainActor
final class SyncModel: ObservableObject {
    @Published var direction: SyncDirection = .push
    @Published var macFolder: String = ""
    @Published var deviceFolder: String = ""
    @Published var verifyChecksums: Bool = false
    @Published var propagateDeletes: Bool = false
    @Published var dryRun: Bool = false
    @Published var conflictPolicy: ConflictPolicy = .both

    @Published var isRunning: Bool = false
    @Published var statusLine: String = "Ready"
    @Published var output: String = ""
    @Published var jobs: [SyncJob] = []

    private var process: Process?

    var syncHelperPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/mtp-sync").path
    }

    var canStart: Bool {
        !isRunning
            && !macFolder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !deviceFolder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func applyDefaultDeviceFolderIfNeeded(mountedPath: String, isMounted: Bool) {
        guard isMounted else { return }
        if deviceFolder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            deviceFolder = mountedPath
        }
    }

    func chooseFolder(initialPath: String?, onSelect: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if let p = initialPath, !p.isEmpty, FileManager.default.fileExists(atPath: p) {
            panel.directoryURL = URL(fileURLWithPath: p)
        }
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            onSelect(url.path)
        }
    }

    func startTransfer() {
        guard canStart else { return }
        let mac = macFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let dev = deviceFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        var args: [String] = [direction.rawValue]
        if dryRun { args.append("--dry-run") }
        if verifyChecksums { args.append("--verify") }
        if propagateDeletes { args.append("--delete") }
        if direction == .bisync {
            args.append(contentsOf: ["--conflict", conflictPolicy.rawValue])
        }
        switch direction {
        case .push:
            args.append(contentsOf: [mac, dev])
        case .pull:
            args.append(contentsOf: [dev, mac])
        case .bisync:
            args.append(contentsOf: [mac, dev])
        }
        launchSync(args: args, description: "\(direction.label)")
    }

    func resumeJob(_ jobId: String) {
        guard !isRunning else { return }
        var args: [String] = ["resume", jobId]
        if dryRun { args.append("--dry-run") }
        launchSync(args: args, description: "Resuming job \(jobId)")
    }

    func stopTransfer() {
        guard let p = process, p.isRunning else { return }
        statusLine = "Stopping (saving checkpoint)…"
        appendOutput("\n[Stopping transfer — sending SIGINT to save resume checkpoint…]\n")
        p.interrupt()
    }

    func refreshJobs() {
        let helper = syncHelperPath
        guard FileManager.default.fileExists(atPath: helper) else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let res = run("/usr/bin/python3", [helper, "status", "--json"])
            let decoded: [SyncJob]
            if res.0 == 0, let data = res.1.data(using: .utf8),
               let parsed = try? JSONDecoder().decode([SyncJob].self, from: data) {
                decoded = parsed
            } else {
                decoded = []
            }
            Task { @MainActor in
                self?.jobs = decoded
            }
        }
    }

    func clearCompletedJobs() {
        let helper = syncHelperPath
        guard FileManager.default.fileExists(atPath: helper) else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let res = run("/usr/bin/python3", [helper, "clean"])
            Task { @MainActor in
                guard let self else { return }
                let msg = res.1.trimmingCharacters(in: .whitespacesAndNewlines)
                if !msg.isEmpty { self.appendOutput(msg + "\n") }
                self.refreshJobs()
            }
        }
    }

    func clearOutput() {
        output = ""
    }

    private func appendOutput(_ text: String) {
        let cleaned = redact(text)
        output += cleaned
        // Keep memory bounded for very large batch transfers.
        if output.count > 200_000 {
            output = String(output.suffix(150_000))
        }
    }

    private func launchSync(args: [String], description: String) {
        let helper = syncHelperPath
        guard FileManager.default.fileExists(atPath: helper) else {
            statusLine = "mtp-sync helper is missing"
            appendOutput("Error: bundled helper not found at \(helper)\n")
            return
        }
        isRunning = true
        statusLine = "Running: \(description)…"
        appendOutput("$ mtp-sync \(args.joined(separator: " "))\n")
        appendLog("mtp-sync start: \(args.joined(separator: " "))")

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-u", helper] + args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else {
                h.readabilityHandler = nil
                return
            }
            let chunk = String(decoding: d, as: UTF8.self)
            Task { @MainActor in self?.appendOutput(chunk) }
        }
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                Task { @MainActor in
                    guard let self else { return }
                    self.process = nil
                    self.isRunning = false
                    switch code {
                    case 0:
                        self.statusLine = "Completed"
                    case 130:
                        self.statusLine = "Paused (checkpoint saved — click Resume to continue)"
                    default:
                        self.statusLine = "Finished with exit code \(code)"
                    }
                    appendLog("mtp-sync exited (\(code))")
                    self.refreshJobs()
                }
            }
        }
        do {
            try p.run()
            process = p
        } catch {
            isRunning = false
            statusLine = "Failed to start mtp-sync"
            appendOutput("Error: \(error)\n")
        }
    }
}

// MARK: - Sync Window Controller & SwiftUI View

@MainActor
final class SyncWindowManager {
    private var window: NSWindow?

    nonisolated init() {}

    func show(mountModel: Model, syncModel: SyncModel) {
        syncModel.applyDefaultDeviceFolderIfNeeded(
            mountedPath: mountModel.activeMountPoint,
            isMounted: mountModel.phase == .mounted
        )
        syncModel.refreshJobs()

        if let existing = window {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let rootView = SyncWindowView(mountModel: mountModel, syncModel: syncModel)
        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(contentViewController: hosting)
        win.title = "MTP Transfer & Sync"
        win.setContentSize(NSSize(width: 680, height: 640))
        win.minSize = NSSize(width: 560, height: 500)
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.isReleasedWhenClosed = false
        win.center()
        self.window = win

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }
}

struct SyncWindowView: View {
    @ObservedObject var mountModel: Model
    @ObservedObject var syncModel: SyncModel

    private static func formatBytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Direction
            VStack(alignment: .leading, spacing: 6) {
                Text("Transfer Mode")
                    .font(.headline)
                Picker("Direction", selection: $syncModel.direction) {
                    ForEach(SyncDirection.allCases) { dir in
                        Text(dir.label).tag(dir)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(syncModel.isRunning)
            }

            // Folder pickers
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Mac Folder:")
                        .frame(width: 96, alignment: .trailing)
                    TextField("/Users/you/Folder", text: $syncModel.macFolder)
                        .textFieldStyle(.roundedBorder)
                        .disabled(syncModel.isRunning)
                    Button("Choose…") {
                        syncModel.chooseFolder(initialPath: syncModel.macFolder) { path in
                            syncModel.macFolder = path
                        }
                    }
                    .disabled(syncModel.isRunning)
                }

                HStack {
                    Text("Device Folder:")
                        .frame(width: 96, alignment: .trailing)
                    TextField(mountModel.activeMountPoint, text: $syncModel.deviceFolder)
                        .textFieldStyle(.roundedBorder)
                        .disabled(syncModel.isRunning)
                    Button("Choose…") {
                        let start = syncModel.deviceFolder.isEmpty
                            ? (mountModel.phase == .mounted ? mountModel.activeMountPoint : "/Volumes")
                            : syncModel.deviceFolder
                        syncModel.chooseFolder(initialPath: start) { path in
                            syncModel.deviceFolder = path
                        }
                    }
                    .disabled(syncModel.isRunning)
                }

                if mountModel.phase != .mounted {
                    HStack(spacing: 8) {
                        Spacer().frame(width: 96)
                        Text("Tip: Mount your device first so its folder appears under /Volumes.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("Mount Device") { mountModel.mount() }
                            .controlSize(.small)
                            .disabled(mountModel.phase != .idle)
                    }
                } else if syncModel.deviceFolder != mountModel.activeMountPoint {
                    HStack(spacing: 8) {
                        Spacer().frame(width: 96)
                        Button("Use Mounted Device (\(mountModel.activeMountPoint))") {
                            syncModel.deviceFolder = mountModel.activeMountPoint
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        .disabled(syncModel.isRunning)
                    }
                }
            }

            // Options
            GroupBox("Options") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Verify SHA-256 checksums", isOn: $syncModel.verifyChecksums)
                        .disabled(syncModel.isRunning)

                    VStack(alignment: .leading, spacing: 2) {
                        Toggle("Propagate deletions", isOn: $syncModel.propagateDeletes)
                            .disabled(syncModel.isRunning)
                        Text("Deletes on MTP devices are permanent (no Trash).")
                            .font(.caption)
                            .foregroundColor(syncModel.propagateDeletes ? .orange : .secondary)
                            .padding(.leading, 20)
                    }

                    Toggle("Dry run (preview only)", isOn: $syncModel.dryRun)
                        .disabled(syncModel.isRunning)

                    if syncModel.direction == .bisync {
                        HStack {
                            Text("Conflicts:")
                            Picker("Conflicts", selection: $syncModel.conflictPolicy) {
                                ForEach(ConflictPolicy.allCases) { policy in
                                    Text(policy.label).tag(policy)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 220)
                            .disabled(syncModel.isRunning)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            // Action bar
            HStack(spacing: 10) {
                Button {
                    syncModel.startTransfer()
                } label: {
                    Label("Start / Resume Transfer", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!syncModel.canStart)

                Button {
                    syncModel.stopTransfer()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .disabled(!syncModel.isRunning)

                if syncModel.isRunning {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(syncModel.statusLine)
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
            }

            // Saved / Interrupted Jobs
            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Saved / Interrupted Jobs")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                        Spacer()
                        Button("Refresh") { syncModel.refreshJobs() }
                            .controlSize(.small)
                        Button("Clear Completed") { syncModel.clearCompletedJobs() }
                            .controlSize(.small)
                            .disabled(syncModel.isRunning || !syncModel.jobs.contains(where: { !$0.isIncomplete }))
                    }

                    if syncModel.jobs.isEmpty {
                        Text("No saved transfer or sync jobs.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.vertical, 4)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(syncModel.jobs) { job in
                                    HStack(alignment: .center, spacing: 8) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(job.mode.uppercased())
                                                    .font(.caption2)
                                                    .fontWeight(.bold)
                                                Text(job.state)
                                                    .font(.caption)
                                                    .foregroundColor(job.isIncomplete ? .orange : .green)
                                                Text("\(job.doneFiles)/\(job.totalFiles) files (\(Self.formatBytes(job.doneBytes)) / \(Self.formatBytes(job.totalBytes)))")
                                                    .font(.caption)
                                                    .foregroundColor(.secondary)
                                            }
                                            Text("\(job.src) → \(job.dst)")
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                        Spacer()
                                        if job.isIncomplete {
                                            Button("Resume") {
                                                syncModel.resumeJob(job.jobId)
                                            }
                                            .controlSize(.small)
                                            .disabled(syncModel.isRunning)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                        .frame(maxHeight: 110)
                    }
                }
                .padding(4)
            }

            // Live Output / Progress
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Live Output")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Spacer()
                    Button("Clear Log") { syncModel.clearOutput() }
                        .controlSize(.small)
                        .disabled(syncModel.output.isEmpty)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(syncModel.output.isEmpty ? "Transfer output will appear here." : syncModel.output)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(syncModel.output.isEmpty ? .secondary : .primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .padding(8)
                            Color.clear
                                .frame(height: 1)
                                .id("logBottom")
                        }
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .onChange(of: syncModel.output) { _, _ in
                        proxy.scrollTo("logBottom", anchor: .bottom)
                    }
                }
                .frame(minHeight: 130)
            }
        }
        .padding(16)
        .onAppear {
            syncModel.applyDefaultDeviceFolderIfNeeded(
                mountedPath: mountModel.activeMountPoint,
                isMounted: mountModel.phase == .mounted
            )
            syncModel.refreshJobs()
        }
    }
}

// MARK: - App Delegate & URL Scheme Handler

/// Handles mountmtp://mount, mountmtp://unmount, mountmtp://sync, mountmtp://quit
/// (and mountkindle:// for backwards compatibility).
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: Model?
    var syncModel: SyncModel?
    let windowManager = SyncWindowManager()

    func applicationDidFinishLaunching(_ n: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
        appendLog("Mount MTP started")
    }

    @objc func handleURL(_ e: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let s = e.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let u = URL(string: s) else { return }
        Task { @MainActor in
            guard let m = self.model else { return }
            switch (u.host ?? "").lowercased() {
            case "mount":
                m.mount()
            case "unmount":
                m.unmount()
            case "sync":
                if let sm = self.syncModel {
                    self.windowManager.show(mountModel: m, syncModel: sm)
                }
            case "quit":
                m.quit()
            default:
                break
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Release the device if the app is quit while mounted (for example at logout).
        if let mp = MountPathTracker.shared.get(), isMounted(at: mp) {
            _ = run("/sbin/umount", [mp])
        }
        return .terminateNow
    }
}

// MARK: - App Entrypoint & Menu Bar

@main
struct MountMTPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = Model()
    @StateObject private var syncModel = SyncModel()

    private func bindDelegate() {
        let d = delegate
        let m = model
        let sm = syncModel
        d.model = m
        d.syncModel = sm
        m.onOpenSyncWindow = { [weak d, weak m, weak sm] in
            guard let d, let m, let sm else { return }
            d.windowManager.show(mountModel: m, syncModel: sm)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
                .onAppear {
                    bindDelegate()
                    model.discoverDevices()
                }
        } label: {
            Image(systemName: model.phase == .mounted ? "externaldrive.fill" : "externaldrive")
                .onAppear { bindDelegate() }
        }
        .menuBarExtraStyle(.menu)
    }
}

struct MenuContent: View {
    @ObservedObject var model: Model

    var body: some View {
        Text(model.status)
        if let m = model.message {
            Text(m)
        }
        if model.phase == .idle {
            if model.devices.count == 1, let dev = model.devices.first {
                Text("Device: \(dev.name) (\(dev.vidPid))")
            } else if model.devices.count > 1 {
                Divider()
                Section("Connected Devices") {
                    ForEach(model.devices) { dev in
                        Button {
                            model.selectedDeviceID = dev.id
                        } label: {
                            let mark = (model.selectedDevice?.id == dev.id) ? "✓ " : "   "
                            Text("\(mark)\(dev.name) (\(dev.vidPid))")
                        }
                    }
                }
            }
        }
        Divider()
        Button("Mount") { model.mount() }
            .disabled(model.phase != .idle)
        Button("Unmount") { model.unmount() }
            .disabled(model.phase != .mounted)
        Button("Open in Finder") { model.openInFinder() }
            .disabled(model.phase != .mounted)
        Toggle("Read-only", isOn: $model.readOnly)
            .disabled(model.phase != .idle)
        Divider()
        Button("Sync & Batch Transfer…") { model.openSyncWindow() }
        Divider()
        Text(model.readOnly
             ? "Read-only: changes are refused"
             : "Read-write: deletes on MTP devices are permanent")
        Button("Quit") { model.quit() }
            .keyboardShortcut("q")
    }
}
