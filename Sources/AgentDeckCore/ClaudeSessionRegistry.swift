import Darwin
import Foundation

/// Claude Code maintains a live registry of its own sessions, one JSON file
/// per process, at ~/.claude/sessions/<pid>.json. It knows things hooks
/// cannot express — notably that a permission prompt was ANSWERED (no hook
/// fires for that) and *why* a session is blocked.
///
/// Files persist after a process exits, so entries must always be matched
/// against a live pid and the snapshot's own session id before being trusted.
public enum ClaudeSessionRegistry {
    public struct Entry: Sendable, Equatable {
        public var pid: Int32
        public var sessionId: String
        /// "busy" | "shell" | "idle" | "waiting"
        public var status: String
        /// e.g. "permission prompt", "input needed", "sandbox request"
        public var waitingFor: String?
        /// Claude's own session name — cleaner than the terminal title and
        /// available without AppleScript (so it works outside iTerm too).
        public var name: String?
        /// "derived" marks an auto-generated name; absent means user-set.
        public var nameSource: String?
        /// "interactive" | "bg" | "daemon" | "daemon-worker"
        public var kind: String?
        /// The session's working directory. Durable across a reboot and the
        /// only thing besides `sessionId` that resuming needs.
        public var cwd: String?
        /// When the process started, per Claude's own record. Paired with
        /// `pid` this is a process identity, which is what makes it safe to
        /// trust a registry file whose process may have exited.
        public var startedAt: Date?
        public var statusUpdatedAt: Date?
        /// The registry file's mtime, filled in at load time. Fallback for
        /// `observedAt` when a build omits `statusUpdatedAt` (some Claude
        /// versions), so reconciliation never silently no-ops.
        public var fileModifiedAt: Date?

        public init(
            pid: Int32, sessionId: String, status: String, waitingFor: String? = nil,
            name: String? = nil, nameSource: String? = nil, kind: String? = nil,
            cwd: String? = nil, startedAt: Date? = nil,
            statusUpdatedAt: Date? = nil, fileModifiedAt: Date? = nil
        ) {
            self.pid = pid
            self.sessionId = sessionId
            self.status = status
            self.waitingFor = waitingFor
            self.name = name
            self.nameSource = nameSource
            self.kind = kind
            self.cwd = cwd
            self.startedAt = startedAt
            self.statusUpdatedAt = statusUpdatedAt
            self.fileModifiedAt = fileModifiedAt
        }

        public var isUserNamed: Bool { name != nil && nameSource != "derived" }

        /// Best available time for "when the registry last observed this
        /// session's status" — the field if present, else the file mtime.
        /// Used as the single authority for both the newer-than comparison
        /// and the corrected snapshot's timestamp, so an unchanged entry can
        /// never keep re-arming (mtime is stable until the file is rewritten).
        public var observedAt: Date? { statusUpdatedAt ?? fileModifiedAt }
    }

    public static var defaultDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["AGENTDECK_REGISTRY_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return ClaudeConfig.current.appendingPathComponent("sessions", isDirectory: true)
    }

    /// The config-directory key a snapshot's registry entries are filed
    /// under: its recorded `claudeConfigDir` (`~` expanded, standardized),
    /// or the machine default when it has none — the same key
    /// `registryDirectories(forSnapshots:)` produces, so a snapshot can
    /// find its own directory's entries and only those.
    public static func configDirectoryPath(
        forConfigDir recorded: String?,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        if let recorded, let url = ClaudeConfig.absolute(recorded, home: home) {
            return url.standardizedFileURL.path
        }
        return ClaudeConfig.current.standardizedFileURL.path
    }

