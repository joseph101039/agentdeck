import Foundation

/// The whole snapshots→UI derivation as one pure function. This ordering is
/// load-bearing (a mis-ordering here shipped a production bug when it lived
/// as untested app-target glue), so it lives in the core where every hop is
/// under test. The app's reload() should contain no decisions: read files,
/// call this, assign the output, perform the removals it was told about.
public enum SessionPipeline {
    public struct Output: Sendable {
        public var rows: [SessionSnapshot]
        public var frozenOrder: [String]?
        public var alertCount: Int
        public var doneCount: Int
        public var mostUrgent: SessionState?
        public var waitingReasons: [String: String]
    }

    /// Per-config-directory registries, as `ClaudeSessionRegistry.
    /// registries(forSnapshots:)` produces them (keyed by config-directory
    /// path). Provide both together; when either is nil the single
    /// `registry`/`liveSessions` arguments are used for every snapshot
    /// instead. When provided, each Claude snapshot is matched only
    /// against its OWN config directory's entries — `claudeConfigDir`
    /// when it has one, the machine default when it doesn't — so a session
    /// under a second Claude account never pairs with the default
    /// directory's registry, and vice versa.
    public static func run(
        snapshots: [SessionSnapshot],
        registry: [Int32: ClaudeSessionRegistry.Entry],
        liveSessions: [String: ClaudeSessionRegistry.Entry] = [:],
        registryByConfigDir: [String: [Int32: ClaudeSessionRegistry.Entry]]? = nil,
        liveSessionsByConfigDir: [String: [String: ClaudeSessionRegistry.Entry]]? = nil,
        acks: [String: Date],
        frozenOrder: [String]?,
        popoverVisible: Bool,
        now: Date = Date()
    ) -> Output {
        let perConfigDir = registryByConfigDir != nil && liveSessionsByConfigDir != nil
        var reasons: [String: String] = [:]
        let normalized: [SessionSnapshot] = snapshots.map { snapshot in
            let scopedRegistry: [Int32: ClaudeSessionRegistry.Entry]
            let scopedLive: [String: ClaudeSessionRegistry.Entry]
            if perConfigDir {
                if snapshot.provider == .claude {
                    let key = ClaudeSessionRegistry.configDirectoryPath(
                        forConfigDir: snapshot.claudeConfigDir)
                    scopedRegistry = registryByConfigDir?[key] ?? [:]
                    scopedLive = liveSessionsByConfigDir?[key] ?? [:]
                } else {
                    // only Claude sessions have a registry, and
                    // StateReconciler ignores the entry for anything else:
                    // hand Codex snapshots none rather than pay for a
                    // directory lookup per row
                    scopedRegistry = [:]
                    scopedLive = [:]
                }
            } else {
                scopedRegistry = registry
                scopedLive = liveSessions
            }
            // A snapshot whose ancestor walk
            // failed has no pid at all, and one resumed into a new process
            // has a stale one; either way a pid-only lookup missed the
            // registry entirely, so a session the registry *knows* is
            // blocked produced no alert until a hook happened to arrive.
            // `reconcile` re-checks the session id, so this can't mismatch.
            // The live, identity-checked entry for this session id comes
            // first. A pid lookup is consulted only when it names this same
            // session: pids are reused, so the file at a stale pid can belong
            // to another session, and preferring it hid the right one.
            let byPid = snapshot.agentPid.flatMap { scopedRegistry[$0] }
                .flatMap { $0.sessionId == snapshot.sessionId ? $0 : nil }
            let entry = scopedLive[snapshot.sessionId] ?? byPid
            var outcome = StateReconciler.normalize(snapshot: snapshot, entry: entry)
            if let reason = outcome.waitingFor {
                reasons[snapshot.key] = ITermFocus.humanizeReason(reason)
            }
            // The registry knows the session's current process; the snapshot
            // knows the one its last hook ran in. If they differ the session
            // moved (resumed elsewhere, its hook missed), and the recorded
            // pane is the old process's: clicking it would focus a stale tab
            // and acknowledge a session it never reached. Adopt the live pid
            // and drop the pane, so focus resolves through the live process.
            if let live = scopedLive[snapshot.sessionId], live.pid != snapshot.agentPid {
                outcome.snapshot.agentPid = live.pid
                outcome.snapshot.terminalSessionId = nil
            }
            return outcome.snapshot
        }

        // Live sessions the hooks never reported, each tagged with the
        // config directory its registry entry was read from. A snapshot
        // always wins — it carries the pane id and the hook-derived state —
        // so these are added only where no row exists for that session id.
        //
        // The directory tag matters downstream: a discovered row under a
        // second account must name that account's config directory in
        // live.json, or a consumer verifying the row against the registry
        // reads the default directory and cannot confirm — or close — the
        // session. The machine default itself stays nil: "absent means
        // default" is the contract live.json readers use. A session live in
        // two directories resolves to the cross-directory winner, the same
        // rule the merged views use.
        let known = Set(normalized.map(\.key))
        let defaultKey = ClaudeSessionRegistry.configDirectoryPath(forConfigDir: nil)
        var liveBySession: [String: (entry: ClaudeSessionRegistry.Entry, dirKey: String)] = [:]
        if perConfigDir {
            for (dirKey, live) in liveSessionsByConfigDir ?? [:] {
                for (_, entry) in live {
                    if let current = liveBySession[entry.sessionId],
                       !ClaudeSessionRegistry.winsAcrossDirs(
                           entry, over: current.entry, from: dirKey, than: current.dirKey) {
                        continue
                    }
                    liveBySession[entry.sessionId] = (entry, dirKey)
                }
            }
        } else {
            // the single-registry path has no directory information
            for (id, entry) in liveSessions {
                liveBySession[id] = (entry, "")
            }
        }
        let discovered: [SessionSnapshot] = liveBySession
            .filter { !known.contains("claude-\($0.key)") }
            .map { sessionId, match in
                let row = StateReconciler.discoveredSnapshot(
                    from: match.entry,
                    claudeConfigDir: match.dirKey.isEmpty || match.dirKey == defaultKey
                        ? nil : match.dirKey
                )
                if row.state == .waiting, let reason = match.entry.waitingFor {
                    reasons[row.key] = ITermFocus.humanizeReason(reason)
                }
                return row
            }

        // Dedupe before the counts, not after: alertCount/doneCount used to
        // be computed from a list that could still contain duplicates while
        // only `rows` was deduplicated, so a doubled session counted twice
        // in the badge.
        let all = RowOrdering.deduplicated(normalized + discovered)
        let sorted = Attention.sorted(all, acks: acks)
        var rows = sorted
        var order: [String]?
        if popoverVisible {
            let arranged = RowOrdering.arrange(sorted: sorted, frozenOrder: frozenOrder)
            rows = arranged.rows
            order = arranged.frozenOrder
        }
        return Output(
            rows: RowOrdering.deduplicated(rows),
            frozenOrder: order,
            alertCount: Attention.alertCount(all, acks: acks),
            doneCount: Attention.doneCount(all, acks: acks),
            mostUrgent: Attention.mostUrgent(all, acks: acks),
            waitingReasons: reasons
        )
    }
}
