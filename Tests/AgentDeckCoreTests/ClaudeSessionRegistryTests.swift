import Foundation
import Testing
@testable import AgentDeckCore

struct ClaudeSessionRegistryTests {
    /// Shape recorded from a real ~/.claude/sessions/<pid>.json (claude 2.1.220).
    let realFile = """
    {"pid":89540,"sessionId":"9c64a083-c8d8-4c00-9008-6d0ea533783d",
     "cwd":"/Users/x/Code/version2","startedAt":1785417531289,
     "version":"2.1.220","kind":"interactive","entrypoint":"cli",
     "name":"V2B-1516","status":"busy","updatedAt":1785509271809,
     "statusUpdatedAt":1785509271809}
    """

    @Test func parsesRealFile() throws {
        let entry = try #require(ClaudeSessionRegistry.parse(Data(realFile.utf8)))
        #expect(entry.pid == 89540)
        #expect(entry.status == "busy")
        #expect(entry.name == "V2B-1516")
        #expect(entry.kind == "interactive")
        #expect(entry.isUserNamed)
        #expect(entry.statusUpdatedAt?.timeIntervalSince1970 == 1785509271.809)
        // cwd + startedAt are what makes this file a resume handle, not
        // just a status report
        #expect(entry.cwd == "/Users/x/Code/version2")
        #expect(entry.startedAt?.timeIntervalSince1970 == 1785417531.289)
    }

    @Test func liveSessionsFiltersDeadAndRecycledPids() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-reg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let started = Date(timeIntervalSince1970: 1_000_000)
        func write(_ name: String, pid: Int32, session: String, startedAt: Date) throws {
            let ms = startedAt.timeIntervalSince1970 * 1000
            try Data("""
            {"pid":\(pid),"sessionId":"\(session)","status":"idle",
             "cwd":"/tmp/\(session)","startedAt":\(ms)}
            """.utf8).write(to: dir.appendingPathComponent(name))
        }
        try write("1.json", pid: 101, session: "alive", startedAt: started)
        try write("2.json", pid: 102, session: "dead", startedAt: started)
        try write("3.json", pid: 103, session: "recycled", startedAt: started)

