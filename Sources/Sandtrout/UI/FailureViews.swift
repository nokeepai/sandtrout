import AppKit
import SwiftUI

/// A failure shown where it happened: what went wrong, in the failure color, with Retry when
/// trying again can help. One row for every inline error, so they all read alike.
struct InlineErrorRow: View {
    let message: String
    var retry: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(Typeface.caption)
                .foregroundStyle(Palette.failed)
                .accessibilityHidden(true)
            Text(message)
                .font(Typeface.caption)
                .foregroundStyle(Tone.text)
                .textSelection(.enabled)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Space.xs)
            if let retry {
                Button("Retry", action: retry).buttonStyle(.secondaryAction)
            }
        }
        .padding(.horizontal, Space.m).padding(.vertical, Space.s)
        .background(Palette.failed.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Error: \(message)")
    }
}

/// A request Sandtrout held until it ran out of time. The agent's own prompt still waits in its
/// terminal, so that is where it can be answered.
struct ExpiredRequestNote: View {
    let expired: ExpiredRequest
    /// The sidebar's card has Allow and Deny right under it; the inspector spells it out.
    var compact = false
    let showTerminal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.xs) {
                Tag(text: expired.tag, tint: Palette.attention)
                Text(compact ? "Answer below or in its terminal." : expired.summary)
                    .font(compact ? Typeface.caption : Typeface.codeSmall)
                    .foregroundStyle(Tone.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if !compact {
                Text(expired.explanation)
                    .font(Typeface.caption)
                    .foregroundStyle(Tone.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Answer in terminal", action: showTerminal)
                    .buttonStyle(.secondaryAction)
                    .padding(.top, Space.xxs)
            }
        }
        .help("Expired \(expired.at.formatted(date: .omitted, time: .shortened)): \(expired.summary)")
    }
}

/// Why the chosen agent can't start, with the fix beside it.
struct LaunchBlockRow: View {
    let block: LaunchBlock
    let fix: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(Typeface.caption)
                .foregroundStyle(Palette.attention)
                .accessibilityHidden(true)
            Text(block.reason)
                .font(Typeface.callout)
                .foregroundStyle(Tone.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Space.xs)
            Button(block.actionTitle, action: fix).buttonStyle(.secondaryAction)
        }
        .padding(.horizontal, Space.m).padding(.vertical, Space.s)
        .needsYou(true)
    }
}

extension LaunchBlock {
    /// Runs the fix: the install page in the browser, the account's sign-in in a terminal, or
    /// the New Terminal sheet.
    @MainActor func perform(signIn: (AgentAccount) -> Void = { _ in }, account: AgentAccount? = nil, newAgent: () -> Void = {}) {
        switch self {
        case .noFolderYet:
            newAgent()
        case .notInstalled(let kind):
            if let page = kind.installPage { NSWorkspace.shared.open(page) }
        case .signedOut:
            if let account { signIn(account) }
        }
    }
}

/// What to do about a scheduled task that went wrong or seems stuck, from what its scheduler says.
enum ScheduleAdvice {
    /// The scheduler looks every few seconds and ends a run at its limit, so later than this is odd.
    private static let patience: TimeInterval = 120

    /// `result` is the name of the button that shows what the run said.
    static func text(for task: ScheduledTask, now: Date, result: String) -> String? {
        if let run = task.lastRun, run.state == .running {
            let over = now.timeIntervalSince(run.startedAt) - TimeInterval(task.timeoutSeconds)
            return over > patience ? "It runs longer than its limit allows, so it may be stuck. Refresh, and check that the scheduler is running." : nil
        }
        if task.isBusy { return nil }
        if task.pausedByFailures == true { return "\(result) says what went wrong. Then switch it on again." }
        if task.enabled, let next = task.nextAt, now.timeIntervalSince(next) > patience {
            return "It should have started \(elapsed(since: next, now: now)) ago. It may be waiting for another task to finish."
        }
        switch task.lastRun?.state {
        case .failed: return "\(result) says why it failed. Then run it again."
        case .timedOut: return "It ran out of time. Give it a longer limit, or less to do."
        case .interrupted: return "It was cut off before the end. Run it again."
        case .succeeded, .running, nil: return nil
        }
    }
}

/// The line of advice under a task's row.
struct ScheduleAdviceLine: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Image(systemName: "arrow.turn.down.right").font(Typeface.caption).foregroundStyle(Palette.attention).accessibilityHidden(true)
            Text(text).font(Typeface.callout).foregroundStyle(Tone.text).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