    /// Every registry directory to read, keyed by config-directory path
    /// (as `configDirectoryPath(forConfigDir:)` produces): the machine
    /// default plus each distinct `claudeConfigDir` the snapshots name —
    /// a second Claude account runs under its own `CLAUDE_CONFIG_DIR`,
    /// and its registry lives there, where a default-only read never
    /// looks. Values are the `sessions/` subdirectory to load from;
    /// duplicates (e.g. "~/x" and "/cfg/x" under home "/cfg") resolve to
    /// one entry.
    ///
    /// A snapshot-named directory is only collected when BOTH the config
    /// directory (`isTrustedRegistryDirectory`) and the `sessions/`
    /// subdirectory that is actually read (`isTrustedSessionsDirectory`)
    /// pass; the machine default is always collected, trusted or not —
    /// refusing to read ~/.claude would hide every default-account
    /// session.
    public static func registryDirectories(
        forSnapshots snapshots: [SessionSnapshot],
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String: URL] {
        var directories: [String: URL] = [
            ClaudeConfig.current.standardizedFileURL.path: defaultDirectory
        ]
        var candidates: [String: URL] = [:]
        for snapshot in snapshots where snapshot.provider == .claude {
            guard let recorded = snapshot.claudeConfigDir,
                  let url = ClaudeConfig.absolute(recorded, home: home)
            else { continue }
            let key = url.standardizedFileURL.path
            guard directories[key] == nil, candidates[key] == nil,
                  isTrustedRegistryDirectory(url)
            else { continue }
            let sessions = url.appendingPathComponent("sessions", isDirectory: true)
            // the config directory passing says nothing about what
            // `sessions` IS: a symlink there points the read somewhere
            // else entirely, and a group/other-writable one lets another
            // account's process plant registry files
            guard isTrustedSessionsDirectory(sessions) else { continue }
            candidates[key] = sessions
        }
        // Bounded: every directory here is read on every reload, and
        // claudeConfigDir is data written by a hook process, so a runaway
        // or hostile set of values must not multiply the reads or pull in
        // arbitrary paths. Eight is far more than any realistic number of
        // Claude accounts; the lexicographic cut keeps the choice
        // deterministic — the same snapshots always select the same
        // eight, whatever order the snapshots arrive in.
        for (key, url) in candidates.sorted(by: { $0.key < $1.key }).prefix(8) {
            directories[key] = url
        }
        return directories
    }

    /// Whether a config directory can be trusted as a registry source: it
    /// exists, is a directory, belongs to the current user, and is not
    /// group/other-writable — a directory another account's process could
    /// write would let that process plant registry files AgentDeck reads
    /// as this user's session state.
    static func isTrustedRegistryDirectory(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeDirectory,
              let owner = (attrs[.ownerAccountID] as? NSNumber)?.int32Value,
              let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue
        else { return false }
        guard owner == getuid() else { return false }
        return mode & 0o022 == 0  // group (0o020) and other (0o002) write bits
    }