        let probe = Liveness.ProcessProbe { pid in
            switch pid {
            case 101: return started                                  // same process
            case 103: return started.addingTimeInterval(10_000)        // reused pid
            default: return nil                                        // exited
            }
        }
        let live = ClaudeSessionRegistry.liveSessions(from: dir, probe: probe)
        #expect(Set(live.keys) == ["alive"])
        #expect(live["alive"]?.cwd == "/tmp/alive",
                "the inventory must carry cwd — resume needs it")
        // registry files outlive their process; an unfiltered load would
        // show both of these forever
        #expect(ClaudeSessionRegistry.load(from: dir).count == 3)
    }

    @Test func liveSessionsPrefersTheNewerFileForADuplicateSessionId() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-reg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let old = Date(timeIntervalSince1970: 1_000_000)
        let new = Date(timeIntervalSince1970: 2_000_000)
        try Data("""
        {"pid":201,"sessionId":"dup","status":"idle","cwd":"/old",
         "startedAt":\(old.timeIntervalSince1970 * 1000)}
        """.utf8).write(to: dir.appendingPathComponent("a.json"))
        try Data("""
        {"pid":202,"sessionId":"dup","status":"busy","cwd":"/new",
         "startedAt":\(new.timeIntervalSince1970 * 1000)}
        """.utf8).write(to: dir.appendingPathComponent("b.json"))

        let probe = Liveness.ProcessProbe { pid in pid == 201 ? old : new }
        let live = ClaudeSessionRegistry.liveSessions(from: dir, probe: probe)
        #expect(live.count == 1)
        #expect(live["dup"]?.cwd == "/new")
    }

    @Test func parsesWaitingWithReason() throws {
        let json = """
        {"pid":40159,"sessionId":"s1","status":"waiting",
         "waitingFor":"permission prompt","name":"AgentDeck",
         "statusUpdatedAt":1785509000000}
        """
        let entry = try #require(ClaudeSessionRegistry.parse(Data(json.utf8)))
        #expect(entry.status == "waiting")
        #expect(entry.waitingFor == "permission prompt")
    }

    @Test func derivedNamesAreNotUserNamed() throws {
        let json = """
        {"pid":1,"sessionId":"s","status":"idle","name":"knowledge-e5",
         "nameSource":"derived"}
        """
        let entry = try #require(ClaudeSessionRegistry.parse(Data(json.utf8)))
        #expect(!entry.isUserNamed)
    }

    @Test func rejectsMalformedOrIncomplete() {
        #expect(ClaudeSessionRegistry.parse(Data("not json".utf8)) == nil)
        #expect(ClaudeSessionRegistry.parse(Data("{\"pid\":1}".utf8)) == nil)
        #expect(ClaudeSessionRegistry.parse(
            Data("{\"pid\":1,\"sessionId\":\"\",\"status\":\"idle\"}".utf8)) == nil)
    }

    @Test func loadFromMissingDirectoryIsEmpty() {
        #expect(ClaudeSessionRegistry.load(
            from: URL(fileURLWithPath: "/nonexistent/sessions")).isEmpty)
    }

    // MARK: - per-config-directory registries (a second Claude account)

    @Test func configDirectoryPathExpandsTildeAndFallsBackToDefault() {
        let home = URL(fileURLWithPath: "/Users/fake")
        #expect(ClaudeSessionRegistry.configDirectoryPath(forConfigDir: "~/acct", home: home)
                == "/Users/fake/acct")
        #expect(ClaudeSessionRegistry.configDirectoryPath(forConfigDir: "/abs/dir", home: home)
                == "/abs/dir")
        // relative paths aren't valid config dirs, and an absent one means
        // the machine default — both resolve to the same key
        #expect(ClaudeSessionRegistry.configDirectoryPath(forConfigDir: "rel/dir", home: home)
                == ClaudeSessionRegistry.configDirectoryPath(forConfigDir: nil, home: home))
    }

    func configSnapshot(_ configDir: String?) -> SessionSnapshot {
        SessionSnapshot(
            provider: .claude, sessionId: "s", projectPath: "/p",
            state: .ready, event: "x", claudeConfigDir: configDir
        )
    }

    /// A fresh temp directory to build config-dir fixtures in.
    func tempRoot(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-\(name)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func registryDirectoriesCoverDefaultAndEveryDistinctSnapshotDir() throws {
        let home = tempRoot("cfgdir")
        defer { try? FileManager.default.removeItem(at: home) }
        let acctB = home.appendingPathComponent("acct-b")
        let acctB2 = home.appendingPathComponent("cfg/acct-b2")
        for dir in [acctB, acctB2] {
            // the read happens in <dir>/sessions, so a usable fixture
            // needs that subdirectory to exist
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        }

        let dirs = ClaudeSessionRegistry.registryDirectories(forSnapshots: [
            configSnapshot(acctB.path),
            configSnapshot("~/cfg/acct-b2"),  // ~ expands against home
            configSnapshot(nil),
        ], home: home)

        #expect(dirs[acctB.path]?.path == acctB.appendingPathComponent("sessions").path)
        let tildeKey = ClaudeSessionRegistry.configDirectoryPath(
            forConfigDir: "~/cfg/acct-b2", home: home)
        #expect(dirs[tildeKey]?.path == acctB2.appendingPathComponent("sessions").path)
        // the machine default is always read, keyed by its resolved config dir
        #expect(dirs[ClaudeSessionRegistry.configDirectoryPath(forConfigDir: nil, home: home)]
                != nil)
    }

    @Test func duplicateConfigDirsResolveToOneEntry() throws {
        let home = tempRoot("cfgdup")
        defer { try? FileManager.default.removeItem(at: home) }
        let x = home.appendingPathComponent("cfg/x")
        try FileManager.default.createDirectory(
            at: x.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        // "<home>/cfg/x" and "~/cfg/x" (home = <home>) name the same
        // directory: read once
        let dirs = ClaudeSessionRegistry.registryDirectories(forSnapshots: [
            configSnapshot(x.path), configSnapshot("~/cfg/x"),
        ], home: home)
        #expect(dirs[x.path]?.path == x.appendingPathComponent("sessions").path)
        // the default plus that one directory — no duplicate key
        #expect(dirs.count == 2)
    }

    @Test func untrustedConfigDirectoriesAreSkipped() throws {
        let root = tempRoot("cfgtrust")
        defer { try? FileManager.default.removeItem(at: root) }
        let good = root.appendingPathComponent("good")
        let worldWritable = root.appendingPathComponent("world")
        let missing = root.appendingPathComponent("missing")  // never created
        let notADirectory = root.appendingPathComponent("a-file")
        try FileManager.default.createDirectory(
            at: good.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: good.path)
        try FileManager.default.createDirectory(at: worldWritable, withIntermediateDirectories: true)
        // a group/other-writable directory lets another user's process
        // plant registry files AgentDeck would read as this user's state
        try FileManager.default.setAttributes([.posixPermissions: 0o777],
                                              ofItemAtPath: worldWritable.path)
        // a regular file is not a config directory, however it is owned
        try Data("x".utf8).write(to: notADirectory)
        let dirs = ClaudeSessionRegistry.registryDirectories(forSnapshots: [
            configSnapshot(good.path),
            configSnapshot(worldWritable.path),
            configSnapshot(missing.path),
            configSnapshot(notADirectory.path),
        ])
        #expect(dirs[good.path] != nil)
        #expect(dirs[worldWritable.path] == nil, "world-writable directory skipped")
        #expect(dirs[missing.path] == nil, "nonexistent directory skipped")
        #expect(dirs[notADirectory.path] == nil, "a regular file is not a directory")
        // the owner check needs root to exercise; mode and existence cover
        // the rest of the gate here
    }

    @Test func atMostEightNonDefaultDirectoriesAreRead() throws {
        let root = tempRoot("cfgcap")
        defer { try? FileManager.default.removeItem(at: root) }
        var snapshots: [SessionSnapshot] = []
        for i in 0..<10 {
            let dir = root.appendingPathComponent(String(format: "acct-%02d", i))
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent("sessions"), withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                  ofItemAtPath: dir.path)
            snapshots.append(configSnapshot(dir.path))
        }
        let dirs = ClaudeSessionRegistry.registryDirectories(forSnapshots: snapshots)
        // the lexicographic cut keeps the choice deterministic: acct-00…07
        for i in 0..<10 {
            let dir = root.appendingPathComponent(String(format: "acct-%02d", i))
            #expect((dirs[dir.path] != nil) == (i < 8),
                    "acct-\(i) is \(i < 8 ? "in" : "out of") the cap")
        }
    }

    @Test func codexSnapshotsNeverContributeConfigDirectories() throws {
        let root = tempRoot("cfgcodex")
        defer { try? FileManager.default.removeItem(at: root) }
        let acctB = root.appendingPathComponent("acct-b")
        try FileManager.default.createDirectory(at: acctB, withIntermediateDirectories: true)
        var codex = configSnapshot(acctB.path)
        codex.provider = .codex
        let dirs = ClaudeSessionRegistry.registryDirectories(forSnapshots: [codex])
        #expect(dirs.count == 1, "only the machine default")
        #expect(dirs[ClaudeSessionRegistry.configDirectoryPath(forConfigDir: nil)] != nil)
    }

    @Test func registriesCoverEveryConfigDirectory() throws {
        let root = tempRoot("multireg")
        defer { try? FileManager.default.removeItem(at: root) }
        let dirA = root.appendingPathComponent("acct-a")
        let dirB = root.appendingPathComponent("acct-b")
        for dir in [dirA, dirB] {
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        }
        let started = Date(timeIntervalSince1970: 1_000_000)
        let ms = started.timeIntervalSince1970 * 1000
        try Data("""
        {"pid":101,"sessionId":"sess-a","status":"busy","cwd":"/a","startedAt":\(ms)}
        """.utf8).write(to: dirA.appendingPathComponent("sessions/101.json"))
        try Data("""
        {"pid":202,"sessionId":"sess-b","status":"waiting",
         "waitingFor":"permission prompt","cwd":"/b","startedAt":\(ms)}
        """.utf8).write(to: dirB.appendingPathComponent("sessions/202.json"))

        let snapshots = [
            SessionSnapshot(provider: .claude, sessionId: "sess-a", projectPath: "/p",
                            state: .working, event: "x", claudeConfigDir: dirA.path),
            SessionSnapshot(provider: .claude, sessionId: "sess-b", projectPath: "/p",
                            state: .working, event: "x", claudeConfigDir: dirB.path),
        ]
        let keyA = ClaudeSessionRegistry.configDirectoryPath(forConfigDir: dirA.path)
        let keyB = ClaudeSessionRegistry.configDirectoryPath(forConfigDir: dirB.path)
        let probe = Liveness.ProcessProbe { pid in pid == 101 || pid == 202 ? started : nil }

        // one call feeds both views: the directory list is computed once
        // and each directory's files are parsed once
        let registries = ClaudeSessionRegistry.registries(forSnapshots: snapshots, probe: probe)
        #expect(registries.byDir[keyA]?[101]?.sessionId == "sess-a")
        #expect(registries.byDir[keyB]?[202]?.status == "waiting")
        #expect(registries.byDir[keyA]?[202] == nil, "entries stay under their own directory")
        #expect(registries.liveByDir[keyA]?["sess-a"]?.pid == 101)
        #expect(registries.liveByDir[keyB]?["sess-b"]?.waitingFor == "permission prompt")
        #expect(registries.liveByDir[keyA]?["sess-b"] == nil)
    }

    @Test func mergedLiveSessionsCoverEveryConfigDirectory() throws {
        // the restore-path question ("is this session running?") asks the
        // same merged-across-directories question the deck does
        let root = tempRoot("mergedlive")
        defer { try? FileManager.default.removeItem(at: root) }
        let dirA = root.appendingPathComponent("acct-a")
        let dirB = root.appendingPathComponent("acct-b")
        for dir in [dirA, dirB] {
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        }
        let started = Date(timeIntervalSince1970: 1_000_000)
        let ms = started.timeIntervalSince1970 * 1000
        try Data("""
        {"pid":101,"sessionId":"sess-a","status":"busy","startedAt":\(ms)}
        """.utf8).write(to: dirA.appendingPathComponent("sessions/101.json"))
        try Data("""
        {"pid":202,"sessionId":"sess-b","status":"waiting","startedAt":\(ms)}
        """.utf8).write(to: dirB.appendingPathComponent("sessions/202.json"))
        let snapshots = [
            SessionSnapshot(provider: .claude, sessionId: "sess-a", projectPath: "/p",
                            state: .working, event: "x", claudeConfigDir: dirA.path),
            SessionSnapshot(provider: .claude, sessionId: "sess-b", projectPath: "/p",
                            state: .working, event: "x", claudeConfigDir: dirB.path),
        ]
        let live = ClaudeSessionRegistry.mergedLiveSessions(
            forSnapshots: snapshots,
            probe: Liveness.ProcessProbe { pid in pid == 101 || pid == 202 ? started : nil })
        #expect(live["sess-a"]?.pid == 101)
        #expect(live["sess-b"]?.pid == 202)
        // nothing live under a probe that sees no process
        #expect(ClaudeSessionRegistry.mergedLiveSessions(
            forSnapshots: snapshots,
            probe: Liveness.ProcessProbe { _ in nil }).isEmpty)
    }

    // MARK: - the sessions subdirectory itself (M3)

    @Test func sessionsSubdirectoryMustBeARealTrustedDirectory() throws {
        // The trust check used to stop at the config directory itself,
        // but what is actually read is <dir>/sessions: a symlink there
        // points the read somewhere else entirely, and a group/other-
        // writable one lets another account's process plant files.
        let root = tempRoot("sesssub")
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target-sessions")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: target.path)

        // 1. sessions is a symlink to an otherwise fine directory
        let symlinked = root.appendingPathComponent("acct-symlink")
        try FileManager.default.createDirectory(at: symlinked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: symlinked.path)
        try FileManager.default.createSymbolicLink(
            at: symlinked.appendingPathComponent("sessions"), withDestinationURL: target)

        // 2. sessions is a real directory, group/other-writable
        let worldSessions = root.appendingPathComponent("acct-world")
        try FileManager.default.createDirectory(
            at: worldSessions.appendingPathComponent("sessions"),
            withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o777],
                                              ofItemAtPath: worldSessions.appendingPathComponent("sessions").path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: worldSessions.path)

        // 3. sessions is a real, owner-only directory — still read
        let goodDir = root.appendingPathComponent("acct-good")
        try FileManager.default.createDirectory(
            at: goodDir.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: goodDir.path)

        let dirs = ClaudeSessionRegistry.registryDirectories(forSnapshots: [
            configSnapshot(symlinked.path),
            configSnapshot(worldSessions.path),
            configSnapshot(goodDir.path),
        ], home: root)
        #expect(dirs[symlinked.path] == nil, "a symlinked sessions directory is not read")
        #expect(dirs[worldSessions.path] == nil, "a group/other-writable sessions directory is not read")
        #expect(dirs[goodDir.path] != nil, "a real, trusted sessions directory is read")
    }

    @Test func symlinkedRegistryFilesAreSkipped() throws {
        // Registry files are read as this user's session state: a symlink
        // named <pid>.json could carry ANY file's contents. Only regular
        // files are read.
        let root = tempRoot("regfilelink")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let ms = 1_000_000_000.0
        let outside = root.appendingPathComponent("planted.json")
        try Data("""
        {"pid":303,"sessionId":"planted","status":"busy","startedAt":\(ms)}
        """.utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: sessions.appendingPathComponent("303.json"), withDestinationURL: outside)
        try Data("""
        {"pid":101,"sessionId":"real","status":"busy","startedAt":\(ms)}
        """.utf8).write(to: sessions.appendingPathComponent("101.json"))
        let entries = ClaudeSessionRegistry.load(from: sessions)
        #expect(entries[101]?.sessionId == "real")
        #expect(entries[303] == nil, "a symlinked registry file is not read")
    }

    // MARK: - cross-directory merge (M5/M6/M9)

    @Test func mergedEntriesTieBreaksAreDeterministic() {
        func entry(session: String, started: Date?, observed: Date?)
            -> ClaudeSessionRegistry.Entry
        {
            ClaudeSessionRegistry.Entry(
                pid: 1, sessionId: session, status: "busy",
                startedAt: started, statusUpdatedAt: observed)
        }
        let started = Date(timeIntervalSince1970: 1_000_000)

        // 1. the newer startedAt wins outright — the same identity signal
        //    liveSessions uses within one directory
        let byStart = ClaudeSessionRegistry.mergedEntries([
            "/a": ["s": entry(session: "old-start", started: started, observed: nil)],
            "/b": ["s": entry(session: "new-start",
                              started: started.addingTimeInterval(60), observed: nil)],
        ])
        #expect(byStart["s"]?.sessionId == "new-start")

        // 2. equal startedAt → the newer observedAt wins
        let byObserved = ClaudeSessionRegistry.mergedEntries([
            "/a": ["s": entry(session: "older-seen", started: started,
                              observed: started.addingTimeInterval(-100))],
            "/b": ["s": entry(session: "newer-seen", started: started,
                              observed: started.addingTimeInterval(-10))],
        ])
        #expect(byObserved["s"]?.sessionId == "newer-seen")

        // 3. everything equal → the lexicographically smaller directory
        //    path wins, in either iteration order
        let aaa = entry(session: "aaa", started: started, observed: started)
        let zzz = entry(session: "zzz", started: started, observed: started)
        for sets in [
            ["/zzz": ["s": zzz], "/aaa": ["s": aaa]],
            ["/aaa": ["s": aaa], "/zzz": ["s": zzz]],
        ] {
            #expect(ClaudeSessionRegistry.mergedEntries(sets)["s"]?.sessionId == "aaa",
                    "the smaller path must win regardless of iteration order")
        }
    }

    @Test func samePidInTwoDirectoriesResolvesToTheNewerProcess() {
        // a stale file in one account's directory, its pid reused by a
        // live process in the other, under a DIFFERENT session id: the
        // merged pid-keyed view keeps the newer process
        let older = Date(timeIntervalSince1970: 1_000_000)
        let newer = older.addingTimeInterval(500)
        let merged = ClaudeSessionRegistry.mergedEntries([
            "/aaa": [5: ClaudeSessionRegistry.Entry(
                pid: 5, sessionId: "from-aaa", status: "busy", startedAt: older)],
            "/bbb": [5: ClaudeSessionRegistry.Entry(
                pid: 5, sessionId: "from-bbb", status: "busy", startedAt: newer)],
        ])
        #expect(merged[5]?.sessionId == "from-bbb")
    }

    @Test func mergedLiveByPidUsesTheSameCrossDirectoryRule() {
        // The reload's pid-keyed live view (the sweep's liveByPid) must
        // resolve pid collisions by the SAME rule as the merged session
        // views — startedAt → observedAt → directory path — not by
        // observedAt alone and not by dictionary iteration order.
        let started = Date(timeIntervalSince1970: 1_000_000)
        // same pid, two directories, DIFFERENT session ids: the entry with
        // the OLDER observedAt but the NEWER startedAt must win
        let staleStarted = ClaudeSessionRegistry.Entry(
            pid: 42, sessionId: "from-aaa", status: "busy",
            startedAt: started, statusUpdatedAt: started.addingTimeInterval(500))
        let freshStarted = ClaudeSessionRegistry.Entry(
            pid: 42, sessionId: "from-bbb", status: "busy",
            startedAt: started.addingTimeInterval(60), statusUpdatedAt: started)
        for sets in [
            ["/aaa": ["s1": staleStarted], "/bbb": ["s2": freshStarted]],
            ["/bbb": ["s2": freshStarted], "/aaa": ["s1": staleStarted]],
        ] {
            let merged = ClaudeSessionRegistry.mergedLiveByPid(sets)
            #expect(merged[42]?.sessionId == "from-bbb",
                    "startedAt must outweigh observedAt, in either iteration order")
        }

        // everything equal → the lexicographically smaller directory path,
        // in either iteration order
        let a = ClaudeSessionRegistry.Entry(
            pid: 7, sessionId: "aaa-s", status: "busy",
            startedAt: started, statusUpdatedAt: started)
        let b = ClaudeSessionRegistry.Entry(
            pid: 7, sessionId: "bbb-s", status: "busy",
            startedAt: started, statusUpdatedAt: started)
        for sets in [
            ["/zzz": ["s2": b], "/aaa": ["s1": a]],
            ["/aaa": ["s1": a], "/zzz": ["s2": b]],
        ] {
            #expect(ClaudeSessionRegistry.mergedLiveByPid(sets)[7]?.sessionId == "aaa-s",
                    "the smaller path must win regardless of iteration order")
        }
    }

    @Test func liveCaptureIsReadOncePerRoundAndFreshEachRound() throws {
        // The restore polling reads snapshots and every config directory's
        // registry ONCE per round and shares the capture across the batch —
        // a batch of entries costs one read per round, not one per entry.
        // The next round builds a fresh capture, so "same definition,
        // always fresh" holds per round.
        let root = tempRoot("livecapture")
        defer { try? FileManager.default.removeItem(at: root) }
        let acct = root.appendingPathComponent("acct")
        let sessions = acct.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let started = Date(timeIntervalSince1970: 1_000_000)
        let ms = started.timeIntervalSince1970 * 1000
        func writeRegistry(pid: Int32, session: String) throws {
            try Data("""
            {"pid":\(pid),"sessionId":"\(session)","status":"busy","startedAt":\(ms)}
            """.utf8).write(to: sessions.appendingPathComponent("\(pid).json"))
        }
        try writeRegistry(pid: 101, session: "sess-a")
        let snapshots = [SessionSnapshot(
            provider: .claude, sessionId: "sess-a", projectPath: "/p",
            state: .working, event: "x", claudeConfigDir: acct.path)]
        let probe = Liveness.ProcessProbe { pid in pid == 101 || pid == 202 ? started : nil }

        let roundOne = ClaudeSessionRegistry.LiveCapture(forSnapshots: snapshots, probe: probe)
        #expect(roundOne.isRunning(sessionId: "sess-a"))
        #expect(!roundOne.isRunning(sessionId: "sess-b"))

        // a second session's registry file appears between rounds
        try writeRegistry(pid: 202, session: "sess-b")
        let roundTwo = ClaudeSessionRegistry.LiveCapture(forSnapshots: snapshots, probe: probe)
        #expect(roundTwo.isRunning(sessionId: "sess-b"),
                "the next round re-reads — always fresh")

        // the first capture is unchanged: the batch shared ONE answer
        #expect(!roundOne.isRunning(sessionId: "sess-b"))
    }
}

