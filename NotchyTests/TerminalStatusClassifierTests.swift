import Foundation
import Testing
@testable import Notchy

/// Tests for `TerminalStatusClassifier` — the pure text-parsing heart of the
/// notch status indicator. Samples mirror the real chrome Claude and Codex draw
/// while working, waiting, finishing, and being interrupted. When either TUI
/// changes its output and a status stops being detected, a case here should be
/// the first thing to fail.
@MainActor
@Suite("TerminalStatusClassifier")
struct TerminalStatusClassifierTests {

    // MARK: - Top-level classify()

    @Test("Claude token-counter line reads as working")
    func claudeTokenCounterIsWorking() {
        let text = "✳ Cogitating… (12s · ↑ 1.2k tokens · esc to interrupt)"
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .working)
    }

    @Test("A bare \"esc to interrupt\" footer reads as working")
    func escToInterruptIsWorking() {
        let text = "Running tests (esc to interrupt)"
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .working)
    }

    @Test("Codex \"esc to cancel\" confirm prompt reads as waiting")
    func escToCancelIsWaiting() {
        let text = "Allow command? (esc to cancel)"
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .waitingForInput)
    }

    @Test("Claude numbered choice prompt reads as waiting")
    func choicePromptIsWaiting() {
        let text = """
        Do you want to proceed?
        ❯ 1. Yes
          2. No
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .waitingForInput)
    }

    @Test("Codex approval confirmation hides a stale prompt above it")
    func codexApprovalHidesStalePrompt() {
        let text = """
        Allow command? (esc to cancel)
        You approved codex to run npm test this session
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .idle)
    }

    @Test("Codex still reads as working while an approved command runs")
    func codexApprovedCommandRunningIsWorking() {
        let text = """
        You approved codex to run npm test this time
        • Working (12s • esc to interrupt)
        › Ask Codex to do anything
        ← for agents · ? for shortcuts
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .working)
    }

    /// A Codex screen: the status row above the composer, a footer below.
    private func codexScreen(status: String, composer: String = "› Ask Codex to do anything") -> String {
        """
        ✓ You approved codex to run npm test this time
        \(status)
        \(composer)
        ← for agents · ? for shortcuts
        """
    }

    /// Classifies `frames` in order, one second apart, sharing one timer.
    private func classifyFrames(_ frames: [String]) -> TerminalStatus {
        var timer = CodexStatusTimer()
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var status = TerminalStatus.idle
        for (offset, frame) in frames.enumerated() {
            status = TerminalStatusClassifier.classify(
                visible: frame, full: frame, codexTimer: &timer,
                now: start.addingTimeInterval(TimeInterval(offset))
            )
        }
        return status
    }

    @Test("Codex status line with its interrupt hint reads as working at once", arguments: [
        "• Working (12s • esc to interrupt)",
        "• Working (1m 05s • ctrl+c to interrupt)",  // hint remapped
        "• Working (12s • esc to interrupt) · 1 background terminal running · /ps to view · /stop to close",
    ])
    func codexInterruptibleStatusIsWorking(_ status: String) {
        let text = codexScreen(status: status)
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .working)
    }

    @Test("Codex status line without its interrupt hint reads as working once it ticks", arguments: [
        ("• Working (12s)", "• Working (13s)"),                              // hint hidden
        ("• Working (12s • esc to inter…", "• Working (13s • esc to inter…"), // truncated on a narrow terminal
        ("Working (59s)", "Working (1m 00s)"),                               // reduced motion hides the glyph
    ])
    func codexTickingStatusIsWorking(_ first: String, _ second: String) {
        #expect(classifyFrames([codexScreen(status: first), codexScreen(status: second)]) == .working)
        // A single frame can't tell the row from a reply ending in "(12s)".
        let text = codexScreen(status: first)
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .idle)
    }

    @Test("Codex status line is found above every composer shape", arguments: [
        "› Ask Codex to do anything",
        "! ls",                     // Bash mode
        "!",
        "›\n  second line of a draft whose first line is empty",
    ])
    func codexStatusAboveComposerShapes(_ composer: String) {
        let frames = ["• Working (12s)", "• Working (13s)"].map { codexScreen(status: $0, composer: composer) }
        #expect(classifyFrames(frames) == .working)
    }

    @Test("Codex status line above the /status panel reads as working once it ticks")
    func codexStatusAboveStatusPanelIsWorking() {
        // The panel replaces the composer and hides the interrupt hint.
        let frames = ["• Working (12s)", "• Working (13s)"].map { status in
            """
            • Ran npm test
            \(status)

            >_ Session status                                   v0.179.0
             Overview   Usage   Limits
             Model: gpt-6.3-astra
            ←/→ tabs · esc close
            """
        }
        #expect(classifyFrames(frames) == .working)
    }

    @Test("A Codex status row that stops ticking stops reading as working")
    func codexFrozenStatusGoesStale() throws {
        var timer = CodexStatusTimer()
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let first = codexScreen(status: "• Working (12s)")
        let second = codexScreen(status: "• Working (13s)")
        _ = TerminalStatusClassifier.classify(visible: first, full: first, codexTimer: &timer, now: start)
        #expect(TerminalStatusClassifier.classify(
            visible: second, full: second, codexTimer: &timer, now: start.addingTimeInterval(1)
        ) == .working)
        // Redrawn by the shimmer with the same elapsed time: still fresh.
        #expect(TerminalStatusClassifier.classify(
            visible: second, full: second, codexTimer: &timer, now: start.addingTimeInterval(2)
        ) == .working)
        let expiry = try #require(timer.expiresAt)
        #expect(TerminalStatusClassifier.classify(
            visible: second, full: second, codexTimer: &timer, now: expiry
        ) == .idle)
        #expect(timer.expiresAt == nil)
    }

    @Test("A reply ending in a duration replacing the status row doesn't tick")
    func codexReplyReplacingStatusRowIsIdle() {
        let frames = [
            codexScreen(status: "• Working (40s)"),
            codexScreen(status: "• Working (41s)"),
            codexScreen(status: "• All tests passed (12s)"),
        ]
        #expect(classifyFrames(frames) == .idle)
    }

    @Test("Finished Codex output shaped like a status row reads as idle", arguments: [
        """
        • Ran make
          └ Done (3s)
        • Worked for 1m 20s • 13:33
        • Tests passed.
        › Ask Codex to do anything
        ← for agents · ? for shortcuts
        """,
        """
        • Ran npm test
          └ 58 passed
        • All tests passed (12s)

        › Ask Codex to do anything
        ← for agents · ? for shortcuts
        """,
    ])
    func codexFinishedOutputShapedLikeStatusIsIdle(_ text: String) {
        // Repeated frames of a still screen never tick.
        #expect(classifyFrames([text, text, text]) == .idle)
    }

    @Test("A timer-shaped line outside Codex does not read as working")
    func timerShapedShellOutputIsIdle() {
        let text = """
        $ make
        Done (3s)
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .idle)
    }

    @Test("An approval line pasted into a multi-line draft doesn't hide the working line")
    func codexDraftContinuationWithApprovalStaysWorking() {
        let text = """
        • Working (12s • esc to interrupt)
        › 解释这行
          ✓ You approved codex to run npm test this time
        ← for agents · ? for shortcuts
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .working)
    }

    @Test("An approval line in history still hides a stale prompt above the composer")
    func codexApprovalInHistoryHidesStalePrompt() {
        let text = """
        Allow command? (esc to cancel)
        ✓ You approved codex to run npm test this time
        › Ask Codex to do anything
        ← for agents · ? for shortcuts
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .idle)
    }

    @Test("A Codex approval list still reads as waiting with a user message above it")
    func codexApprovalListIsWaiting() {
        // History's "› run the tests" must not be taken for the composer.
        let text = """
        › run the tests
        • Running npm test
        Would you like to run the following command?
        › 1. Yes, proceed (y)
          2. No, and tell Codex what to do differently (esc)
        Press enter to confirm or esc to cancel
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .waitingForInput)
    }

    @Test("A composer draft mentioning an approval doesn't hide the working line")
    func codexDraftMentioningApprovalStaysWorking() {
        let text = """
        • Working (12s • esc to interrupt)
        › Have you approved Codex to run npm test?
        ← for agents · ? for shortcuts
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .working)
    }

    @Test("A finished Codex turn with an approval in scrollback reads as idle")
    func codexFinishedTurnAfterApprovalIsIdle() {
        // Codex stopped long ago; the approval line from mid-turn is still on screen.
        let text = """
        • Worked for 5m 31s • 13:33
        ✓ You approved codex to run printf '%s' 'review notes' ... this time
        • 第二轮只读 Review 完成，完整建议已复制到剪贴板。
        › Ask Codex to do anything
        GPT-6.3-Astra xhigh · ~/dev/iOS/NightSnore
        ← for agents · ? for shortcuts        ⚠ 2 warnings · f2 to view
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .idle)
    }

    @Test("Interrupted output reads as interrupted", arguments: [
        "Interrupted",
        "Interrupted by user",
        "Conversation interrupted - tell the model what to do differently",
    ])
    func interruptedIsInterrupted(_ line: String) {
        #expect(TerminalStatusClassifier.classify(visible: line, full: line) == .interrupted)
    }

    @Test("Idle footers read as idle", arguments: [
        "? for shortcuts",
        "* Brewed for 59s",
        "Ready",
        "Agent turn complete",
    ])
    func idleFootersAreIdle(_ line: String) {
        #expect(TerminalStatusClassifier.classify(visible: line, full: line) == .idle)
    }

    @Test("Claude's completion line outranks working chrome above it", arguments: [
        ("✻ Churned for 2m 50s · done 2:29 PM\n", TerminalStatus.idle),
        ("", TerminalStatus.working),
    ])
    func claudeCompletionLineOutranksWorkingChrome(_ completion: String, _ expected: TerminalStatus) {
        // Auto mode replaces the "? for shortcuts" footer, so the completion
        // line is the only thing that outranks a working line above it.
        let text = """
        ✻ Churning… (12s · esc to interrupt)
        正在用的 Notchy 是旧版。
        \(completion)────────────────
        ❯ 提交吧
        ────────────────
          ⏵⏵ auto mode on (shift+tab to cycle)
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == expected)
    }

    @Test("A reply ending in a quoted interrupt hint reads as idle")
    func replyEndingInQuotedHintIsIdle() {
        let text = """
        说明文档写的是 esc to interrupt
        ────────────────
        ❯ 
        ────────────────
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .idle)
    }

    @Test("A reply quoting working chrome reads as idle without a completion line")
    func replyQuotingWorkingChromeWithoutDurationIsIdle() {
        // showTurnDuration=false hides "✻ Churned for …", so nothing outranks the quote.
        let text = """
        修复：Codex 的 • Working (… esc to interrupt) 状态行在批准行下面。
        正在用的 Notchy 是旧版。
        ────────────────
        ❯ 提交吧
        ────────────────
          ⏵⏵ auto mode on (shift+tab to cycle)
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .idle)
    }

    @Test("A Codex reply quoting working chrome below an approval reads as idle")
    func codexReplyQuotingWorkingChromeIsIdle() {
        let text = """
        ✓ You approved codex to run npm test this time
        • 状态行是 • Working (12s • esc to interrupt) 这种格式，已经处理。
        › Ask Codex to do anything
        ← for agents · ? for shortcuts
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .idle)
    }

    @Test("A finished Codex review that quotes working chrome reads as idle")
    func codexReviewQuotingWorkingChromeIsIdle() {
        // Real screen: the reply discusses the classifier, quoting both the
        // Codex status line and "esc to interrupt" mid-sentence.
        let text = """
        • Worked for 3m 8s • 15:56
        ✓ You approved codex to run printf '%s' 'Notchy 状态识别 review ... this time
        • Review 完成，建议已复制到剪贴板并校验成功，没有修改任何项目文件。
          发现两处回归和一个已有缺口。
          1. [P2] Codex 运行中被误判为空闲
             批准命令后，如果状态栏显示 • Working (12s)，缺少完整的 esc to interrupt，新版会判为 .idle，可能提前触发完成提醒并解除防休眠。建议补充运行状态的识别规则。Codex 状态栏源码
             (https://raw.githubusercontent.com/openai/codex/rust-v0.179.0/codex-rs/tui/src/status_indicator_widget.rs)
          2. [P2] 批准提示的匹配范围过宽
             用户在输入框中输入 Have you approved Codex to run npm test?，就可能让正在工作的 Agent 被判为空闲。建议限定批准行的开头格式，并排除用户输入区域。
          3. [P3] 回复正文仍可能触发工作状态
             Claude 关闭耗时显示后，回复中引用 esc to interrupt 仍会导致持续转圈。Codex 也存在类似问题。建议增加状态行格式或位置约束。Claude 耗时显示设置
             (https://code.claude.com/docs/en/settings-reference#showturnduration)
          我用 Swift 对比了修改前后的分类结果，以上情况均已复现。新增的 4 个整屏测试样例也都通过了，未运行完整 Xcode 测试套件。
          剪贴板里是包含代码行号、复现条件和测试建议的详细版本，可以直接粘贴给 Claude。
        › Ask Codex to do anything
          GPT-6.3-Astra xhigh · ~/dev/notchy · 审查 agent 状态识别逻辑
          ← for agents · ? for shortcuts                                    ⚠ 3 warnings · f2 to view
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .idle)
    }

    @Test("Plain output with no signal falls back to idle")
    func plainOutputIsIdle() {
        let text = """
        $ ls
        README.md  Package.swift  Sources
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .idle)
    }

    @Test("Empty text is idle")
    func emptyIsIdle() {
        #expect(TerminalStatusClassifier.classify(visible: "", full: "") == .idle)
    }

    // MARK: - "Newest signal wins" — the regression this extraction most protects

    @Test("A newer working line below a stale prompt wins")
    func newerWorkingBeatsStalePrompt() {
        // Codex left an old approval prompt on screen, then started working.
        let text = """
        ❯ 1. Yes, run it
          2. No
        Running the command… (esc to interrupt)
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .working)
    }

    @Test("A newer idle line below a working line wins")
    func newerIdleBeatsWorking() {
        let text = """
        Thinking… (esc to interrupt)
        Agent turn complete
        """
        #expect(TerminalStatusClassifier.classify(visible: text, full: text) == .idle)
    }

    @Test("Token counter only in `visible` still reports working via fallback")
    func tokenCounterFallbackBranch() {
        // `full` carries no recognizable signal, but `visible` has a spinner line.
        let full = "some scrollback with no signal"
        let visible = "✻ Distilling… (3s · esc to interrupt)"
        #expect(TerminalStatusClassifier.classify(visible: visible, full: full) == .working)
    }

    // MARK: - Codex line precision

    @Test("Approval line must start the line", arguments: [
        ("✓ You approved codex to run npm test this time", true),
        ("  You approved codex to run npm test for this session", true),
        ("› Have you approved Codex to run npm test?", false),
        ("Did you approved it to run twice?", false),
    ])
    func approvalLinePrecision(_ line: String, _ expected: Bool) {
        #expect(TerminalStatusClassifier.isCodexApprovalConfirmationLine(line) == expected)
    }

    @Test("Interrupt hint counts only in status shapes", arguments: [
        ("Running tests (esc to interrupt)", true),
        ("✻ Churning… (12s · esc to interrupt)", true),
        ("Thinking · esc to interrupt", true),
        ("esc to interrupt", true),
        ("说明文档写的是 esc to interrupt", false),
        ("press esc to interrupt it (default)", false),
    ])
    func interruptHintPrecision(_ line: String, _ expected: Bool) {
        #expect(TerminalStatusClassifier.isInterruptHintLine(line) == expected)
    }

    @Test("Composer line shapes", arguments: [
        ("› Ask Codex to do anything", true),
        ("›", true),
        ("! ls", true),
        ("!", true),
        ("› 1. Yes, proceed (y)", false),
        ("!important", false),
    ])
    func composerLinePrecision(_ line: String, _ expected: Bool) {
        #expect(TerminalStatusClassifier.isCodexComposerLine(line) == expected)
    }

    @Test("Codex status line needs a header and a compact elapsed time", arguments: [
        ("• Working (12s)", true),
        ("• Running npm test (1h 02m 03s • esc to interrupt) · 2 queued", true),
        ("• Worked for 5m 31s • 13:33", false),     // finished-turn line
        ("• Ran npm test", false),                  // history cell
        ("⎿ Done (3 tool uses · 12.3k tokens · 45s)", false),
        ("Done (1m 5s)", false),                    // minutes always carry two-digit seconds
    ])
    func codexStatusPrecision(_ line: String, _ expected: Bool) {
        #expect(TerminalStatusClassifier.isCodexStatusLine(line) == expected)
    }

    // MARK: - isUserPromptLine precision

    @Test("User-prompt line matches only ❯ + space + digit", arguments: [
        ("❯ 1. Yes", true),
        ("  ❯ 2. No", true),      // leading spaces are tolerated
        ("❯ foo", false),         // not a digit
        ("❯1. Yes", false),       // no space after ❯
        ("❯", false),             // nothing after
        ("> 1. Yes", false),      // ASCII '>' is not ❯
    ])
    func userPromptPrecision(_ line: String, _ expected: Bool) {
        #expect(TerminalStatusClassifier.isUserPromptLine(line) == expected)
    }

    // MARK: - isTokenCounterLine precision

    @Test("Token-counter line needs spinner + space + ellipsis", arguments: [
        ("✳ Cogitating… more", true),
        ("· Thinking…", true),
        ("x Working…", false),     // first char is not a spinner glyph
        ("✳Working…", false),      // no space after spinner
        ("✳ Working", false),      // no ellipsis
    ])
    func tokenCounterPrecision(_ line: String, _ expected: Bool) {
        #expect(TerminalStatusClassifier.isTokenCounterLine(line) == expected)
    }

    // MARK: - isIdleLine precision

    @Test("Idle-line matches known footers only", arguments: [
        ("Ready", true),
        ("  Agent turn complete  ", true),
        ("? for shortcuts", true),
        ("* Brewed for 59s", true),
        ("✻ Churned for 2m 50s · done 2:29 PM", true),
        ("✻ Sautéed for 1h 2m 3s", true),
        ("* Brewed for a while", false),  // no duration
        ("✻ Churning… (12s · esc to interrupt)", false),
        ("  Worked for 1m 20s • 13:33", true),     // Codex turn separator
        ("• Worked for <1s", true),
        ("Worked for hours on this", false),
        ("Not ready", false),
    ])
    func idleLinePrecision(_ line: String, _ expected: Bool) {
        #expect(TerminalStatusClassifier.isIdleLine(line) == expected)
    }
}
