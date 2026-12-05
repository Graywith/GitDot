import AppKit
import Combine
import CoreServices
import Foundation
import os

/// Coalesces bursts without indefinitely deferring a refresh during a long edit.
final class EventBatch {
    private let queue: DispatchQueue
    private let delay: TimeInterval
    private var first: DispatchTime?
    private var last = DispatchTime.now()
    private var latest: (() -> Void)?

    init(on queue: DispatchQueue, delay: TimeInterval = 0.35) {
        self.queue = queue
        self.delay = delay
    }

    func schedule(_ action: @escaping () -> Void) {
        latest = action
        last = .now()
        guard first == nil else { return }
        first = last
        queue.asyncAfter(deadline: last + delay) { self.fire() }
    }

    private func fire() {
        guard let first else { return }
        let due = min(first + 3 * delay, last + delay)
        if due > .now() {
            queue.asyncAfter(deadline: due) { self.fire() }
            return
        }
        let action = latest
        self.first = nil
        latest = nil
        action?()
    }
}

private struct Selection: Codable {
    var path: String
    var bookmark: Data?

    init(_ url: URL) {
        path = url.resolvingSymlinksInPath().standardizedFileURL.path
        bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    mutating func resolve() {
        guard let bookmark else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return }
        if url.path != path || stale { self = Selection(url) }
    }
}

private struct Selections: Codable {
    var manual: [Selection] = []
    var parents: [Selection] = []
    var excluded: Set<String> = []
    var disabledRepositories: Set<String> = []
    var disabledParents: Set<String> = []
    var discoveryMaxDepth: Int = GitEngine.defaultDiscoveryMaxDepth

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        manual = try container.decodeIfPresent([Selection].self, forKey: .manual) ?? []
        parents = try container.decodeIfPresent([Selection].self, forKey: .parents) ?? []
        excluded = try container.decodeIfPresent(Set<String>.self, forKey: .excluded) ?? []
        disabledRepositories = try container.decodeIfPresent(Set<String>.self, forKey: .disabledRepositories) ?? []
        disabledParents = try container.decodeIfPresent(Set<String>.self, forKey: .disabledParents) ?? []
        let rawDepth = try container.decodeIfPresent(Int.self, forKey: .discoveryMaxDepth) ?? GitEngine.defaultDiscoveryMaxDepth
        discoveryMaxDepth = min(max(rawDepth, GitEngine.minDiscoveryMaxDepth), GitEngine.maxDiscoveryMaxDepth)
    }
}

private final class FileEvents {
    private final class Callback {
        let receive: (String, FSEventStreamEventFlags) -> Void
        init(_ receive: @escaping (String, FSEventStreamEventFlags) -> Void) { self.receive = receive }
    }

    private var stream: FSEventStreamRef?

    init?(paths: [String], queue: DispatchQueue, receive: @escaping (String, FSEventStreamEventFlags) -> Void) {
        let callback = Callback(receive)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                return UnsafeRawPointer(Unmanaged<Callback>.fromOpaque(pointer).retain().toOpaque())
            }, release: { pointer in
                if let pointer { Unmanaged<Callback>.fromOpaque(pointer).release() }
            }, copyDescription: nil)
        defer { withExtendedLifetime(callback) {} }
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer
        stream = FSEventStreamCreate(nil, { _, opaque, count, paths, flags, _ in
            guard let opaque else { return }
            let watcher = Unmanaged<Callback>.fromOpaque(opaque).takeUnretainedValue()
            let strings = unsafeBitCast(paths, to: NSArray.self)
            for index in 0..<count {
                if let path = strings[index] as? String { watcher.receive(path, flags[index]) }
            }
        }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1, UInt32(flags))
        guard let stream else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            return nil
        }
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}

final class Monitor: ObservableObject {
    @Published private(set) var repositories: [String] = []
    @Published private(set) var allRepositories: [String] = []
    @Published private(set) var manualRepositories: [String] = []
    @Published private(set) var disabledRepositories: Set<String> = []
    @Published private(set) var parents: [String] = []
    @Published private(set) var disabledParents: Set<String> = []
    @Published private(set) var parentDiscoveredCounts: [String: Int] = [:]
    @Published private(set) var unreadablePaths: Set<String> = []
    @Published private(set) var summaries: [String: RepositorySummary] = [:]
    @Published private(set) var discoveryMaxDepth: Int = GitEngine.defaultDiscoveryMaxDepth
    @Published private(set) var errorMessage: String?