struct StateReconcilerTests {
    let now = Date(timeIntervalSince1970: 1_785_000_000)

    func snapshot(_ state: SessionState, ageSeconds: TimeInterval = 60) -> SessionSnapshot {
        SessionSnapshot(
            provider: .claude, sessionId: "s1", projectPath: "/p",
            state: state, event: "x", updatedAt: now.addingTimeInterval(-ageSeconds),
            agentPid: 100
        )
    }

    func entry(_ status: String, waitingFor: String? = nil, ageSeconds: TimeInterval = 0)
        -> ClaudeSessionRegistry.Entry
    {
        ClaudeSessionRegistry.Entry(
            pid: 100, sessionId: "s1", status: status, waitingFor: waitingFor,
            statusUpdatedAt: now.addingTimeInterval(-ageSeconds)
        )
    }

    @Test func clearsStaleWaitingWhenRegistrySawTheAnswer() {
        // the exact production bug: 3 rows stuck at `waiting` for 13h
        let result = StateReconciler.reconcile(
            snapshot: snapshot(.waiting, ageSeconds: 13 * 3600), entry: entry("idle")
        )
        #expect(result.state == .ready)
        #expect(result.correctedByRegistry)
    }

    @Test func busyRegistryClearsWaitingAsWorking() {
        let result = StateReconciler.reconcile(
            snapshot: snapshot(.waiting, ageSeconds: 600), entry: entry("busy")
        )
        #expect(result.state == .working)
    }

