import AppKit
import FinderSync
import os

final class FinderSync: FIFinderSync {
    private let logger = Logger(subsystem: "org.gitdot.GitDot", category: "finder")
    private let controller = FIFinderSyncController.default()
    private let reader = DispatchQueue(label: "GitDot.snapshot-reader", qos: .userInitiated)
    private let heartbeatQueue = DispatchQueue(label: "GitDot.heartbeat-writer", qos: .utility)
    private struct IndexedSnapshot {
        let snapshot: RepositorySnapshot
        let children: [String: [String]]
    }

    // The reader queue owns revision caching. The main queue publishes the selected snapshots.
    private var cached: [UUID: IndexedSnapshot] = [:]
    // Finder delivers callbacks on worker threads. Keep the snapshot, visibility
    // and heartbeat state on the same main queue as apply(), without blocking Finder.
    private var snapshots: [String: IndexedSnapshot] = [:]
    private var settings: Exchange.Index?
    private var repositoryFoldersByParent: [String: [String]] = [:]
    private var visible: [URL: String] = [:]
    private var observed: [String: URL] = [:]
    private var heartbeat = Exchange.Heartbeat(sessionStartedAt: Date())

    override init() {
        super.init()
        controller.directoryURLs = []
        for badge in Badge.allCases {
            let (image, label) = Self.art(badge)
            controller.setBadgeImage(image, label: label, forBadgeIdentifier: badge.rawValue)
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(reload), name: Exchange.changed, object: nil, suspensionBehavior: .deliverImmediately)
        logger.info("FinderSync initialized")
        persistHeartbeat()
        reload()
    }

    deinit { DistributedNotificationCenter.default().removeObserver(self) }

    @objc private func reload() {
        reader.async { [weak self] in
            guard let self else { return }
            do {
                let decoder = PropertyListDecoder()
                let index = try decoder.decode(Exchange.Index.self, from: Data(contentsOf: Exchange.index))
                var fresh: [UUID: IndexedSnapshot] = [:]
                var roots: [String: IndexedSnapshot] = [:]
                for (root, id) in index.revisions {
                    let indexed: IndexedSnapshot
                    if let existing = self.cached[id] {
                        indexed = existing
                    } else {
                        let snapshot = try decoder.decode(RepositorySnapshot.self, from: Data(contentsOf: Exchange.file(id)))
                        indexed = IndexedSnapshot(snapshot: snapshot, children: snapshot.presentedChildrenByDirectory())
                    }
                    fresh[id] = indexed
                    roots[root] = indexed
                }
                self.cached = fresh
                self.logger.info("Reloaded \(roots.count, privacy: .public) repository snapshot(s)")
                DispatchQueue.main.async { self.apply(index, roots) }
            } catch {
                self.logger.info("Snapshot unavailable at \(Exchange.index.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func apply(_ index: Exchange.Index, _ roots: [String: IndexedSnapshot]) {
        settings = index
        snapshots = roots
        repositoryFoldersByParent = Exchange.visibleRepositoryFolders(
            configuredParents: index.projectParents ?? [], repositoryRoots: Set(roots.keys),
            showDirectories: index.showDirectories)
        if let path = heartbeat.observedDirectory,
           repository(for: path) == nil, repositoryFoldersByParent[path] == nil,
           heartbeat.endChecking(directory: path) { persistHeartbeat() }
        // Finder only accepts badge changes while the URL is still monitored.
        for url in Array(visible.keys) { update(url) }
        visible = visible.filter { repository(for: FinderPath.item($0.key)) != nil }
        let directories = Set(roots.keys).union(repositoryFoldersByParent.keys)
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if controller.directoryURLs != Set(directories) {
            controller.directoryURLs = Set(directories)
            logger.info("Updated directoryURLs count=\(directories.count, privacy: .public)")
        }
        for url in observed.values { paint(url) }
    }

    /// Finder calls `requestBadgeIdentifier` when an item becomes visible. It
    /// does not call it for icons already drawn in a window that was open
    /// before the repository was added to `directoryURLs`.
    private func paint(_ directory: URL) {
        let path = FinderPath.directory(directory)
        guard let snapshot = repository(for: path) else {
            // The project folder itself has no Git status. Paint its tracked repo icons only.
            for root in repositoryFoldersByParent[path, default: []] {
                update(URL(fileURLWithPath: root, isDirectory: true))
            }
            return
        }
        var urls = [directory]
        if let listed = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil) {
            urls.append(contentsOf: listed)
            logger.info("Listed \(listed.count, privacy: .public) item(s) while observing \(path, privacy: .public)")
        } else {
            let cached = snapshot.children[path, default: []]
            let canonicalDirectory = URL(fileURLWithPath: path, isDirectory: true)
            for name in cached {
                urls.append(canonicalDirectory.appendingPathComponent(name, isDirectory: false))
            }
            logger.info("Using \(cached.count, privacy: .public) cached item(s) for \(path, privacy: .public)")
        }
        for url in urls { update(url) }
    }

    private func repository(for path: String) -> IndexedSnapshot? {
        var current = path as NSString
        while current.length > 1 {
            if let snapshot = snapshots[current as String] { return snapshot }
            current = current.deletingLastPathComponent as NSString
        }
        return nil
    }

    private func update(_ url: URL) {
        let path = FinderPath.item(url)
        let badge = settings.flatMap { options in
            repository(for: path)?.snapshot.badge(at: path, showClean: options.showClean,
                                        showIgnored: options.showIgnored, showDirectories: options.showDirectories, isDirectory: url.hasDirectoryPath)
        }?.rawValue ?? ""
        guard visible[url] != badge else { return }
        visible[url] = badge
        controller.setBadgeIdentifier(badge, for: url)
        let parent = (path as NSString).deletingLastPathComponent
        if !badge.isEmpty, heartbeat.didSubmitBadge(in: parent, at: Date()) { persistHeartbeat() }
        logger.info("Set badge '\(badge, privacy: .public)' for \(path, privacy: .public)")
    }

    override func requestBadgeIdentifier(for url: URL) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let item = FinderPath.item(url)
            let parent = (item as NSString).deletingLastPathComponent
            let belongsToMonitoredView = repository(for: parent) != nil ||
                repositoryFoldersByParent[parent, default: []].contains(item)
            if belongsToMonitoredView, heartbeat.didRequestBadge(in: parent, at: Date()) { persistHeartbeat() }
            // Finder can request an item again after discarding its own badge.
            visible.removeValue(forKey: url)
            update(url)
        }
    }

