import Foundation
import XCTest
#if canImport(GitDotCore)
@testable import GitDotCore
#else
@testable import GitDot
#endif

final class MonitorTests: XCTestCase {
    func testConcurrentEventsCoalesceToOneRefresh() {
        let queue = DispatchQueue(label: "test.events")
        let batch = EventBatch(on: queue, delay: 0.05)
        let completed = expectation(description: "one refresh")
        completed.assertForOverFulfill = true
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            queue.async { batch.schedule { completed.fulfill() } }
        }
        wait(for: [completed], timeout: 2)
        let idle = expectation(description: "no duplicate callbacks after the debounce window")
        queue.asyncAfter(deadline: .now() + 0.2) { idle.fulfill() }
        wait(for: [idle], timeout: 2)
    }

    private func git(_ args: [String], at folder: URL) throws {
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", folder.path] + args
        git.environment = ["HOME": folder.path, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin"]
        git.standardOutput = FileHandle.nullDevice
        try git.run()
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0, args.joined(separator: " "))
    }

    private func until(_ description: String, _ matches: @escaping () -> Bool) {
        let condition = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in matches() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [condition], timeout: 8), .completed, description)
    }

    func testDiscoverRefreshForgetAndRestore() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let suite = "GitDot.Tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: parent)
        }
        var values = [String: RepositorySnapshot]()
        var monitor: Monitor? = Monitor(defaults: defaults) { values = $0 }
        monitor?.start()
        monitor?.addParent(parent)
        until("project parent ready") { monitor?.parents == [parent.path] }
        let repo = parent.appendingPathComponent("new repository")
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q"], at: repo)
        let file = repo.appendingPathComponent("test.txt")
        try Data("new".utf8).write(to: file)

        func badge() -> Badge? {
            values[repo.path]?.badge(at: file.path, showClean: true, showIgnored: true, showDirectories: true)
        }
        until("a repository created after launch is discovered") { badge() == .untracked }
        try git(["add", "--", "test.txt"], at: repo)
        until("index change") { badge() == .added }
        try git(["-c", "user.name=GitDot Test", "-c", "user.email=test@example.invalid",
                 "commit", "-qm", "Testing"], at: repo)
        until("commit") { badge() == .clean }
        try Data("modified".utf8).write(to: file)
        until("worktree edit") { badge() == .modified }
        try git(["commit", "-qam", "Modified"], at: repo)
        until("clean after commit") { badge() == .clean }
        try fm.removeItem(at: file)
        until("tracked file deletion updates parent folder badge") {
            values[repo.path]?.badge(at: repo.path, showClean: true, showIgnored: true, showDirectories: true) == .modified
        }
        try git(["checkout", "--", "test.txt"], at: repo)
        until("clean after restore") { badge() == .clean }
        try Data("modified again".utf8).write(to: file)
        until("worktree edit after restore") { badge() == .modified }

        monitor = nil
        values = [:]
        monitor = Monitor(defaults: defaults) { values = $0 }
        monitor?.start()
        until("restored settings and cache rebuild") { badge() == .modified }
        monitor?.removeRepository(repo.path)
        until("discovered repo removal clears cache") { values.isEmpty && monitor?.repositories == [] }
        monitor?.refresh()
        monitor?.addRepository(repo)
        until("explicit add reverses the exclusion") { badge() == .modified }
        try fm.removeItem(at: repo)
        until("deleted repository clears cache and list") { values.isEmpty && monitor?.repositories == [] }
        monitor = nil
    }

    func testRepositorySummaryCountsAndHighestBadge() throws {
        let tracked = Data("clean.txt\0mod.txt\0staged.txt\0".utf8)
        let status = Data(" M mod.txt\0M  staged.txt\0A  added.txt\0?? untracked.txt\0!! ignored.log\0".utf8)
        let snapshot = try GitEngine.parse(root: "/tmp/repo", tracked: tracked, status: status)

        XCTAssertEqual(snapshot.summary, RepositorySummary(
            clean: 1, modified: 1, added: 1, staged: 1, untracked: 1, conflict: 0, ignored: 1
        ))
        XCTAssertTrue(snapshot.summary.hasChanges)
        XCTAssertEqual(snapshot.summary.highestBadge, .modified)

        let conflictSnapshot = try GitEngine.parse(root: "/tmp/repo", tracked: tracked, status: Data("UU mod.txt\0".utf8))
        XCTAssertEqual(conflictSnapshot.summary.conflict, 1)
        XCTAssertEqual(conflictSnapshot.summary.highestBadge, .conflict)

        let cleanSnapshot = try GitEngine.parse(root: "/tmp/repo", tracked: Data("a.txt\0".utf8), status: Data())
        XCTAssertFalse(cleanSnapshot.summary.hasChanges)
        XCTAssertEqual(cleanSnapshot.summary.highestBadge, .clean)
    }

    func testEnableDisableRepositoryAndParent() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let repo = parent.appendingPathComponent("demo")
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q"], at: repo)
        try Data("hello".utf8).write(to: repo.appendingPathComponent("a.txt"))

        let suite = "GitDot.Tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: parent)
        }

        var values = [String: RepositorySnapshot]()
        var monitor: Monitor? = Monitor(defaults: defaults) { values = $0 }
        monitor?.start()
        monitor?.addParent(parent)

        until("repo discovered and summarized") {
            monitor?.repositories == [repo.path]
                && monitor?.allRepositories == [repo.path]
                && monitor?.summaries[repo.path]?.untracked == 1
        }

        monitor?.setRepositoryEnabled(repo.path, enabled: false)
        until("disabled repo stops publishing while staying listed") {
            monitor?.repositories == []
                && monitor?.allRepositories == [repo.path]
                && monitor?.disabledRepositories == [repo.path]
                && values.isEmpty
        }

        monitor?.setRepositoryEnabled(repo.path, enabled: true)
        until("re-enabled repo resumes publishing") {
            monitor?.repositories == [repo.path]
                && values[repo.path] != nil
        }

        monitor?.setParentEnabled(parent.path, enabled: false)
        until("disabled parent pauses discovered repos") {
            monitor?.parents == [parent.path]
                && monitor?.disabledParents == [parent.path]
                && monitor?.repositories == []
                && values.isEmpty
        }

        monitor?.setParentEnabled(parent.path, enabled: true)
        until("re-enabled parent restores discovered repos") {
            monitor?.disabledParents.isEmpty == true
                && monitor?.repositories == [repo.path]
                && values[repo.path] != nil
        }
        monitor = nil
    }

    func testAdjustableDiscoveryMaxDepthPersistsAndRescans() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let nestedRepo = parent.appendingPathComponent("group/deep-repo")
        try fm.createDirectory(at: nestedRepo, withIntermediateDirectories: true)
        try git(["init", "-q"], at: nestedRepo)

        let suite = "GitDot.Tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: parent)
        }

        var monitor: Monitor? = Monitor(defaults: defaults) { _ in }
        monitor?.start()
        monitor?.addParent(parent)

        until("default depth 5 discovers depth-2 repo") {
            monitor?.discoveryMaxDepth == GitEngine.defaultDiscoveryMaxDepth
                && monitor?.repositories == [nestedRepo.path]
        }

        monitor?.setDiscoveryMaxDepth(1)
        until("lowering depth to 1 excludes depth-2 repo") {
            monitor?.discoveryMaxDepth == 1 && monitor?.repositories == []
        }

        // Verify persistence and clamping across restart
        monitor = nil
        monitor = Monitor(defaults: defaults) { _ in }
        XCTAssertEqual(monitor?.discoveryMaxDepth, 1)
        monitor?.start()
        until("restarted monitor preserves depth 1") {
            monitor?.discoveryMaxDepth == 1 && monitor?.repositories == []
        }

        monitor?.setDiscoveryMaxDepth(99)
        until("clamped depth 10 rediscovers depth-2 repo") {
            monitor?.discoveryMaxDepth == GitEngine.maxDiscoveryMaxDepth
                && monitor?.repositories == [nestedRepo.path]
                && monitor?.parentDiscoveredCounts[parent.path] == 1
        }
        monitor = nil
    }

    func testUnreadableParentFolderReportedAndRecoveredOnRetry() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let repo = parent.appendingPathComponent("demo")
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q"], at: repo)

        let attrs = try fm.attributesOfItem(atPath: parent.path)
        let originalPerms = try XCTUnwrap(attrs[.posixPermissions])
        let suite = "GitDot.Tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? fm.setAttributes([.posixPermissions: originalPerms], ofItemAtPath: parent.path)
            defaults.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: parent)
        }

        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: parent.path)
        guard !fm.isReadableFile(atPath: parent.path) else { throw XCTSkip("Directory is readable despite mode 0.") }

        var monitor: Monitor? = Monitor(defaults: defaults) { _ in }
        monitor?.start()
        monitor?.addParent(parent)
        until("unreadable parent is flagged after adding") {
            monitor?.parents == [parent.path]
                && monitor?.unreadablePaths.contains(parent.path) == true
        }

        try fm.setAttributes([.posixPermissions: originalPerms], ofItemAtPath: parent.path)
        monitor?.rescan(path: parent.path)
        until("retrying clears error and discovers repo") {
            monitor?.unreadablePaths.isEmpty == true
                && monitor?.parentDiscoveredCounts[parent.path] == 1
                && monitor?.repositories == [repo.path]
        }
        monitor = nil
    }
}

