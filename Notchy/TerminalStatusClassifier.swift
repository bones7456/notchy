import Foundation

/// Pure classification of terminal buffer text into a `TerminalStatus`.
///
/// Extracted from `ClickThroughTerminalView` so the detection logic can be
/// unit-tested without an NSView, a running shell, or the SwiftTerm buffer.
/// Every method is a pure function of its `String` input — no app state, no
/// side effects — which is exactly why it lives here on its own.
///
/// The classifier recognizes the on-screen "chrome" that Claude and Codex draw
/// while they work, wait, or finish. Because those TUIs can change their output
/// between releases, this is the most fragile logic in the app and the place a
/// regression is most likely to slip in silently — hence the dedicated tests in
/// `NotchyTests/TerminalStatusClassifierTests.swift`.
enum TerminalStatusClassifier {

    /// Top-level decision tree, mirroring `ClickThroughTerminalView.evaluateStatus`.
    ///
    /// - Parameters:
    ///   - visible: text above the prompt separator (`extractVisibleText`).
    ///   - full: full visible text including the prompt area (`extractFullVisibleText`).
    ///   - codexTimer: what Codex's status row looked like on earlier calls;
    ///     a row whose interrupt hint is hidden only counts while its elapsed
    ///     time keeps advancing.
    static func classify(
        visible: String,
        full: String,
        codexTimer: inout CodexStatusTimer,
        now: Date = Date()
    ) -> TerminalStatus {
        if let latestSignal = latestStatusSignal(in: full, codexTimer: &codexTimer, now: now) {
            return latestSignal
        }
        if hasTokenCounterLine(visible) {
            return .working
        }
        if visible.range(of: "interrupted", options: .caseInsensitive) != nil {
            // Claude shows "Interrupted"; Codex shows "Conversation interrupted - ..."
            return .interrupted
        }
        return .idle
    }

    /// One-shot classification with no history, so a Codex status row without
    /// its interrupt hint never counts as working.
    static func classify(visible: String, full: String) -> TerminalStatus {
        var codexTimer = CodexStatusTimer()
        return classify(visible: visible, full: full, codexTimer: &codexTimer)
    }

    /// Claude spinner glyphs shown while the token counter is animating.
    static let spinnerCharacters: Set<Character> = ["·", "✢", "✳", "✶", "✻", "✽"]

    static func hasTokenCounterLine(_ text: String) -> Bool {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.contains { line in
            isTokenCounterLine(String(line))
        }
    }

