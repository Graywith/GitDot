import Foundation

enum Badge: String, CaseIterable, Codable {
    case clean, modified, added, staged, untracked, conflict, ignored

    fileprivate var priority: Int {
        switch self {
        case .ignored: return 0
        case .clean: return 1
        case .staged: return 2
        case .added: return 3
        case .untracked: return 4
        case .modified: return 5
        case .conflict: return 6
        }
    }
}

struct Repository: Codable, Equatable {
    let root: String
    let gitDir: String
    let commonDir: String
}

struct RepositorySummary: Equatable {
    var clean: Int = 0
    var modified: Int = 0
    var added: Int = 0
    var staged: Int = 0
    var untracked: Int = 0
    var conflict: Int = 0
    var ignored: Int = 0

    var hasChanges: Bool {
        conflict > 0 || modified > 0 || added > 0 || staged > 0 || untracked > 0
    }

    var highestBadge: Badge {
        if conflict > 0 { return .conflict }
        if modified > 0 { return .modified }
        if untracked > 0 { return .untracked }
        if added > 0 { return .added }
        if staged > 0 { return .staged }
        return .clean
    }
}

struct RepositorySnapshot: Codable, Equatable {
    let root: String
    fileprivate var files: [String: Badge] = [:]
    fileprivate var directories: [String: Badge] = [:]
    fileprivate var collapsedDirectories: [String: Badge] = [:]

    var summary: RepositorySummary {
        var result = RepositorySummary()
        for badge in files.values {
            switch badge {
            case .clean: result.clean += 1
            case .modified: result.modified += 1
            case .added: result.added += 1
            case .staged: result.staged += 1
            case .untracked: result.untracked += 1
            case .conflict: result.conflict += 1
            case .ignored: result.ignored += 1
            }
        }
        return result
    }

    func badge(at path: String, showClean: Bool, showIgnored: Bool, showDirectories: Bool,
               isDirectory: Bool = false) -> Badge? {
        let relative: String
        if path == root { relative = "" }
        else if path.hasPrefix(root + "/") { relative = String(path.dropFirst(root.count + 1)) }
        else { return nil }
        guard !relative.split(separator: "/").contains(".git") else { return nil }
        if (directories[relative] != nil || isDirectory) && !showDirectories { return nil }

        var value = directories[relative] ?? files[relative]
        if value == nil {
            var parent = relative
            while let slash = parent.lastIndex(of: "/") {
                parent = String(parent[..<slash])
                if let inherited = collapsedDirectories[parent] {
                    value = inherited
                    break
                }
            }
        }
        if value == .clean && !showClean || value == .ignored && !showIgnored { return nil }
        return value
    }

    func presentedChildrenByDirectory() -> [String: [String]] {
        var children: [String: [String]] = [:]

        func add(_ path: String) {
            guard !path.isEmpty, !path.split(separator: "/").contains(".git") else { return }
            if let slash = path.lastIndex(of: "/") {
                let parent = root + "/" + path[..<slash]
                children[parent, default: []].append(String(path[path.index(after: slash)...]))
            } else {
                children[root, default: []].append(path)
            }
        }

        for path in directories.keys { add(path) }
        for path in files.keys where directories[path] == nil { add(path) }
        return children
    }

    fileprivate mutating func aggregate(_ value: Badge, at relative: String, directory: Bool = false) {
        var path = relative[...]
        if directory {
            directories[relative] = value
            if value == .ignored || value == .untracked { collapsedDirectories[relative] = value }
        }
        while let slash = path.lastIndex(of: "/") {
            path = path[..<slash]
            if let existing = directories[String(path)], existing.priority >= value.priority { break }
            directories[String(path)] = value
        }
        if directories[""].map({ $0.priority < value.priority }) ?? true { directories[""] = value }
    }
}

