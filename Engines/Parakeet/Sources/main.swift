import FluidAudio
import Foundation
import Network

// blarneykey-parakeet: Parakeet TDT speech-to-text on the Neural Engine, for BlarneyKey.
//
//   blarneykey-parakeet serve --host 127.0.0.1 --port 5xxxx
//       Keeps the model loaded and answers the same two routes as `whisperkit-cli serve`:
//       GET /health, and POST /v1/audio/transcriptions (multipart: file, optional
//       `vocabulary` with one term per line). Replies {"text": "..."}.
//   blarneykey-parakeet transcribe clip.wav [more.wav ...] [--vocabulary-file words.txt] [--json]
//       One-shot: loads, transcribes each file, prints the text (or a JSON line with timing).
//
// Parakeet takes no prompt, so names come through vocabulary boosting instead: a small CTC
// model listens for the listed terms and swaps them in only where the audio supports it.

actor Engine {
    private let thresholds: VocabularyBoostingSession.Thresholds
    private var models: AsrModels?
    private var manager: AsrManager?
    private var ctcModels: CtcModels?
    private var boosting: (key: String, session: VocabularyBoostingSession)?

    init(thresholds: VocabularyBoostingSession.Thresholds) {
        self.thresholds = thresholds
    }

    func load() async throws {
        let models = try await AsrModels.downloadAndLoad(version: .v3)
        let manager = AsrManager()
        try await manager.loadModels(models)
        self.models = models
        self.manager = manager
    }

    /// The small model that listens for listed words, loaded on first need.
    func wordModel() async throws -> CtcModels {
        if let ctcModels { return ctcModels }
        let loaded = try await CtcModels.downloadAndLoad()
        ctcModels = loaded
        return loaded
    }

    private func session(for vocabulary: [String]) async throws -> VocabularyBoostingSession? {
        guard !vocabulary.isEmpty else { return nil }
        let key = vocabulary.joined(separator: "\n")
        if let boosting, boosting.key == key { return boosting.session }
        let context = CustomVocabularyContext(terms: vocabulary.map { CustomVocabularyTerm(text: $0) })
        let session = try await VocabularyBoostingSession(
            vocabulary: context, ctcModels: try await wordModel(), thresholds: thresholds)
        boosting = (key, session)
        return session
    }

    func transcribe(_ url: URL, vocabulary: [String]) async throws -> String {
        guard let models, let manager else { throw EngineError.notLoaded }
        // The manager lets go of its models after each run; handing them back is cheap.
        try await manager.loadModels(models)
        let samples = try AudioConverter().resampleAudioFile(url)
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(samples, decoderState: &state)
        var text = result.text
        if let session = try await session(for: vocabulary),
           let rescored = await session.rescore(
               text: text, tokenTimings: result.tokenTimings ?? [], audioSamples: samples),
           rescored.wasModified {
            text = rescored.text
        }
        return Self.tidy(text)
    }

    /// Parakeet writes what it hears, hesitations included, where Whisper quietly drops them.
    /// Removes "uh"/"um" and a word said twice in a row ("the the"), and re-capitalises a
    /// sentence that started with a filler. "that that" and "had had" are real English, so stay.
    static func tidy(_ text: String) -> String {
        let filler = #"(?:uh|um|uhm|erm|hmm)\b[,.]?\s*"#
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A filler that opened a sentence takes the capital with it: give it to the next word.
        let opener = try! NSRegularExpression(pattern: #"(^|[.?!]\s+)(?i:"# + filler + #")(\p{Ll})"#)
        for match in opener.matches(in: t, range: NSRange(t.startIndex..., in: t)).reversed() {
            guard let whole = Range(match.range, in: t), let lead = Range(match.range(at: 1), in: t),
                  let letter = Range(match.range(at: 2), in: t) else { continue }
            t.replaceSubrange(whole, with: t[lead] + t[letter].uppercased())
        }
        t = t.replacingOccurrences(of: #"(?i)\b"# + filler, with: "", options: .regularExpression)
        t = t.replacingOccurrences(
            of: #"(?i)\b(?!that\b|had\b)(\w+)\s+\1\b"#, with: "$1", options: .regularExpression)
        return t.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+([,.?!])"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    enum EngineError: Error { case notLoaded }
}

// MARK: - Arguments

var args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return value
}
func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

// Measured on real dictation with names (Sotto, Woollam, BlarneyKey; 2026-12-02):
// FluidAudio's defaults (cbw 4.5, similarity 0.5) caught every name but also turned
// "listed" into "Vinted"; its strict dictation setting (0, 0.7) missed six names in nineteen.
// 2 and 0.6 caught eighteen with no wrong swaps. Both can be overridden for tuning.
var thresholds = VocabularyBoostingSession.Thresholds(cbw: 2, minSimilarity: 0.6)
if let cbw = option("--cbw").flatMap(Float.init) { thresholds.cbw = cbw }
if let similarity = option("--min-similarity").flatMap(Float.init) { thresholds.minSimilarity = similarity }
let engine = Engine(thresholds: thresholds)

func vocabularyList(_ text: String?) -> [String] {
    (text ?? "").split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
}

// MARK: - One-shot

@MainActor
func runTranscribe() async {
    let vocabulary = vocabularyList(option("--vocabulary-file").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) })
    let json = flag("--json")
    let files = args.dropFirst()  // "transcribe"
    do {
        let started = Date()
        try await engine.load()
        let loadSeconds = Date().timeIntervalSince(started)
        for file in files {
            let start = Date()
            let text = try await engine.transcribe(URL(fileURLWithPath: file), vocabulary: vocabulary)
            if json {
                let line: [String: Any] = ["file": file, "text": text,
                                           "seconds": Date().timeIntervalSince(start), "load_seconds": loadSeconds]
                print(String(data: try JSONSerialization.data(withJSONObject: line), encoding: .utf8)!)
            } else {
                print(text)
            }
        }
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("transcription failed: \(error)\n".utf8))
        exit(1)
    }
}

