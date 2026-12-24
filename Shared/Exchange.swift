import Foundation

/// Shared exchange directory between the menu-bar process and the sandboxed
/// Finder Sync extension (`index.plist` + revision snapshots are written by the
/// main app; `heartbeat.plist` is written by the Finder extension).
enum Exchange {
    static let directory: URL = {
        let home: URL
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            home = URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser
        }
        return home.appendingPathComponent("Library/Application Support/org.gitdot.GitDot", isDirectory: true)
    }()
    static let index = directory.appendingPathComponent("index.plist")
    static let heartbeat = directory.appendingPathComponent("heartbeat.plist")
    static let changed = Notification.Name("org.gitdot.GitDot.snapshot-changed")

    struct Index: Codable {
        var revisions: [String: UUID]
        var showClean: Bool
        var showIgnored: Bool
        var showDirectories: Bool
        var projectParents: [String]? = nil
    }

    /// Include explicitly configured parent folders only when an active repository icon
    /// can appear directly in that Finder view. Do not mark unrelated siblings.
    static func visibleRepositoryFolders(configuredParents: [String], repositoryRoots: Set<String>,
                                         showDirectories: Bool) -> [String: [String]] {
        guard showDirectories else { return [:] }
        let allowed = Set(configuredParents)
        var result: [String: [String]] = [:]
        for root in repositoryRoots.sorted() {
            let parent = (root as NSString).deletingLastPathComponent
            if allowed.contains(parent) { result[parent, default: []].append(root) }
        }
        return result
    }

    struct Heartbeat: Codable, Equatable {
        var sessionStartedAt: Date
        var firstObservedAt: Date?
        var lastObservedAt: Date?
        var lastBadgeRequestAt: Date?
        private(set) var observedDirectory: String?
        private(set) var lastBadgeSubmissionAt: Date?

        init(sessionStartedAt: Date? = nil,
             firstObservedAt: Date? = nil,
             lastObservedAt: Date? = nil,
             lastBadgeRequestAt: Date? = nil) {
            let first = firstObservedAt ?? lastObservedAt
            let earliest = [first, lastObservedAt, lastBadgeRequestAt].compactMap { $0 }.min() ?? Date()
            self.sessionStartedAt = sessionStartedAt ?? earliest
            self.firstObservedAt = first
            self.lastObservedAt = lastObservedAt
            self.lastBadgeRequestAt = lastBadgeRequestAt
        }

        mutating func beginChecking(directory: String, at now: Date) {
            observedDirectory = directory
            firstObservedAt = now
            lastObservedAt = now
            lastBadgeRequestAt = nil
            lastBadgeSubmissionAt = nil
        }

        mutating func didSubmitBadge(in directory: String, at now: Date) -> Bool {
            guard directory == observedDirectory, lastBadgeSubmissionAt == nil else { return false }
            lastBadgeSubmissionAt = now
            return true
        }

        mutating func didRequestBadge(in directory: String, at now: Date) -> Bool {
            guard directory == observedDirectory, lastBadgeRequestAt == nil else { return false }
            lastBadgeRequestAt = now
            return true
        }

        mutating func endChecking(directory: String) -> Bool {
            guard directory == observedDirectory else { return false }
            observedDirectory = nil
            firstObservedAt = nil
            lastObservedAt = nil
            lastBadgeRequestAt = nil
            lastBadgeSubmissionAt = nil
            return true
        }

        static func read(from url: URL = Exchange.heartbeat) -> Heartbeat? {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? PropertyListDecoder().decode(Heartbeat.self, from: data)
        }

        static func observeChanges(in directory: URL = Exchange.directory, on queue: DispatchQueue,
                                   handler: @escaping () -> Void) throws -> DispatchSourceFileSystemObject {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let descriptor = open(directory.path, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            // Heartbeats are atomically replaced, so watch the parent directory.
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                                                                  eventMask: .write, queue: queue)
            source.setEventHandler(handler: handler)
            source.setCancelHandler { close(descriptor) }
            source.resume()
            return source
        }

        func write(to url: URL = Exchange.heartbeat) throws {
            let fm = FileManager.default
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(self).write(to: url, options: .atomic)
        }
    }

    static func file(_ revision: UUID) -> URL {
        directory.appendingPathComponent(revision.uuidString + ".plist")
    }

    static func removeExpiredSnapshots(in directory: URL, preserving active: Set<UUID>,
                                       olderThan cutoff: Date) throws {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        for file in files where file.pathExtension == "plist" {
            guard let revision = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  !active.contains(revision),
                  let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate, modified < cutoff else { continue }
            do { try manager.removeItem(at: file) }
            catch let error as CocoaError where error.code == .fileNoSuchFile {}
        }
    }
}

