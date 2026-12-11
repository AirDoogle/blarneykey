import Foundation

/// Runs whisperkit-cli on a WAV file. stdout is the transcript and nothing else;
/// all the progress chatter goes to stderr, so parsing is just "trim stdout".
enum Transcriber {
    enum Failure: Error, LocalizedError {
        case cliMissing(String)
        case modelMissing(String)
        case failed(Int32, String)

        var errorDescription: String? {
            switch self {
            case .cliMissing(let path):
                return "whisperkit-cli not found at \(path)"
            case .modelMissing(let path):
                return "no model at \(path)"
            case .failed(let code, let stderr):
                let tail = stderr.split(separator: "\n")
                    .filter { !$0.contains("[ INFO ]") }
                    .suffix(2).joined(separator: " ")
                return "transcription failed (exit \(code)): \(tail)"
            }
        }
    }

    /// Uses the loaded engine for short clips and the CLI for anything else, including
    /// whenever the engine is not available.
    static func transcribe(_ audio: URL, settings: Settings,
                           projectWords: [String] = []) throws -> String {
        if settings.usesParakeet {
            return try parakeet(audio, settings: settings, words: settings.vocabulary + projectWords)
        }
        let seconds = Vocabulary.duration(of: audio)
        let prompt = Vocabulary.prompt(words: settings.vocabulary + projectWords, audioSeconds: seconds)

        if let seconds, seconds <= SpeechServer.maxSeconds,
           let text = SpeechServer.shared.transcribe(audio, language: settings.language, prompt: prompt) {
            return withoutNoise(text)
        }

        guard FileManager.default.isExecutableFile(atPath: settings.cliPath) else {
            throw Failure.cliMissing(settings.cliPath)
        }
        guard FileManager.default.fileExists(atPath: settings.modelPath) else {
            throw Failure.modelMissing(settings.modelPath)
        }

        var args = [
            "transcribe",
            "--model-path", settings.modelPath,
            "--model-prefix", settings.modelPrefix,
            "--audio-path", audio.path,
            "--without-timestamps",
            "--skip-special-tokens"
        ]
        if let language = settings.language, !language.isEmpty {
            args += ["--language", language]
        }
        if let prompt {
            args += ["--prompt", prompt]
        }

        return withoutNoise(try run(settings.cliPath, args))
    }

    /// Parakeet takes no prompt. It gets the words to listen for instead, at any clip
    /// length, so the 30-second limits above don't apply.
    private static func parakeet(_ audio: URL, settings: Settings, words vocabulary: [String]) throws -> String {
        if let text = SpeechServer.shared.transcribe(audio, language: nil, prompt: nil,
                                                     vocabulary: vocabulary) {
            return withoutNoise(text)
        }

        // The engine isn't loaded: run it once, which loads the model first.
        var args = ["transcribe", audio.path]
        var listFile: URL?
        defer { if let listFile { try? FileManager.default.removeItem(at: listFile) } }
        if !vocabulary.isEmpty {
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("blarneykey-words-\(UUID().uuidString).txt")
            try vocabulary.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
            listFile = file
            args += ["--vocabulary-file", file.path]
        }
        return withoutNoise(try run(settings.parakeetPath, args))
    }

    /// Runs an engine and returns its stdout, the transcript.
    private static func run(_ executable: String, _ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args

        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err

        try process.run()
        // Drain stderr on the side while reading stdout here: a full pipe on either would
        // block the child, and both engines write progress to stderr.
        var stderr = Data()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            stderr = err.fileHandleForReading.readDataToEndOfFile()
            drained.signal()
        }
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        drained.wait()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw Failure.failed(
                process.terminationStatus,
                String(data: stderr, encoding: .utf8) ?? ""
            )
        }
        return String(data: stdout, encoding: .utf8) ?? ""
    }

    static func withoutNoise(_ transcript: String) -> String {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)

        // Whisper emits these markers when it hears nothing but room noise. Only the
        // bracketed ones are safe to drop — plenty of real dictation is two words long.
        let noise = ["(silence)", "[BLANK_AUDIO]", "[silence]", "[ Silence ]", "...", "."]
        return noise.contains(text) ? "" : text
    }
}
