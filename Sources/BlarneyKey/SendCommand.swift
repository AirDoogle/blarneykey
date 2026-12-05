import AppKit
import SwiftUI

/// Hold Option with your Blarney key and what you say goes to a command of your own
/// instead of the cursor: the transcript on its standard input, nothing pasted.
///
/// The command is yours, so what it does with the words is up to it: a home assistant, a
/// notes file, a to-do list. Each line it prints is shown on a small pill, and it is
/// stopped when the next one starts or you press the pill's stop button. Nothing here
/// runs until you hold Option, so ordinary dictation is exactly as fast as before.
final class SendRunner: ObservableObject {
    static let shared = SendRunner()

    struct Status: Equatable {
        var text: String
        var running: Bool
        var failed = false
    }

    @Published private(set) var status: Status?

    private var process: Process?
    /// Identifies the running command, so one that was replaced cannot touch the pill.
    private var runID = 0
    private let queue = DispatchQueue(label: "blarneykey.send")

    /// The longest a line may be on the pill; the rest is cut with an ellipsis.
    static let maxLine = 220

    /// Runs `command` in a shell with `text` on its standard input. `finished` gets the
    /// exit status and the last line it printed on each stream, on the main thread.
    func run(_ command: String, text: String,
             finished: ((_ status: Int32, _ lastOut: String?, _ lastErr: String?) -> Void)? = nil) {
        cancel()
        runID += 1
        let run = runID

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        // Launched from the menu bar there is no shell profile, so Homebrew is not on the
        // path unless it is put there.
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (environment["PATH"] ?? "/usr/bin:/bin")
        process.environment = environment
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        var lastOut: String?
        var lastErr: String?
        let group = DispatchGroup()
        group.enter()
        Self.lines(of: output, on: queue, each: { [weak self] line in
            lastOut = line
            DispatchQueue.main.async {
                guard let self, run == self.runID else { return }
                self.status = Status(text: Self.trimmed(line), running: true)
            }
        }, done: { group.leave() })
        group.enter()
        Self.lines(of: errors, on: queue, each: { lastErr = $0 }, done: { group.leave() })

        process.terminationHandler = { [weak self] finishedProcess in
            // Both pipes are read to their ends first, so the last line is not lost.
            group.notify(queue: .main) {
                guard let self, run == self.runID else { return }
                self.process = nil
                let code = finishedProcess.terminationStatus
                finished?(code, lastOut, lastErr)
                if code == 0 {
                    // A command that printed nothing leaves nothing to read.
                    self.status = lastOut.map { Status(text: Self.trimmed($0), running: false) }
                    self.clear(after: 4, run: run)
                } else {
                    let reason = lastErr ?? lastOut ?? "The command stopped with status \(code)."
                    self.status = Status(text: Self.trimmed(reason), running: false, failed: true)
                    self.clear(after: 6, run: run)
                }
            }
        }

        do {
            try process.run()
        } catch {
            status = Status(text: "Could not start the command.", running: false, failed: true)
            clear(after: 6, run: run)
            return
        }
        self.process = process
        status = Status(text: "Sending\u{2026}", running: true)

        // Written off the main thread: a command that never reads its input must not hang
        // the app.
        let handle = input.fileHandleForWriting
        queue.async {
            try? handle.write(contentsOf: Data((text + "\n").utf8))
            try? handle.close()
        }
    }

    /// Stops the running command and whatever it started, and clears the pill.
    func cancel() {
        runID += 1
        status = nil
        guard let process, process.isRunning else { self.process = nil; return }
        let pid = process.processIdentifier
        // The shell's children first: a command given as a pipeline is not the shell itself.
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-TERM", "-P", String(pid)]
        try? pkill.run()
        process.terminate()
        self.process = nil
    }

    var isRunning: Bool { process?.isRunning ?? false }

    private func clear(after seconds: TimeInterval, run: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, run == self.runID else { return }
            self.status = nil
        }
    }

    static func trimmed(_ line: String) -> String {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > maxLine ? String(text.prefix(maxLine - 1)) + "\u{2026}" : text
    }

    /// Calls `each` with every non-empty line a pipe produces, then `done` at its end.
    private static func lines(of pipe: Pipe, on queue: DispatchQueue,
                              each: @escaping (String) -> Void, done: @escaping () -> Void) {
        var buffer = Data()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            // Cleared here, not on the queue: at the end of the pipe this is called again
            // and again until it is, and `done` must happen once.
            if chunk.isEmpty { handle.readabilityHandler = nil }
            queue.async {
                if chunk.isEmpty {
                    if let rest = String(data: buffer, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines), !rest.isEmpty { each(rest) }
                    buffer.removeAll()
                    done()
                    return
                }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = String(data: buffer[buffer.startIndex..<newline], encoding: .utf8) ?? ""
                    buffer.removeSubrange(buffer.startIndex...newline)
                    let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { each(text) }
                }
            }
        }
    }
}

/// What the command last said, floating above where the dictation pill sits. Like that
/// pill it never takes the focus.
final class SendPill {
    private var panel: NSPanel?
    private let model = SendPillModel()

    func show(_ status: SendRunner.Status, onStop: @escaping () -> Void) {
        model.status = status
        guard panel == nil else { return }

        let size = NSSize(width: 460, height: 72)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: SendPillView(model: model, onStop: onStop))

        if let screen = NSScreen.screens.first(where: {
            NSMouseInRect(NSEvent.mouseLocation, $0.frame, false)
        }) ?? NSScreen.main {
            let frame = screen.visibleFrame
            // Above the dictation pill, so the two can be up together.
            panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.minY + 146))
        }
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}

private final class SendPillModel: ObservableObject {
    @Published var status = SendRunner.Status(text: "", running: false)
}

private struct SendPillView: View {
    @ObservedObject var model: SendPillModel
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: model.status.failed ? "exclamationmark.triangle.fill" : "paperplane.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(model.status.failed ? Theme.Colour.warn : Theme.Colour.bodyMuted)

            Text(model.status.text)
                .font(Theme.Text.caption())
                .foregroundStyle(Theme.Colour.onDark)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)

            if model.status.running {
                Button(action: onStop) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Theme.Colour.onDark)
                        .padding(6)
                        .background(Circle().fill(Theme.Colour.primaryOnDark))
                }
                .buttonStyle(PressableButtonStyle())
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
        .background(RoundedRectangle(cornerRadius: 22).fill(Theme.Colour.tile1))
        .overlay(RoundedRectangle(cornerRadius: 22)
            .strokeBorder(Theme.Colour.onDarkFaint.opacity(0.25), lineWidth: 1))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}