enum FinderPath {
    static func item(_ url: URL) -> String {
        let item = url.standardizedFileURL
        guard item.path != "/" else { return item.path }
        let parent = directory(item.deletingLastPathComponent())
        return (parent as NSString).appendingPathComponent(item.lastPathComponent)
    }

    static func directory(_ url: URL) -> String {
        let fm = FileManager.default
        var current = url
        var suffix: [String] = []
        while current.path != "/", !fm.fileExists(atPath: current.path) {
            suffix.append(current.lastPathComponent)
            current.deleteLastPathComponent()
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in suffix.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }
}

enum BadgeConflictStatus: Equatable {
    case pending
    case checking
    case submitted
    case ok
    case badgesMayBeBlocked(conflictingExtensions: [String])

    var isWarning: Bool {
        if case .badgesMayBeBlocked = self { return true }
        return false
    }
}

/// The open folder owns the grace timer; the Finder process owns the last
/// completed check. Keep it in the menu-bar app only, never in the heartbeat.
struct BadgeConflictSession {
    private var currentFinder: Date?
    private var lastResult: BadgeConflictStatus = .pending

    static func startDate(pid: Int32, launchDate: Date?) -> Date? {
        if let launchDate { return launchDate }
        // Finder can report a nil NSRunningApplication.launchDate.
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }

    mutating func evaluate(heartbeat: Exchange.Heartbeat?, finderStartedAt: Date?, now: Date = Date(),
                           conflictingExtensions: [String] = [], extensionEnabled: Bool = true,
                           hasMonitoredRepositories: Bool = true) -> (status: BadgeConflictStatus, delay: TimeInterval?) {
        guard extensionEnabled, hasMonitoredRepositories, let finderStartedAt else {
            self = Self()
            return (.pending, nil)
        }
        if currentFinder != finderStartedAt {
            currentFinder = finderStartedAt
            lastResult = .pending
        }
        if lastResult.isWarning { lastResult = .badgesMayBeBlocked(conflictingExtensions: conflictingExtensions) }
        guard let heartbeat, heartbeat.observedDirectory != nil,
              let observed = heartbeat.firstObservedAt ?? heartbeat.lastObservedAt, observed >= finderStartedAt else {
            return (lastResult, nil)
        }
        let result = BadgeConflictEvaluator.evaluate(heartbeat: heartbeat, now: now,
                                                       conflictingExtensions: conflictingExtensions)
        switch result {
        case .pending, .checking:
            return (lastResult == .pending ? result : lastResult,
                    BadgeConflictEvaluator.nextCheckDelay(heartbeat: heartbeat, now: now))
        case .submitted:
            lastResult = result
            return (result, BadgeConflictEvaluator.nextCheckDelay(heartbeat: heartbeat, now: now))
        case .ok, .badgesMayBeBlocked:
            lastResult = result
            return (result, nil)
        }
    }
}

enum BadgeConflictEvaluator {
    static let defaultGraceInterval: TimeInterval = 5

    static func evaluate(heartbeat: Exchange.Heartbeat?,
                         now: Date = Date(),
                         graceInterval: TimeInterval = defaultGraceInterval,
                         conflictingExtensions: [String] = [],
                         extensionEnabled: Bool = true,
                         hasMonitoredRepositories: Bool = true) -> BadgeConflictStatus {
        guard extensionEnabled, hasMonitoredRepositories, let heartbeat else { return .pending }
        if let lastBadge = heartbeat.lastBadgeRequestAt, lastBadge >= heartbeat.sessionStartedAt {
            return .ok
        }
        if let submitted = heartbeat.lastBadgeSubmissionAt, submitted >= heartbeat.sessionStartedAt {
            if !conflictingExtensions.isEmpty, let observed = heartbeat.firstObservedAt ?? heartbeat.lastObservedAt,
               now.timeIntervalSince(observed) >= graceInterval {
                return .badgesMayBeBlocked(conflictingExtensions: conflictingExtensions)
            }
            return .submitted
        }
        guard let observedSince = heartbeat.firstObservedAt ?? heartbeat.lastObservedAt else { return .pending }
        guard now.timeIntervalSince(observedSince) >= graceInterval else { return .checking }
        return .badgesMayBeBlocked(conflictingExtensions: conflictingExtensions)
    }

    /// Returns the remaining time until the grace window elapses when observing
    /// has started but no badge request has arrived in the current session.
    static func nextCheckDelay(heartbeat: Exchange.Heartbeat?,
                               now: Date = Date(),
                               graceInterval: TimeInterval = defaultGraceInterval,
                               extensionEnabled: Bool = true,
                               hasMonitoredRepositories: Bool = true) -> TimeInterval? {
        guard extensionEnabled, hasMonitoredRepositories,
              let heartbeat,
              let observedSince = heartbeat.firstObservedAt ?? heartbeat.lastObservedAt else {
            return nil
        }
        if let lastBadge = heartbeat.lastBadgeRequestAt, lastBadge >= heartbeat.sessionStartedAt {
            return nil
        }
        let remaining = graceInterval - now.timeIntervalSince(observedSince)
        return remaining > 0 ? remaining : nil
    }