final class BadgeConflictTests: XCTestCase {
    func testNilFinderLaunchDateUsesProcessStart() throws {
        let date = try XCTUnwrap(BadgeConflictSession.startDate(pid: getpid(), launchDate: nil))
        XCTAssertLessThanOrEqual(date, Date())
        XCTAssertEqual(date, BadgeConflictSession.startDate(pid: getpid(), launchDate: nil))
        XCTAssertNil(BadgeConflictSession.startDate(pid: -1, launchDate: nil))
    }

    func testLastResultSurvivesClosingAndReopeningWithinFinderSession() {
        let start = Date(timeIntervalSince1970: 1_000)
        var session = BadgeConflictSession()
        var heartbeat = Exchange.Heartbeat(sessionStartedAt: start)
        func result(_ seconds: TimeInterval) -> (status: BadgeConflictStatus, delay: TimeInterval?) {
            session.evaluate(heartbeat: heartbeat, finderStartedAt: start, now: start.addingTimeInterval(seconds),
                             conflictingExtensions: ["Other"])
        }
        heartbeat.beginChecking(directory: "/a", at: start)
        XCTAssertEqual(result(1).status, .checking)
        XCTAssertTrue(heartbeat.endChecking(directory: "/a"))
        XCTAssertEqual(result(6).status, .pending) // Closing early must not invent a warning.
        XCTAssertNil(result(6).delay)

        heartbeat.beginChecking(directory: "/a", at: start.addingTimeInterval(7))
        XCTAssertTrue(heartbeat.didSubmitBadge(in: "/a", at: start.addingTimeInterval(8)))
        XCTAssertEqual(result(8).status, .submitted)
        XCTAssertTrue(heartbeat.endChecking(directory: "/a"))
        XCTAssertEqual(result(9).status, .submitted)
        heartbeat.beginChecking(directory: "/b", at: start.addingTimeInterval(10))
        XCTAssertTrue(heartbeat.didRequestBadge(in: "/b", at: start.addingTimeInterval(11)))
        XCTAssertEqual(result(11).status, .ok)
        XCTAssertTrue(heartbeat.endChecking(directory: "/b"))
        XCTAssertEqual(result(12).status, .ok)
        heartbeat.beginChecking(directory: "/c", at: start.addingTimeInterval(13))
        XCTAssertEqual(result(14).status, .ok)
        XCTAssertEqual(result(14).delay, 4) // Still evaluate the new folder.
        let warning = BadgeConflictStatus.badgesMayBeBlocked(conflictingExtensions: ["Other"])
        XCTAssertEqual(result(18).status, warning)
        XCTAssertTrue(heartbeat.endChecking(directory: "/c"))
        XCTAssertEqual(result(19).status, warning)
        heartbeat.beginChecking(directory: "/d", at: start.addingTimeInterval(20))
        XCTAssertEqual(result(21).status, warning)
        XCTAssertEqual(result(21).delay, 4)
        XCTAssertTrue(heartbeat.didRequestBadge(in: "/d", at: start.addingTimeInterval(22)))
        XCTAssertEqual(result(22).status, .ok)
    }