    override func beginObservingDirectory(at url: URL) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let path = FinderPath.directory(url)
            observed[path] = url
            if repository(for: path) != nil || repositoryFoldersByParent[path] != nil {
                heartbeat.beginChecking(directory: path, at: Date())
                persistHeartbeat()
            }
            logger.info("Begin observing \(path, privacy: .public)")
            paint(url)
        }
    }

    private func persistHeartbeat() {
        let snapshot = heartbeat
        heartbeatQueue.async { [logger] in
            do {
                try snapshot.write()
            } catch {
                logger.info("Heartbeat write failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    override func endObservingDirectory(at url: URL) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let path = FinderPath.directory(url)
            observed.removeValue(forKey: path)
            if heartbeat.endChecking(directory: path) { persistHeartbeat() }
            visible = visible.filter { item, _ in
                let itemPath = FinderPath.item(item)
                let parent = (itemPath as NSString).deletingLastPathComponent
                return parent != path || self.observed[itemPath] != nil
            }
        }
    }

    private static func art(_ badge: Badge) -> (NSImage, String) {
        let chinese = Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true
        let style: (NSColor, String, String)
        switch badge {
        case .clean: style = (.systemGreen, "Unmodified", "未修改")
        case .modified: style = (.systemRed, "Modified", "已修改")
        case .added: style = (.systemBlue, "Staged addition", "已暂存新增")
        case .staged: style = (.systemBlue, "Staged change", "已暂存修改")
        case .untracked: style = (.systemGray, "Untracked", "未跟踪")
        case .conflict: style = (.systemOrange, "Conflict", "存在冲突")
        case .ignored: style = (.systemGray, "Ignored", "已忽略")
        }
        let side: CGFloat = 320
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            style.0.setFill()
            NSBezierPath(ovalIn: rect).fill()
            NSColor.white.setStroke()
            let line = NSBezierPath()
            line.lineWidth = 30
            line.lineCapStyle = .round
            line.lineJoinStyle = .round
            func move(_ x: Int, _ y: Int) { line.move(to: NSPoint(x: x, y: y)) }
            func to(_ x: Int, _ y: Int) { line.line(to: NSPoint(x: x, y: y)) }
            func dot() {
                NSColor.white.setFill()
                NSBezierPath(ovalIn: NSRect(x: 143, y: 62, width: 34, height: 34)).fill()
            }
            switch badge {
            case .clean, .staged: move(78,161); to(133,105); to(244,217)
            case .modified, .conflict: move(160,244); to(160,129); dot()
            case .added: move(84,160); to(236,160); move(160,236); to(160,84)
            case .ignored: move(84,160); to(236,160)
            case .untracked:
                move(106,204)
                line.curve(to: NSPoint(x:212,y:207), controlPoint1: NSPoint(x:109,y:266), controlPoint2: NSPoint(x:219,y:266))
                line.curve(to: NSPoint(x:160,y:128), controlPoint1: NSPoint(x:211,y:167), controlPoint2: NSPoint(x:160,y:175))
                dot()
            }
            line.stroke()
            return true
        }
        return (image, chinese ? style.2 : style.1)
    }
}