    /// Whether the `sessions/` subdirectory that is actually read can be
    /// trusted, checked with lstat so a symlink never passes even when its
    /// target is a perfectly owned directory: it must BE a real directory
    /// (not a symlink, not a file), belong to the current user, and not be
    /// group/other-writable — the same planting concern as
    /// `isTrustedRegistryDirectory`, one level down.
    static func isTrustedSessionsDirectory(_ url: URL) -> Bool {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0, &info) }) == 0
        else { return false }
        let mode = info.st_mode
        // S_IFDIR (0o040000); lstat means a symlink (0o120000) never
        // matches, so "real directory" falls out of the same check
        guard mode & mode_t(0o170000) == mode_t(0o040000) else { return false }
        guard info.st_uid == uid_t(getuid()) else { return false }
        return mode & mode_t(0o022) == 0  // group and other write bits
    }

    /// Whether `url` is a regular file, by lstat: a symlink — even one
    /// pointing at a fine regular file — fails.
    static func isRegularFile(_ url: URL) -> Bool {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0, &info) }) == 0
        else { return false }
        // S_IFREG (0o100000)
        return info.st_mode & mode_t(0o170000) == mode_t(0o100000)
    }

    /// The per-config-directory registry read as one unit: the directory
    /// list is computed once and each directory's files are parsed once,
    /// feeding both views. (Two separate calls used to walk the same
    /// directories twice per reload.)
    public struct ConfigDirRegistries: Sendable {
        /// pid-keyed entries per config-directory path.
        public let byDir: [String: [Int32: Entry]]
        /// Liveness-checked live sessions per config-directory path.
        public let liveByDir: [String: [String: Entry]]

        public init(byDir: [String: [Int32: Entry]], liveByDir: [String: [String: Entry]]) {
            self.byDir = byDir
            self.liveByDir = liveByDir
        }
    }

    /// Read every registry directory `registryDirectories` names, once
    /// each, into both views keyed by config-directory path.
    public static func registries(
        forSnapshots snapshots: [SessionSnapshot],
        probe: Liveness.ProcessProbe = .system,
        slack: TimeInterval = 120,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> ConfigDirRegistries {
        var byDir: [String: [Int32: Entry]] = [:]
        var liveByDir: [String: [String: Entry]] = [:]
        for (key, directory) in registryDirectories(forSnapshots: snapshots, home: home) {
            let entries = load(from: directory)
            byDir[key] = entries
            liveByDir[key] = liveSessions(from: entries, probe: probe, slack: slack)
        }
        return ConfigDirRegistries(byDir: byDir, liveByDir: liveByDir)
    }

    public static func parse(_ data: Data, fileModifiedAt: Date? = nil) -> Entry? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              let pid = (dict["pid"] as? NSNumber)?.int32Value,
              let sessionId = dict["sessionId"] as? String, !sessionId.isEmpty,
              let status = dict["status"] as? String
        else { return nil }
        let stamp = (dict["statusUpdatedAt"] as? NSNumber)?.doubleValue
        let started = (dict["startedAt"] as? NSNumber)?.doubleValue
        return Entry(
            pid: pid,
            sessionId: sessionId,
            status: status,
            waitingFor: dict["waitingFor"] as? String,
            name: dict["name"] as? String,
            nameSource: dict["nameSource"] as? String,
            kind: dict["kind"] as? String,
            cwd: (dict["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            startedAt: started.map { Date(timeIntervalSince1970: $0 / 1000) },
            statusUpdatedAt: stamp.map { Date(timeIntervalSince1970: $0 / 1000) },
            fileModifiedAt: fileModifiedAt
        )
    }

    public static func load(from directory: URL = ClaudeSessionRegistry.defaultDirectory)
        -> [Int32: Entry]
    {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return [:] }
        var entries: [Int32: Entry] = [:]
        for url in files where url.pathExtension == "json" {
            // registry files are read as this user's session state: only
            // regular files, never a symlink to whatever contents
            guard isRegularFile(url) else { continue }
            guard let data = try? Data(contentsOf: url) else { continue }
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            guard let entry = parse(data, fileModifiedAt: mtime) else { continue }
            entries[entry.pid] = entry
        }
        return entries
    }

    /// The sessions Claude believes are running right now, keyed by session id.
    ///
    /// This is the same set `claude agents --json` returns — verified on a
    /// machine with 36 live sessions, zero differences in either direction —
    /// without spawning anything. That matters: the `claude` binary lives at
    /// a version-named path that gets pruned on update, a GUI app does not
    /// inherit the shell's PATH, and a subprocess on the reload path would
    /// block the main actor.
    ///
    /// Registry files outlive their process, so every entry is checked
    /// against a live pid AND that pid's start time. Without the second
    /// check a recycled pid would resurrect a dead session forever.
    public static func liveSessions(
        from directory: URL = ClaudeSessionRegistry.defaultDirectory,
        probe: Liveness.ProcessProbe = .system,
        slack: TimeInterval = 120
    ) -> [String: Entry] {
        liveSessions(from: load(from: directory), probe: probe, slack: slack)
    }

    /// The live subset of already-loaded entries, keyed by session id.
    /// Split out so a caller holding the entries (the per-directory
    /// reload) doesn't re-read the directory's files to answer the
    /// liveness question.
    public static func liveSessions(
        from entries: [Int32: Entry],
        probe: Liveness.ProcessProbe = .system,
        slack: TimeInterval = 120
    ) -> [String: Entry] {
        var live: [String: Entry] = [:]
        for entry in entries.values {
            guard isLive(entry, probe: probe, slack: slack) else { continue }
            // One session id can only have one live process. If two files
            // claim it, prefer the one that started later — the older is a
            // stale file whose pid has been reused.
            if let existing = live[entry.sessionId],
               (existing.startedAt ?? .distantPast) >= (entry.startedAt ?? .distantPast) {
                continue
            }
            live[entry.sessionId] = entry
        }
        return live
    }

    /// Best-effort pid-reuse rejection, not proof of identity.
    ///
    /// Requires a live process that looks like Claude (by executable path
    /// or name) and, when the entry records `startedAt`, that started no
    /// later than that plus `slack`. Together they reject the realistic
    /// failure — a long-dead session's pid handed to something else. What
    /// remains accepted is another Claude process reusing the pid within
    /// `slack` of the original's start, which needs the original to have
    /// exited within two minutes of starting and its pid to go to another
    /// Claude straight away.
    static func isLive(
        _ entry: Entry, probe: Liveness.ProcessProbe, slack: TimeInterval
    ) -> Bool {
        guard let started = probe.startTime(entry.pid),
              probe.isAgent(entry.pid, .claude) else { return false }
        guard let claimed = entry.startedAt else { return true }
        return started <= claimed.addingTimeInterval(slack)
    }

    /// The live sessions of every config directory the snapshots'
    /// `claudeConfigDir` values name, merged into one set — the same
    /// definition the deck's merged view uses, computed fresh from the
    /// current snapshots and registry files. For callers that ask "is this
    /// session running?" outside the reload path (the restore worker), and
    /// must not answer from a copy taken before the sessions launched.
    public static func mergedLiveSessions(
        forSnapshots snapshots: [SessionSnapshot],
        probe: Liveness.ProcessProbe = .system,
        slack: TimeInterval = 120,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String: Entry] {
        mergedEntries(
            registries(forSnapshots: snapshots, probe: probe, slack: slack, home: home).liveByDir
        )
    }

    /// One polling round's registry view, for the restore worker's batch
    /// waits: the snapshots and every config directory's registry are read
    /// ONCE, and every entry of the batch answers from this one capture —
    /// a batch of thirty costs one read per round, not thirty. A new
    /// capture is built for the next round, so the definition stays
    /// "same as the deck, always fresh" — per round.
    public struct LiveCapture: Sendable {
        public let liveSessions: [String: Entry]

        public init(
            forSnapshots snapshots: [SessionSnapshot],
            probe: Liveness.ProcessProbe = .system,
            slack: TimeInterval = 120,
            home: URL = FileManager.default.homeDirectoryForCurrentUser
        ) {
            liveSessions = ClaudeSessionRegistry.mergedLiveSessions(
                forSnapshots: snapshots, probe: probe, slack: slack, home: home
            )
        }

        /// Whether THIS round's capture names the session's process.
        public func isRunning(sessionId: String) -> Bool {
            liveSessions[sessionId] != nil
        }
    }

    /// Fold the per-config-directory views into one, for the consumers
    /// that look a session up by id or pid without knowing which account
    /// ran it. A key appearing under two directories (a pid reused between
    /// two config directories, or — practically impossible for session
    /// ids, which are UUIDs — the same id in two) resolves on the same
    /// identity signal `liveSessions` uses within one directory — the
    /// newer `startedAt` wins — then the newer `observedAt`, then the
    /// lexicographically smaller config-directory path — so the answer
    /// never depends on dictionary iteration order.
    public static func mergedEntries<Key>(
        _ sets: [String: [Key: Entry]]
    ) -> [Key: Entry] {
        winners(in: sets) { key, _ in key }
    }

    /// The same fold for the pid-keyed live view the sweep consumes
    /// (`Liveness.keysToRemove`'s `liveByPid`). The merged VIEW is keyed by
    /// session id, so two live sessions under two config directories can
    /// still share a pid; the pid map must resolve that collision by the
    /// SAME rule — `winsAcrossDirs`, startedAt → observedAt → directory
    /// path — not by observedAt alone, which disagreed with the merged
    /// view and leaned on dictionary iteration order on ties.
    public static func mergedLiveByPid(
        _ liveByDir: [String: [String: Entry]]
    ) -> [Int32: Entry] {
        winners(in: liveByDir) { _, entry in entry.pid }
    }

    /// The shared fold: for every merged key, keep the entry that
    /// `winsAcrossDirs` prefers, whatever order the directory dictionary
    /// iterates in. `keyOf` maps a set's dictionary key to the merged key
    /// (the key itself for `mergedEntries`, `entry.pid` for
    /// `mergedLiveByPid`).
    static func winners<MergedKey, SetKey>(
        in sets: [String: [SetKey: Entry]],
        keyOf: (SetKey, Entry) -> MergedKey
    ) -> [MergedKey: Entry] {
        var merged: [MergedKey: Entry] = [:]
        var winnerDirs: [MergedKey: String] = [:]
        for (dirKey, set) in sets {
            for (key, entry) in set {
                let mergedKey = keyOf(key, entry)
                guard let current = merged[mergedKey],
                      let currentDir = winnerDirs[mergedKey],
                      !winsAcrossDirs(entry, over: current, from: dirKey, than: currentDir)
                else {
                    merged[mergedKey] = entry
                    winnerDirs[mergedKey] = dirKey
                    continue
                }
            }
        }
        return merged
    }

    /// The cross-directory tie-break: newer `startedAt` wins; tie → newer
    /// `observedAt`; tie → the lexicographically smaller config-directory
    /// path, which makes the result deterministic whatever order the
    /// directory dictionary iterates in.
    static func winsAcrossDirs(
        _ candidate: Entry, over current: Entry,
        from candidateDir: String, than currentDir: String
    ) -> Bool {
        let candidateStart = candidate.startedAt ?? .distantPast
        let currentStart = current.startedAt ?? .distantPast
        if candidateStart != currentStart { return candidateStart > currentStart }
        let candidateSeen = candidate.observedAt ?? .distantPast
        let currentSeen = current.observedAt ?? .distantPast
        if candidateSeen != currentSeen { return candidateSeen > currentSeen }
        return candidateDir < currentDir
    }
}

