import Foundation
import Testing
@testable import AgentDeckCore

struct LiveExportTests {
    let now = Date(timeIntervalSince1970: 1_792_918_982.793)  // 2026-10-25T09:03:02.793Z

    func snapshot(
        _ provider: Provider, _ id: String, pid: Int32? = nil,
        event: String = "UserPromptSubmit", model: String? = nil,
        configDir: String? = nil
    ) -> SessionSnapshot {
        SessionSnapshot(
            provider: provider, sessionId: id, projectPath: "/tmp/p", state: .working,
            event: event, updatedAt: now, agentPid: pid, model: model,
            claudeConfigDir: configDir
        )
    }

    func feed(
        _ rows: [SessionSnapshot],
        claudeLive: [String: ClaudeSessionRegistry.Entry] = [:],
        codexNames: [String: String] = [:],
        claudeModels: [String: String] = [:],
        kinds: [String: String] = [:],
        waiting: [String: String] = [:],
        parentOf: (SessionSnapshot) -> String? = { _ in nil },
        process: (SessionSnapshot) -> LiveExport.ProcessFacts = { _ in
            .init(running: false, startedAt: nil, shared: false)
        }
    ) -> LiveFeed {
        LiveExport.makeFeed(
            rows: rows, waitingReasons: waiting, claudeLive: claudeLive,
            codexNames: codexNames, claudeModels: claudeModels,
            claudeSessionKinds: kinds, parentOf: parentOf, process: process,
            appPid: 4242, now: now
        )
    }

