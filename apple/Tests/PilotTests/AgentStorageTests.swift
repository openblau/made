import AppKit
import Foundation
import Testing
@testable import Pilot

@Suite("Agent storage")
struct AgentStorageTests {
    @Test("Scan separates logs, sessions, caches, and other data")
    func classificationAndRetention() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldKimi = try fixture.write(
            ".kimi-code/sessions/wd/session/agents/main/tasks/bash-old/output.log",
            size: 2_048,
            modified: now.addingTimeInterval(-40 * 86_400)
        )
        try fixture.write(
            ".kimi-code/sessions/wd/session/agents/main/tasks/bash-new/output.log",
            size: 1_024,
            modified: now
        )
        try fixture.write(
            ".kimi-code/sessions/wd/session/agents/main/wire.jsonl",
            size: 4_096,
            modified: now.addingTimeInterval(-90 * 86_400)
        )
        try fixture.write(".kimi-code/credentials/auth.log", size: 512, modified: now.addingTimeInterval(-90 * 86_400))
        try fixture.write(".kimi-code/cache/index", size: 256, modified: now)
        let codexLog = try fixture.write(".codex/log/old.log", size: 128, modified: now.addingTimeInterval(-100 * 86_400))
        try fixture.write(".codex/logs_2.sqlite", size: 1_024, modified: now.addingTimeInterval(-100 * 86_400))
        try fixture.write(".codex/sessions/2026/rollout.jsonl", size: 2_048, modified: now)
        let geminiLog = try fixture.write(
            ".gemini/antigravity-cli/brain/run/.system_generated/tasks/task.log",
            size: 512,
            modified: now.addingTimeInterval(-10 * 86_400)
        )
        try fixture.write(
            "Library/Application Support/Antigravity/Local Storage/leveldb/0001.log",
            size: 512,
            modified: now.addingTimeInterval(-100 * 86_400)
        )
        try fixture.write(
            ".paperclip/instances/default/logs/server.log",
            size: 128,
            modified: now.addingTimeInterval(-200 * 86_400)
        )
        try fixture.write(
            ".paperclip/instances/default/data/run-logs/run.ndjson",
            size: 128,
            modified: now.addingTimeInterval(-200 * 86_400)
        )
        let scanner = AgentStorageScanner(homeDirectory: fixture.root, now: { now })
        let report = await scanner.scan(retention: .thirtyDays)
        let kimi = try #require(report.snapshots.first { $0.agent == .kimi })
        #expect(kimi.logFileCount == 2)
        #expect(kimi.purgeableLogs.map { normalizedPath($0.url) } == [normalizedPath(oldKimi)])
        #expect(kimi.sessionBytes > 0)
        #expect(kimi.cacheBytes > 0)
        #expect(kimi.otherBytes > 0)
        let codex = try #require(report.snapshots.first { $0.agent == .codex })
        #expect(codex.purgeableLogs.map { normalizedPath($0.url) } == [normalizedPath(codexLog)])
        #expect(codex.logFileCount == 2)
        #expect(codex.sessionBytes > 0)
        let gemini = try #require(report.snapshots.first { $0.agent == .gemini })
        #expect(gemini.logFileCount == 1)
        #expect(gemini.purgeableLogs.isEmpty)
        let allLogs = await scanner.scan(retention: .all)
        #expect(allLogs.snapshots.first { $0.agent == .gemini }?.purgeableLogs.map { normalizedPath($0.url) } == [normalizedPath(geminiLog)])
        let paperclip = try #require(report.snapshots.first { $0.agent == .paperclip })
        #expect(paperclip.purgeableLogs.count == 2)
    }

    @Test("Purge moves only the confirmed selection and revalidates it")
    func purgeAndRevalidation() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = now.addingTimeInterval(-60 * 86_400)
        let log = try fixture.write(".kimi-code/sessions/wd/session/tasks/bash/output.log", size: 128, modified: old)
        let credential = try fixture.write(".kimi-code/credentials/auth.log", size: 128, modified: old)
        let trash = fixture.root.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let scanner = AgentStorageScanner(homeDirectory: fixture.root, now: { now }, trash: { url in
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        })
        let report = await scanner.scan(retention: .thirtyDays)
        let candidates = try #require(report.snapshots.first { $0.agent == .kimi }).purgeableLogs
        #expect(candidates.map { normalizedPath($0.url) } == [normalizedPath(log)])
        let result = await scanner.purge(candidates, for: .kimi)
        #expect(result.movedFiles == 1)
        #expect(result.skippedFiles == 0)
        #expect(!FileManager.default.fileExists(atPath: log.path))
        #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent(log.lastPathComponent).path))
        let repeated = await scanner.purge(candidates, for: .kimi)
        #expect(repeated.movedFiles == 0)
        #expect(repeated.skippedFiles == 1)
        let values = try credential.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey, .contentModificationDateKey])
        let injected = AgentLogFile(
            url: credential,
            byteCount: Int64(values.totalFileAllocatedSize ?? 0),
            logicalByteCount: Int64(values.fileSize ?? 0),
            modificationDate: try #require(values.contentModificationDate)
        )
        let rejected = await scanner.purge([injected], for: .kimi)
        #expect(rejected.movedFiles == 0)
        #expect(rejected.skippedFiles == 1)
        #expect(FileManager.default.fileExists(atPath: credential.path))
    }

    @Test("Project checkouts and database journals are never purged")
    func checkoutsAndDatabasesAreKept() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = now.addingTimeInterval(-60 * 86_400)
        let log = try fixture.write(".gemini/antigravity-cli/log/cli.log", size: 128, modified: old)
        try fixture.write(".gemini/antigravity-browser-profile/Default/Local Storage/leveldb/000003.log", size: 128, modified: old)
        try fixture.write(".gemini/antigravity-cli/worktrees/app/.git", size: 16, modified: old)
        let project = try fixture.write(".gemini/antigravity-cli/worktrees/app/fixtures/deep/sample.log", size: 128, modified: old)
        let scanner = AgentStorageScanner(homeDirectory: fixture.root, now: { now }, trash: { _ in
            Issue.record("A project file must not reach the Trash handler")
        })
        let gemini = try #require(await scanner.scan(retention: .all).snapshots.first { $0.agent == .gemini })
        #expect(gemini.purgeableLogs.map { normalizedPath($0.url) } == [normalizedPath(log)])
        let values = try project.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey, .contentModificationDateKey])
        let injected = AgentLogFile(
            url: project,
            byteCount: Int64(values.totalFileAllocatedSize ?? 0),
            logicalByteCount: Int64(values.fileSize ?? 0),
            modificationDate: try #require(values.contentModificationDate)
        )
        #expect(await scanner.purge([injected], for: .gemini).skippedFiles == 1)
        #expect(FileManager.default.fileExists(atPath: project.path))
    }

    @Test("Changed files are skipped instead of purging a stale review")
    func changedFileIsSkipped() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let log = try fixture.write(".codex/log/old.log", size: 128, modified: now.addingTimeInterval(-60 * 86_400))
        let scanner = AgentStorageScanner(homeDirectory: fixture.root, now: { now }, trash: { _ in
            Issue.record("A changed file must not reach the Trash handler")
        })
        let report = await scanner.scan(retention: .thirtyDays)
        let candidates = try #require(report.snapshots.first { $0.agent == .codex }).purgeableLogs
        try Data(repeating: 1, count: 256).write(to: log)
        let result = await scanner.purge(candidates, for: .codex)
        #expect(result.movedFiles == 0)
        #expect(result.skippedFiles == 1)
        #expect(FileManager.default.fileExists(atPath: log.path))
    }

    @Test("Settings renders the result of a real scan")
    @MainActor
    func settingsRendersScan() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try fixture.write(".kimi-code/sessions/wd/session/tasks/bash/output.log", size: 128, modified: now.addingTimeInterval(-60 * 86_400))
        let controller = StorageSettingsViewController(scanner: AgentStorageScanner(homeDirectory: fixture.root, now: { now }))
        _ = controller.view
        controller.viewWillAppear()
        defer { controller.viewWillDisappear() }
        var purge: NSButton?
        for _ in 0..<100 {
            purge = descendants(controller.view).first { $0.identifier?.rawValue == "settings.storage.purge.kimi" } as? NSButton
            if purge != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(purge?.isEnabled == true)
        let labels = descendants(controller.view).compactMap { ($0 as? NSTextField)?.stringValue }
        #expect(labels.contains("Kimi Code"))
    }

    @MainActor
    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}

private func normalizedPath(_ url: URL) -> String {
    let path = url.path
    return path.hasPrefix("/private/var/") ? String(path.dropFirst(8)) : path
}

private struct Fixture {
    let root = URL(fileURLWithPath: "/private" + FileManager.default.temporaryDirectory.path, isDirectory: true)
        .appendingPathComponent("agent-storage-tests-\(UUID().uuidString)", isDirectory: true)

    @discardableResult
    func write(_ relative: String, size: Int, modified: Date) throws -> URL {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0, count: size).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url.resolvingSymlinksInPath()
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }
}
