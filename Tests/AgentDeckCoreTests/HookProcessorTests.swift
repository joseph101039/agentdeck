import Foundation
import Testing
@testable import AgentDeckCore

/// Fixture tests for the stdin→snapshot path, using payload shapes recorded
/// from real claude 2.1.220 and codex-cli 0.145.0 hook invocations.
final class HookProcessorTests {
    let dir: URL
    let store: SnapshotStore

    init() {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-hookproc-\(UUID().uuidString)")
        store = SnapshotStore(directory: dir)
    }

    deinit {
        try? FileManager.default.removeItem(at: dir)
    }

    func payload(_ dict: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: dict)
    }

    func process(
        _ provider: Provider, _ dict: [String: Any],
        env: [String: String] = [:], parentPid: pid_t? = nil, now: Date = Date()
    ) -> HookAction {
        HookProcessor.process(
            provider: provider, payloadData: payload(dict),
            environment: env, parentPid: parentPid, store: store, now: now
        )
    }

    @Test func claudeUserPromptSubmitCreatesWorkingSnapshot() {
        // shape recorded from a live claude 2.1.220 UserPromptSubmit hook
        let action = process(.claude, [
            "session_id": "d047f956-a5ed-4248-8938-92685f0da7f7",
            "transcript_path": "/Users/x/.claude/projects/tmp/session.jsonl",
            "cwd": "/private/tmp",
            "permission_mode": "default",
            "hook_event_name": "UserPromptSubmit",
            "prompt": "say ok",
        ], env: ["ITERM_SESSION_ID": "w0t4p0:B4F41D67-F1B2-4A6C-A21F-4431B718477E"])
        #expect(action == .set(.working))
        let snap = store.load(key: "claude-d047f956-a5ed-4248-8938-92685f0da7f7")
        #expect(snap?.state == .working)
        #expect(snap?.projectPath == "/private/tmp")
        #expect(snap?.terminalSessionId == "w0t4p0:B4F41D67-F1B2-4A6C-A21F-4431B718477E")
        // the prompt text must never be persisted
        let raw = String(
            decoding: try! Data(contentsOf: store.url(forKey: snap!.key)), as: UTF8.self
        )
        #expect(!raw.contains("say ok"))
    }

    @Test func missingOrEmptySessionIdIgnored() {
        #expect(process(.claude, ["hook_event_name": "Stop"]) == .ignore)
        #expect(process(.claude, ["hook_event_name": "Stop", "session_id": ""]) == .ignore)
        #expect(store.loadAll().isEmpty)
    }

    @Test func malformedPayloadIgnored() {
        let action = HookProcessor.process(
            provider: .claude, payloadData: Data("{not json".utf8),
            environment: [:], parentPid: nil, store: store
        )
        #expect(action == .ignore)
        #expect(HookProcessor.process(
            provider: .claude, payloadData: Data(),
            environment: [:], parentPid: nil, store: store
        ) == .ignore)
    }

    @Test func traversalSessionIdCannotEscapeDirectory() throws {
        // .json snapshots only — a per-key .lock dotfile also lives here now
        func snapshots() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: dir.path)
                .filter { $0.hasSuffix(".json") }
        }
        let evil = "../../../../.claude/settings"
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": evil, "cwd": "/tmp",
        ])
        // whatever was written must be inside the sessions dir
        let written = try snapshots()
        #expect(written.count == 1)
        #expect(!written[0].contains(".."))
        // and removal with the same evil id must not leave a snapshot behind
        _ = process(.claude, ["hook_event_name": "SessionEnd", "session_id": evil])
        #expect(try snapshots().isEmpty)
    }

    @Test func sessionEndRemovesSnapshot() {
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "s1", "cwd": "/p",
        ])
        #expect(store.load(key: "claude-s1") != nil)
        #expect(process(.claude, [
            "hook_event_name": "SessionEnd", "session_id": "s1", "reason": "other",
        ]) == .remove)
        #expect(store.load(key: "claude-s1") == nil)
    }

    @Test func stopOnlyUpdatesNeverCreates() {
        // Stop for an unknown session (e.g. racing a SessionEnd removal)
        // must not resurrect a snapshot
        #expect(process(.claude, [
            "hook_event_name": "Stop", "session_id": "gone", "cwd": "/p",
        ]) == .ignore)
        #expect(store.load(key: "claude-gone") == nil)

        // but a live session's Stop updates state
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "s2", "cwd": "/p",
        ])
        _ = process(.claude, ["hook_event_name": "Stop", "session_id": "s2"])
        #expect(store.load(key: "claude-s2")?.state == .done)
    }

    @Test func mergePreservesTerminalAndCwdAcrossEvents() {
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "s3", "cwd": "/proj",
        ], env: ["ITERM_SESSION_ID": "w0t0p0:GUID-1"])
        // later event arrives without env/cwd (e.g. Notification)
        _ = process(.claude, [
            "hook_event_name": "Notification", "session_id": "s3",
            "notification_type": "permission_prompt",
        ])
        let snap = store.load(key: "claude-s3")
        #expect(snap?.state == .waiting)
        #expect(snap?.terminalSessionId == "w0t0p0:GUID-1")
        #expect(snap?.projectPath == "/proj")
    }

    @Test func notificationTypeInTypeFieldAlsoWorks() {
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "s4", "cwd": "/p",
        ])
        _ = process(.claude, [
            "hook_event_name": "Notification", "session_id": "s4",
            "type": "agent_needs_input",
        ])
        #expect(store.load(key: "claude-s4")?.state == .waiting)
    }

    @Test func capturesSessionMetadataFromPayload() {
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "meta", "cwd": "/p",
            "permission_mode": "bypassPermissions", "model": "claude-fable-5",
            "effort": ["level": "high"],
        ])
        let snap = store.load(key: "claude-meta")
        #expect(snap?.permissionMode == "bypassPermissions")
        #expect(snap?.isUnsupervised == true)
        #expect(snap?.model == "claude-fable-5")
        #expect(snap?.effort == "high")
        #expect(snap?.schemaVersion == 2)
    }

    @Test func metadataSurvivesLaterEventsThatOmitIt() {
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "m2", "cwd": "/p",
            "permission_mode": "plan", "model": "claude-opus-5",
        ])
        _ = process(.claude, ["hook_event_name": "Stop", "session_id": "m2"])
        let snap = store.load(key: "claude-m2")
        #expect(snap?.permissionMode == "plan")
        #expect(snap?.model == "claude-opus-5")
    }

    @Test func waitingReasonRecordedThenClearedWhenUnblocked() {
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "w1", "cwd": "/p",
        ])
        _ = process(.claude, [
            "hook_event_name": "Notification", "session_id": "w1",
            "notification_type": "permission_prompt",
        ])
        #expect(store.load(key: "claude-w1")?.notificationType == "permission_prompt")
        // a stale reason on a non-waiting row would mislead
        _ = process(.claude, ["hook_event_name": "Stop", "session_id": "w1"])
        #expect(store.load(key: "claude-w1")?.notificationType == nil)
    }

    @Test func stopFailureRecordsErrorKind() {
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "e1", "cwd": "/p",
        ])
        _ = process(.claude, [
            "hook_event_name": "StopFailure", "session_id": "e1", "error": "rate_limit",
        ])
        let snap = store.load(key: "claude-e1")
        #expect(snap?.state == .error)
        #expect(snap?.errorKind == "rate_limit")
    }

    @Test func sessionEndKeepsRowAliveOnClearAndResume() {
        // on /clear and resume the process keeps running — removing the row
        // would drop a live session off the deck
        for reason in ["clear", "resume"] {
            _ = process(.claude, [
                "hook_event_name": "SessionStart", "session_id": "keep", "cwd": "/p",
            ])
            let action = process(.claude, [
                "hook_event_name": "SessionEnd", "session_id": "keep", "reason": reason,
            ])
            #expect(action == .set(.ready), "reason \(reason) must not remove the row")
            #expect(store.load(key: "claude-keep") != nil)
        }
        let gone = process(.claude, [
            "hook_event_name": "SessionEnd", "session_id": "keep", "reason": "logout",
        ])
        #expect(gone == .remove)
        #expect(store.load(key: "claude-keep") == nil)
    }

    @Test func compactionMidTurnKeepsWorkingAndAtPromptKeepsDone() {
        // auto-compaction fires SessionStart(source: compact) while the turn
        // goes on; no hook follows until Stop, so resetting to ready would
        // show a working session as idle for the rest of the turn
        for (before, event) in [(SessionState.working, "UserPromptSubmit"), (.done, "Stop")] {
            let id = "compact-\(before)"
            _ = process(.claude, ["hook_event_name": "UserPromptSubmit", "session_id": id, "cwd": "/p"])
            if event == "Stop" { _ = process(.claude, ["hook_event_name": "Stop", "session_id": id]) }
            let action = process(.claude, [
                "hook_event_name": "SessionStart", "session_id": id, "source": "compact", "model": "claude-opus-5-5",
            ])
            #expect(action == .keep)
            let prior = store.load(key: "claude-\(id)")
            Thread.sleep(forTimeInterval: 0.01)
            let action2 = process(.claude, [
                "hook_event_name": "SessionStart", "session_id": id, "source": "compact", "model": "claude-opus-5-5",
            ])
            #expect(action2 == .keep)
            let snap = store.load(key: "claude-\(id)")
            #expect(snap?.state == before)
            // an acknowledged row must not look new again
            #expect(snap?.updatedAt == prior?.updatedAt)
            #expect(snap?.event == prior?.event)
            #expect(snap?.projectPath == "/p")
            #expect(snap?.model == "claude-opus-5-5")
        }
    }

    @Test func compactionKeepsAnErrorAndItsKind() {
        _ = process(.claude, ["hook_event_name": "UserPromptSubmit", "session_id": "err", "cwd": "/p"])
        _ = process(.claude, ["hook_event_name": "StopFailure", "session_id": "err", "error": "rate_limit"])
        _ = process(.claude, ["hook_event_name": "SessionStart", "session_id": "err", "source": "compact"])
        #expect(store.load(key: "claude-err")?.state == .error)
        #expect(store.load(key: "claude-err")?.errorKind == "rate_limit")
    }

    @Test func compactionKeepsAWaitAndItsReason() {
        _ = process(.claude, ["hook_event_name": "UserPromptSubmit", "session_id": "w", "cwd": "/p"])
        _ = process(.claude, ["hook_event_name": "Notification", "session_id": "w", "notification_type": "permission_prompt"])
        _ = process(.claude, ["hook_event_name": "SessionStart", "session_id": "w", "source": "compact", "notification_type": "idle_prompt"])
        #expect(store.load(key: "claude-w")?.state == .waiting)
        #expect(store.load(key: "claude-w")?.notificationType == "permission_prompt")
    }

    @Test func compactionOfAnUnknownSessionStartsItReady() {
        let action = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "late", "source": "compact", "cwd": "/p",
        ])
        #expect(action == .keep)
        #expect(store.load(key: "claude-late")?.state == .ready)
    }

    @Test func codexPostToolUseResumesWaitingRow() throws {
        let before = Date(timeIntervalSince1970: 100)
        let now = Date(timeIntervalSince1970: 200)
        let waiting = SessionSnapshot(
            provider: .codex, sessionId: "waiting", projectPath: "/p",
            state: .waiting, event: "PermissionRequest", updatedAt: before,
            terminalSessionId: "w0t0p0:GUID", agentPid: 123,
            notificationType: "permission_prompt", permissionMode: "default",
            model: "gpt-5.6-sol", modelObservedAt: before, effort: "high"
        )
        try store.write(waiting)

        let action = process(.codex, [
            "hook_event_name": "PostToolUse", "session_id": waiting.sessionId,
            "tool_input": ["command": "fixture input"], "tool_response": "fixture output",
        ], now: now)
        #expect(action == .resumeIfWaiting)
        var expected = waiting
        expected.state = .working
        expected.event = "PostToolUse"
        expected.updatedAt = now
        expected.notificationType = nil
        #expect(store.load(key: waiting.key) == expected)
        let written = String(decoding: try Data(contentsOf: store.url(forKey: waiting.key)), as: UTF8.self)
        #expect(!written.contains("fixture input"))
        #expect(!written.contains("fixture output"))
    }

    @Test(arguments: [SessionState.working, .done])
    func codexPostToolUseLeavesOtherRowsUntouched(state: SessionState) throws {
        let existing = SessionSnapshot(
            provider: .codex, sessionId: "active", projectPath: "/p", state: state,
            event: state == .working ? "UserPromptSubmit" : "Stop",
            updatedAt: Date(timeIntervalSince1970: 100), model: "original-model"
        )
        try store.write(existing)
        let url = store.url(forKey: existing.key)
        let original = try Data(contentsOf: url)

        #expect(process(.codex, [
            "hook_event_name": "PostToolUse", "session_id": existing.sessionId,
            "cwd": "/other", "model": "other-model",
        ], now: Date(timeIntervalSince1970: 200)) == .ignore)
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func codexPostToolUseNeverCreatesARow() {
        #expect(process(.codex, [
            "hook_event_name": "PostToolUse", "session_id": "unknown",
        ]) == .ignore)
        #expect(!FileManager.default.fileExists(atPath: store.url(forKey: "codex-unknown").path))
    }

    @Test func claudeConfigDirRecordedFromEnvironmentForClaudeOnly() {
        // a second Claude account runs its hooks with CLAUDE_CONFIG_DIR
        // pointed at its own config directory; its registry lives under
        // that directory, so the snapshot must carry which one produced it
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "acct-b", "cwd": "/p",
        ], env: ["CLAUDE_CONFIG_DIR": "/Users/x/.claude-acct-b"])
        #expect(store.load(key: "claude-acct-b")?.claudeConfigDir == "/Users/x/.claude-acct-b")

        // codex has no registry: never record one, even with the variable set
        _ = process(.codex, [
            "hook_event_name": "SessionStart", "session_id": "cx", "cwd": "/p",
        ], env: ["CLAUDE_CONFIG_DIR": "/Users/x/.claude-acct-b"])
        #expect(store.load(key: "codex-cx")?.claudeConfigDir == nil)

        // claude without the variable records nothing
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "plain", "cwd": "/p",
        ])
        #expect(store.load(key: "claude-plain")?.claudeConfigDir == nil)

        // an empty value is not a value
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "empty", "cwd": "/p",
        ], env: ["CLAUDE_CONFIG_DIR": "   "])
        #expect(store.load(key: "claude-empty")?.claudeConfigDir == nil)
    }

    @Test func claudeConfigDirSurvivesLaterEventsWithoutTheVariable() {
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "keep-dir", "cwd": "/p",
        ], env: ["CLAUDE_CONFIG_DIR": "/Users/x/.claude-acct-b"])
        // later events arrive without the variable (e.g. Notification)
        _ = process(.claude, [
            "hook_event_name": "Notification", "session_id": "keep-dir",
            "notification_type": "permission_prompt",
        ])
        let snap = store.load(key: "claude-keep-dir")
        #expect(snap?.state == .waiting)
        #expect(snap?.claudeConfigDir == "/Users/x/.claude-acct-b",
                "the directory must not be lost on events that omit it")
    }

    @Test func sessionStartWithoutTheVariableDoesNotInheritAStaleConfigDir() {
        // account B's process records its directory on SessionStart
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "acct-b", "cwd": "/p",
        ], env: ["CLAUDE_CONFIG_DIR": "/Users/x/.claude-acct-b"])
        #expect(store.load(key: "claude-acct-b")?.claudeConfigDir == "/Users/x/.claude-acct-b")
        // the same conversation resumes under the DEFAULT account — a new
        // process, a new SessionStart, no variable. Both accounts share
        // the projects directory through symlinks, so the session id comes
        // back; inheriting the old directory would send the registry
        // lookup to the account that no longer runs it.
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "acct-b", "cwd": "/p",
        ])
        #expect(store.load(key: "claude-acct-b")?.claudeConfigDir == nil)
        // non-SessionStart events still carry it forward
        _ = process(.claude, [
            "hook_event_name": "SessionStart", "session_id": "carry", "cwd": "/p",
        ], env: ["CLAUDE_CONFIG_DIR": "/cfg/b"])
        _ = process(.claude, [
            "hook_event_name": "Notification", "session_id": "carry",
            "notification_type": "permission_prompt",
        ])
        #expect(store.load(key: "claude-carry")?.claudeConfigDir == "/cfg/b")
    }

    @Test func compactSessionStartKeepsTheConfigDir() {
        // compact fires in the SAME process continuing the same
        // conversation — not a new process — so the environment the process
        // started with still stands and the recorded directory must survive
        // even though this payload carries no CLAUDE_CONFIG_DIR. (/clear
        // starts a new session id, so it never finds an earlier snapshot.)
        for source in ["compact"] {
            let id = "keep-\(source)"
            _ = process(.claude, [
                "hook_event_name": "SessionStart", "session_id": id, "cwd": "/p",
            ], env: ["CLAUDE_CONFIG_DIR": "/cfg/b"])
            _ = process(.claude, [
                "hook_event_name": "SessionStart", "session_id": id, "cwd": "/p",
                "source": source,
            ])
            #expect(store.load(key: "claude-\(id)")?.claudeConfigDir == "/cfg/b",
                    "source=\(source) continues the same process")
        }
    }

    @Test func startupAndResumeSessionStartsClearTheConfigDir() {
        // startup and resume are process boundaries: the directory of the
        // process that no longer runs the session must not be inherited
        for source in ["startup", "resume"] {
            let id = "clear-\(source)"
            _ = process(.claude, [
                "hook_event_name": "SessionStart", "session_id": id, "cwd": "/p",
            ], env: ["CLAUDE_CONFIG_DIR": "/cfg/b"])
            _ = process(.claude, [
                "hook_event_name": "SessionStart", "session_id": id, "cwd": "/p",
                "source": source,
            ])
            #expect(store.load(key: "claude-\(id)")?.claudeConfigDir == nil,
                    "source=\(source) is a new process")
        }
    }

    @Test func codexLifecycleFixture() {
        // shape recorded from codex-cli 0.145.0 (session_id, turn_id, model…)
        let base: [String: Any] = [
            "session_id": "019fa95a-2ebf-7a83-b3ef-418972a171aa",
            "turn_id": "t-1", "cwd": "/private/tmp", "model": "gpt-5.6-sol",
            "permission_mode": "default",
        ]
        var start = base; start["hook_event_name"] = "SessionStart"
        var stop = base; stop["hook_event_name"] = "Stop"
        var end = base; end["hook_event_name"] = "SessionEnd"
        _ = process(.codex, start)
        #expect(store.load(key: "codex-019fa95a-2ebf-7a83-b3ef-418972a171aa")?.state == .ready)
        _ = process(.codex, stop)
        #expect(store.load(key: "codex-019fa95a-2ebf-7a83-b3ef-418972a171aa")?.state == .done)
        _ = process(.codex, end)
        #expect(store.load(key: "codex-019fa95a-2ebf-7a83-b3ef-418972a171aa") == nil)
    }
}