    @Test func detectsBlockNoHookReported() {
        // the inverse bug: registry knows about a permission prompt we missed
        let result = StateReconciler.reconcile(
            snapshot: snapshot(.working, ageSeconds: 600),
            entry: entry("waiting", waitingFor: "permission prompt")
        )
        #expect(result.state == .waiting)
        #expect(result.waitingFor == "permission prompt")
        #expect(result.correctedByRegistry)
    }

    @Test func staleRegistryDoesNotOverrideNewerHook() {
        // the registry lags too — a hook observed more recently wins
        let result = StateReconciler.reconcile(
            snapshot: snapshot(.working, ageSeconds: 10),
            entry: entry("waiting", ageSeconds: 3600)
        )
        #expect(result.state == .working)
        #expect(!result.correctedByRegistry)
    }

    @Test func enrichesAgreedWaitWithReason() {
        let result = StateReconciler.reconcile(
            snapshot: snapshot(.waiting, ageSeconds: 10),
            entry: entry("waiting", waitingFor: "input needed", ageSeconds: 3600)
        )
        #expect(result.state == .waiting)
        #expect(result.waitingFor == "input needed")
    }

    @Test func ignoresEntryForADifferentSession() {
        // guards pid reuse: same pid, different session id
        var other = entry("idle")
        other.sessionId = "someone-else"
        let result = StateReconciler.reconcile(
            snapshot: snapshot(.waiting, ageSeconds: 13 * 3600), entry: other
        )
        #expect(result.state == .waiting)
        #expect(!result.correctedByRegistry)
    }