    @Test func encodeUsesIsoMillisAndNulls() throws {
        let data = try LiveExport.encode(feed([snapshot(.claude, "c1")]))
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("\"generatedAt\":\"2026-10-25T09:03:02.793Z\""))
        #expect(json.contains("\"agentPid\":null"))
        #expect(json.contains("\"parentSessionId\":null"))
        #expect(json.contains("\"processStartedAt\":null"))
        #expect(json.contains("\"schemaVersion\":1"))
        #expect(json.contains("\"appPid\":4242"))
    }

    @Test func namePrecedencePerProvider() {
        let entry = ClaudeSessionRegistry.Entry(
            pid: 80, sessionId: "c1", status: "busy", name: "okcloud-56"
        )
        let result = feed(
            [snapshot(.claude, "c1"), snapshot(.codex, "x1"), snapshot(.claude, "c2")],
            claudeLive: ["c1": entry],
            // a Codex name for a Claude id must not be used, and vice versa
            codexNames: ["x1": "renamed-codex", "c2": "wrong"]
        )
        #expect(result.sessions.map(\.name) == ["okcloud-56", "renamed-codex", nil])
    }

    @Test func derivedFieldsFollowTheirSources() {
        let rows = [
            snapshot(.claude, "c1", event: "RegistryDiscovery", model: "payload-model"),
            snapshot(.codex, "x1", model: "gpt-x"),
        ]
        let result = feed(
            rows, claudeModels: ["c1": "claude-opus-5-5"], kinds: ["c1": "bg"],
            waiting: ["claude-c1": "permission prompt"]
        )
        let claude = result.sessions[0], codex = result.sessions[1]
        #expect(claude.model == "claude-opus-5-5")
        #expect(claude.discovered && claude.background)
        #expect(claude.waitingReason == "permission prompt")
        #expect(codex.model == "gpt-x")
        #expect(!codex.discovered && !codex.background && codex.waitingReason == nil)
    }

    // MARK: - Parent session

    let registry: [Int32: ClaudeSessionRegistry.Entry] = [
        80: .init(pid: 80, sessionId: "c1", status: "busy"),
    ]

    @Test func parentFoundThroughShellAncestors() {
        let parents: [Int32: Int32] = [100: 90, 90: 80, 80: 70, 70: 1]
        let found = LiveExport.parentClaudeSession(
            agentPid: 100, parentPid: { parents[$0] }, isClaude: { $0 == 80 },
            registry: registry
        )
        #expect(found == "c1")
    }

    @Test func parentSkipsClaudeAncestorWithoutRegistryEntry() {
        let parents: [Int32: Int32] = [100: 95, 95: 80, 80: 1]
        let found = LiveExport.parentClaudeSession(
            agentPid: 100, parentPid: { parents[$0] }, isClaude: { $0 == 95 || $0 == 80 },
            registry: registry
        )
        #expect(found == "c1")
    }

    @Test func parentStopsAtLaunchd() {
        // 80 is in the registry but sits above launchd's reparented child
        let parents: [Int32: Int32] = [100: 1, 1: 80]
        let found = LiveExport.parentClaudeSession(
            agentPid: 100, parentPid: { parents[$0] }, isClaude: { _ in true },
            registry: registry
        )
        #expect(found == nil)
    }

    @Test func parentDepthLimit() {
        // claude 15 levels up: beyond the default limit of 12
        var parents: [Int32: Int32] = [:]
        for pid in Int32(201)...Int32(215) { parents[pid] = pid - 1 }
        parents[200] = 80
        let isClaude: (Int32) -> Bool = { $0 == 80 }
        #expect(LiveExport.parentClaudeSession(
            agentPid: 215, parentPid: { parents[$0] }, isClaude: isClaude,
            registry: registry
        ) == nil)
        #expect(LiveExport.parentClaudeSession(
            agentPid: 215, parentPid: { parents[$0] }, isClaude: isClaude,
            registry: registry, maxDepth: 20
        ) == "c1")
    }

    @Test func claudeRowsHaveNoParent() {
        var asked: [String] = []
        let result = feed(
            [snapshot(.claude, "c2", pid: 10), snapshot(.codex, "x1", pid: 11)],
            parentOf: { asked.append($0.sessionId); return "c1" }
        )
        #expect(asked == ["x1"])
        #expect(result.sessions.map(\.parentSessionId) == [nil, "c1"])
    }

    @Test func processFactsCopiedPerRow() {
        let started = Date(timeIntervalSince1970: 1_792_900_000.5)
        let result = feed(
            [snapshot(.claude, "c1", pid: 10), snapshot(.codex, "x1", pid: 11)],
            process: { row in
                row.provider == .claude
                    ? .init(running: true, startedAt: started, shared: false)
                    : .init(running: false, startedAt: nil, shared: true)
            }
        )
        let claude = result.sessions[0], codex = result.sessions[1]
        #expect(claude.running && claude.processStartedAt == started && !claude.sharedProcess)
        #expect(!codex.running && codex.processStartedAt == nil && codex.sharedProcess)
        #expect(claude.agentPid == 10 && codex.agentPid == 11)
    }

    @Test func clientAttachedCopiedAndEncoded() throws {
        let result = feed(
            [snapshot(.codex, "x1", pid: 11), snapshot(.codex, "x2", pid: 11)],
            process: { row in
                .init(running: true, startedAt: nil, shared: true,
                      clientAttached: row.sessionId == "x1")
            }
        )
        #expect(result.sessions.map(\.clientAttached) == [true, false])
        let json = String(decoding: try LiveExport.encode(result), as: UTF8.self)
        #expect(json.contains("\"clientAttached\":true"))
        #expect(json.contains("\"clientAttached\":false"))
    }

    @Test func claudeConfigDirEncodedOnlyWhenPresent() throws {
        // the office viewer's close.js reads the row's registry to verify
        // identity, so a Claude row under a second account must say which
        // config directory produced it — and rows without one must not
        // carry the key at all (absent, not null)
        let feed = feed([
            snapshot(.claude, "c1", configDir: "/Users/x/.claude-acct-b"),
            snapshot(.claude, "c2"),
            snapshot(.codex, "x1"),
        ])
        #expect(feed.sessions[0].claudeConfigDir == "/Users/x/.claude-acct-b")
        #expect(feed.sessions[1].claudeConfigDir == nil)
        #expect(feed.sessions[2].claudeConfigDir == nil)

        let data = try LiveExport.encode(feed)
        let json = try #require(
            try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let sessions = try #require(json["sessions"] as? [[String: Any]])
        #expect(sessions[0]["claudeConfigDir"] as? String == "/Users/x/.claude-acct-b")
        #expect(!sessions[1].keys.contains("claudeConfigDir"),
                "no value → the key is absent, not null")
        #expect(!sessions[2].keys.contains("claudeConfigDir"))
        // and the file still round-trips
        #expect(try LiveExport.decode(data) == feed)
    }

    @Test func claudeConfigDirIsExportedResolvedAndNeverForCodex() {
        // a tilde value is exported as the absolute path the app matched
        // the registry under; a Codex row carrying a value exports none
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let feed = feed([
            snapshot(.claude, "c1", configDir: "~/.claude-acct-b"),
            snapshot(.codex, "x1", configDir: "/Users/x/.claude-acct-b"),
        ])
        #expect(feed.sessions[0].claudeConfigDir == home + "/.claude-acct-b")
        #expect(feed.sessions[1].claudeConfigDir == nil)
    }

    @Test func discoveredRowsExportTheirConfigDirectory() throws {
        // end to end for the board's close flow: the pipeline tags a
        // discovered account-B row with its config directory, and live.json
        // carries it; a default-directory discovery emits no key at all
        let defaultKey = ClaudeSessionRegistry.configDirectoryPath(forConfigDir: nil)
        let entryB = ClaudeSessionRegistry.Entry(
            pid: 21, sessionId: "sess-b", status: "busy", statusUpdatedAt: now)
        let entryD = ClaudeSessionRegistry.Entry(
            pid: 22, sessionId: "sess-d", status: "idle", statusUpdatedAt: now)
        let out = SessionPipeline.run(
            snapshots: [], registry: [:], liveSessions: [:],
            registryByConfigDir: ["/cfg-b": [21: entryB], defaultKey: [22: entryD]],
            liveSessionsByConfigDir: [
                "/cfg-b": ["sess-b": entryB], defaultKey: ["sess-d": entryD],
            ],
            acks: [:], frozenOrder: nil, popoverVisible: false, now: now
        )
        #expect(out.rows.count == 2)
        let data = try LiveExport.encode(feed(out.rows))
        let json = try #require(
            try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let sessions = try #require(json["sessions"] as? [[String: Any]])
        let rowB = try #require(sessions.first { $0["sessionId"] as? String == "sess-b" })
        #expect(rowB["claudeConfigDir"] as? String == "/cfg-b")
        let rowD = try #require(sessions.first { $0["sessionId"] as? String == "sess-d" })
        #expect(!rowD.keys.contains("claudeConfigDir"),
                "a default-directory discovery emits no key")
    }

    @Test func codexClientAttachedMatchesProjectDirectory() {
        let dirs: Set<String> = ["/Users/j/projects/okcloud", "/tmp/other"]
        #expect(LiveExport.codexClientAttached(
            projectPath: "/Users/j/projects/okcloud", clientDirectories: dirs))
        // trailing slash and dot segments name the same directory
        #expect(LiveExport.codexClientAttached(
            projectPath: "/Users/j/projects/./okcloud/", clientDirectories: dirs))
        // a parent or child directory is a different project
        #expect(!LiveExport.codexClientAttached(
            projectPath: "/Users/j/projects", clientDirectories: dirs))
        #expect(!LiveExport.codexClientAttached(
            projectPath: "/Users/j/projects/okcloud/sub", clientDirectories: dirs))
        // no project, or no client at all, is never attached
        #expect(!LiveExport.codexClientAttached(projectPath: "", clientDirectories: dirs))
        #expect(!LiveExport.codexClientAttached(
            projectPath: "/Users/j/projects/okcloud", clientDirectories: []))
    }

    @Test func writeIsAtomicAndReadable() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        // the parent directory doesn't exist yet: write must create it
        let url = dir.appendingPathComponent("nested/live.json")
        let original = feed(
            [snapshot(.codex, "x1", pid: 11)],
            parentOf: { _ in "c1" },
            process: { _ in .init(running: true, startedAt: self.now, shared: false) }
        )
        try LiveExport.write(original, to: url)
        try LiveExport.write(original, to: url)  // replacing an existing file
        let decoded = try LiveExport.decode(Data(contentsOf: url))
        #expect(decoded == original)
        let leftovers = try FileManager.default
            .contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(leftovers == ["live.json"])
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }
}
