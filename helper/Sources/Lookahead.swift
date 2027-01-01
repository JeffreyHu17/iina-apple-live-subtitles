import Foundation
import Speech
import CryptoKit

struct Word: Codable {
    let text: String
    let start: Double
    let end: Double

    static func words(_ transcript: SFTranscription, offset: Double = 0) -> [Word] {
        let string = transcript.formattedString as NSString
        return transcript.segments.enumerated().map { index, segment in
            let start = segment.substringRange.location
            let next = index + 1 < transcript.segments.count
                ? transcript.segments[index + 1].substringRange.location : string.length
            let text = start <= next && next <= string.length
                ? string.substring(with: NSRange(location: start, length: next - start)) : segment.substring
            let time = offset + segment.timestamp
            return Word(text: text, start: time, end: time + segment.duration)
        }
    }
}

// Keep the task alive until a final result, cancellation or the deadline.
@MainActor
private final class FileRecognition {
    var task: SFSpeechRecognitionTask?
    var continuation: CheckedContinuation<[Word], Error>?

    func finish(_ result: Result<[Word], Error>) {
        guard let pending = continuation else { return }
        continuation = nil
        task?.cancel()
        task = nil
        pending.resume(with: result)
    }

    func run(_ url: URL, recognizer: SFSpeechRecognizer, offset: Double,
             obsolete: @escaping () -> Bool) async throws -> [Word] {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.taskHint = .dictation
        return try await withCheckedThrowingContinuation { pending in
            continuation = pending
            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                DispatchQueue.main.async {
                    if let result, result.isFinal {
                        self?.finish(.success(Word.words(result.bestTranscription, offset: offset)))
                    } else if let error {
                        let ns = error as NSError
                        if ns.domain == "kAFAssistantErrorDomain" && ns.code == 1110 {
                            self?.finish(.success([]))
                        } else {
                            self?.finish(.failure(error))
                        }
                    }
                }
            }
            Task { @MainActor [weak self] in
                for _ in 0..<100 {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    guard self?.continuation != nil else { return }
                    if obsolete() { self?.finish(.failure(CancellationError())); return }
                }
                self?.finish(.failure(URLError(.timedOut)))
            }
        }
    }
}

struct Lookahead {
    let source: String
    let stream: Int
    let control: String
    let duration: Double
    let pace: Double
    let persistent: Bool
    let locale: String

    func position() -> Double? {
        guard let value = try? String(contentsOfFile: control, encoding: .utf8),
              let time = Double(value), time.isFinite else { return nil }
        return max(0, time)
    }

    @MainActor func run(send: ([String: Any]) -> Void) async throws {
        let fm = FileManager.default
        guard let executable = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: fm.isExecutableFile),
              let recognizer = SFSpeechRecognizer(locale: locale == "auto" ? .current : Locale(identifier: locale)),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition,
              duration.isFinite, duration > 0, stream >= 0 else { throw URLError(.unsupportedURL) }
        let attrs = try fm.attributesOfItem(atPath: source)
        let key = "v1|\(source)|\(attrs[.size] ?? 0)|\((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|\(stream)|\(recognizer.locale.identifier)"
        let id = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let cache = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("IINAAppleLiveSubtitles/\(id)")
        if persistent { try fm.createDirectory(at: cache, withIntermediateDirectories: true) }
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let wav = folder.appendingPathComponent("audio.wav")
        let size = 6.0
        let count = Int(ceil(duration / size))
        var missing = IndexSet(integersIn: 0..<count)
        func next(_ time: Double) -> Int? {
            missing.integerGreaterThanOrEqualTo(Int(time / size)) ?? missing.last
        }
        send(["type":"ready", "pid":ProcessInfo.processInfo.processIdentifier,
              "locale":recognizer.locale.identifier, "engine":"lookahead"])
        while fm.fileExists(atPath: control) {
            if CommandLine.arguments.contains("--ahead-only"), missing.isEmpty { return }
            guard let now = position(), let index = next(now) else {
                try await Task.sleep(nanoseconds: 1_000_000_000); continue
            }
            let anchor = Int(now / size)
            let started = ProcessInfo.processInfo.systemUptime
            var decoded = false
            let start = Double(index) * size
            let end = min(duration, start + size)
            let file = cache.appendingPathComponent("\(index).json")
            let words: [Word]
            if persistent, let data = try? Data(contentsOf: file),
               let saved = try? JSONDecoder().decode([Word].self, from: data) {
                words = saved
            } else {
                decoded = true
                let offset = max(0, start - 0.8)
                let process = Process()
                process.qualityOfService = .background
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = ["-nostdin","-threads","1","-filter_threads","1","-v","error","-y","-protocol_whitelist","file",
                    "-ss",String(offset),"-i",source,"-map","0:\(stream)","-vn","-t",String(end + 0.8 - offset),
                    "-ac","1","-ar","16000","-c:a","pcm_s16le",wav.path]
                try process.run()
                while process.isRunning {
                    try await Task.sleep(nanoseconds: 50_000_000)
                    if !fm.fileExists(atPath: control) { process.terminate(); return }
                }
                guard process.terminationStatus == 0 else { throw URLError(.cannotDecodeContentData) }
                defer { try? fm.removeItem(at: wav) }
                do {
                    let result = try await FileRecognition().run(wav, recognizer: recognizer, offset: offset) {
                        guard let time = position() else { return !fm.fileExists(atPath: control) }
                        return abs(time - now) > size && next(time) != index && missing.contains(Int(time / size))
                    }
                    words = result.filter { $0.start >= start && $0.start < end }
                } catch is CancellationError { continue }
                if persistent { try JSONEncoder().encode(words).write(to: file, options: .atomic) }
            }
            missing.remove(index)
            send(["type":"chunk", "index":index, "words":try JSONSerialization.jsonObject(with: JSONEncoder().encode(words))])
            // Near playback, fill immediately. Farther away, yield between chunks.
            if decoded && (index < anchor || index > anchor + 1) && pace > 0 {
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                let delay = min(5, max(0.5, elapsed) * pace)
                for _ in 0..<Int(delay * 5) {
                    try await Task.sleep(nanoseconds: 200_000_000)
                    guard let time = position(), !missing.contains(Int(time / size)) else { break }
                }
            }
        }
    }
}
