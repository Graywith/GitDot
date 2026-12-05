import AppKit
import Combine
import FinderSync
import Foundation
import os

final class SnapshotStore {
    static let shared = SnapshotStore()
    private let queue = DispatchQueue(label: "GitDot.snapshot-writer", qos: .utility)
    private var previous: [String: RepositorySnapshot] = [:]
    private var revisions: [String: UUID] = [:]
    private var observer: NSObjectProtocol?
    private var needsStartupCleanup = true

    func observePreferences() {
        observer = NotificationCenter.default.addObserver(forName: .init("GitDotBadgePreferencesChanged"), object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.write(self.previous) }
        }
    }

    func publish(_ values: [String: RepositorySnapshot]) {
        queue.async { self.write(values) }
    }

    private func write(_ values: [String: RepositorySnapshot]) {
        let fm = FileManager.default
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        do {
            try fm.createDirectory(at: Exchange.directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            var next: [String: UUID] = [:]
            for (root, snapshot) in values {
                if let id = revisions[root], previous[root] == snapshot {
                    next[root] = id
                } else {
                    let id = UUID()
                    try encoder.encode(snapshot).write(to: Exchange.file(id), options: .atomic)
                    next[root] = id
                }
            }
            func setting(_ name: String) -> Bool { UserDefaults.standard.object(forKey: name) as? Bool ?? true }
            let index = Exchange.Index(revisions: next, showClean: setting("showClean"),
                                       showIgnored: setting("showIgnored"), showDirectories: setting("showDirectories"))
            try encoder.encode(index).write(to: Exchange.index, options: .atomic)
            let old = Set(revisions.values).subtracting(next.values)
            revisions = next
            previous = values
            DistributedNotificationCenter.default().postNotificationName(Exchange.changed, object: nil, userInfo: nil, deliverImmediately: true)
            for id in old { try? fm.removeItem(at: Exchange.file(id)) }
            if needsStartupCleanup {
                needsStartupCleanup = false
                do {
                    try Exchange.removeExpiredSnapshots(in: Exchange.directory, preserving: Set(next.values),
                                                        olderThan: Date().addingTimeInterval(-24 * 60 * 60))
                } catch {
                    Logger(subsystem: "org.gitdot.GitDot", category: "cache")
                        .error("Snapshot cleanup failed: \(error.localizedDescription)")
                }
            }
        } catch {
            Logger(subsystem: "org.gitdot.GitDot", category: "cache").error("Snapshot write failed: \(error.localizedDescription)")
        }
    }
}

func startGitDotIPC(monitor: Monitor) {
    SnapshotStore.shared.observePreferences()
}

@MainActor
final class BadgeConflictMonitor: ObservableObject {
    @Published private(set) var status: BadgeConflictStatus = .pending

    private let monitor: Monitor
    private let probeQueue = DispatchQueue(label: "GitDot.pluginkit-probe", qos: .utility)
    private var heartbeatWatcher: DispatchSourceFileSystemObject?
    private var lastHeartbeat: Exchange.Heartbeat?
    private var activeObserver: NSObjectProtocol?
    private var repoSubscription: AnyCancellable?
    private var graceWorkItem: DispatchWorkItem?
    private var cachedOtherExtensions: [String] = []
    private var lastProbeAt: Date = .distantPast
    private var probeInFlight = false

    init(monitor: Monitor) {
        self.monitor = monitor
    }

    deinit {
        graceWorkItem?.cancel()
        heartbeatWatcher?.cancel()
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
    }