    @Test func noEntryLeavesStateAlone() {
        let result = StateReconciler.reconcile(snapshot: snapshot(.done), entry: nil)
        #expect(result.state == .done)
    }

    // MARK: - normalize(): ordering of the two corrections

    func idleWait(pid: Int32? = 100) -> SessionSnapshot {
        SessionSnapshot(
            provider: .claude, sessionId: "s1", projectPath: "/p",
            state: .waiting, event: "Notification",
            updatedAt: now.addingTimeInterval(-3600), agentPid: pid,
            notificationType: "idle_prompt"
        )
    }

    @Test func registryMustNotResurrectAnIdleWait() {
        // Regression: the repair ran first, then the registry was handed the
        // ORIGINAL snapshot and its `waiting` overwrote the repair — two idle
        // sessions kept showing as blocked and inflated the badge.
        let outcome = StateReconciler.normalize(
            snapshot: idleWait(), entry: entry("idle", ageSeconds: 7200)
        )
        #expect(outcome.snapshot.state == .ready)
        #expect(outcome.waitingFor == nil)
    }

    @Test func idleRepairAppliesWithoutARegistryEntry() {
        let outcome = StateReconciler.normalize(snapshot: idleWait(pid: nil), entry: nil)
        #expect(outcome.snapshot.state == .ready)
    }