    private let logger = Logger(subsystem: "org.gitdot.GitDot", category: "monitor")
    private let defaults: UserDefaults
    private let defaultsKey = "repositorySelections.v1"
    private let onChange: ([String: RepositorySnapshot]) -> Void
    private var wake: NSObjectProtocol?

    // Everything below is owned by the serial background queue, including the FSEvent stream.
    private let queue = DispatchQueue(label: "GitDot.repositories", qos: .utility)
    private lazy var batch = EventBatch(on: queue)
    private var config = Selections()
    private var allKnown = [String: Repository]()
    private var known = [String: Repository]()
    private var unreadable = Set<String>()
    private var snapshots = [String: RepositorySnapshot]()
    private var watchPaths = Set<String>()
    private var watcher: FileEvents?
    private var dirty = Set<String>()
    private var scan = Set<String>()
    private var reconcile = false
    private var started = false
    private var forcePublish = false

    init(defaults: UserDefaults = .standard, onChange: @escaping ([String: RepositorySnapshot]) -> Void) {
        self.defaults = defaults
        self.onChange = onChange
        if let data = defaults.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(Selections.self, from: data) {
            self.discoveryMaxDepth = decoded.discoveryMaxDepth
        }
    }

    deinit {
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
    }

    func start() {
        guard wake == nil else { return }
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                       object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        queue.async {
            guard !self.started else { return }
            self.started = true
            self.forcePublish = true
            if let data = self.defaults.data(forKey: self.defaultsKey) {
                do { self.config = try JSONDecoder().decode(Selections.self, from: data) }
                catch { self.logger.error("Failed to decode selections: \(error.localizedDescription, privacy: .public)") }
            }
            self.reload()
        }
    }

    func refresh() {
        queue.async { [self] in
            self.reconcile = true
            self.batch.schedule { [weak self] in self?.flush() }
        }
    }

    func rescan(path: String) {
        queue.async { [self] in
            self.unreadable.remove(path)
            self.reconcile = true
            self.reload()
        }
    }

    func clearError() { errorMessage = nil }

    func addRepository(_ url: URL) {
        queue.async {
            do {
                let repo = try GitEngine.repository(at: url)
                self.config.excluded.remove(repo.root)
                self.config.disabledRepositories.remove(repo.root)
                if !self.config.manual.contains(where: { $0.path == repo.root }) {
                    self.config.manual.append(Selection(URL(fileURLWithPath: repo.root)))
                }
                self.save()
                self.reload()
            } catch { self.report(error.localizedDescription) }
        }
    }

    func addParent(_ url: URL) {
        queue.async {
            let folder = Selection(url)
            guard folder.path != "/", folder.path != "/Volumes",
                  folder.path != FileManager.default.homeDirectoryForCurrentUser.path,
                  (try? url.resourceValues(forKeys: [.isVolumeKey]).isVolume) != true else {
                self.report(NSLocalizedString("Choose a projects folder inside your home folder or volume.", comment: ""))
                return
            }
            self.config.disabledParents.remove(folder.path)
            if !self.config.parents.contains(where: { $0.path == folder.path }) {
                self.config.parents.append(folder)
            }
            self.save()
            self.reload()
        }
    }

    func removeRepository(_ path: String) {
        queue.async {
            self.config.manual.removeAll { $0.path == path }
            self.config.disabledRepositories.remove(path)
            self.config.excluded.insert(path)
            self.save()
            self.reload()
        }
    }

    func removeParent(_ path: String) {
        queue.async {
            self.config.parents.removeAll { $0.path == path }
            self.config.disabledParents.remove(path)
            self.save()
            self.reload()
        }
    }

    func setRepositoryEnabled(_ path: String, enabled: Bool) {
        queue.async {
            let changed = enabled
                ? (self.config.disabledRepositories.remove(path) != nil)
                : self.config.disabledRepositories.insert(path).inserted
            guard changed else { return }
            self.save()
            self.reload()
        }
    }

    func setParentEnabled(_ path: String, enabled: Bool) {
        queue.async {
            let changed = enabled
                ? (self.config.disabledParents.remove(path) != nil)
                : self.config.disabledParents.insert(path).inserted
            guard changed else { return }
            self.save()
            self.reload()
        }
    }

    func setDiscoveryMaxDepth(_ depth: Int) {
        let clamped = min(max(depth, GitEngine.minDiscoveryMaxDepth), GitEngine.maxDiscoveryMaxDepth)
        queue.async {
            guard self.config.discoveryMaxDepth != clamped else { return }
            self.config.discoveryMaxDepth = clamped
            self.save()
            self.reload()
        }
    }