    func start() {
        do {
            heartbeatWatcher = try Exchange.Heartbeat.observeChanges(on: .main) { [weak self] in
                guard let self, let heartbeat = Exchange.Heartbeat.read(), heartbeat != self.lastHeartbeat else { return }
                self.refresh()
            }
        } catch {
            Logger(subsystem: "org.gitdot.GitDot", category: "finder-check")
                .error("Could not watch Finder status: \(error.localizedDescription)")
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh(forceExtensionProbe: true) }
        }
        repoSubscription = monitor.$repositories.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.refresh(forceExtensionProbe: false)
        }
        refresh(forceExtensionProbe: false)
    }

    func refresh(forceExtensionProbe: Bool = false) {
        graceWorkItem?.cancel()
        graceWorkItem = nil

        let now = Date()
        let heartbeat = Exchange.Heartbeat.read()
        lastHeartbeat = heartbeat
        let enabled = FIFinderSyncController.isExtensionEnabled
        let hasRepos = !monitor.repositories.isEmpty

        let evaluated = BadgeConflictEvaluator.evaluate(
            heartbeat: heartbeat,
            now: now,
            conflictingExtensions: cachedOtherExtensions,
            extensionEnabled: enabled,
            hasMonitoredRepositories: hasRepos
        )
        if status != evaluated {
            status = evaluated
        }

        if evaluated.isWarning {
            probeOtherExtensionsIfNeeded(force: forceExtensionProbe)
        } else if let delay = BadgeConflictEvaluator.nextCheckDelay(
            heartbeat: heartbeat,
            now: now,
            extensionEnabled: enabled,
            hasMonitoredRepositories: hasRepos
        ) {
            let work = DispatchWorkItem { [weak self] in
                self?.refresh(forceExtensionProbe: true)
            }
            graceWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.15, execute: work)
        }
    }

    private func probeOtherExtensionsIfNeeded(force: Bool) {
        let now = Date()
        guard !probeInFlight else { return }
        guard force || now.timeIntervalSince(lastProbeAt) >= 3 else { return }
        probeInFlight = true
        lastProbeAt = now
        probeQueue.async { [weak self] in
            let names = Self.detectOtherEnabledFinderExtensions()
            DispatchQueue.main.async {
                guard let self else { return }
                self.probeInFlight = false
                self.cachedOtherExtensions = names
                if self.status.isWarning {
                    let updated = BadgeConflictStatus.badgesMayBeBlocked(conflictingExtensions: names)
                    if self.status != updated {
                        self.status = updated
                    }
                }
            }
        }
    }

    private nonisolated static func detectOtherEnabledFinderExtensions() -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        process.arguments = ["-mAvvv", "-p", "com.apple.FinderSync"]
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return []
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else {
            return []
        }
        return BadgeConflictEvaluator.parseEnabledFinderExtensions(from: text)
    }
}

@MainActor
final class ChecklistMonitor: ObservableObject {
    @Published private(set) var report: ChecklistReport

    private let monitor: Monitor
    private let conflictMonitor: BadgeConflictMonitor
    private let probeQueue = DispatchQueue(label: "GitDot.checklist-probe", qos: .utility)
    private var cancellables = Set<AnyCancellable>()
    private var cachedGitVersion: String?
    private var gitProbeInFlight = false

    init(monitor: Monitor, conflictMonitor: BadgeConflictMonitor) {
        self.monitor = monitor
        self.conflictMonitor = conflictMonitor
        self.report = ChecklistEvaluator.evaluate(ChecklistInput(
            finderExtensionEnabled: FIFinderSyncController.isExtensionEnabled,
            gitVersion: nil,
            repositoryCount: monitor.repositories.count,
            parentCount: monitor.parents.filter { !monitor.disabledParents.contains($0) }.count,
            badgeConflict: conflictMonitor.status
        ))
    }

    func start() {
        monitor.$repositories.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.evaluateCurrent()
        }.store(in: &cancellables)
        monitor.$parents.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.evaluateCurrent()
        }.store(in: &cancellables)
        monitor.$disabledParents.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.evaluateCurrent()
        }.store(in: &cancellables)
        conflictMonitor.$status.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.evaluateCurrent()
        }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.recheck()
            }
            .store(in: &cancellables)
        recheck()
    }

    func recheck() {
        conflictMonitor.refresh(forceExtensionProbe: true)
        evaluateCurrent()
        probeGitVersion()
    }

    func restartFinder() {
        probeQueue.async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            process.arguments = ["Finder"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.recheck()
        }
    }

    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
            NSWorkspace.shared.open(url)
        }
    }

    private func evaluateCurrent() {
        let next = ChecklistEvaluator.evaluate(ChecklistInput(
            finderExtensionEnabled: FIFinderSyncController.isExtensionEnabled,
            gitVersion: cachedGitVersion,
            repositoryCount: monitor.repositories.count,
            parentCount: monitor.parents.filter { !monitor.disabledParents.contains($0) }.count,
            badgeConflict: conflictMonitor.status
        ))
        if report != next {
            report = next
        }
    }

    private func probeGitVersion() {
        guard !gitProbeInFlight else { return }
        gitProbeInFlight = true
        probeQueue.async { [weak self] in
            let version = Self.detectGitVersion()
            DispatchQueue.main.async {
                guard let self else { return }
                self.gitProbeInFlight = false
                self.cachedGitVersion = version
                self.evaluateCurrent()
            }
        }
    }

    private nonisolated static func detectGitVersion() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--version"]
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        return text
    }
}
