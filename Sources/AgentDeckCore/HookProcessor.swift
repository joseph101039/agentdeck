import Foundation

/// The helper's hook-mode brain, extracted from the executable so the
/// payload-parsing path — the one component that must never fail loudly in
/// production — is unit-testable with recorded fixtures.
public enum HookProcessor {
    /// Selects session metadata from the decoded hook payload.
    /// Fields such as `prompt`, `tool_input` and `tool_response` are discarded.
    static func metadata(from payload: [String: Any]) -> (
        notificationType: String?, permissionMode: String?,
        model: String?, effort: String?, errorKind: String?
    ) {
        let effort: String?
        if let dict = payload["effort"] as? [String: Any] {
            effort = dict["level"] as? String
        } else {
            effort = payload["effort"] as? String
        }
        return (
            notificationType: payload["notification_type"] as? String
                ?? payload["type"] as? String,
            permissionMode: payload["permission_mode"] as? String,
            model: payload["model"] as? String,
            effort: effort,
            errorKind: payload["error"] as? String
        )
    }

    @discardableResult
    public static func process(
        provider: Provider,
        payloadData: Data,
        environment: [String: String],
        parentPid: pid_t?,
        store: SnapshotStore,
        now: Date = Date()
    ) -> HookAction {
        guard let payload = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any],
              let event = payload["hook_event_name"] as? String,
              let rawId = payload["session_id"] as? String,
              !rawId.isEmpty
        else { return .ignore }

        // session_id becomes a filename: sanitize or a crafted id could
        // write/delete JSON outside the sessions directory
        let sessionId = SnapshotStore.sanitizeKeyComponent(rawId)
        guard !sessionId.isEmpty else { return .ignore }

        let meta = metadata(from: payload)
        let action = EventMapping.action(
            provider: provider,
            event: event,
            notificationType: meta.notificationType,
            endReason: payload["reason"] as? String,
            startSource: payload["source"] as? String
        )
        let key = "\(provider.rawValue)-\(sessionId)"

        // Serialize the whole load-merge-write/remove for this key so a `Stop`
        // and a racing `SessionEnd` for the same session can't resurrect a
        // just-removed snapshot (load and delete were previously unordered).
        // no lock, no write: dropping one event beats racing another
        // writer for this session (see withKeyLock)
        return (try? store.withKeyLock(key) {
            switch action {
            case .ignore:
                break
            case .remove:
                store.remove(key: key)
            case .set, .keep, .resumeIfWaiting:
                let existing = store.load(key: key)
                let state: SessionState
                if action == .resumeIfWaiting {
                    // PermissionRequest lacks tool_use_id, so a parallel sibling
                    // tool can clear the wait while a real prompt is still open.
                    guard existing?.state == .waiting else { return .ignore }
                    state = .working
                } else if case .set(let newState) = action {
                    state = newState
                } else {
                    state = existing?.state ?? .ready
                }
                // .keep refreshes metadata only: the state, its event and its
                // time stay, so an acknowledged done/wait doesn't re-alert
                let kept = action == .keep ? existing : nil
                // Stop only ever updates: creating on Stop would resurrect a
                // session that a concurrent SessionEnd hook just removed
                if event == "Stop" && existing == nil { return .ignore }
                let terminal = environment["ITERM_SESSION_ID"] ?? existing?.terminalSessionId
                // A second Claude account runs its hooks with
                // CLAUDE_CONFIG_DIR pointed at its own config directory,
                // whose session registry AgentDeck would otherwise never
                // read. Only the claude provider has a registry, so only
                // it ever records one.
                let configDir: String?
                if provider == .claude,
                   let dir = environment["CLAUDE_CONFIG_DIR"]?
                       .trimmingCharacters(in: .whitespaces),
                   !dir.isEmpty {
                    configDir = dir
                } else if event == "SessionStart" {
                    // SessionStart is a process boundary: the same
                    // conversation can come back under the OTHER account
                    // (both accounts' projects directories are the same
                    // through symlinks, and the session id survives a
                    // resume), so carrying the old value forward would
                    // send the registry lookup to the account that no
                    // longer runs it. The new process's environment is
                    // the only authority; no variable means default.
                    //
                    // EXCEPT compact: it fires in the SAME process
                    // continuing the same conversation, so the process
                    // environment still stands and the recorded directory
                    // carries forward. (/clear starts a NEW session id in
                    // the same process: there is no earlier snapshot to
                    // carry from, and its hooks report the process
                    // environment like any start.) Any other or absent
                    // source is a new process — clear.
                    let source = (payload["source"] as? String)?.lowercased()
                    if source == "compact" {
                        configDir = existing?.claudeConfigDir
                    } else {
                        configDir = nil
                    }
                } else {
                    // later events of the same process carry it forward,
                    // like the terminal id above
                    configDir = existing?.claudeConfigDir
                }
                // cwd fallback chain ends at the short session id so a
                // Notification-before-SessionStart can't render a blank row
                let cwd = (payload["cwd"] as? String) ?? existing?.projectPath ?? ""
                let pid = parentPid.flatMap {
                    ProcessTree.findAgentAncestor(provider: provider, startingAt: $0)
                } ?? existing?.agentPid
                let snapshot = SessionSnapshot(
                    provider: provider,
                    sessionId: sessionId,
                    projectPath: cwd,
                    state: state,
                    event: kept?.event ?? event,
                    updatedAt: kept?.updatedAt ?? now,
                    terminalSessionId: terminal,
                    agentPid: pid,
                    // only meaningful while waiting; stale reasons would mislead
                    notificationType: state == .waiting
                        ? (kept != nil ? kept?.notificationType : meta.notificationType ?? existing?.notificationType) : nil,
                    permissionMode: meta.permissionMode ?? existing?.permissionMode,
                    model: meta.model ?? existing?.model,
                    // only a payload that actually carried a model refreshes
                    // this; carrying the old value forward must not make it
                    // look newly observed
                    modelObservedAt: meta.model != nil ? now : existing?.modelObservedAt,
                    effort: meta.effort ?? existing?.effort,
                    errorKind: state == .error ? (kept != nil ? kept?.errorKind : meta.errorKind) : nil,
                    claudeConfigDir: configDir
                )
                try? store.write(snapshot)
            }
            return action
        }) ?? .ignore
    }
}