// MARK: - Server

final class Server: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "blarneykey-parakeet.http")
    private var ready = false
    private let allowedHosts: Set<String>

    init(host: String, port: UInt16) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
        listener = try NWListener(using: parameters)
        allowedHosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
    }

    func start() {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(connection, buffer: Data(), continued: false)
        }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                FileHandle.standardError.write(Data("listener failed: \(error)\n".utf8))
                exit(1)
            }
        }
        listener.start(queue: queue)
    }

    func markReady() { queue.async { self.ready = true } }

    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let maxHeader = 64 * 1024
    private static let maxBody = 200 * 1024 * 1024

    private func receive(_ connection: NWConnection, buffer: Data, continued: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let range = buffer.range(of: Self.headerEnd) else {
                if buffer.count > Self.maxHeader { return self.reply(connection, 431, ["error": "headers too large"]) }
                if isComplete || error != nil { connection.cancel(); return }
                return self.receive(connection, buffer: buffer, continued: continued)
            }
            let head = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
            // A missing length means no body; a negative or unreadable one is refused.
            let declared = Self.header("content-length", in: head) ?? "0"
            guard let length = Int(declared), length >= 0, length <= Self.maxBody else {
                return self.reply(connection, 413, ["error": "bad or too large content-length"])
            }
            let body = buffer[range.upperBound...]
            if body.count >= length {
                return self.handle(connection, head: head, body: Data(body.prefix(length)))
            }
            // curl and others wait for this before sending a body over 1 MB.
            if !continued, Self.header("expect", in: head)?.lowercased() == "100-continue" {
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                return self.receive(connection, buffer: buffer, continued: true)
            }
            if isComplete || error != nil { connection.cancel(); return }
            self.receive(connection, buffer: buffer, continued: continued)
        }
    }

    private static func header(_ name: String, in head: String) -> String? {
        for line in head.split(separator: "\r\n").dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == name {
                return parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private func handle(_ connection: NWConnection, head: String, body: Data) {
        let requestLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = requestLine.split(separator: " ")
        let method = parts.first.map(String.init) ?? ""
        let path = parts.count > 1 ? String(parts[1]) : ""

        // A web page can reach a local port too: browsers add Origin to its requests, and a
        // DNS-rebinding page arrives under a foreign Host. BlarneyKey sends neither.
        if Self.header("origin", in: head) != nil
            || !allowedHosts.contains(Self.header("host", in: head)?.lowercased() ?? "") {
            return reply(connection, 403, ["error": "only BlarneyKey on this Mac may connect"])
        }

        switch (method, path) {
        case ("GET", "/health"):
            reply(connection, ready ? 200 : 503, ["status": ready ? "ok" : "loading"])
        case ("POST", "/v1/audio/transcriptions"):
            guard ready else { return reply(connection, 503, ["error": "loading"]) }
            guard let type = Self.header("content-type", in: head),
                  let boundary = type.components(separatedBy: "boundary=").last?
                      .trimmingCharacters(in: CharacterSet(charactersIn: "\" ")),
                  let form = Self.multipart(body, boundary: boundary),
                  let audio = form["file"] else {
                return reply(connection, 400, ["error": "expected multipart with a file field"])
            }
            let vocabulary = vocabularyList(form["vocabulary"].map { String(decoding: $0, as: UTF8.self) })
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("blarneykey-parakeet-\(UUID().uuidString).wav")
            Task {
                defer { try? FileManager.default.removeItem(at: file) }
                do {
                    try audio.write(to: file)
                    let text = try await engine.transcribe(file, vocabulary: vocabulary)
                    self.reply(connection, 200, ["text": text])
                } catch {
                    self.reply(connection, 500, ["error": "\(error)"])
                }
            }
        default:
            reply(connection, 404, ["error": "not found"])
        }
    }

    /// Field name to raw bytes. Enough for the forms BlarneyKey sends; not a general parser.
    private static func multipart(_ body: Data, boundary: String) -> [String: Data]? {
        let delimiter = Data("--\(boundary)".utf8)
        var fields: [String: Data] = [:]
        var cursor = body.startIndex
        guard let first = body.range(of: delimiter, in: cursor..<body.endIndex) else { return nil }
        cursor = first.upperBound
        while let next = body.range(of: delimiter, in: cursor..<body.endIndex) {
            var part = body[cursor..<next.lowerBound]
            if part.starts(with: Data("\r\n".utf8)) { part = part.dropFirst(2) }
            if part.suffix(2) == Data("\r\n".utf8) { part = part.dropLast(2) }
            if let split = part.range(of: headerEnd) {
                let headers = String(decoding: part[..<split.lowerBound], as: UTF8.self)
                if let nameRange = headers.range(of: "name=\"") {
                    let rest = headers[nameRange.upperBound...]
                    if let end = rest.firstIndex(of: "\"") {
                        fields[String(rest[..<end])] = Data(part[split.upperBound...])
                    }
                }
            }
            cursor = next.upperBound
        }
        return fields
    }

    private func reply(_ connection: NWConnection, _ status: Int, _ json: [String: String]) {
        let body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        let reason = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 413: "Payload Too Large",
                      431: "Request Header Fields Too Large",
                      500: "Internal Server Error", 503: "Service Unavailable"][status] ?? "Error"
        var response = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }
}

@MainActor
func runServe() async {
    let host = option("--host") ?? "127.0.0.1"
    guard let port = option("--port").flatMap(UInt16.init) else {
        FileHandle.standardError.write(Data("serve needs --port\n".utf8))
        exit(2)
    }
    guard host == "127.0.0.1" || host == "localhost" else {
        FileHandle.standardError.write(Data("serve only listens on this Mac (127.0.0.1)\n".utf8))
        exit(2)
    }
    do {
        let server = try Server(host: host, port: port)
        server.start()
        try await engine.load()
        // So the first dictation with a Words list doesn't wait for the word model.
        _ = try? await engine.wordModel()
        server.markReady()
        while true { try await Task.sleep(nanoseconds: 3_600 * 1_000_000_000) }
    } catch {
        FileHandle.standardError.write(Data("could not start: \(error)\n".utf8))
        exit(1)
    }
}

switch args.first {
case "serve": await runServe()
case "transcribe": await runTranscribe()
default:
    FileHandle.standardError.write(Data("usage: blarneykey-parakeet serve --port N | transcribe clip.wav [--vocabulary-file f] [--json]\n".utf8))
    exit(2)
}