    /// Returns the newest visible status signal. This prevents stale prompts
    /// above newer Codex output from keeping the tab in "waiting" state after
    /// the user approves a command.
    ///
    /// Codex's composer (or the `/status` panel that replaces it) and
    /// everything below it are skipped: that is the user's draft and the
    /// footer, and a pasted draft can contain any of the lines matched here.
    static func latestStatusSignal(
        in text: String,
        codexTimer: inout CodexStatusTimer,
        now: Date = Date()
    ) -> TerminalStatus? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let bottomPane = codexBottomPaneStart(in: lines)
        let statusRow = bottomPane.flatMap { codexStatusRow(above: $0, in: lines) }
        let timerRunning = codexTimer.observe(elapsed: statusRow?.elapsed, at: now)
        for index in (0..<(bottomPane ?? lines.count)).reversed() {
            let line = lines[index]
            // Codex's approval line only marks everything above it as stale.
            // While the approved command runs, Codex's status line sits below
            // it and is reached first; once the turn ends the line stays in
            // scrollback, so reading it as working would keep the tab spinning
            // after Codex has stopped.
            if isIdleLine(line) || isCodexApprovalConfirmationLine(line) {
                return .idle
            }
            // Codex can hide, remap, or truncate the interrupt hint, leaving
            // only "• Working (12s)". A finished reply can end the same way,
            // so that shape counts only in the status row's slot and only
            // while its timer ticks.
            if isWorkingLine(line) || (index == statusRow?.index && timerRunning) {
                return .working
            }
            if isWaitingLine(line) {
                return .waitingForInput
            }
            if line.range(of: "interrupted", options: .caseInsensitive) != nil {
                return .interrupted
            }
        }
        return nil
    }

    static func isWorkingLine(_ line: String) -> Bool {
        isTokenCounterLine(line) || isInterruptHintLine(line) || isInterruptibleCodexStatusLine(line)
    }

    /// The interrupt hint is status chrome only in the shapes the TUIs draw it:
    /// closing a parenthesized status ("Running tests (esc to interrupt)",
    /// "(12s · esc to interrupt)") or as a footer segment ("… · esc to
    /// interrupt"). A reply that quotes it in prose must not keep the tab
    /// working, since Claude can hide the completion line (`showTurnDuration`)
    /// that would otherwise sit below the reply and outrank it.
    static func isInterruptHintLine(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces)
            .range(of: interruptHintPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let interruptHintPattern =
        #"(\(([^()]* )?esc to interrupt\)|(^|· )esc to interrupt)$"#

    /// Codex's live status row with its interrupt hint intact, which may be
    /// followed by an inline message: "• Working (12s • esc to interrupt) ·
    /// 1 background terminal running · /ps to view".
    static func isInterruptibleCodexStatusLine(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces)
            .range(of: interruptibleCodexStatusPattern, options: .regularExpression) != nil
    }

    private static let codexElapsedPattern = #"(\d+h \d{2}m \d{2}s|\d+m \d{2}s|\d+s)"#

    private static let interruptibleCodexStatusPattern =
        #"^(\S )?\S.*? \("# + codexElapsedPattern + #" • [^()]* to interrupt\)( · .*)?$"#

    /// Codex's live status row: optional activity glyph, header, then the
    /// elapsed time in parentheses — "• Working (12s)", "• Working (1m 05s •
    /// ctrl+c to interrupt) · …", or cut short with "…" on a narrow terminal.
    /// See `status_indicator_widget.rs` / `fmt_elapsed_compact` in codex-rs/tui.
    static func isCodexStatusLine(_ line: String) -> Bool {
        codexStatusElapsed(line) != nil
    }

    /// The elapsed seconds on a Codex status row, or nil if `line` isn't one.
    static func codexStatusElapsed(_ line: String) -> Int? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let match = codexStatusRegex.firstMatch(
            in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)
        ), let range = Range(match.range(at: 2), in: trimmed) else { return nil }
        var seconds = 0
        for part in trimmed[range].split(separator: " ") {
            guard let unit = part.last, let value = Int(part.dropLast()) else { return nil }
            seconds += value * (unit == "h" ? 3600 : unit == "m" ? 60 : 1)
        }
        return seconds
    }

    private static let codexStatusRegex = try! NSRegularExpression(
        pattern: #"^(\S )?\S.*? \("# + codexElapsedPattern + #"(\)( · .*)?| • .* to interrupt\)( · .*)?|( •.*)?…)$"#
    )

    /// Where Codex's bottom pane starts: the composer's first line, or the
    /// `/status` panel's title when that panel replaces the composer mid-turn.
    /// Nil when something else holds the bottom of the screen — an approval
    /// list, a waiting prompt, Claude's prompt box — since "›" lines above
    /// those are user messages in history, not the composer.
    static func codexBottomPaneStart(in lines: [String]) -> Int? {
        for index in lines.indices.reversed() {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isCodexSelectionRow(trimmed) || isWaitingLine(line) ||
                trimmed.hasPrefix("❯") || (!trimmed.isEmpty && trimmed.allSatisfy { $0 == "─" }) {
                return nil
            }
            if isCodexComposerLine(trimmed) || trimmed.hasPrefix(">_ Session status") {
                return index
            }
        }
        return nil
    }

    /// The status row's index and elapsed seconds when it sits right above
    /// the bottom pane, past blank lines and its "  └ " detail lines.
    private static func codexStatusRow(above bottomPane: Int, in lines: [String]) -> (index: Int, elapsed: Int)? {
        for index in (0..<bottomPane).reversed() {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("└ ") || line.hasPrefix("    ") {
                continue
            }
            return codexStatusElapsed(trimmed).map { (index, $0) }
        }
        return nil
    }

    /// Codex's composer prompt: "› Ask Codex to do anything", a draft, a bare
    /// "›" when the draft's first line is empty, or "!" in Bash mode.
    static func isCodexComposerLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed == "›" || trimmed == "!" || trimmed.hasPrefix("! ") {
            return true
        }
        return trimmed.hasPrefix("› ") && !isCodexSelectionRow(trimmed)
    }

    /// The highlighted row of a Codex list, such as an approval prompt's
    /// "› 1. Yes, proceed (y)".
    private static func isCodexSelectionRow(_ trimmed: String) -> Bool {
        trimmed.range(of: #"^› \d+\. "#, options: .regularExpression) != nil
    }

    static func isWaitingLine(_ line: String) -> Bool {
        // Claude shows "Esc to cancel"; Codex shows lowercase "esc to cancel"
        // on confirm-command prompts.
        line.range(of: "esc to cancel", options: .caseInsensitive) != nil ||
            isUserPromptLine(line)
    }

    static func isIdleLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed == "Ready" || trimmed == "Agent turn complete" {
            return true
        }
        // Claude idle footer — only shown when not working / not prompting.
        if trimmed == "? for shortcuts" {
            return true
        }
        // Claude post-task indicator: "* Brewed for 59s", "✻ Churned for 2m 50s · done 2:29 PM".
        // The verb varies per turn. Must be recognized: with auto mode on the
        // footer is not "? for shortcuts", so this is the only idle marker
        // below the reply, and the reply itself may quote working chrome.
        if trimmed.range(of: completedTurnPattern, options: .regularExpression) != nil {
            return true
        }
        // Codex's turn separator: "Worked for 1m 20s • 13:33".
        return trimmed.range(of: codexCompletedTurnPattern, options: .regularExpression) != nil
    }

    private static let codexCompletedTurnPattern =
        #"^(• )?Worked for (<1s|(\d+h )?(\d+m )?\d+s)( • .*)?$"#

    /// Spinner glyph (or "*"), one verb, "for" and an "XhYmZs" duration, then
    /// end of line or a " · " suffix. The working line ("✻ Churning… (12s · …)")
    /// has an ellipsis and no "for", so it never matches.
    private static let completedTurnPattern =
        #"^[*·✢✳✶✻✽] \p{L}+ for (\d+h )?(\d+m )?\d+s( · .*)?$"#

    /// "✓ You approved codex to run npm test this time". Anchored at the start
    /// so a draft in the composer ("› Have you approved codex to run …?")
    /// doesn't count.
    static func isCodexApprovalConfirmationLine(_ line: String) -> Bool {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("✓ ") {
            trimmed.removeFirst(2)
        }
        return trimmed.lowercased().hasPrefix("you approved codex to run ")
    }

    static func isUserPromptLine(_ line: String) -> Bool {
        let trimmed = line.drop(while: { $0 == " " })
        return trimmed.hasPrefix("❯") &&
            trimmed.dropFirst().first == " " &&
            trimmed.dropFirst(2).first?.isNumber == true
    }

    static func isTokenCounterLine(_ line: String) -> Bool {
        guard let first = line.first, spinnerCharacters.contains(first) else { return false }
        guard line.dropFirst().first == " " else { return false }
        return line.contains("…")
    }
}