enum GitEngine {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static func run(_ arguments: [String], in directory: URL, allowNoMatch: Bool = false) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--no-optional-locks", "-c", "core.fsmonitor=false",
                             "-c", "core.untrackedCache=false", "-c", "core.hooksPath=/dev/null",
                             "-c", "core.preloadIndex=false", "-C", directory.path] + arguments
        process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "LC_ALL": "C",
                               "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": ""]
        let pipe = Pipe()
        process.standardOutput = pipe
        // Drain diagnostics concurrently: either pipe can exceed its kernel buffer.
        let errors = Pipe()
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let reader = DispatchGroup()
        final class Diagnostics: @unchecked Sendable { var data = Data() }
        let diagnostics = Diagnostics()
        reader.enter()
        DispatchQueue.global(qos: .utility).async {
            diagnostics.data = errors.fileHandleForReading.readDataToEndOfFile()
            reader.leave()
        }
        let result = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        reader.wait()
        guard process.terminationStatus == 0 || (allowNoMatch && process.terminationStatus == 1) else {
            let message = String(decoding: diagnostics.data.prefix(4096), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(message.isEmpty ? String(format: NSLocalizedString("Git exited with code %d.", comment: ""), process.terminationStatus) : message)
        }
        return result
    }

    static func repository(at url: URL) throws -> Repository {
        func absolute(_ option: String) throws -> String {
            var data = try run(["rev-parse", "--path-format=absolute", option], in: url)
            if data.last == 10 { data.removeLast() }
            guard let path = String(data: data, encoding: .utf8), path.hasPrefix("/") else {
                throw Failure(NSLocalizedString("Git returned an invalid repository path.", comment: ""))
            }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        }
        return try Repository(root: absolute("--show-toplevel"), gitDir: absolute("--git-dir"),
                              commonDir: absolute("--git-common-dir"))
    }

    static let minDiscoveryMaxDepth = 1
    static let maxDiscoveryMaxDepth = 10
    static let defaultDiscoveryMaxDepth = 5

    static func clampDiscoveryMaxDepth(_ value: Int) -> Int {
        min(max(value, minDiscoveryMaxDepth), maxDiscoveryMaxDepth)
    }

    static func parseDiscoveryMaxDepth(_ raw: String, fallback: Int) -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Int(trimmed) else {
            return clampDiscoveryMaxDepth(fallback)
        }
        return clampDiscoveryMaxDepth(value)
    }

    static func abbreviateHomePath(
        _ path: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        let normalizedHome: String
        if homeDirectory.count > 1 && homeDirectory.hasSuffix("/") {
            normalizedHome = String(homeDirectory.dropLast())
        } else {
            normalizedHome = homeDirectory
        }
        guard !normalizedHome.isEmpty, normalizedHome != "/" else { return path }
        if path == normalizedHome { return "~" }
        if path.hasPrefix(normalizedHome + "/") {
            return "~" + path.dropFirst(normalizedHome.count)
        }
        return path
    }

    static func discover(under url: URL, maxDepth: Int = defaultDiscoveryMaxDepth) throws -> [Repository] {
        let root = url.resolvingSymlinksInPath().standardizedFileURL
        guard root.path != "/", root.path != NSHomeDirectory() else {
            throw Failure(NSLocalizedString("Choose a project directory inside your home folder or a volume.", comment: ""))
        }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .volumeIsLocalKey, .volumeURLKey]
        let info = try root.resourceValues(forKeys: keys)
        guard info.isDirectory == true, root.path != info.volume?.path else {
            throw Failure(NSLocalizedString("Choose a project directory inside a volume.", comment: ""))
        }
        let volume = info.volume?.path
        let fm = FileManager.default
        // Ensure the target directory itself is readable (enumerator silently swallows EPERM/EACCES).
        _ = try fm.contentsOfDirectory(atPath: root.path)
        var repositories = [Repository]()
        var ignoredRoots = Set<String>()
        func visit(_ folder: URL) {
            guard fm.fileExists(atPath: folder.appendingPathComponent(".git").path),
                  let repo = try? repository(at: folder), repo.root == folder.standardizedFileURL.path else { return }
            repositories.append(repo)
            if let data = try? run(["ls-files", "-z", "--others", "--ignored", "--directory",
                                    "--exclude-standard"], in: folder) {
                for item in data.split(separator: 0) where item.last == 47 {
                    ignoredRoots.insert(repo.root + "/" + String(decoding: item.dropLast(), as: UTF8.self))
                }
            }
        }
        if !fm.fileExists(atPath: root.appendingPathComponent(".git").path),
           let ignored = try? run(["check-ignore", "--", "."], in: root, allowNoMatch: true),
           !ignored.isEmpty { return [] }
        visit(root)
        guard maxDepth > 0 else { return repositories }
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                             options: [.skipsPackageDescendants]) else {
            throw Failure(String(format: NSLocalizedString("Unable to read %@.", comment: ""), root.path))
        }
        for case let folder as URL in enumerator {
            if folder.lastPathComponent == ".git" {
                enumerator.skipDescendants()
                continue
            }
            guard let info = try? folder.resourceValues(forKeys: keys), info.isDirectory == true,
                  info.isSymbolicLink != true else { continue }
            if info.volume?.path != volume || ignoredRoots.contains(folder.standardizedFileURL.path) {
                enumerator.skipDescendants()
                continue
            }
            visit(folder)
            if enumerator.level >= maxDepth {
                enumerator.skipDescendants()
            }
        }
        return repositories
    }

    static func snapshot(_ repo: Repository) throws -> RepositorySnapshot {
        let directory = URL(fileURLWithPath: repo.root)
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) else {
            throw Failure(String(format: NSLocalizedString("Repository is unavailable: %@", comment: ""), repo.root))
        }
        // Git may invoke arbitrary user-configured clean filters while checking the worktree.
        // Suppress those external processes, including a driver's required flag.
        let filterKeys = try run(["config", "--null", "--name-only", "--get-regexp",
                                  "^filter\\..*\\.(clean|process|required)$"], in: directory, allowNoMatch: true)
        var options: [String] = []
        for bytes in filterKeys.split(separator: 0) {
            let key = String(decoding: bytes, as: UTF8.self)
            options += ["-c", key + (key.hasSuffix(".required") ? "=false" : "=")]
        }
        let tracked = try run(["ls-files", "--cached", "-z"], in: directory)
        let status = try run(options + ["status", "--porcelain=v1", "-z", "--untracked-files=all",
                                       "--ignored=matching", "--ignore-submodules=dirty"], in: directory)
        return try parse(root: repo.root, tracked: tracked, status: status)
    }

    static func parse(root: String, tracked: Data, status: Data) throws -> RepositorySnapshot {
        var snapshot = RepositorySnapshot(root: root)
        for entry in tracked.split(separator: 0) {
            snapshot.files[String(decoding: entry, as: UTF8.self)] = .clean
        }
        var records = status.split(separator: 0).makeIterator()
        while let record = records.next() {
            guard record.count > 3, record[record.startIndex + 2] == 32 else {
                throw Failure("Malformed Git porcelain record.")
            }
            let xy = String(decoding: record.prefix(2), as: UTF8.self)
            let x = xy.first, y = xy.last
            let directory = record.last == 47
            let bytes = record.dropFirst(3)
            let path = String(decoding: directory ? bytes.dropLast() : bytes[...], as: UTF8.self)
            let badge: Badge
            if xy == "!!" { badge = .ignored }
            else if xy == "??" { badge = .untracked }
            else if x == "U" || y == "U" || xy == "AA" || xy == "DD" { badge = .conflict }
            else if y != " " { badge = .modified }
            else if x == "A" { badge = .added }
            else { badge = .staged }
            snapshot.files[path] = badge
            if directory { snapshot.aggregate(badge, at: path, directory: true) }
            if x == "R" || x == "C" || y == "R" || y == "C" {
                guard let original = records.next() else { throw Failure("Missing Git rename source.") }
                if x == "R" || y == "R" {
                    snapshot.aggregate(badge, at: String(decoding: original, as: UTF8.self))
                }
            }
        }
        for (path, badge) in snapshot.files {
            snapshot.aggregate(badge, at: path)
        }
        if (snapshot.directories[""]?.priority ?? 0) < Badge.clean.priority { snapshot.directories[""] = .clean }
        return snapshot
    }
}