/// Merges the hook-driven snapshot with Claude's registry view.
///
/// Neither source is a perfect oracle: hooks miss the answering of a
/// permission prompt, and the registry only writes on transitions so it can
/// lag a busy session. So the newer observation wins, and the registry is
/// used only to correct the blocked/not-blocked question it uniquely knows.
public enum StateReconciler {
    public struct Result: Equatable, Sendable {
        public var state: SessionState
        public var waitingFor: String?
        public var correctedByRegistry: Bool
    }

    static func blockedState(_ status: String) -> Bool { status == "waiting" }

    static func unblockedState(_ status: String) -> SessionState {
        // "busy"/"shell" = actively running; anything else = sitting idle
        (status == "busy" || status == "shell") ? .working : .ready
    }

    /// A row for a live session the hooks never reported — one that started
    /// before the hooks were installed, or whose snapshot was swept while it
    /// sat idle. Without this they are simply invisible, which on one real
    /// machine meant 15 rows for 36 live sessions, two of them blocked on
    /// the user.
    ///
    /// Deliberately NOT set:
    /// - `notificationType`: `normalize` downgrades a `.waiting` row whose
    ///   notification type isn't a recognised blocking prefix, so putting
    ///   the registry's free-text `waitingFor` there would silently un-block
    ///   the row. The reason travels in the pipeline's `waitingReasons`.
    /// - `.done` / `.error`: neither can be inferred from a status. They are
    ///   hook-only facts, and guessing them would fake a completion.
    public static func discoveredSnapshot(
        from entry: ClaudeSessionRegistry.Entry,
        claudeConfigDir: String? = nil
    ) -> SessionSnapshot {
        SessionSnapshot(
            provider: .claude,
            sessionId: entry.sessionId,
            projectPath: entry.cwd ?? "",
            state: blockedState(entry.status) ? .waiting : unblockedState(entry.status),
            event: "RegistryDiscovery",
            // Never `now`: a timestamp that advances on every scan re-arms
            // acknowledged waits through Attention's ack comparison, so an
            // acknowledged session would nag again on the next reload.
            updatedAt: entry.observedAt ?? entry.startedAt ?? .distantPast,
            terminalSessionId: nil,
            agentPid: entry.pid,
            permissionMode: nil,
            model: nil,
            effort: nil,
            // the config directory the entry was read from, so live.json
            // can name the account whose registry produced the row
            claudeConfigDir: claudeConfigDir
        )
    }