    func testClosingDoesNotCarryBadgeResultAcrossProcessOrMonitoringBoundaries() {
        let start = Date(timeIntervalSince1970: 1_000)
        var heartbeat = Exchange.Heartbeat(sessionStartedAt: start)
        heartbeat.beginChecking(directory: "/a", at: start)
        XCTAssertTrue(heartbeat.didRequestBadge(in: "/a", at: start.addingTimeInterval(1)))
        var session = BadgeConflictSession()
        XCTAssertEqual(session.evaluate(heartbeat: heartbeat, finderStartedAt: start).status, .ok)
        let restart = start.addingTimeInterval(10)
        var restarted = session
        XCTAssertEqual(restarted.evaluate(heartbeat: heartbeat, finderStartedAt: restart).status, .pending)
        XCTAssertEqual(restarted.evaluate(heartbeat: heartbeat, finderStartedAt: restart).status, .pending)
        heartbeat.beginChecking(directory: "/a", at: restart.addingTimeInterval(1))
        XCTAssertTrue(heartbeat.didRequestBadge(in: "/a", at: restart.addingTimeInterval(2)))
        XCTAssertEqual(restarted.evaluate(heartbeat: heartbeat, finderStartedAt: restart).status, .ok)

        XCTAssertTrue(heartbeat.endChecking(directory: "/a"))
        var newApp = BadgeConflictSession()
        XCTAssertEqual(newApp.evaluate(heartbeat: heartbeat, finderStartedAt: restart).status, .pending)
        for (finder, enabled, repos) in [(nil, true, true), (start, false, true), (start, true, false)] as [(Date?, Bool, Bool)] {
            var invalidated = session
            XCTAssertEqual(invalidated.evaluate(heartbeat: heartbeat, finderStartedAt: finder,
                                                extensionEnabled: enabled, hasMonitoredRepositories: repos).status, .pending)
            XCTAssertEqual(invalidated.evaluate(heartbeat: heartbeat, finderStartedAt: start).status, .pending)
        }
    }

