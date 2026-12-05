import Foundation
import XCTest
#if canImport(GitDotCore)
@testable import GitDotCore
#else
@testable import GitDot
#endif

final class EngineTests: XCTestCase {
    private var base: URL!
    private var repo: URL!
    private var info: Repository!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .resolvingSymlinksInPath()
        repo = base.appendingPathComponent("项目 A", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try initialize(repo)
        info = try GitEngine.repository(at: repo)
    }

    override func tearDownWithError() throws {
        if let base { try FileManager.default.removeItem(at: base) }
    }

    private func initialize(_ at: URL) throws {
        try git(["init", "-q", "-b", "main"], at: at)
        try git(["config", "user.email", "test@localhost"], at: at)
        try git(["config", "user.name", "GitDot Test"], at: at)
        try git(["config", "commit.gpgsign", "false"], at: at)
        try git(["config", "core.hooksPath", "/dev/null"], at: at)
    }

    @discardableResult
    private func git(_ args: [String], at: URL? = nil, expect: Int32 = 0) throws -> Data {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", (at ?? repo).path] + args
        p.environment = ["PATH": "/usr/bin:/bin", "HOME": base.path, "GIT_CONFIG_NOSYSTEM": "1"]
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, expect, String(decoding: output, as: UTF8.self))
        return output
    }

    private func write(_ path: String, _ content: String, in at: URL? = nil) throws {
        let file = (at ?? repo).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: file)
    }

    private func badge(_ s: RepositorySnapshot, _ relative: String, clean: Bool = true,
                       ignored: Bool = true, directories: Bool = true) -> Badge? {
        s.badge(at: relative.isEmpty ? s.root : s.root + "/" + relative, showClean: clean,
                showIgnored: ignored, showDirectories: directories)
    }

    func testIndexWorktreeDeletionAndRenameWithUnusualNames() throws {
        let name = "旧目录/子 文/换行\n\t→.txt", dest = "新目录/引号\" ' .txt"
        try write(name, "first\n")
        var s = try GitEngine.snapshot(info)
        XCTAssertEqual(badge(s, name), .untracked)
        XCTAssertEqual(badge(s, "旧目录"), .untracked)
        try git(["add", "--", name])
        s = try GitEngine.snapshot(info)
        XCTAssertEqual(badge(s, name), .added)
        try write(name, "second\n")
        XCTAssertEqual(badge(try GitEngine.snapshot(info), name), .modified)
        try git(["commit", "-qm", "first"])
        try git(["add", "--", name])
        XCTAssertEqual(badge(try GitEngine.snapshot(info), name), .staged)
        try git(["commit", "-qm", "second"])
        s = try GitEngine.snapshot(info)
        XCTAssertEqual(badge(s, name), .clean)
        XCTAssertNil(badge(s, name, clean: false))
        XCTAssertNil(badge(s, "旧目录", directories: false))
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("新目录"), withIntermediateDirectories: true)
        try git(["mv", "--", name, dest])
        s = try GitEngine.snapshot(info)
        XCTAssertEqual(badge(s, dest), .staged)
        XCTAssertEqual(badge(s, "旧目录"), .staged)
        XCTAssertEqual(badge(s, "新目录"), .staged)
        try git(["commit", "-qm", "move"])
        try FileManager.default.removeItem(at: repo.appendingPathComponent(dest))
        XCTAssertEqual(badge(try GitEngine.snapshot(info), "新目录"), .modified)
        try git(["add", "-u"])
        XCTAssertEqual(badge(try GitEngine.snapshot(info), "新目录"), .staged)
    }

    func testIgnoreInheritancePreferencesAndCacheReplacement() throws {
        try write(".gitignore", "输出/\n*.bak\n")
        try write("输出/内层/一", "ok")
        try write("test.bak", "ok")
        try git(["add", ".gitignore"])
        try git(["commit", "-qm", "ignore"])
        let before = try GitEngine.snapshot(info)
        XCTAssertEqual(badge(before, "输出/内层/一"), .ignored)
        XCTAssertEqual(badge(before, "test.bak"), .ignored)
        XCTAssertNil(badge(before, "输出/内层/一", ignored: false))
        XCTAssertEqual(badge(before, ""), .clean)
        try write(".gitignore", "")
        let after = try GitEngine.snapshot(info)
        XCTAssertEqual(badge(after, "输出/内层/一"), .untracked)
        XCTAssertEqual(badge(before, "输出/内层/一"), .ignored)
        XCTAssertEqual(after, try JSONDecoder().decode(RepositorySnapshot.self, from: JSONEncoder().encode(after)))
    }

    func testMergeConflictOutranksOtherChanges() throws {
        try write("a/b/争议", "original")
        try git(["add", "."])
        try git(["commit", "-qm", "base"])
        try git(["switch", "-qc", "other"])
        try write("a/b/争议", "other")
        try git(["commit", "-qam", "other"])
        try git(["switch", "-q", "main"])
        try write("a/b/争议", "main")
        try git(["commit", "-qam", "main"])
        try git(["merge", "other"], expect: 1)
        try write("a/new", "found")
        let snapshot = try GitEngine.snapshot(info)
        for path in ["a/b/争议", "a/b", "a", ""] { XCTAssertEqual(badge(snapshot, path), .conflict) }
    }

    func testNestedWorktreeAndScopeIsolation() throws {
        try write("file", "main")
        try git(["add", "."])
        try git(["commit", "-qm", "base"])
        let nested = repo.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try initialize(nested)
        try write("file", "child", in: nested)
        let worktree = base.appendingPathComponent("linked worktree")
        try git(["worktree", "add", "-q", "-b", "linked", worktree.path])
        let linked = try GitEngine.repository(at: worktree)
        XCTAssertEqual(linked.commonDir, info.commonDir)
        XCTAssertNotEqual(linked.gitDir, info.gitDir)
        let discovered = try GitEngine.discover(under: base)
        XCTAssertEqual(Set(discovered.map(\.root)), Set([info.root, nested.path, worktree.path]))
        try write("file", "modified", in: worktree)
        let main = try GitEngine.snapshot(info)
        XCTAssertEqual(badge(main, "file"), .clean)
        XCTAssertEqual(badge(try GitEngine.snapshot(linked), "file"), .modified)
        let child = try GitEngine.snapshot(GitEngine.repository(at: nested))
        XCTAssertEqual(badge(child, "file"), .untracked)
        XCTAssertNil(main.badge(at: worktree.appendingPathComponent("file").path, showClean: true,
                                showIgnored: true, showDirectories: true))
        try FileManager.default.removeItem(at: nested)
        XCTAssertThrowsError(try GitEngine.snapshot(try XCTUnwrap(discovered.first { $0.root == nested.path })))
        XCTAssertThrowsError(try GitEngine.repository(at: base))
    }

    func testRepositoryPermissionLossAndRecovery() throws {
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: repo.path)
        let permissions = try XCTUnwrap(attributes[.posixPermissions])
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: repo.path)
        defer { try? fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: repo.path) }
        guard !fm.isReadableFile(atPath: repo.path) else { throw XCTSkip("Directory is readable despite its mode.") }
        XCTAssertThrowsError(try GitEngine.snapshot(info))
        try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: repo.path)
        XCTAssertEqual(badge(try GitEngine.snapshot(info), ""), .clean)
    }

    func testSnapshotLeavesIndexWorktreeConfigAndHeadUntouched() throws {
        try write("file", "original")
        try git(["add", "."])
        try git(["commit", "-qm", "first"])
        try write("file", "modified")
        let paths = [".git/index", ".git/config", ".git/HEAD", ".git/refs/heads/main", "file"]
        func contents() throws -> [Data] {
            try paths.map { try Data(contentsOf: repo.appendingPathComponent($0)) }
        }
        let before = try contents()
        XCTAssertEqual(badge(try GitEngine.snapshot(info), "file"), .modified)
        XCTAssertEqual(try contents(), before)
    }

    func testConfiguredGitCleanFilterIsNotExecuted() throws {
        try write(".gitattributes", "*.txt filter=sideeffect\n")
        try write("test.txt", "base")
        try git(["add", "."])
        try git(["commit", "-qm", "base"])
        try git(["config", "filter.sideeffect.clean", "touch filter-ran && cat"])
        try write("test.txt", "edited")
        let s = try GitEngine.snapshot(info)
        XCTAssertEqual(badge(s, "test.txt"), .modified)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("filter-ran").path))
    }

    func testFinderBadgeLookupPreservesSymlinkItemNames() throws {
        let fm = FileManager.default
        let external = base.appendingPathComponent("outside")
        try Data().write(to: external)
        let alias = base.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: repo)
        let link = repo.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: external)
        let dangling = repo.appendingPathComponent("dangling link")
        try fm.createSymbolicLink(at: dangling, withDestinationURL: base.appendingPathComponent("missing"))
        try git(["add", "--", link.lastPathComponent, dangling.lastPathComponent])
        let snapshot = try GitEngine.snapshot(info)

        for name in [link.lastPathComponent, dangling.lastPathComponent] {
            let path = FinderPath.item(alias.appendingPathComponent(name))
            XCTAssertEqual(path, info.root + "/" + name)
            XCTAssertEqual(snapshot.badge(at: path, showClean: true, showIgnored: true, showDirectories: true), .added)
        }
    }

    func testPresentedChildrenAreIndexedByDirectParent() throws {
        let tracked = Data("README.md\0src/deep/App.swift\0docs/guide.md\0.git/hidden\0".utf8)
        let status = Data(" M README.md\0!! node_modules/\0?? docs/new.md\0".utf8)
        let snapshot = try GitEngine.parse(root: "/repo", tracked: tracked, status: status)
        let children = snapshot.presentedChildrenByDirectory()
        XCTAssertEqual(children["/repo"]?.sorted(), ["README.md", "docs", "node_modules", "src"])
        XCTAssertEqual(children["/repo/src"], ["deep"])
        XCTAssertEqual(children["/repo/src/deep"], ["App.swift"])
        XCTAssertEqual(children["/repo/docs"]?.sorted(), ["guide.md", "new.md"])
        XCTAssertNil(children["/repo/node_modules"])
        XCTAssertNil(children["/repo/.git"])
        XCTAssertNil(children["/elsewhere"])
    }

    func testDiscoverySkipsIgnoredTreesAtBothEntryPoints() throws {
        try write(".gitignore", "generated/\n")
        let container = repo.appendingPathComponent("generated/level")
        let hidden = container.appendingPathComponent("inner")
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try initialize(hidden)
        XCTAssertEqual(try GitEngine.discover(under: repo).map(\.root), [info.root])
        XCTAssertTrue(try GitEngine.discover(under: container).isEmpty)
        XCTAssertEqual(try GitEngine.discover(under: hidden).map(\.root), [hidden.path])
    }

    func testDiscoveryRespectsMaxDepth() throws {
        let parent = base.appendingPathComponent("depth-test", isDirectory: true)
        let depth1 = parent.appendingPathComponent("r1", isDirectory: true)
        let depth5 = parent.appendingPathComponent("a/b/c/d/r5", isDirectory: true)
        let depth6 = parent.appendingPathComponent("a/b/c/d/e/r6", isDirectory: true)
        for dir in [depth1, depth5, depth6] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try initialize(dir)
        }
        let defaultFound = Set(try GitEngine.discover(under: parent).map(\.root))
        XCTAssertEqual(defaultFound, Set([depth1.path, depth5.path]))
        XCTAssertFalse(defaultFound.contains(depth6.path))

        XCTAssertEqual(Set(try GitEngine.discover(under: parent, maxDepth: 1).map(\.root)),
                       Set([depth1.path]))
        XCTAssertTrue(try GitEngine.discover(under: parent, maxDepth: 0).isEmpty)
        XCTAssertEqual(try GitEngine.discover(under: depth1, maxDepth: 0).map(\.root), [depth1.path])
        XCTAssertEqual(Set(try GitEngine.discover(under: parent, maxDepth: 6).map(\.root)),
                       Set([depth1.path, depth5.path, depth6.path]))
    }

    func testAllConflictPairsAndTypeChanges() throws {
        for (xy, expected): (String, Badge) in [
            ("DD", .conflict), ("AU", .conflict), ("UD", .conflict), ("UA", .conflict),
            ("DU", .conflict), ("AA", .conflict), ("UU", .conflict), (" T", .modified),
            ("T ", .staged), ("AD", .modified), ("RM", .modified)
        ] {
            var records = Data((xy + " path\0").utf8)
            if xy.hasPrefix("R") { records.append(contentsOf: "old\0".utf8) }
            let s = try GitEngine.parse(root: "/fixture", tracked: Data(), status: records)
            XCTAssertEqual(badge(s, "path"), expected, xy)
        }
    }

    func testResetAndStashRefresh() throws {
        try write("file", "original")
        try git(["add", "."])
        try git(["commit", "-qm", "first"])
        try write("file", "modified")
        try git(["add", "."])
        try git(["reset", "-q", "HEAD", "--", "file"])
        XCTAssertEqual(badge(try GitEngine.snapshot(info), "file"), .modified)
        try git(["stash", "push", "-q"])
        XCTAssertEqual(badge(try GitEngine.snapshot(info), "file"), .clean)
        try git(["stash", "pop", "-q"])
        XCTAssertEqual(badge(try GitEngine.snapshot(info), "file"), .modified)
    }
}