    @Test func genuineBlockSurvivesNormalization() {
        var blocked = idleWait()
        blocked.notificationType = "permission_prompt"
        let outcome = StateReconciler.normalize(
            snapshot: blocked, entry: entry("waiting", waitingFor: "permission prompt")
        )
        #expect(outcome.snapshot.state == .waiting)
        #expect(outcome.waitingFor == "permission prompt")
    }

    @Test func registryCorrectionCarriesItsOwnTimestamp() {
        // A block detected by the registry AFTER the user acknowledged the
        // session must out-date the ack, or it can never earn attention.
        let ackTime = now.addingTimeInterval(-1800)
        let blockTime = now.addingTimeInterval(-120)
        var done = snapshot(.done, ageSeconds: 3600)  // hook event long ago
        done.notificationType = nil
        let blocked = ClaudeSessionRegistry.Entry(
            pid: 100, sessionId: "s1", status: "waiting",
            waitingFor: "permission prompt", statusUpdatedAt: blockTime
        )
        let outcome = StateReconciler.normalize(snapshot: done, entry: blocked)
        #expect(outcome.snapshot.state == .waiting)
        #expect(outcome.snapshot.updatedAt == blockTime,
                "corrected state must carry the observation time")
        #expect(Attention.needsAttention(outcome.snapshot, ackedAt: ackTime),
                "the new block must beat the old ack")
        // and WaitingTracker seeds from the real block time, not hook time
        var tracker = WaitingTracker()
        let due = tracker.candidates([outcome.snapshot], now: now, threshold: 300)
        #expect(due.isEmpty, "a 2-minute-old block must not escalate at a 5m threshold")
    }

    @Test func fileModifiedTimeIsUsedWhenStatusUpdatedAtIsMissing() {
        // Regression: a build that omits statusUpdatedAt made reconciliation
        // a silent no-op (registryIsNewer could never be true), so the
        // 13h-stale-waiting bug returned. observedAt falls back to file mtime.
        let blockObserved = now.addingTimeInterval(-120)
        var done = snapshot(.done, ageSeconds: 3600)
        done.notificationType = nil
        let noStamp = ClaudeSessionRegistry.Entry(
            pid: 100, sessionId: "s1", status: "waiting",
            waitingFor: "permission prompt",
            statusUpdatedAt: nil, fileModifiedAt: blockObserved
        )
        let outcome = StateReconciler.normalize(snapshot: done, entry: noStamp)
        #expect(outcome.snapshot.state == .waiting, "mtime fallback drives the correction")
        #expect(outcome.snapshot.updatedAt == blockObserved)
    }

    @Test func unchangedEntryDoesNotRearmAnAcknowledgedRow() {
        // The re-arm hazard astra caught: if the correction stamped `now`
        // every reload, an unchanged registry entry would forever out-date
        // any ack. mtime is stable until the file is rewritten, so a second
        // reload with the SAME entry produces the SAME timestamp.
        let mtime = now.addingTimeInterval(-120)
        var done = snapshot(.done, ageSeconds: 3600)
        done.notificationType = nil
        let entry = ClaudeSessionRegistry.Entry(
            pid: 100, sessionId: "s1", status: "waiting",
            statusUpdatedAt: nil, fileModifiedAt: mtime
        )
        let first = StateReconciler.normalize(snapshot: done, entry: entry).snapshot
        // user acks the corrected block
        let ack = first.updatedAt.addingTimeInterval(1)
        #expect(!Attention.needsAttention(first, ackedAt: ack))
        // next reload: feed the corrected snapshot back through the SAME entry
        let second = StateReconciler.normalize(snapshot: first, entry: entry).snapshot
        #expect(second.updatedAt == first.updatedAt, "no re-arm from an unchanged entry")
        #expect(!Attention.needsAttention(second, ackedAt: ack))
    }

    @Test func agreementWithAnOlderRegistryKeepsTheHookTime() {
        let snap = snapshot(.waiting, ageSeconds: 60)
        let agreeing = entry("waiting", waitingFor: "input needed", ageSeconds: 600)
        let outcome = StateReconciler.normalize(snapshot: snap, entry: agreeing)
        #expect(outcome.snapshot.updatedAt == snap.updatedAt,
                "nothing newer was observed; the hook time stands")
    }

    @Test func aNewerRegistryWaitIsANewWaitEvenWhenBothSayWaiting() {
        // hook wait at -600s, acknowledged at -300s; the session was
        // answered and blocked again at -60s with no hook in between. Both
        // sources say waiting, but this is a second wait, and the
        // acknowledgement of the first must not cover it.
        let snap = snapshot(.waiting, ageSeconds: 600)
        let again = entry("waiting", waitingFor: "permission prompt", ageSeconds: 60)
        let outcome = StateReconciler.normalize(snapshot: snap, entry: again)
        let ackedAt = snap.updatedAt.addingTimeInterval(300)
        #expect(outcome.snapshot.updatedAt > ackedAt)
        #expect(Attention.needsAttention(outcome.snapshot, ackedAt: ackedAt))
    }

    @Test func codexKeepsItsOwnReasonWithoutARegistry() {
        var codex = idleWait(pid: nil)
        codex.provider = .codex
        codex.notificationType = "permission_prompt"
        let outcome = StateReconciler.normalize(snapshot: codex, entry: nil)
        #expect(outcome.snapshot.state == .waiting)
        #expect(outcome.waitingFor == "permission prompt")
    }
}