/// Remembers the elapsed time on Codex's status row between evaluations. A
/// row whose interrupt hint is hidden reads exactly like a reply ending in
/// "(12s)"; only the running one keeps counting up.
struct CodexStatusTimer {
    /// How long one tick vouches for the row. Codex redraws the elapsed time
    /// every second, so a live row ticks well inside this.
    static let freshness: TimeInterval = 2.5

    private var lastElapsed: Int?
    private var lastTick: Date?

    /// Records this evaluation's row and returns whether it is ticking.
    mutating func observe(elapsed: Int?, at now: Date) -> Bool {
        defer { lastElapsed = elapsed }
        guard let elapsed else {
            lastTick = nil
            return false
        }
        // A step forward of a few seconds is the timer; anything else is a
        // different line taking the slot, or a new turn starting over.
        if let lastElapsed, elapsed > lastElapsed, elapsed - lastElapsed <= 10 {
            lastTick = now
        } else if let lastElapsed, elapsed != lastElapsed {
            lastTick = nil
        }
        guard let lastTick, now.timeIntervalSince(lastTick) < Self.freshness else {
            self.lastTick = nil
            return false
        }
        return true
    }

    /// When the current tick stops vouching for the row. Past this, the
    /// status needs re-evaluating even without new output: a frozen screen
    /// sends nothing, and would otherwise stay working.
    var expiresAt: Date? {
        lastTick.map { $0.addingTimeInterval(Self.freshness) }
    }
}