    /// Parses `pluginkit -mAvvv -p com.apple.FinderSync` output and returns display
    /// names of enabled Finder Sync extensions other than GitDot.
    static func parseEnabledFinderExtensions(from output: String,
                                             excludingBundleID: String = "org.gitdot.GitDot.Finder") -> [String] {
        struct Entry {
            var enabled: Bool
            var identifier: String
            var displayName: String?
            var parentName: String?
            var shortName: String?
        }

        var entries: [Entry] = []
        var current: Entry?

        func commitCurrent() {
            if let entry = current {
                entries.append(entry)
                current = nil
            }
        }

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.hasPrefix("\t") {
                guard var entry = current else { continue }
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if let range = trimmed.range(of: " = ") {
                    let key = String(trimmed[..<range.lowerBound])
                    let value = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty {
                        switch key {
                        case "Display Name": entry.displayName = value
                        case "Parent Name": entry.parentName = value
                        case "Short Name": entry.shortName = value
                        default: break
                        }
                    }
                    current = entry
                }
                continue
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || (trimmed.hasPrefix("(") && trimmed.hasSuffix(")")) {
                commitCurrent()
                continue
            }

            commitCurrent()
            let enabled = line.hasPrefix("+")
            var remainder = trimmed
            while let first = remainder.first, "+-!?=".contains(first) {
                remainder.removeFirst()
            }
            remainder = remainder.trimmingCharacters(in: .whitespaces)
            if let paren = remainder.firstIndex(of: "(") {
                remainder = String(remainder[..<paren]).trimmingCharacters(in: .whitespaces)
            }
            guard !remainder.isEmpty else { continue }
            current = Entry(enabled: enabled, identifier: remainder)
        }
        commitCurrent()

        var seen = Set<String>()
        var names: [String] = []
        for entry in entries where entry.enabled {
            if entry.identifier == excludingBundleID || entry.identifier.hasPrefix("com.apple.") {
                continue
            }
            let name = entry.displayName ?? entry.parentName ?? entry.shortName ?? entry.identifier
            if seen.insert(name).inserted {
                names.append(name)
            }
        }
        return names
    }
}

enum ChecklistItemID: String, CaseIterable, Equatable {
    case gitAvailable
    case watchDirectories
    case finderExtension
    case badgeNotBlocked
}

struct ChecklistInput: Equatable {
    var finderExtensionEnabled: Bool
    var gitVersion: String?
    var repositoryCount: Int
    var parentCount: Int
    var badgeConflict: BadgeConflictStatus
}

enum ChecklistItemKind: Equatable {
    case finderExtension(enabled: Bool)
    case gitAvailable(version: String?)
    case watchDirectories(repositoryCount: Int, parentCount: Int)
    case badgeNotBlocked(BadgeConflictStatus)
}

struct ChecklistItem: Identifiable, Equatable {
    let id: ChecklistItemID
    let passed: Bool
    let kind: ChecklistItemKind
}

struct ChecklistReport: Equatable {
    let items: [ChecklistItem]

    var failedCount: Int {
        items.filter { !$0.passed && $0.kind != .badgeNotBlocked(.pending) && $0.kind != .badgeNotBlocked(.checking) && $0.kind != .badgeNotBlocked(.submitted) }.count
    }

    var hasPendingCheck: Bool {
        items.contains { $0.kind == .badgeNotBlocked(.pending) || $0.kind == .badgeNotBlocked(.checking) || $0.kind == .badgeNotBlocked(.submitted) }
    }

    var allPassed: Bool {
        failedCount == 0 && !hasPendingCheck
    }
}

enum ChecklistEvaluator {
    static func evaluate(_ input: ChecklistInput) -> ChecklistReport {
        let extPassed = input.finderExtensionEnabled
        let gitPassed = input.gitVersion.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let dirsPassed = input.repositoryCount > 0 || input.parentCount > 0

        return ChecklistReport(items: [
            ChecklistItem(
                id: .gitAvailable,
                passed: gitPassed,
                kind: .gitAvailable(version: gitPassed ? input.gitVersion : nil)
            ),
            ChecklistItem(
                id: .watchDirectories,
                passed: dirsPassed,
                kind: .watchDirectories(repositoryCount: input.repositoryCount, parentCount: input.parentCount)
            ),
            ChecklistItem(
                id: .finderExtension,
                passed: extPassed,
                kind: .finderExtension(enabled: extPassed)
            ),
            ChecklistItem(
                id: .badgeNotBlocked,
                passed: input.badgeConflict == .ok,
                kind: .badgeNotBlocked(input.badgeConflict)
            )
        ])
    }
}