    private func save() {
        do { defaults.set(try JSONEncoder().encode(config), forKey: defaultsKey) }
        catch { report(error.localizedDescription) }
    }

    private func report(_ message: String) {
        DispatchQueue.main.async { self.errorMessage = message }
    }

    private var activeParents: [Selection] {
        config.parents.filter { !config.disabledParents.contains($0.path) }
    }

    private var discoverySelections: [String] {
        (config.manual + activeParents).map(\.path)
    }

    private var watchedSelections: [String] {
        (config.manual.filter { !config.disabledRepositories.contains($0.path) } + activeParents).map(\.path)
    }

    private static func isAccessDenied(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoPermissionError { return true }
        if nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(EACCES) || nsError.code == Int(EPERM)) { return true }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error, isAccessDenied(underlying) { return true }
        let message = error.localizedDescription.lowercased()
        return message.contains("operation not permitted") || message.contains("permission denied")
    }

    private func reload() {
        for i in config.manual.indices { config.manual[i].resolve() }
        for i in config.parents.indices { config.parents[i].resolve() }
        save()
        allKnown.removeAll()
        known.removeAll()
        let configuredPaths = Set(config.manual.map(\.path) + config.parents.map(\.path))
        unreadable = unreadable.intersection(configuredPaths)
        startWatching()
        for path in Self.topmost(Set(discoverySelections)) { discover(path) }
        for item in config.manual where allKnown[item.path] == nil && FileManager.default.fileExists(atPath: item.path) {
            if !config.disabledRepositories.contains(item.path),
               !FileManager.default.isReadableFile(atPath: item.path) {
                unreadable.insert(item.path)
                continue
            }
            do {
                let repo = try GitEngine.repository(at: URL(fileURLWithPath: item.path))
                if repo.root == item.path {
                    unreadable.remove(item.path)
                    allKnown[repo.root] = repo
                    if !config.disabledRepositories.contains(repo.root) {
                        known[repo.root] = repo
                    }
                }
            } catch {
                if Self.isAccessDenied(error) { unreadable.insert(item.path) }
            }
        }
        dirty = Set(known.keys)
        publishList()
        startWatching()
        updateSnapshots()
    }

    private func discover(_ path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        let maxDepth = config.discoveryMaxDepth
        let remaining = discoverySelections.compactMap { Self.relativeDepth(of: path, under: $0) }
            .map { maxDepth - $0 }
            .max() ?? maxDepth
        guard remaining >= 0 else { return }
        do {
            for repo in try GitEngine.discover(under: URL(fileURLWithPath: path), maxDepth: remaining)
            where !config.excluded.contains(repo.root) {
                allKnown[repo.root] = repo
                if !config.disabledRepositories.contains(repo.root) {
                    if known[repo.root] != repo { dirty.insert(repo.root) }
                    known[repo.root] = repo
                }
            }
            unreadable.remove(path)
        } catch {
            if Self.isAccessDenied(error) || !FileManager.default.isReadableFile(atPath: path) {
                unreadable.insert(path)
            }
            logger.error("Discovery failed for \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func relativeDepth(of path: String, under root: String) -> Int? {
        if path == root { return 0 }
        guard path.hasPrefix(root + "/") else { return nil }
        return path.dropFirst(root.count + 1).split(separator: "/").count
    }

    private static func inside(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    private static func topmost(_ paths: Set<String>) -> [String] {
        var result = [String]()
        for path in paths.sorted() where !result.contains(where: { inside(path, $0) }) {
            result.append(path)
        }
        return result
    }

    private func startWatching() {
        // Keep individual roots so WatchRoot reports repository moves, even under a selected parent.
        let paths = Set(watchedSelections + known.values.flatMap { [$0.root, $0.gitDir, $0.commonDir] })
        guard paths != watchPaths || (watcher == nil && !paths.isEmpty) else { return }
        if paths.isEmpty { watcher = nil; watchPaths = []; return }
        guard let next = FileEvents(paths: Array(paths), queue: queue, receive: { [weak self] in self?.event($0, $1) }) else {
            report(NSLocalizedString("Could not start file monitoring.", comment: ""))
            return
        }
        watcher = next
        watchPaths = paths
    }

    private static func resolvePath(_ rawPath: String) -> String {
        let fm = FileManager.default
        var current = URL(fileURLWithPath: rawPath, isDirectory: false)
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

    private func event(_ eventPath: String, _ flags: FSEventStreamEventFlags) {
        let path = Self.resolvePath(eventPath)
        let url = URL(fileURLWithPath: path, isDirectory: false)
        let recovery = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged
                              | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
        if flags & recovery != 0 { reconcile = true }
        let structural = flags & UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
                                        | kFSEventStreamEventFlagItemRenamed) != 0
        let directory = flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0
        let roots = known.values
        for repo in roots where Self.inside(path, repo.root) || Self.inside(path, repo.gitDir)
            || Self.inside(path, repo.commonDir) {
            dirty.insert(repo.root)
        }

        if structural, url.lastPathComponent == ".git" {
            let root = url.deletingLastPathComponent().path
            if known[root] != nil { reconcile = true } else { scan.insert(root) }
        } else if structural && directory,
                  !url.pathComponents.contains(".git"),
                  !roots.contains(where: { Self.inside(path, $0.gitDir) || Self.inside(path, $0.commonDir) }),
                  watchedSelections.contains(where: { Self.inside(path, $0) }) {
            if known.keys.contains(where: { Self.inside($0, path) }) { reconcile = true }
            else if FileManager.default.fileExists(atPath: path) { scan.insert(path) }
        }
        if reconcile || !scan.isEmpty || !dirty.isEmpty {
            batch.schedule { [weak self] in self?.flush() }
        }
    }

    private func flush() {
        let candidates = Self.topmost(scan)
        scan.removeAll()
        if reconcile {
            reconcile = false
            reload()
            return
        }
        for path in candidates { discover(path) }
        if !candidates.isEmpty { startWatching(); publishList() }
        updateSnapshots()
    }

    private func publishList() {
        let activeRepos = known.keys.sorted()
        let listedRepos = allKnown.keys.sorted()
        let manualRepos = config.manual.map(\.path).sorted()
        let disabledRepos = config.disabledRepositories
        let folders = config.parents.map(\.path).sorted()
        let disabledFolders = config.disabledParents
        let depth = config.discoveryMaxDepth
        let unreadableNow = unreadable
        var parentCounts: [String: Int] = [:]
        for parent in folders where !disabledFolders.contains(parent) {
            parentCounts[parent] = allKnown.keys.filter { Self.inside($0, parent) }.count
        }
        DispatchQueue.main.async {
            if self.repositories != activeRepos { self.repositories = activeRepos }
            if self.allRepositories != listedRepos { self.allRepositories = listedRepos }
            if self.manualRepositories != manualRepos { self.manualRepositories = manualRepos }
            if self.disabledRepositories != disabledRepos { self.disabledRepositories = disabledRepos }
            if self.parents != folders { self.parents = folders }
            if self.disabledParents != disabledFolders { self.disabledParents = disabledFolders }
            if self.parentDiscoveredCounts != parentCounts { self.parentDiscoveredCounts = parentCounts }
            if self.unreadablePaths != unreadableNow { self.unreadablePaths = unreadableNow }
            if self.discoveryMaxDepth != depth { self.discoveryMaxDepth = depth }
        }
    }

    private func updateSnapshots() {
        let previous = snapshots
        snapshots = snapshots.filter { known[$0.key] != nil }
        var listChanged = false
        for path in dirty.sorted() {
            guard let repo = known[path] else { continue }
            do {
                snapshots[path] = try GitEngine.snapshot(repo)
                if unreadable.remove(path) != nil { listChanged = true }
            } catch {
                snapshots.removeValue(forKey: path)
                logger.error("Snapshot failed for \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                let exists = FileManager.default.fileExists(atPath: path)
                if Self.isAccessDenied(error) || (exists && !FileManager.default.isReadableFile(atPath: path)) {
                    if unreadable.insert(path).inserted { listChanged = true }
                } else if !FileManager.default.fileExists(atPath: URL(fileURLWithPath: path).appendingPathComponent(".git").path) {
                    known.removeValue(forKey: path)
                    allKnown.removeValue(forKey: path)
                    listChanged = true
                }
            }
        }
        dirty.removeAll()
        if listChanged {
            publishList()
            startWatching()
        }
        if forcePublish || previous != snapshots {
            forcePublish = false
            let result = snapshots
            let nextSummaries = snapshots.mapValues(\.summary)
            DispatchQueue.main.async {
                if self.summaries != nextSummaries { self.summaries = nextSummaries }
                self.onChange(result)
            }
        }
    }
}