    public static func reconcile(
        snapshot: SessionSnapshot, entry: ClaudeSessionRegistry.Entry?
    ) -> Result {
        guard let entry, entry.sessionId == snapshot.sessionId else {
            return Result(state: snapshot.state, waitingFor: nil, correctedByRegistry: false)
        }
        // observedAt (statusUpdatedAt ?? file mtime) is the single authority.
        // Using mtime as the fallback means a build that omits statusUpdatedAt
        // still reconciles — and because mtime is stable until the file is
        // actually rewritten, an unchanged entry can't keep re-arming an ack.
        let registryIsNewer = (entry.observedAt ?? .distantPast) > snapshot.updatedAt

        // A prompt was answered and no hook told us.
        if snapshot.state == .waiting, !blockedState(entry.status), registryIsNewer {
            return Result(
                state: unblockedState(entry.status), waitingFor: nil, correctedByRegistry: true
            )
        }
        // A block we never got a hook for.
        if blockedState(entry.status), snapshot.state != .waiting, registryIsNewer {
            return Result(
                state: .waiting, waitingFor: entry.waitingFor, correctedByRegistry: true
            )
        }
        // Agreement: enrich a known wait with the reason. If the registry's
        // wait is newer than the hook's, it is a new wait — the session was
        // unblocked in between (which a hook doesn't report) and blocked
        // again — so it carries its own time. Keeping the hook's time let
        // an acknowledgement of the first wait silently cover the second.
        // `statusUpdatedAt` holds still for the length of a wait (observed:
        // unchanged across a 75-day one), so this can't re-arm an
        // acknowledged wait on its own.
        if snapshot.state == .waiting {
            return Result(
                state: .waiting,
                waitingFor: entry.waitingFor ?? snapshot.notificationType,
                correctedByRegistry: blockedState(entry.status) && registryIsNewer
            )
        }
        return Result(state: snapshot.state, waitingFor: nil, correctedByRegistry: false)
    }

