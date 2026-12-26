import Testing
import Foundation
import AppKit
import SwiftTerm
@testable import Notchy

/// Contract tests for the places Notchy leans on SwiftTerm. Each test states a
/// behavior Notchy depends on, not how SwiftTerm happens to provide it, so a
/// SwiftTerm upgrade should pass them unchanged; only the harness below
/// (`RecordingTerminalView`, `feed`) may need adapting.
///
/// Four groups:
/// - Buffer reads: text fed straight into the emulator, read back the way the
///   status classifier and the click-to-open helpers read it.
/// - Mouse: selections and Cmd+clicked links.
/// - Process output: a real `/bin/sh` child. These guard the handler that tells
///   Notchy output arrived — a direct `feed` would not notice it missing.
/// - Keyboard input: the bytes a key press sends to the process.
/// Polls `condition` while the main run loop delivers process output.
@MainActor
private func waitUntil(_ what: String, timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline {
            Issue.record("Timed out waiting for \(what)")
            return
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}

@MainActor
@Suite("SwiftTerm seam")
struct SwiftTermSeamTests {

    /// Sends its input to a child that records it. SwiftTerm hands input to the
    /// process without going through anything a subclass can override, so the
    /// bytes have to be read back at the receiving end.
    final class RecordingTerminalView: ClickThroughTerminalView {
        var clipboardTypes: [NSPasteboard.PasteboardType] = []
        var clipboardFiles: [String] = []
        var jobNames: [String] = []
        override var pasteboardTypes: [NSPasteboard.PasteboardType] { clipboardTypes }
        override var pasteboardFileURLs: [URL] { clipboardFiles.map { URL(fileURLWithPath: $0) } }
        override var foregroundProcessNames: [String] { jobNames }

        private let log = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchy-input-\(UUID().uuidString)").path
        private var taken = 0

        func startRecording() async throws {
            startProcess(
                executable: "/bin/sh",
                args: ["-c", "stty raw -echo; exec cat -u > '\(log)'"],
                environment: ["TERM=xterm-256color", "PATH=/usr/bin:/bin"]
            )
            try await waitUntil("recording child") { FileManager.default.fileExists(atPath: self.log) }
        }

        func stopRecording() {
            terminate()
            try? FileManager.default.removeItem(atPath: log)
        }

        /// Everything sent since the last call. A marker sent behind it tells
        /// when it has all arrived, so "nothing was sent" doesn't rest on a
        /// timeout. Mouse reports reach the process through the main queue;
        /// the sleep lets the ones already queued go first.
        func takeSent() async throws -> String {
            try await Task.sleep(for: .milliseconds(50))
            let marker = "<\(UUID().uuidString)>"
            send(txt: marker)
            var sent = ""
            try await waitUntil("sent bytes") {
                let bytes = FileManager.default.contents(atPath: self.log) ?? Data()
                let text = String(decoding: bytes.dropFirst(self.taken), as: UTF8.self)
                guard let end = text.range(of: marker) else { return false }
                sent = String(text[..<end.lowerBound])
                self.taken = bytes.count
                return true
            }
            return sent
        }
    }

    private func recording(_ body: (RecordingTerminalView) async throws -> Void) async throws {
        let view = RecordingTerminalView(frame: Self.frame)
        try await view.startRecording()
        defer { view.stopRecording() }
        try await body(view)
    }

    /// Large enough for the classifier's 20-row minimum at the default font.
    private static let frame = NSRect(x: 0, y: 0, width: 800, height: 600)

    private func makeView() -> ClickThroughTerminalView {
        ClickThroughTerminalView(frame: Self.frame)
    }

    private func feed(_ view: TerminalView, _ text: String) {
        view.feed(text: text)
    }

    private func expectSent(
        _ expected: String, by view: RecordingTerminalView, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let sent = try await view.takeSent()
        #expect(sent == expected, sourceLocation: sourceLocation)
    }

    /// Lines as the classifier sees them: newline-joined, trailing blanks dropped.
    private func lines(_ text: String?) -> [String] {
        (text ?? "").components(separatedBy: "\n").map { $0.replacingOccurrences(of: " +$", with: "", options: .regularExpression) }
    }

    // MARK: - Process harness

    /// Runs `script` under `/bin/sh` in `view`. The environment is pinned so the
    /// result doesn't depend on the developer's shell setup.
    private func run(_ script: String, in view: ClickThroughTerminalView, environment: [String]? = nil) {
        view.startProcess(
            executable: "/bin/sh",
            args: ["-c", script],
            environment: environment ?? ["TERM=xterm-256color", "LANG=en_US.UTF-8", "PATH=/usr/bin:/bin"]
        )
    }

    /// Lets a script pause until the test says go, without typing into the
    /// terminal — sending input scrolls the viewport to the bottom, which would
    /// spoil the scrollback test. `wait` is shell code that blocks until `open`.
    private struct Gate {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchy-gate-\(UUID().uuidString)").path

        var wait: String { "while [ ! -e '\(path)' ]; do sleep 0.02; done; rm -f '\(path)'" }

        func open() {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
    }

    private func screenContains(_ view: ClickThroughTerminalView, _ needle: String) -> Bool {
        view.extractFullVisibleText()?.contains(needle) ?? false
    }

    // MARK: - Buffer reads

    @Test("Visible text is the last 20 non-blank lines")
    func visibleTextKeepsLastTwentyLines() {
        let view = makeView()
        #expect(view.terminalSize.rows >= 20)
        feed(view, (1...30).map { "line\($0)" }.joined(separator: "\r\n") + "\r\n\r\n")
        #expect(lines(view.extractFullVisibleText()) == (11...30).map { "line\($0)" })
    }

    @Test("Visible text stops above the last prompt separator")
    func visibleTextStopsAtSeparator() {
        let view = makeView()
        feed(view, "output one\r\n────────────\r\nold prompt\r\nmore output\r\n────────────\r\n> typing\r\n")
        #expect(lines(view.extractVisibleText()) == ["output one", "────────────", "old prompt", "more output"])
        #expect(lines(view.extractFullVisibleText()).last == "> typing")
    }

    @Test("Too few rows to classify yields nil")
    func shortTerminalYieldsNil() {
        let view = ClickThroughTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 120))
        #expect(view.terminalSize.rows < 20)
        feed(view, "hello\r\n")
        #expect(view.extractFullVisibleText() == nil)
    }

    @Test("Spinner glyphs and token counters survive the round trip")
    func classifierInputSurvives() {
        let view = makeView()
        feed(view, "✻ Thinking… (12s · ↑ 1.2k tokens · esc to interrupt)\r\n")
        #expect(lines(view.extractFullVisibleText()) == ["✻ Thinking… (12s · ↑ 1.2k tokens · esc to interrupt)"])
    }

    @Test("Mode flags follow the escape sequences that set them")
    func modeFlagsTrackEscapes() {
        let view = makeView()
        #expect(!view.usesApplicationCursor)
        #expect(!view.isAlternateScreen)
        #expect(!view.appRequestsMouseEvents)

        feed(view, "\u{1b}[?1h")
        #expect(view.usesApplicationCursor)
        feed(view, "\u{1b}[?1l")
        #expect(!view.usesApplicationCursor)

        feed(view, "\u{1b}[?1049h")
        #expect(view.isAlternateScreen)
        feed(view, "\u{1b}[?1049l")
        #expect(!view.isAlternateScreen)

        for mode in [1000, 1002, 1003] {
            feed(view, "\u{1b}[?\(mode)h")
            #expect(view.appRequestsMouseEvents, "mode \(mode)")
            feed(view, "\u{1b}[?\(mode)l")
            #expect(!view.appRequestsMouseEvents, "mode \(mode)")
        }
    }

    @Test("Size reports the grid the frame fits")
    func sizeMatchesFrame() {
        let view = makeView()
        let size = view.terminalSize
        #expect(size.cols > 40)
        #expect(size.rows >= 20)
        feed(view, String(repeating: "x", count: size.cols) + "y")
        // The overflow wrapped onto the next row, so cols is the real width.
        #expect(lines(view.extractFullVisibleText()) == [String(repeating: "x", count: size.cols), "y"])
    }

    // MARK: - Token expansion (Cmd-click URLs, force-click lookup)

    @Test("A URL expands to its full run of URL characters")
    func expandsURLToken() throws {
        let view = makeView()
        feed(view, "see https://example.com/a?b=1&c=%20 now")
        let token = try #require(view.expandToken(row: 0, col: 12, allowed: ClickThroughTerminalView.urlCharacters))
        #expect(token.text == "https://example.com/a?b=1&c=%20")
        #expect(token.startCol == 4)
        #expect(ClickThroughTerminalView.parseURL(token.text)?.host == "example.com")
    }

    @Test("A word expands within its row and not past punctuation")
    func expandsWordToken() throws {
        let view = makeView()
        feed(view, "first line\r\n(hello-world) tail")
        let token = try #require(view.expandToken(row: 1, col: 3, allowed: ClickThroughTerminalView.wordCharacters))
        #expect(token.text == "hello-world")
        #expect(token.startCol == 1)
    }

    @Test("A blank cell expands to nothing")
    func blankCellHasNoToken() {
        let view = makeView()
        feed(view, "a   b")
        #expect(view.expandToken(row: 0, col: 2, allowed: ClickThroughTerminalView.wordCharacters) == nil)
    }

    private final class ScaledWindow: NSWindow {
        var scale: CGFloat = 2
        override var backingScaleFactor: CGFloat { scale }
    }

    /// Half a point per column adds up to several columns at the right edge.
    /// The window supplies the pixel density cells are rounded to; without one,
    /// SwiftTerm uses the main screen's, which differs between machines.
    @Test("Cell size matches SwiftTerm's grid", arguments: 10...18, [1, 2] as [CGFloat])
    func cellSizeMatchesGrid(fontSize: Int, scale: CGFloat) {
        let view = makeView()
        let window = ScaledWindow(contentRect: Self.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.scale = scale
        window.contentView = view
        view.scrollerStyle = .overlay // a legacy scroller adds to the grid's width
        view.font = .monospacedSystemFont(ofSize: CGFloat(fontSize), weight: .regular)
        let grid = view.getOptimalFrameSize(), cell = view.cellDimensions()
        #expect(cell.width * CGFloat(view.terminalSize.cols) == grid.width)
        #expect(cell.height * CGFloat(view.terminalSize.rows) == grid.height)
    }

    // MARK: - Mouse

    @Test("A selection starting on a wide character's right half copies that character",
          arguments: [(5, 12), (12, 5)])
    func selectionKeepsWideCharUnderLeadingEdge(anchor: Int, drag: Int) throws {
        let view = makeView()
        // Two columns per character: 怎 occupies cols 4–5, 的 starts at 12.
        feed(view, "二、怎么导入的")
        view.setSelectionRange(start: Position(col: anchor, row: 0), end: Position(col: drag, row: 0))
        #expect(view.getSelection() == "怎么导入")
    }

    /// Agents stream output for minutes; a selection made meanwhile must stay
    /// until its own text changes.
    @Test("A selection survives output that doesn't touch it")
    func selectionSurvivesOutput() {
        let view = makeView()
        feed(view, "keep me\r\n")
        view.setSelectionRange(start: Position(col: 0, row: 0), end: Position(col: 7, row: 0))
        feed(view, (1...100).map { "line\($0)\r\n" }.joined())
        #expect(view.getSelection() == "keep me")
    }

    /// Drives real clicks through SwiftTerm and records what Notchy would do.
    final class ClickableTerminalView: ClickThroughTerminalView {
        var directory: String?
        var opened: [LinkTarget] = []
        var copied: [String?] = []
        override var shellDirectory: String? { directory }
        override func open(_ target: LinkTarget) { opened.append(target) }
        override func copy(_ sender: Any) { copied.append(getSelection()) }

        /// Clicks the middle of a cell. SwiftTerm needs a window to map events.
        func click(col: Int, row: Int, _ modifiers: NSEvent.ModifierFlags = [], count: Int = 1) throws {
            let grid = getOptimalFrameSize()
            let height = grid.height / CGFloat(terminalSize.rows)
            let point = CGPoint(x: (CGFloat(col) + 0.5) * caretFrame.width,
                                y: frame.height - (CGFloat(row) + 0.5) * height)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: convert(point, to: nil), modifierFlags: modifiers, timestamp: 0,
                    windowNumber: window?.windowNumber ?? 0, context: nil, eventNumber: 0,
                    clickCount: count, pressure: 1))
                type == .leftMouseDown ? mouseDown(with: event) : mouseUp(with: event)
            }
        }
    }

    private func clickable() -> (ClickableTerminalView, NSWindow) {
        let view = ClickableTerminalView(frame: Self.frame)
        let window = NSWindow(contentRect: Self.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return (view, window)
    }

    /// Agents print paths relative to the shell's directory, with a line
    /// number. SwiftTerm's own link policy knows neither, so the raw text has
    /// to reach Notchy.
    @Test("Cmd+click opens paths relative to the shell, at their line")
    func commandClickOpensRelativePath() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("notchy-links-\(UUID().uuidString)")
        let file = directory.appendingPathComponent("src/Main.swift")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: directory) }

        let (view, window) = clickable()
        defer { window.close() }
        view.directory = directory.path
        feed(view, "see src/Main.swift:12 ok\r\nsee https://example.com/a ok\r\nsee src/Gone.swift:3 ok")

        let path = NSString(string: file.path).standardizingPath
        try view.click(col: 8, row: 0)
        #expect(view.opened.isEmpty, "a plain click opens nothing")
        try view.click(col: 8, row: 0, .command)
        #expect(view.opened == [.file(path: path, line: 12)])
        try view.click(col: 8, row: 1, .command)
        let url = try #require(URL(string: "https://example.com/a"))
        #expect(view.opened.last == .url(url))
        view.opened = []
        try view.click(col: 8, row: 2, .command)
        #expect(view.opened.isEmpty, "a path that doesn't exist opens nothing")

        // The pointer agrees with the click.
        #expect(view.pointerShowsHand(overLink: "src/Main.swift:12", isExplicit: false))
        #expect(!view.pointerShowsHand(overLink: "src/Gone.swift:3", isExplicit: false))
        // Not the URL scheme "main.swift" it also parses as.
        view.directory = file.deletingLastPathComponent().path
        #expect(view.linkTarget(for: "Main.swift:12") == .file(path: path, line: 12))
    }

    @Test("Copy on selection runs once a selection gesture ends")
    func copyOnSelection() throws {
        let enabled = SettingsManager.shared.selectionCopyEnabled
        defer { SettingsManager.shared.selectionCopyEnabled = enabled }
        SettingsManager.shared.selectionCopyEnabled = true
        let (view, window) = clickable()
        defer { window.close() }
        feed(view, "hello world")

        try view.click(col: 7, row: 0)
        #expect(view.copied.isEmpty, "a plain click selects nothing")
        try view.click(col: 7, row: 0, count: 2)
        #expect(view.copied == ["world"])

        SettingsManager.shared.selectionCopyEnabled = false
        try view.click(col: 2, row: 0, count: 2)
        #expect(view.copied == ["world"])
    }

    // MARK: - Process output

    @Test("Process output reaches Notchy's output hook")
    func processOutputFlagsNewData() async throws {
        let view = makeView()
        defer { view.terminate() }
        #expect(!view.hasNewData)
        run("echo READY; sleep 30", in: view)
        try await waitUntil("READY on screen") { screenContains(view, "READY") }
        // Without a sessionId the status timer leaves the flag alone, so this
        // only reads true if the handler ran for the batch.
        try await waitUntil("new-data flag") { view.hasNewData }
    }

    /// A new tab types its `cd … && claude` without waiting for the shell.
    @Test("Input sent right after launch reaches the shell")
    func inputRightAfterLaunch() async throws {
        let view = makeView()
        run("read line; echo GOT:$line; sleep 5", in: view)
        view.send(txt: "hello\r")
        defer { view.terminate() }
        try await waitUntil("echoed line") { screenContains(view, "GOT:hello") }
    }

    @Test("Releasing the view ends its shell")
    func releasingViewEndsShell() async throws {
        var view: ClickThroughTerminalView? = makeView()
        run("echo READY; sleep 30", in: view!)
        try await waitUntil("READY") { screenContains(view!, "READY") }
        let pid = view!.process.shellPid
        #expect(pid > 0 && kill(pid, 0) == 0)
        view = nil
        try await waitUntil("shell exit") { kill(pid, 0) != 0 }
    }

    /// Closing a tab hangs up and drops the view (`TerminalManager.destroyTerminal`).
    @Test("Hanging up ends a shell that exits slowly, and its background jobs")
    func hangUpEndsJobs() async throws {
        let jobFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchy-job-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: jobFile) }
        var view: ClickThroughTerminalView? = makeView()
        view!.sessionId = UUID()
        // Only an interactive shell has jobs to pass a hangup on to. This one
        // still writes, after a delay, more than a terminal holds unread.
        view!.startProcess(
            executable: "/bin/zsh", args: ["-f", "-i"],
            environment: ["TERM=xterm-256color", "PATH=/usr/bin:/bin"])
        view!.send(txt: "zshexit() { sleep 0.3; yes | head -c 100000 }; sleep 60 & echo $! > '\(jobFile)'\r")
        var job: pid_t = 0
        try await waitUntil("background job") {
            job = (try? String(contentsOfFile: jobFile, encoding: .utf8))
                .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
            return job > 0
        }
        try #require(job > 0)
        defer { kill(job, SIGKILL) }
        let shell = view!.process.shellPid

        // Without the pool, a leftover reference can keep the view reading
        // longer than closing a tab does.
        autoreleasepool {
            view!.hangUp()
            #expect(view!.sessionId == nil)
            view = nil
        }
        try await waitUntil("job exit") { !processExists(job) }
        try await waitUntil("shell exit") { !processExists(shell) }
    }

    /// Unlike `kill(pid, 0)`, also true for a process stuck while exiting.
    private func processExists(_ pid: pid_t) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        return sysctl(&name, 4, &info, &size, nil, 0) == 0 && size > 0
    }

    @Test("Status reads the live bottom while the user browses scrollback")
    func readsLiveBottomWhileScrolledBack() async throws {
        let view = makeView()
        defer { view.terminate() }
        let gate = Gate()
        run("i=1; while [ $i -le 200 ]; do echo line$i; i=$((i+1)); done; \(gate.wait); echo AFTER; sleep 30", in: view)
        try await waitUntil("line200") { screenContains(view, "line200") }

        view.scrollUp(lines: 100)
        try #require(view.scrollPosition < 1, "viewport didn't move into scrollback")

        gate.open()
        try await waitUntil("AFTER while scrolled back") { screenContains(view, "AFTER") }
        // Precondition for the test to mean anything: output didn't simply
        // snap the viewport back to the bottom.
        #expect(view.scrollPosition < 1)
        #expect(lines(view.extractFullVisibleText()).suffix(2) == ["line200", "AFTER"])
    }

    @Test("Leaving the alternate screen restores the normal screen's live bottom")
    func alternateScreenRoundTrip() async throws {
        let view = makeView()
        defer { view.terminate() }
        let gate = Gate()
        let script = """
            i=1; while [ $i -le 60 ]; do echo line$i; i=$((i+1)); done
            printf '\\033[?1049h\\033[HALT-SCREEN\\n'; \(gate.wait)
            printf '\\033[?1049l'; echo BACK; sleep 30
            """
        run(script, in: view)

        try await waitUntil("alternate screen") { screenContains(view, "ALT-SCREEN") }
        #expect(view.isAlternateScreen)
        #expect(!screenContains(view, "line60"))

        gate.open()
        try await waitUntil("BACK") { screenContains(view, "BACK") }
        #expect(!view.isAlternateScreen)
        #expect(!screenContains(view, "ALT-SCREEN"))
        #expect(lines(view.extractFullVisibleText()).suffix(2) == ["line60", "BACK"])
    }

    /// Quitting vim/less usually arrives in the same chunk as the shell prompt,
    /// and a burst of output can arrive together with the switch into a TUI.
    @Test("Alternate screen switches mid-chunk still track the live bottom")
    func alternateScreenSwitchesMidChunk() {
        let view = makeView()
        feed(view, (1...60).map { "line\($0)\r\n" }.joined() + "\u{1b}[?1049h\u{1b}[HALT\r\n")
        #expect(lines(view.extractFullVisibleText()) == ["ALT"])
        feed(view, "\u{1b}[?1049lBACK\r\n")
        #expect(lines(view.extractFullVisibleText()).suffix(2) == ["line60", "BACK"])
    }

    private func cells(_ view: TerminalView, row: Int) -> [TerminalCellSnapshot] {
        view.terminalContentSnapshot(region: .viewport)?.rows[row].cells ?? []
    }

    /// Cell widths of the first `count` columns of a visible row.
    private func widths(_ view: TerminalView, row: Int, count: Int = 14) -> [Int] {
        cells(view, row: row).prefix(count).map(\.width)
    }

    /// Codex (ratatui) repaints only changed cells, so a shorter label written
    /// over a longer one lands a space on half of a wide character. xterm and
    /// iTerm2 blank the whole character; a half left behind draws as a solid block.
    @Test("Overwriting half of a wide character blanks the other half",
          arguments: [
              "\u{1b}[1;9H ",      // left half: 符's continuation at col 9 is orphaned
              "\u{1b}[1;10H ",     // right half: 符 at col 8 loses its continuation
              "\u{1b}[1;10H\u{1b}[1@", // insert: shifts the continuation away
              "\u{1b}[1;9H\u{1b}[1P",  // delete: pulls the continuation onto col 8
          ])
    func splitWideCharacter(edit: String) {
        let view = makeView()
        feed(view, "\u{1b}[H肤色修饰符  👍")
        feed(view, edit)
        let row = widths(view, row: 0, count: 20)
        for x in row.indices where row[x] == 0 {
            #expect(x > 0 && row[x - 1] == 2, "orphaned continuation at col \(x): \(row)")
        }
        for x in row.indices.dropLast() where row[x] == 2 {
            #expect(row[x + 1] == 0, "wide character without continuation at col \(x): \(row)")
        }
        // The untouched wide characters survive.
        #expect(Array(row.prefix(8)) == [2, 0, 2, 0, 2, 0, 2, 0])
        // An inverted background on a blank is the solid block.
        let line = cells(view, row: 0)
        for x in row.indices where row[x] != 0 {
            #expect(line[x].attribute.bg != .defaultInvertedColor, "inverted background at col \(x)")
        }
    }

    @Test("NOTCHY_SESSION_ID reaches the spawned process")
    func sessionIdReachesChild() async throws {
        let view = makeView()
        defer { view.terminate() }
        let id = UUID()
        // The test host's environment carries XCTest's DYLD injection. SIP
        // strips it from /bin/sh locally, but CI runners have SIP off, so the
        // shell would load the test bundle injector too. The app never has it.
        let env = TerminalManager.shared.buildEnvironment(sessionId: id)
            .filter { !$0.hasPrefix("DYLD_") && !$0.hasPrefix("__XPC_DYLD_") }
        run("echo \"id=$NOTCHY_SESSION_ID term=$TERM\"; sleep 30", in: view, environment: env)
        try await waitUntil("session id echoed") { screenContains(view, "id=") }
        #expect(screenContains(view, "id=\(id.uuidString) term=xterm-256color"))
    }

    @Test("Foreground lookup finds a launcher's child and forgets it after exit")
    func foregroundProcessGroup() async throws {
        let view = makeView()
        defer { view.terminate() }
        #expect(view.foregroundProcessNames.isEmpty)
        // Job control gives the launcher its own foreground group. The child
        // reading input is in that same group, as with an npm launch.
        run("set -m; /bin/sh -c 'cat; echo EXITED'; sleep 30", in: view)
        try await waitUntil("cat in foreground") { view.foregroundProcessNames.contains("cat") }
        #expect(view.foregroundProcessNames.count >= 2)
        view.process.send(data: [0x04]) // EOF
        try await waitUntil("cat exit") { screenContains(view, "EXITED") }
        #expect(!view.foregroundProcessNames.contains("cat"))
    }

    /// A shell ends with its tab, or with Notchy, only because the kernel hangs
    /// up when the last copy of the terminal's master side closes. Any process
    /// started later that inherited a copy keeps the shell, and the agent in
    /// it, running unseen.
    @Test("A tab's processes don't hold an earlier tab's terminal open")
    func laterTabsDontInheritTerminals() async throws {
        let first = makeView()
        let second = makeView()
        defer {
            first.terminate()
            second.terminate()
        }
        run("sleep 30", in: first)
        var master = stat()
        try #require(fstat(first.process.childfd, &master) == 0)
        // Until its output shows, the child may not have exec'ed yet and still
        // has everything the test host has open.
        run("echo READY; sleep 30", in: second)
        try await waitUntil("second child") { screenContains(second, "READY") }

        let devices = openDevices(of: second.process.shellPid)
        #expect(!devices.isEmpty) // its own terminal, so the lookup works
        #expect(!devices.contains(master.st_rdev))
    }

    /// Device numbers of the files a process has open.
    private func openDevices(of pid: pid_t) -> [dev_t] {
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: 1024)
        let bytes = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        return descriptors.prefix(max(0, Int(bytes)) / MemoryLayout<proc_fdinfo>.stride).compactMap {
            var info = vnode_fdinfo()
            let size = Int32(MemoryLayout<vnode_fdinfo>.size)
            guard $0.proc_fdtype == PROX_FDTYPE_VNODE,
                  proc_pidfdinfo(pid, $0.proc_fd, PROC_PIDFDVNODEINFO, &info, size) == size
            else { return nil }
            return dev_t(bitPattern: info.pvi.vi_stat.vst_rdev)
        }
    }

    // MARK: - Keyboard input

    @Test("Paste sends Ctrl+V for images only while Codex is in the foreground")
    func codexImagePaste() async throws {
        try await recording { view in
            view.jobNames = ["codex"]
            view.clipboardTypes = [.png]
            feed(view, "\u{1b}[?2004h") // bracketed paste must not wrap Ctrl+V
            view.paste(view)
            try await expectSent("\u{16}", by: view)

            view.jobNames = ["node", "codex"]
            view.clipboardTypes = [.tiff]
            feed(view, "\u{1b}[>1u")
            view.paste(view)
            try await expectSent("\u{1b}[118;5u", by: view)

            // WeChat image copy: a temporary file plus the bitmap, no text.
            view.clipboardTypes = [.fileURL, .tiff]
            view.clipboardFiles = ["/tmp/copied.jpg"]
            view.paste(view)
            try await expectSent("\u{1b}[118;5u", by: view)
        }
    }

    /// The preedit an IME leaves behind when the pinyin is typed and deleted.
    private func emptyPreedit(in view: TerminalView) {
        let nowhere = NSRange(location: NSNotFound, length: 0)
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: nowhere)
        view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: nowhere)
    }

    @Test("Image paste still gets through after the IME clears its preedit")
    func codexImagePasteAfterEmptiedPreedit() async throws {
        try await recording { view in
            view.jobNames = ["codex"]
            view.clipboardTypes = [.png]
            feed(view, "\u{1b}[>1u")
            emptyPreedit(in: view)
            view.paste(view)
            try await expectSent("\u{1b}[118;5u", by: view)
        }
    }

    @Test("Text, other files, and other foreground jobs keep SwiftTerm paste")
    func defaultPaste() {
        let view = RecordingTerminalView(frame: Self.frame)
        view.jobNames = ["codex"]
        view.clipboardTypes = [.string]
        #expect(!view.canPasteCodexImage)
        // A file that isn't an image; the TIFF is its icon.
        view.clipboardTypes = [.fileURL, .tiff]
        view.clipboardFiles = ["/tmp/report.pdf"]
        #expect(!view.canPasteCodexImage)
        // Finder file copy: URL, name, and the file's icon.
        view.clipboardTypes = [.fileURL, .string, .tiff]
        view.clipboardFiles = ["/tmp/photo.png"]
        #expect(!view.canPasteCodexImage)
        // Office/iWork copy: the text plus a rendering of it.
        view.clipboardTypes = [.rtf, .string, .png]
        #expect(!view.canPasteCodexImage)

        view.clipboardTypes = [.png]
        view.jobNames = ["claude"]
        #expect(!view.canPasteCodexImage)
        view.jobNames = ["zsh"]
        #expect(!view.canPasteCodexImage)
    }

    // MARK: - Scroll wheel

    /// A trackpad (precise, pixel-unit) scroll event at `point` in view coordinates.
    private func trackpadScroll(_ pixels: Int32, at point: CGPoint = CGPoint(x: 100, y: 300)) throws -> NSEvent {
        let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                      wheelCount: 1, wheel1: pixels, wheel2: 0, wheel3: 0))
        cg.location = point
        let event = try #require(NSEvent(cgEvent: cg))
        #expect(event.hasPreciseScrollingDeltas)
        return event
    }

    /// SGR wheel reports (`ESC [ < 64/65 ; col ; row M`) in what the view sent.
    private func wheelReports(_ view: RecordingTerminalView) async throws -> [String] {
        try await view.takeSent().matches(of: /\x1b\[<6[45];\d+;\d+M/).map { String($0.output) }
    }

    /// Codex enables the alternate screen and SGR mouse reporting. Each
    /// trackpad event carries a few pixels; SwiftTerm banks them and reports a
    /// wheel step per row's worth, at the pointer. Notchy used to intercept
    /// these and report each event as at least one step at column 1, row 1 —
    /// over Codex's pinned prompt header — so the transcript barely moved.
    @Test("Trackpad scrolling in a mouse-reporting TUI reports wheel steps at the pointer")
    func trackpadScrollReportsWheel() async throws {
        try await recording { view in
            feed(view, "\u{1b}[?1049h\u{1b}[?1000h\u{1b}[?1002h\u{1b}[?1003h\u{1b}[?1006h\u{1b}[?1007l")
            feed(view, "transcript")

            view.scrollWheel(with: try trackpadScroll(1))
            let nothing = try await wheelReports(view)
            #expect(nothing.isEmpty, "a 1px nudge is less than a row")

            for _ in 0..<199 { view.scrollWheel(with: try trackpadScroll(1)) }
            let steps = try await wheelReports(view)
            #expect(steps.count > 1 && steps.count < 50, "200px should be a handful of rows, not one per event: \(steps.count)")
            #expect(steps.allSatisfy { $0.hasPrefix("\u{1b}[<64;") })

            // The report follows the pointer rather than a fixed cell.
            view.scrollWheel(with: try trackpadScroll(200, at: CGPoint(x: 100, y: 300)))
            let here = try #require(await wheelReports(view).first)
            view.scrollWheel(with: try trackpadScroll(200, at: CGPoint(x: 400, y: 100)))
            let there = try #require(await wheelReports(view).first)
            #expect(here != there)
            #expect(!here.hasPrefix("\u{1b}[<64;1;1M"))
        }
    }

    /// less, man and vim without `mouse=a` use the alternate screen without
    /// mouse reporting; SwiftTerm's alternate scroll mode (DECSET 1007, on by
    /// default) turns the wheel into arrows that honor DECCKM.
    @Test("Trackpad scrolling in a pager sends arrow keys that follow DECCKM")
    func trackpadScrollSendsArrows() async throws {
        try await recording { view in
            feed(view, "\u{1b}[?1049h\u{1b}[?1h")
            view.scrollWheel(with: try trackpadScroll(200))
            let sent = try await view.takeSent()
            #expect(!sent.isEmpty)
            #expect(sent.replacingOccurrences(of: "\u{1b}OA", with: "").isEmpty, "\(sent.debugDescription)")
        }
    }

    @Test("Trackpad scrolling on the normal screen moves scrollback and sends nothing")
    func trackpadScrollMovesScrollback() async throws {
        try await recording { view in
            feed(view, (1...100).map { "line\($0)\r\n" }.joined())
            let bottom = view.scrollPosition
            view.scrollWheel(with: try trackpadScroll(200))
            #expect(view.scrollPosition < bottom)
            let nothing = try await view.takeSent()
            #expect(nothing.isEmpty)
        }
    }

    /// SwiftTerm draws the scroll knob in `labelColor`: black on our black
    /// background if the view took its appearance from a light-mode window.
    @Test("The terminal stays dark in a light-mode window")
    func staysDarkInLightMode() {
        let view = makeView()
        let window = NSWindow(contentRect: Self.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        #expect(view.effectiveAppearance.name == .aqua)
        view.useDarkColors()
        #expect(view.effectiveAppearance.name == .darkAqua)
    }

    @Test("Arrow sequences follow DECCKM; modified arrows always use CSI")
    func arrowSequences() {
        let seq = ClickThroughTerminalView.arrowKeySequence
        #expect(seq("A", [], false) == "\u{1b}[A")
        #expect(seq("A", [], true) == "\u{1b}OA")
        #expect(seq("D", .shift, true) == "\u{1b}[1;2D")
        #expect(seq("C", .option, false) == "\u{1b}[1;3C")
        #expect(seq("B", .control, false) == "\u{1b}[1;5B")
        #expect(seq("A", [.shift, .option, .control], false) == "\u{1b}[1;8A")
        // ⌘ and caps lock don't count as arrow modifiers.
        #expect(seq("A", [.command, .capsLock], true) == "\u{1b}OA")
    }

    private func controlC() throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{3}", charactersIgnoringModifiers: "c",
            isARepeat: false, keyCode: 8))
    }

    @Test("Ctrl+C sends ETX in legacy keyboard mode")
    func controlCLegacy() async throws {
        try await recording { view in
            view.keyDown(with: try controlC())
            try await expectSent("\u{3}", by: view)
        }
    }

    @Test("Ctrl+C sends its kitty encoding once the app enables the protocol")
    func controlCKitty() async throws {
        try await recording { view in
            feed(view, "\u{1b}[>1u") // what Claude Code sends: disambiguate escape codes
            view.keyDown(with: try controlC())
            try await expectSent("\u{1b}[99;5u", by: view)
        }
    }

    @Test("Ctrl+C still gets through after the IME clears its preedit")
    func controlCAfterEmptiedPreedit() async throws {
        try await recording { view in
            feed(view, "\u{1b}[>1u")
            emptyPreedit(in: view)
            #expect(!view.hasMarkedText())
            view.keyDown(with: try controlC())
            try await expectSent("\u{1b}[99;5u", by: view)
        }
    }

    @Test("Switching tabs mid-composition drops the preedit")
    func detachingDropsPreedit() async throws {
        try await recording { view in
            let window = NSWindow(contentRect: Self.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let container = NSView(frame: Self.frame)
            window.contentView = container
            container.addSubview(view)
            feed(view, "\u{1b}[>1u")
            view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(view.hasMarkedText())

            view.removeFromSuperview()
            container.addSubview(view)
            #expect(!view.hasMarkedText())
            view.keyDown(with: try controlC())
            try await expectSent("\u{1b}[99;5u", by: view)
        }
    }
}
