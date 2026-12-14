import Foundation

public enum HookAction: Equatable, Sendable {
    case set(SessionState)
    /// Refresh the row's metadata but keep its state (ready when there is no row yet).
    case keep
    /// Return an existing waiting row to working.
    case resumeIfWaiting
    case remove
    case ignore
}

/// Maps provider lifecycle hook events to session-state actions.
///
/// Claude events verified against code.claude.com/docs/en/hooks (2026-07).
/// Codex uses PermissionRequest and PostToolUse for approval waits. It has
/// no StopFailure, so its sessions never reach .error and the PID sweep
/// backstops removal.
public enum EventMapping {
    /// Notification types that mean "this session is BLOCKED on a human".
    /// agent_needs_input = a background/subagent task blocked on the user.
    ///
    /// Deliberately NOT here:
    /// - `idle_prompt`: the agent is merely sitting at the prompt with
    ///   nothing to do. That's the ball being in your court, not a block —
    ///   and counting it made five idle sessions read as "5 need you".
    ///   Claude's own registry calls these `idle`, not `waiting`.
    /// - `agent_completed`: a background task finishing must not flip the
    ///   main session's state — Stop owns "done".
    /// - `elicitation_complete`/`_response`: those mean the wait resolved.
    static let waitingNotificationPrefixes = [
        "permission", "elicitation_dialog", "agent_needs",
    ]

    /// SessionEnd reasons where the process keeps running, so the row must
    /// survive: /clear starts a fresh conversation in the same process, and
    /// resume hands the session to another client.
    static let survivingEndReasons: Set<String> = ["clear", "resume"]

    /// SessionStart sources that continue the same conversation: compaction
    /// fires mid-turn when automatic, or at the prompt after /compact, and
    /// no hook follows until the turn's Stop.
    static let continuingStartSources: Set<String> = ["compact"]

    /// Whether a notification type means the session is blocked on a human.
    /// Also used to re-judge snapshots written by older builds, which
    /// recorded idle nudges as blocking waits.
    public static func isBlockingNotification(_ type: String) -> Bool {
        let lowered = type.lowercased()
        return waitingNotificationPrefixes.contains { lowered.hasPrefix($0) }
    }

    public static func action(
        provider: Provider,
        event: String,
        notificationType: String? = nil,
        endReason: String? = nil,
        startSource: String? = nil
    ) -> HookAction {
        switch event {
        case "SessionStart":
            if let startSource, continuingStartSources.contains(startSource.lowercased()) {
                return .keep
            }
            return .set(.ready)
        case "UserPromptSubmit":
            return .set(.working)
        case "PermissionRequest":
            return .set(.waiting)
        case "PostToolUse":
            return provider == .codex ? .resumeIfWaiting : .ignore
        case "Notification":
            guard let type = notificationType?.lowercased() else { return .ignore }
            let waiting = waitingNotificationPrefixes.contains { type.hasPrefix($0) }
            return waiting ? .set(.waiting) : .ignore
        case "Stop":
            return .set(.done)
        case "StopFailure":
            return .set(.error)
        case "SessionEnd":
            if let endReason, survivingEndReasons.contains(endReason.lowercased()) {
                return .set(.ready)
            }
            return .remove
        default:
            return .ignore
        }
    }
}