    /// The whole per-row correction, in the order that matters:
    /// re-judge non-blocking notification types FIRST, then reconcile the
    /// corrected snapshot against the registry. Doing it the other way round
    /// let the registry hand back the stale `waiting` and silently undo the
    /// repair — which is exactly the bug this function exists to prevent.
    public static func normalize(
        snapshot: SessionSnapshot, entry: ClaudeSessionRegistry.Entry?
    ) -> (snapshot: SessionSnapshot, waitingFor: String?) {
        var adjusted = snapshot
        if adjusted.state == .waiting, let type = snapshot.notificationType,
           !EventMapping.isBlockingNotification(type) {
            adjusted.state = .ready
        }
        guard snapshot.provider == .claude else {
            let reason = adjusted.state == .waiting
                ? snapshot.notificationType.map { $0.replacingOccurrences(of: "_", with: " ") }
                : nil
            return (adjusted, reason)
        }
        let outcome = reconcile(snapshot: adjusted, entry: entry)
        adjusted.state = outcome.state
        // Claude sessions with NO registry entry (pid unknown, older CLI, or
        // a machine that never writes ~/.claude/sessions) must still explain
        // their wait from the hook's own notification type — this fallback
        // used to exist only for Codex, and the golden file-path test caught
        // the gap.
        let reason = outcome.waitingFor
            ?? (adjusted.state == .waiting ? snapshot.notificationType : nil)
        // A correction is an OBSERVATION and must carry its own time, or
        // three consumers lie: acks judge the corrected state against the
        // stale hook time (a registry-detected block on an acked session
        // stays invisible), WaitingTracker seeds its clock hours in the past
        // (instant escalation), and the row shows the wrong age. Use the SAME
        // observedAt the comparison used — a separate `now` would re-arm the
        // ack on every reload even though nothing changed.
        if outcome.correctedByRegistry, let observed = entry?.observedAt,
           observed > adjusted.updatedAt {
            adjusted.updatedAt = observed
        }
        return (adjusted, reason)
    }
}