    func testSnapshotCleanupKeepsActiveRecentAndOtherFiles() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }
        let active = UUID()
        let activeFile = directory.appendingPathComponent(active.uuidString + ".plist")
        let stale = directory.appendingPathComponent(UUID().uuidString + ".plist")
        let recent = directory.appendingPathComponent(UUID().uuidString + ".plist")
        let other = directory.appendingPathComponent("heartbeat.plist")
        let cutoff = Date().addingTimeInterval(-60)
        for file in [activeFile, stale, other] {
            try Data().write(to: file)
            try manager.setAttributes([.modificationDate: cutoff.addingTimeInterval(-60)], ofItemAtPath: file.path)
        }
        try Data().write(to: recent)
        try Exchange.removeExpiredSnapshots(in: directory, preserving: [active], olderThan: cutoff)
        XCTAssertFalse(manager.fileExists(atPath: stale.path))
        for kept in [activeFile, recent, other] { XCTAssertTrue(manager.fileExists(atPath: kept.path)) }
    }

    func testHeartbeatWatcherReportsAtomicReplacement() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("heartbeat.plist")
        let initial = Exchange.Heartbeat(sessionStartedAt: Date())
        try initial.write(to: file)
        var observed = initial
        observed.firstObservedAt = initial.sessionStartedAt
        let expected = observed
        let changed = expectation(description: "atomically replaced heartbeat is visible")
        let watcher = try Exchange.Heartbeat.observeChanges(in: directory, on: .main) {
            if Exchange.Heartbeat.read(from: file) == expected { changed.fulfill() }
        }
        defer { watcher.cancel() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            do { try expected.write(to: file) }
            catch { XCTFail(error.localizedDescription) }
        }
        wait(for: [changed], timeout: 2)
    }

    func testNoHeartbeatOrUnobservedSessionIsPending() {
        let now = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(BadgeConflictEvaluator.evaluate(heartbeat: nil, now: now), .pending)
        XCTAssertNil(BadgeConflictEvaluator.nextCheckDelay(heartbeat: nil, now: now))

        let fresh = Exchange.Heartbeat(sessionStartedAt: now.addingTimeInterval(-30))
        XCTAssertEqual(BadgeConflictEvaluator.evaluate(heartbeat: fresh, now: now), .pending)
        XCTAssertNil(BadgeConflictEvaluator.nextCheckDelay(heartbeat: fresh, now: now))

        let report = ChecklistEvaluator.evaluate(ChecklistInput(
            finderExtensionEnabled: true, gitVersion: "git version 2.54", repositoryCount: 1,
            parentCount: 0, badgeConflict: BadgeConflictEvaluator.evaluate(heartbeat: fresh, now: now)
        ))
        XCTAssertFalse(report.allPassed)
        XCTAssertTrue(report.hasPendingCheck)
        XCTAssertEqual(report.failedCount, 0)
        XCTAssertEqual(report.items.last?.kind, .badgeNotBlocked(.pending))
    }

    func testProjectFolderShowsOnlyImmediateMonitoredRepositories() {
        let roots: Set<String> = ["/projects/coffee", "/projects/nested/gitdot", "/other/redfruit"]
        XCTAssertEqual(Exchange.visibleRepositoryFolders(
            configuredParents: ["/projects", "/empty"], repositoryRoots: roots, showDirectories: true),
            ["/projects": ["/projects/coffee"]])
        XCTAssertTrue(Exchange.visibleRepositoryFolders(
            configuredParents: ["/projects"], repositoryRoots: roots, showDirectories: false).isEmpty)
        XCTAssertTrue(Exchange.visibleRepositoryFolders(
            configuredParents: [], repositoryRoots: roots, showDirectories: true).isEmpty)
    }

    func testSubmittedBadgesStillCheckForConflictsUntilFinderRequests() {
        let start = Date(timeIntervalSince1970: 1000)
        var session = BadgeConflictSession()
        var heartbeat = Exchange.Heartbeat(sessionStartedAt: start)
        heartbeat.beginChecking(directory: "/repos", at: start)
        XCTAssertTrue(heartbeat.didSubmitBadge(in: "/repos", at: start))
        func result(_ seconds: Double, _ names: [String]) -> (status: BadgeConflictStatus, delay: TimeInterval?) {
            session.evaluate(heartbeat: heartbeat, finderStartedAt: start,
                             now: start.addingTimeInterval(seconds), conflictingExtensions: names)
        }
        XCTAssertEqual(result(1, []).delay, 4)
        XCTAssertEqual(result(5, []).status, .submitted)
        XCTAssertNil(result(5, []).delay)
        XCTAssertEqual(result(5, ["Other"]).status, .badgesMayBeBlocked(conflictingExtensions: ["Other"]))
        XCTAssertEqual(result(6, []).status, .submitted)
        XCTAssertTrue(heartbeat.didRequestBadge(in: "/repos", at: start.addingTimeInterval(7)))
        XCTAssertEqual(result(7, ["Other"]).status, .ok)
        XCTAssertNil(result(7, ["Other"]).delay)
    }

    func testSubmittingBadgesAvoidsFalseAlarmWithoutClaimingTheyAreVisible() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var heartbeat = Exchange.Heartbeat(sessionStartedAt: t0)
        heartbeat.beginChecking(directory: "/repos", at: t0)
        XCTAssertFalse(heartbeat.didSubmitBadge(in: "/other", at: t0.addingTimeInterval(1)))
        XCTAssertTrue(heartbeat.didSubmitBadge(in: "/repos", at: t0.addingTimeInterval(1)))
        XCTAssertEqual(BadgeConflictEvaluator.evaluate(heartbeat: heartbeat, now: t0.addingTimeInterval(9)), .submitted)
        XCTAssertEqual(BadgeConflictEvaluator.nextCheckDelay(heartbeat: heartbeat, now: t0.addingTimeInterval(2)), 3)
        let report = ChecklistEvaluator.evaluate(ChecklistInput(finderExtensionEnabled: true, gitVersion: "git version",
            repositoryCount: 1, parentCount: 1, badgeConflict: .submitted))
        XCTAssertEqual(report.failedCount, 0)
        XCTAssertTrue(heartbeat.didRequestBadge(in: "/repos", at: t0.addingTimeInterval(10)))
        XCTAssertEqual(BadgeConflictEvaluator.evaluate(heartbeat: heartbeat, now: t0.addingTimeInterval(11)), .ok)
        heartbeat.beginChecking(directory: "/another", at: t0.addingTimeInterval(12))
        XCTAssertEqual(BadgeConflictEvaluator.evaluate(heartbeat: heartbeat, now: t0.addingTimeInterval(13)), .checking)
    }

    func testNewFinderFolderNeedsItsOwnBadgeRequest() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var heartbeat = Exchange.Heartbeat(sessionStartedAt: t0)
        heartbeat.beginChecking(directory: "/repos/a", at: t0)
        XCTAssertFalse(heartbeat.didRequestBadge(in: "/repos/b", at: t0.addingTimeInterval(1)))
        XCTAssertTrue(heartbeat.didRequestBadge(in: "/repos/a", at: t0.addingTimeInterval(2)))
        XCTAssertEqual(BadgeConflictEvaluator.evaluate(heartbeat: heartbeat, now: t0.addingTimeInterval(2)), .ok)

        heartbeat.beginChecking(directory: "/repos/b", at: t0.addingTimeInterval(3))
        XCTAssertFalse(heartbeat.didRequestBadge(in: "/repos/a", at: t0.addingTimeInterval(4)))
        XCTAssertEqual(BadgeConflictEvaluator.evaluate(heartbeat: heartbeat, now: t0.addingTimeInterval(4)), .checking)
        XCTAssertEqual(BadgeConflictEvaluator.evaluate(heartbeat: heartbeat, now: t0.addingTimeInterval(8)),
                       .badgesMayBeBlocked(conflictingExtensions: []))
        XCTAssertTrue(heartbeat.didRequestBadge(in: "/repos/b", at: t0.addingTimeInterval(9)))
        XCTAssertEqual(BadgeConflictEvaluator.evaluate(heartbeat: heartbeat, now: t0.addingTimeInterval(9)), .ok)
        XCTAssertFalse(heartbeat.endChecking(directory: "/repos/a"))
        XCTAssertTrue(heartbeat.endChecking(directory: "/repos/b"))
        XCTAssertEqual(BadgeConflictEvaluator.evaluate(heartbeat: heartbeat, now: t0.addingTimeInterval(10)), .pending)
    }

    func testObservedWithinGraceWindowDoesNotWarnYet() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let hb = Exchange.Heartbeat(sessionStartedAt: t0, firstObservedAt: t0, lastObservedAt: t0)
        let checkAt = t0.addingTimeInterval(2)

        XCTAssertEqual(BadgeConflictEvaluator.evaluate(heartbeat: hb, now: checkAt, graceInterval: 5), .checking)
        let delay = BadgeConflictEvaluator.nextCheckDelay(heartbeat: hb, now: checkAt, graceInterval: 5)
        XCTAssertEqual(delay ?? -1, 3, accuracy: 0.001)
    }

    func testObservedPastGraceWindowWithoutBadgeRequestsWarns() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let hb = Exchange.Heartbeat(
            sessionStartedAt: t0,
            firstObservedAt: t0.addingTimeInterval(1),
            lastObservedAt: t0.addingTimeInterval(5),
            lastBadgeRequestAt: nil
        )
        let checkAt = t0.addingTimeInterval(6.5)

        XCTAssertEqual(
            BadgeConflictEvaluator.evaluate(
                heartbeat: hb,
                now: checkAt,
                graceInterval: 5,
                conflictingExtensions: ["iRightMenu"]
            ),
            .badgesMayBeBlocked(conflictingExtensions: ["iRightMenu"])
        )
        XCTAssertNil(BadgeConflictEvaluator.nextCheckDelay(heartbeat: hb, now: checkAt, graceInterval: 5))
    }

    func testBadgeRequestClearsWarningAndPreventsLaterFalsePositivesInSameSession() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let hb = Exchange.Heartbeat(
            sessionStartedAt: t0,
            firstObservedAt: t0.addingTimeInterval(1),
            lastObservedAt: t0.addingTimeInterval(60),
            lastBadgeRequestAt: t0.addingTimeInterval(1.1)
        )
        let checkAt = t0.addingTimeInterval(120)

        XCTAssertEqual(
            BadgeConflictEvaluator.evaluate(
                heartbeat: hb,
                now: checkAt,
                graceInterval: 5,
                conflictingExtensions: ["iRightMenu"]
            ),
            .ok
        )
        XCTAssertNil(BadgeConflictEvaluator.nextCheckDelay(heartbeat: hb, now: checkAt, graceInterval: 5))
    }

    func testStaleBadgeRequestFromEarlierSessionStillWarnsInNewSession() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let hb = Exchange.Heartbeat(
            sessionStartedAt: t0.addingTimeInterval(100),
            firstObservedAt: t0.addingTimeInterval(101),
            lastObservedAt: t0.addingTimeInterval(101),
            lastBadgeRequestAt: t0.addingTimeInterval(50)
        )
        let checkAt = t0.addingTimeInterval(110)

        XCTAssertEqual(
            BadgeConflictEvaluator.evaluate(heartbeat: hb, now: checkAt, graceInterval: 5),
            .badgesMayBeBlocked(conflictingExtensions: [])
        )
    }

    func testWarningSuppressedWhenExtensionDisabledOrNoRepositories() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let hb = Exchange.Heartbeat(sessionStartedAt: t0, lastObservedAt: t0)
        let checkAt = t0.addingTimeInterval(30)

        XCTAssertEqual(
            BadgeConflictEvaluator.evaluate(heartbeat: hb, now: checkAt, extensionEnabled: false, hasMonitoredRepositories: true),
            .pending
        )
        XCTAssertEqual(
            BadgeConflictEvaluator.evaluate(heartbeat: hb, now: checkAt, extensionEnabled: true, hasMonitoredRepositories: false),
            .pending
        )
    }

    func testHeartbeatPersistenceRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("heartbeat.plist")

        let expected = Exchange.Heartbeat(
            sessionStartedAt: Date(timeIntervalSince1970: 1_700_000_000),
            firstObservedAt: Date(timeIntervalSince1970: 1_700_000_005),
            lastObservedAt: Date(timeIntervalSince1970: 1_700_000_010),
            lastBadgeRequestAt: Date(timeIntervalSince1970: 1_700_000_011)
        )
        try expected.write(to: file)
        let loaded = Exchange.Heartbeat.read(from: file)
        XCTAssertEqual(loaded, expected)
    }

    func testParsePluginkitFinderSyncOutput() {
        let sample = """
             com.tencent.yybmac.contextmenu.finder(0.8.7)
        \t            Path = /Applications/YYBMacApp.app/Contents/PlugIns/ContextMenuFinderExtension.appex
        \t             SDK = com.apple.FinderSync
        \t    Display Name = 应用宝超级右键
        \t     Parent Name = 腾讯应用宝

        +    net.ymlab.iRightMenu.iRightMenuPlugin(1.1.7)
        \t            Path = /Applications/iRightMenu.app/Contents/PlugIns/iRightMenuPlugin.appex
        \t             SDK = com.apple.FinderSync
        \t    Display Name = iRightMenu
        \t      Short Name = iRightMenu
        \t     Parent Name = iRightMenu

        -    com.example.disabled.finder(1.0)
        \t    Display Name = Disabled Helper

        +    com.example.noname.finder(2.0)
        \t     Parent Name = CloudDrive

        +    com.example.bare.finder(3.0)

        +    com.apple.CloudDocs.MobileDocumentsFileProvider(1.0)
        \t    Display Name = iCloud

        +    org.gitdot.GitDot.Finder(0.1.0)
        \t    Display Name = GitDot Finder

         (6 plug-ins)
        """

        let names = BadgeConflictEvaluator.parseEnabledFinderExtensions(from: sample)
        XCTAssertEqual(names, ["iRightMenu", "CloudDrive", "com.example.bare.finder"])
        XCTAssertEqual(BadgeConflictEvaluator.parseEnabledFinderExtensions(from: ""), [])
    }

    func testChecklistAllPassed() {
        let report = ChecklistEvaluator.evaluate(ChecklistInput(
            finderExtensionEnabled: true,
            gitVersion: "git version 2.39.5",
            repositoryCount: 16,
            parentCount: 1,
            badgeConflict: .ok
        ))
        XCTAssertEqual(report.items.map(\.id), [.gitAvailable, .watchDirectories, .finderExtension, .badgeNotBlocked])
        XCTAssertTrue(report.allPassed)
        XCTAssertEqual(report.failedCount, 0)
    }

    func testChecklistDetectsIndividualAndCombinedFailures() {
        let report = ChecklistEvaluator.evaluate(ChecklistInput(
            finderExtensionEnabled: false,
            gitVersion: "   ",
            repositoryCount: 0,
            parentCount: 0,
            badgeConflict: .badgesMayBeBlocked(conflictingExtensions: ["iRightMenu"])
        ))
        XCTAssertFalse(report.allPassed)
        XCTAssertEqual(report.failedCount, 4)
        XCTAssertEqual(report.items[0], ChecklistItem(id: .gitAvailable, passed: false, kind: .gitAvailable(version: nil)))
        XCTAssertEqual(report.items[1], ChecklistItem(id: .watchDirectories, passed: false, kind: .watchDirectories(repositoryCount: 0, parentCount: 0)))
        XCTAssertEqual(report.items[2], ChecklistItem(id: .finderExtension, passed: false, kind: .finderExtension(enabled: false)))
        XCTAssertEqual(report.items[3], ChecklistItem(id: .badgeNotBlocked, passed: false, kind: .badgeNotBlocked(.badgesMayBeBlocked(conflictingExtensions: ["iRightMenu"]))))
    }

    func testChecklistWatchDirectoriesPassesWithParentOnlyOrManualRepos() {
        let parentOnly = ChecklistEvaluator.evaluate(ChecklistInput(
            finderExtensionEnabled: true,
            gitVersion: "git version 2.45.0",
            repositoryCount: 0,
            parentCount: 1,
            badgeConflict: .ok
        ))
        XCTAssertTrue(parentOnly.allPassed)

        let blockedOnly = ChecklistEvaluator.evaluate(ChecklistInput(
            finderExtensionEnabled: true,
            gitVersion: "git version 2.45.0",
            repositoryCount: 3,
            parentCount: 0,
            badgeConflict: .badgesMayBeBlocked(conflictingExtensions: ["iRightMenu"])
        ))
        XCTAssertEqual(blockedOnly.failedCount, 1)
        XCTAssertFalse(blockedOnly.items.first { $0.id == .badgeNotBlocked }?.passed ?? true)
    }

    func testParseDiscoveryMaxDepthValidationAndClamping() {
        XCTAssertEqual(GitEngine.parseDiscoveryMaxDepth("5", fallback: 5), 5)
        XCTAssertEqual(GitEngine.parseDiscoveryMaxDepth(" 8 ", fallback: 5), 8)
        XCTAssertEqual(GitEngine.parseDiscoveryMaxDepth("1", fallback: 5), 1)
        XCTAssertEqual(GitEngine.parseDiscoveryMaxDepth("10", fallback: 5), 10)
        // Out-of-range numbers clamp to 1...10
        XCTAssertEqual(GitEngine.parseDiscoveryMaxDepth("0", fallback: 5), 1)
        XCTAssertEqual(GitEngine.parseDiscoveryMaxDepth("-4", fallback: 5), 1)
        XCTAssertEqual(GitEngine.parseDiscoveryMaxDepth("99", fallback: 5), 10)
        // Non-numbers and empty strings restore previous value
        XCTAssertEqual(GitEngine.parseDiscoveryMaxDepth("", fallback: 7), 7)
        XCTAssertEqual(GitEngine.parseDiscoveryMaxDepth("   ", fallback: 7), 7)
        XCTAssertEqual(GitEngine.parseDiscoveryMaxDepth("abc", fallback: 7), 7)
        XCTAssertEqual(GitEngine.parseDiscoveryMaxDepth("3.5", fallback: 7), 7)
        XCTAssertEqual(GitEngine.parseDiscoveryMaxDepth("5px", fallback: 7), 7)
    }

    func testAbbreviateHomePath() {
        let root = FileManager.default.temporaryDirectory
        let home = root.appendingPathComponent("home", isDirectory: true).path
        let repository = "\(home)/Projects/Demo"
        let siblingRepository = root.appendingPathComponent("home-other/Projects/Demo").path
        let outsideRepository = root.appendingPathComponent("workspace/Demo").path

        XCTAssertEqual(
            GitEngine.abbreviateHomePath(repository, homeDirectory: home),
            "~/Projects/Demo"
        )
        XCTAssertEqual(
            GitEngine.abbreviateHomePath(home, homeDirectory: home),
            "~"
        )
        XCTAssertEqual(
            GitEngine.abbreviateHomePath(repository, homeDirectory: "\(home)/"),
            "~/Projects/Demo"
        )
        // Must not partially match sibling user directory sharing the same prefix
        XCTAssertEqual(
            GitEngine.abbreviateHomePath(siblingRepository, homeDirectory: home),
            siblingRepository
        )
        // Non-home paths stay unchanged
        XCTAssertEqual(
            GitEngine.abbreviateHomePath(outsideRepository, homeDirectory: home),
            outsideRepository
        )
    }
}
