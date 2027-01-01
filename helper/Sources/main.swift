import Foundation
import AppKit
import AVFoundation
import AudioToolbox
import CoreAudio
import Speech
import Darwin

private let outputQueue = DispatchQueue(label: "live-subtitles.stdout")
private let helperLogQueue = DispatchQueue(label: "live-subtitles.filelog")
private let helperLogURL: URL = {
    let fm = FileManager.default
    let base = fm.homeDirectoryForCurrentUser
        .appendingPathComponent("Library", isDirectory: true)
        .appendingPathComponent("Logs", isDirectory: true)
        .appendingPathComponent("IINAAppleLiveSubtitles", isDirectory: true)
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    return base.appendingPathComponent("helper.log")
}()
private let helperLogBackupURL = helperLogURL.deletingLastPathComponent().appendingPathComponent("helper.log.1")
private let helperLogMaxBytes: UInt64 = 2 * 1024 * 1024

private func rotateHelperLogIfNeeded(_ fm: FileManager) {
    guard let attrs = try? fm.attributesOfItem(atPath: helperLogURL.path),
          let size = (attrs[.size] as? NSNumber)?.uint64Value,
          size >= helperLogMaxBytes else { return }
    try? fm.removeItem(at: helperLogBackupURL)
    try? fm.moveItem(at: helperLogURL, to: helperLogBackupURL)
}

private func helperLog(_ message: String) {
    let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n"
    helperLogQueue.async {
        let fm = FileManager.default
        rotateHelperLogIfNeeded(fm)
        if !fm.fileExists(atPath: helperLogURL.path) {
            fm.createFile(atPath: helperLogURL.path, contents: nil)
        }
        guard let h = try? FileHandle(forWritingTo: helperLogURL) else { return }
        defer { try? h.close() }
        do {
            try h.seekToEnd()
            try h.write(contentsOf: Data(line.utf8))
        } catch { }
    }
}

// One atomic batch at a time. IINA acknowledges by emptying the file.
private var outgoing = [String]()
private var partial: String?
private func flushEvents(_ path: String) {
    guard !outgoing.isEmpty || partial != nil else { return }
    let url = URL(fileURLWithPath: path)
    guard let data = try? Data(contentsOf: url), data.isEmpty else { return }
    let batch = outgoing.prefix(12)
    do {
        try Data((batch.joined() + (partial ?? "")).utf8).write(to: url, options: .atomic)
        outgoing.removeFirst(batch.count)
        partial = nil
    } catch { helperLog("Mailbox write failed: \(error)") }
}

private func emit(_ object: [String: Any]) {
    if let type = object["type"] as? String {
        // Partial captions can arrive many times per second. Do not duplicate
        // every one into the file log; SpeechEngine already samples callbacks.
        // This keeps long-video logging bounded and useful.
        if type == "caption" || type == "chunk" {
            if (object["final"] as? Bool) == true {
                let count = (object["text"] as? String)?.count ?? 0
                helperLog("emit final caption textChars=\(count)")
            }
        } else {
            helperLog("emit \(object)")
        }
    }
    outputQueue.async {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              var line = String(data: data, encoding: .utf8)
        else { return }
        line.append("\n")
        if let path = args.mailbox {
            if object["type"] as? String == "caption" { partial = line }
            else { outgoing.append(line) }
            flushEvents(path)
            return
        }
        FileHandle.standardOutput.write(line.data(using: .utf8)!)
        try? FileHandle.standardOutput.synchronize()
    }
}

private func fail(_ message: String) -> Never {
    helperLog("fatal: \(message)")
    emit(["type": "error", "message": message])
    usleep(args.mailbox == nil ? 120_000 : 600_000)
    exit(1)
}

private struct Arguments {
    var lookahead: Lookahead?
    var locale = "auto"
    var bundleID = "com.colliderli.iina"
    var mailbox: String?
    var outputFIFO: String? = nil

    init() {
        var i = 1
        let args = CommandLine.arguments
        while i < args.count {
            switch args[i] {
            case "--ahead" where i + 7 < args.count:
                lookahead = Lookahead(source: args[i+1], stream: Int(args[i+2]) ?? -1,
                    control: args[i+3], duration: Double(args[i+4]) ?? 0, pace: Double(args[i+5]) ?? 2,
                    persistent: args[i+6] == "1", locale: args[i+7])
                i += 8
            case "--locale" where i + 1 < args.count:
                locale = args[i + 1]
                i += 2
            case "--bundle-id" where i + 1 < args.count:
                bundleID = args[i + 1]
                i += 2
            case "--mailbox" where i + 1 < args.count:
                mailbox = args[i+1]
                i += 2
            case "--output-fifo" where i + 1 < args.count:
                outputFIFO = args[i + 1]
                i += 2
            default:
                i += 1
            }
        }
    }
}

private func requestSpeechPermission() async -> SFSpeechRecognizerAuthorizationStatus {
    let current = SFSpeechRecognizer.authorizationStatus()
    if current != .notDetermined { return current }

    emit(["type": "status", "message": "Requesting Speech Recognition permission…", "osd": true])
    await MainActor.run {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)
    }

    return await withCheckedContinuation { continuation in
        SFSpeechRecognizer.requestAuthorization { status in
            continuation.resume(returning: status)
        }
    }
}

private final class SpeechEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "live-subtitles.speech")
    private let recognizer: SFSpeechRecognizer
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation: Int = 0
    private var restartWork: DispatchWorkItem?

    init(localeIdentifier: String) throws {
        let locale = localeIdentifier == "auto" ? Locale.current : Locale(identifier: localeIdentifier)
        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            throw NSError(domain: "LiveSubtitleHelper", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "Apple Speech does not support locale \(locale.identifier) on this Mac."])
        }
        self.recognizer = recognizer
    }

    var localeIdentifier: String { recognizer.locale.identifier }

    func start() throws {
        guard recognizer.isAvailable else {
            throw NSError(domain: "LiveSubtitleHelper", code: 11,
                          userInfo: [NSLocalizedDescriptionKey: "Apple Speech recognizer is currently unavailable."])
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw NSError(domain: "LiveSubtitleHelper", code: 12,
                          userInfo: [NSLocalizedDescriptionKey: "This language does not support on-device recognition on this Mac."])
        }
        queue.sync { startTaskLocked() }
    }

    private var appendedBuffers: UInt64 = 0
    private var appendedFrames: UInt64 = 0
    private var recognitionCallbacks: UInt64 = 0
    private var watchdogGeneration: Int = 0

    private var pendingAudio: [AVAudioPCMBuffer] = []

    func append(_ buffer: AVAudioPCMBuffer) {
        queue.async { [weak self] in
            guard let self else { return }
            guard let request = self.request else {
                if self.pendingAudio.count < 100 { self.pendingAudio.append(buffer) }
                return
            }
            self.appendedBuffers += 1
            self.appendedFrames += UInt64(buffer.frameLength)
            if self.appendedBuffers == 1 {
                helperLog("Speech first append: frameLength=\(buffer.frameLength), capacity=\(buffer.frameCapacity), format=\(buffer.format)")
            }
            request.append(buffer)
        }
    }

    func stop() {
        queue.sync {
            helperLog("Stopping Speech session: buffers=\(appendedBuffers), frames=\(appendedFrames), callbacks=\(recognitionCallbacks)")
            generation += 1
            restartWork?.cancel()
            restartWork = nil
            request?.endAudio()
            task?.cancel()
            request = nil
            task = nil
        }
    }

    private func startTaskLocked() {
        generation += 1
        let myGeneration = generation

        restartWork?.cancel()
        task?.cancel()
        request?.endAudio()

        let newRequest = SFSpeechAudioBufferRecognitionRequest()
        newRequest.shouldReportPartialResults = true
        newRequest.requiresOnDeviceRecognition = true
        newRequest.taskHint = .dictation
        if #available(macOS 13.0, *) {
            newRequest.addsPunctuation = true
        }
        request = newRequest
        appendedBuffers = 0
        appendedFrames = 0
        recognitionCallbacks = 0
        watchdogGeneration += 1
        let myWatchdog = watchdogGeneration
        helperLog("Speech task started generation=\(myGeneration), locale=\(recognizer.locale.identifier), onDevice=\(recognizer.supportsOnDeviceRecognition)")

        task = recognizer.recognitionTask(with: newRequest) { [weak self] result, error in
            guard let self else { return }
            self.queue.async {
                guard myGeneration == self.generation else { return }
                self.recognitionCallbacks += 1

                if let result {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if self.recognitionCallbacks <= 5 || self.recognitionCallbacks % 25 == 0 || result.isFinal {
                        helperLog("Speech callback #\(self.recognitionCallbacks): final=\(result.isFinal), textChars=\(text.count)")
                    }
                    if !text.isEmpty {
                        let words = Word.words(result.bestTranscription)
                        let payload = words.map { ["text": $0.text, "start": $0.start, "end": $0.end] as [String: Any] }
                        emit(["type": "caption", "text": text, "final": result.isFinal,
                              "serial": myGeneration, "words": payload])
                    }
                }

                if let error {
                    let ns = error as NSError
                    helperLog("Speech callback error: domain=\(ns.domain) code=\(ns.code) description=\(ns.localizedDescription) userInfo=\(ns.userInfo)")
                    emit(["type": "status", "message": "Apple Speech error \(ns.code): \(ns.localizedDescription)", "osd": false])
                }

                if error != nil || result?.isFinal == true {
                    self.scheduleRestartLocked(after: 0.18)
                }
            }
        }

        for buffer in pendingAudio { newRequest.append(buffer) }
        pendingAudio.removeAll(keepingCapacity: true)

        // Diagnostic watchdog: audio can be arriving from the Core Audio process tap while
        // the Speech request accidentally receives zero/invalid frames. Logging the
        // actual appended frame count makes that failure mode obvious.
        queue.asyncAfter(deadline: .now() + 6.0) { [weak self] in
            guard let self, myGeneration == self.generation, myWatchdog == self.watchdogGeneration else { return }
            helperLog("Speech watchdog: buffers=\(self.appendedBuffers), frames=\(self.appendedFrames), callbacks=\(self.recognitionCallbacks)")
            if self.appendedFrames == 0 {
                emit(["type": "status", "message": "No valid PCM frames reached Apple Speech.", "osd": true])
            } else if self.recognitionCallbacks == 0 {
                emit(["type": "status", "message": "Audio is reaching Apple Speech; no words recognized yet.", "osd": false])
            }
        }

        // Keep the opaque Apple Speech context bounded. We intentionally do not
        // retain PCM or transcript history in the helper; rotating the request/task
        // releases any recognizer-internal context during long movies.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard myGeneration == self.generation else { return }
                self.request?.endAudio()
                self.scheduleRestartLocked(after: 0.08)
            }
        }
        restartWork = work
        queue.asyncAfter(deadline: .now() + 55.0, execute: work)
    }

    private func scheduleRestartLocked(after delay: Double) {
        generation += 1
        restartWork?.cancel()
        task?.cancel()
        request?.endAudio()
        request = nil
        task = nil
        let nextGeneration = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard self.generation == nextGeneration else { return }
                self.startTaskLocked()
            }
        }
        restartWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }
}


private enum CaptureError: LocalizedError {
    case unsupportedOS
    case iinaNotRunning(String)
    case coreAudio(String, OSStatus)
    case invalidTapFormat

    var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return "Core Audio process taps require macOS 14.2 or later."
        case .iinaNotRunning(let bundleID):
            return "IINA is not running (bundle: \(bundleID))."
        case .coreAudio(let operation, let status):
            return "\(operation) failed: \(formatOSStatus(status)) (OSStatus \(status))."
        case .invalidTapFormat:
            return "Core Audio returned an invalid process-tap audio format."
        }
    }
}

private func formatOSStatus(_ status: OSStatus) -> String {
    let value = UInt32(bitPattern: status)
    let bytes: [UInt8] = [
        UInt8((value >> 24) & 0xff),
        UInt8((value >> 16) & 0xff),
        UInt8((value >> 8) & 0xff),
        UInt8(value & 0xff)
    ]
    if bytes.allSatisfy({ $0 >= 32 && $0 <= 126 }) {
        return "'" + String(bytes: bytes, encoding: .ascii)! + "'"
    }
    return String(status)
}

private func requireNoErr(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else { throw CaptureError.coreAudio(operation, status) }
}

private func translatePIDToAudioProcess(_ pid: pid_t) throws -> AudioObjectID {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var processID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var qualifier = pid
    let status = withUnsafePointer(to: &qualifier) { qualifierPtr in
        AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            qualifierPtr,
            &size,
            &processID
        )
    }
    try requireNoErr(status, "Translate IINA PID to Core Audio process")
    guard processID != kAudioObjectUnknown else {
        throw CaptureError.coreAudio("Translate IINA PID to Core Audio process", kAudioHardwareBadObjectError)
    }
    return processID
}

private func defaultSystemOutputDevice() throws -> AudioDeviceID {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var device = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &address, 0, nil, &size, &device
    )
    try requireNoErr(status, "Read default system output device")
    return device
}

private func deviceUID(_ device: AudioDeviceID) throws -> String {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceUID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var uid: CFString = "" as CFString
    var size = UInt32(MemoryLayout<CFString>.size)
    let status = withUnsafeMutablePointer(to: &uid) { uidPtr in
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, uidPtr)
    }
    try requireNoErr(status, "Read output-device UID")
    return uid as String
}

private func tapFormat(_ tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioTapPropertyFormat,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    var lastStatus: OSStatus = noErr

    // Sequoia 15.7.x can transiently return kAudioHardwareBadObjectError just
    // after creating a tap. Retry the format read for up to ~500 ms instead of
    // tearing down a valid tap immediately.
    for attempt in 0..<10 {
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        lastStatus = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format)
        if lastStatus == noErr { break }
        if lastStatus != kAudioHardwareBadObjectError { break }
        helperLog("Tap format not ready (attempt \(attempt + 1)/10, !obj); retrying")
        usleep(50_000)
    }
    try requireNoErr(lastStatus, "Read process-tap audio format")
    guard format.mSampleRate > 0, format.mChannelsPerFrame > 0 else {
        throw CaptureError.invalidTapFormat
    }
    return format
}

private final class CoreAudioProcessCapture: @unchecked Sendable {
    private let targetBundleID: String
    private let speech: SpeechEngine
    private let audioQueue = DispatchQueue(label: "live-subtitles.coreaudio.tap", qos: .userInitiated)

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var format: AVAudioFormat?
    private var started = false
    private var reportedFirstAudio = false
    private var signalLogCounter = 0
    private var sawNonSilentAudio = false
    private var bufferCount: UInt64 = 0
    private var outputDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var pendingDeviceChangeWork: DispatchWorkItem?
    private var recentNonSilentAudio = false
    private var silenceWarningActive = false
    private var lastSilenceCheckBufferCount: UInt64 = 0

    init(targetBundleID: String, speech: SpeechEngine) {
        self.targetBundleID = targetBundleID
        self.speech = speech
    }

    func start() throws {
        if #unavailable(macOS 14.2) {
            throw CaptureError.unsupportedOS
        }

        emit(["type": "status", "message": "Preparing Core Audio IINA process tap…", "osd": false])

        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID)
            .first(where: { !$0.isTerminated }) else {
            throw CaptureError.iinaNotRunning(targetBundleID)
        }
        let pid = app.processIdentifier
        helperLog("Found IINA process pid=\(pid), name=\(app.localizedName ?? "IINA"), bundle=\(targetBundleID)")

        do {
            let processObjectID = try translatePIDToAudioProcess(pid)
            helperLog("Core Audio process object id=\(processObjectID)")

            let tapDescription = CATapDescription(stereoMixdownOfProcesses: [processObjectID])
            tapDescription.uuid = UUID()
            tapDescription.name = "IINA Apple Live Subtitles"
            tapDescription.isPrivate = true
            tapDescription.muteBehavior = .unmuted

            var newTapID = AudioObjectID(kAudioObjectUnknown)
            try requireNoErr(AudioHardwareCreateProcessTap(tapDescription, &newTapID), "Create IINA Core Audio process tap")
            tapID = newTapID
            helperLog("Created Core Audio process tap id=\(tapID), uuid=\(tapDescription.uuid.uuidString)")

            var asbd = try tapFormat(tapID)
            guard let tapAudioFormat = AVAudioFormat(streamDescription: &asbd) else {
                throw CaptureError.invalidTapFormat
            }
            format = tapAudioFormat
            helperLog("Tap format: \(tapAudioFormat)")

            let outputID = try defaultSystemOutputDevice()
            let outputUID = try deviceUID(outputID)
            let aggregateUID = "com.local.iina-apple-live-subtitles.aggregate.\(UUID().uuidString)"
            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey: "IINA Apple Live Subtitles Tap",
                kAudioAggregateDeviceUIDKey: aggregateUID,
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [
                    [kAudioSubDeviceUIDKey: outputUID]
                ],
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapDriftCompensationKey: true,
                        kAudioSubTapUIDKey: tapDescription.uuid.uuidString
                    ]
                ]
            ]

            var newAggregateID = AudioObjectID(kAudioObjectUnknown)
            try requireNoErr(
                AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &newAggregateID),
                "Create private aggregate device for process tap"
            )
            aggregateDeviceID = newAggregateID
            helperLog("Created private aggregate device id=\(aggregateDeviceID)")

            var newIOProc: AudioDeviceIOProcID?
            let ioBlock: AudioDeviceIOBlock = { [weak self] _, inInputData, _, _, _ in
                self?.consume(inInputData)
            }
            try requireNoErr(
                AudioDeviceCreateIOProcIDWithBlock(&newIOProc, aggregateDeviceID, audioQueue, ioBlock),
                "Create Core Audio tap IOProc"
            )
            ioProcID = newIOProc

            emit(["type": "status", "message": "Requesting System Audio Recording access if needed…", "osd": true])
            helperLog("Calling AudioDeviceStart(); macOS may show the System Audio Recording permission prompt now")
            let startStatus = AudioDeviceStart(aggregateDeviceID, ioProcID)
            if startStatus != noErr {
                if startStatus == kAudioDevicePermissionsError {
                    throw CaptureError.coreAudio("System Audio Recording permission", startStatus)
                }
                throw CaptureError.coreAudio("Start Core Audio process tap", startStatus)
            }
            started = true
            helperLog("AudioDeviceStart() returned successfully")
            emit(["type": "status", "message": "IINA system-audio tap started", "osd": false])

            // There is no public preflight API for Core Audio tap permission. If
            // TCC silently withholds audio, the tap can still appear to run but
            // return all-zero buffers. Log this explicitly for diagnosis.
            audioQueue.asyncAfter(deadline: .now() + 8.0) { [weak self] in
                guard let self, self.started else { return }
                helperLog("Core Audio watchdog: buffers=\(self.bufferCount), nonSilent=\(self.sawNonSilentAudio)")
                if self.bufferCount > 0 && !self.sawNonSilentAudio {
                    emit([
                        "type": "status",
                        "message": "Core Audio tap is active but still silent. If the video has sound, allow System Audio Recording for the helper in Privacy & Security.",
                        "osd": false
                    ])
                }
            }

            registerOutputDeviceListener()
            scheduleOngoingSilenceCheck()
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        pendingDeviceChangeWork?.cancel()
        pendingDeviceChangeWork = nil
        unregisterOutputDeviceListener()

        if aggregateDeviceID != kAudioObjectUnknown {
            if started {
                let status = AudioDeviceStop(aggregateDeviceID, ioProcID)
                if status != noErr { helperLog("AudioDeviceStop failed: \(formatOSStatus(status)) (\(status))") }
            }
            started = false

            if let ioProcID {
                let status = AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
                if status != noErr { helperLog("AudioDeviceDestroyIOProcID failed: \(formatOSStatus(status)) (\(status))") }
                self.ioProcID = nil
            }

            let status = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            if status != noErr { helperLog("AudioHardwareDestroyAggregateDevice failed: \(formatOSStatus(status)) (\(status))") }
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }

        if tapID != kAudioObjectUnknown {
            let status = AudioHardwareDestroyProcessTap(tapID)
            if status != noErr { helperLog("AudioHardwareDestroyProcessTap failed: \(formatOSStatus(status)) (\(status))") }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        format = nil
    }

    private func consume(_ inputData: UnsafePointer<AudioBufferList>) {
        guard started, let format else { return }
        bufferCount += 1

        guard let source = AVAudioPCMBuffer(
            pcmFormat: format,
            bufferListNoCopy: inputData,
            deallocator: nil
        ) else {
            helperLog("Unable to construct AVAudioPCMBuffer from Core Audio tap IOProc")
            return
        }

        let frameCount = source.frameLength
        guard frameCount > 0,
              let owned = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return }
        owned.frameLength = frameCount

        let src = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let dst = UnsafeMutableAudioBufferListPointer(owned.mutableAudioBufferList)
        guard src.count == dst.count else {
            helperLog("Core Audio buffer-list shape mismatch src=\(src.count) dst=\(dst.count)")
            return
        }
        for index in 0..<src.count {
            guard let sourceData = src[index].mData, let destinationData = dst[index].mData else { continue }
            let bytes = min(Int(src[index].mDataByteSize), Int(dst[index].mDataByteSize))
            memcpy(destinationData, sourceData, bytes)
            dst[index].mDataByteSize = UInt32(bytes)
        }

        if !reportedFirstAudio {
            reportedFirstAudio = true
            helperLog("First Core Audio tap buffer: frames=\(owned.frameLength), format=\(owned.format)")
            emit(["type": "status", "message": "Receiving IINA audio frames", "osd": false])
        }

        if owned.format.commonFormat == .pcmFormatFloat32,
           let channels = owned.floatChannelData,
           owned.frameLength > 0 {
            let channelCount = max(1, Int(owned.format.channelCount))
            let count = Int(owned.frameLength)
            var peak: Float = 0
            var sumSquares: Double = 0
            var sampleCount = 0
            for channel in 0..<channelCount {
                let samples = channels[channel]
                for i in 0..<count {
                    let v = samples[i * owned.stride]
                    let a = abs(v)
                    if a > peak { peak = a }
                    sumSquares += Double(v * v)
                    sampleCount += 1
                }
            }
            let rms = sampleCount > 0 ? sqrt(sumSquares / Double(sampleCount)) : 0
            if peak > 0.00001 {
                sawNonSilentAudio = true
                recentNonSilentAudio = true
            }
            if signalLogCounter == 0 {
                helperLog("Audio signal: frames=\(owned.frameLength), rms=\(String(format: "%.6f", rms)), peak=\(String(format: "%.6f", peak)), format=\(owned.format)")
            }
            signalLogCounter = (signalLogCounter + 1) % 250
        }

        speech.append(owned)
    }

    private func registerOutputDeviceListener() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleDeviceChangeRebuild()
        }
        outputDeviceListenerBlock = block
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, audioQueue, block
        )
        if status != noErr {
            helperLog("Failed to register default-output-device listener: \(formatOSStatus(status))")
        }
    }

    private func unregisterOutputDeviceListener() {
        guard let block = outputDeviceListenerBlock else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, audioQueue, block)
        outputDeviceListenerBlock = nil
    }

    // macOS sends a burst of change notifications per device switch; coalesce
    // them so a single switch triggers exactly one tap rebuild.
    private func scheduleDeviceChangeRebuild() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.pendingDeviceChangeWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.rebuildAfterDeviceChange() }
            self.pendingDeviceChangeWork = work
            self.audioQueue.asyncAfter(deadline: .now() + 0.3, execute: work)
        }
    }

    private func rebuildAfterDeviceChange() {
        guard started else { return }
        helperLog("Default system output device changed; rebuilding Core Audio tap")
        emit(["type": "status", "message": "Output device changed; restarting audio capture…", "osd": false])
        stop()
        do {
            try start()
        } catch {
            helperLog("Failed to rebuild capture after output device change: \(String(reflecting: error))")
            emit(["type": "status", "message": "Unable to restart audio capture after output device change: \(error.localizedDescription)", "osd": true])
        }
    }

    // Core Audio process taps are known to intermittently drop to all-zero
    // buffers during long-running captures. The startup watchdog only checks
    // once; this keeps checking for the rest of the session.
    private func scheduleOngoingSilenceCheck() {
        audioQueue.asyncAfter(deadline: .now() + 20.0) { [weak self] in
            guard let self, self.started else { return }
            let sawBuffers = self.bufferCount > self.lastSilenceCheckBufferCount
            self.lastSilenceCheckBufferCount = self.bufferCount
            if sawBuffers && !self.recentNonSilentAudio {
                if !self.silenceWarningActive {
                    self.silenceWarningActive = true
                    helperLog("Ongoing silence check: buffers flowing but no signal above threshold in the last window")
                    emit([
                        "type": "status",
                        "message": "Audio has been silent for a while. If the video has sound, check System Audio Recording permission.",
                        "osd": false
                    ])
                }
            } else if self.recentNonSilentAudio {
                self.silenceWarningActive = false
            }
            self.recentNonSilentAudio = false
            self.scheduleOngoingSilenceCheck()
        }
    }

    deinit { stop() }
}

private final class AppLifetime {
    let speech: SpeechEngine
    let capture: CoreAudioProcessCapture

    init(speech: SpeechEngine, capture: CoreAudioProcessCapture) {
        self.speech = speech
        self.capture = capture
    }

    func shutdown() {
        helperLog("Shutdown signal received")
        speech.stop()
        capture.stop()
        exit(0)
    }
}

private let args = Arguments()
helperLog("Process started pid=\(ProcessInfo.processInfo.processIdentifier), locale=\(args.locale), target=\(args.bundleID), fifo=\(args.outputFIFO ?? "none")")

// LaunchServices gives this helper its own TCC identity. stdout is redirected
// to the FIFO created by the IINA plugin so JSON transcription can stream back.
if let fifo = args.outputFIFO {
    let fd = Darwin.open(fifo, O_WRONLY)
    if fd >= 0 {
        _ = Darwin.dup2(fd, STDOUT_FILENO)
        Darwin.close(fd)
    } else {
        fputs("LiveSubtitleHelper: unable to open output FIFO: \(fifo)\n", stderr)
        exit(2)
    }
}

private let delivery = DispatchSource.makeTimerSource(queue: outputQueue)
if let path = args.mailbox {
    var ticks = 0
    var blocked = 0
    delivery.schedule(deadline: .now(), repeating: .milliseconds(120), leeway: .milliseconds(25))
    delivery.setEventHandler {
        ticks += 1
        if !FileManager.default.fileExists(atPath: path) { exit(0) }
        if ticks % 40 == 0 {
            blocked = outgoing.isEmpty ? 0 : blocked + 1
            if blocked > 6 { exit(0) }
            outgoing.append("{\"type\":\"heartbeat\"}\n")
        }
        flushEvents(path)
    }
    delivery.resume()
}

Task {
    emit(["type": "pid", "pid": ProcessInfo.processInfo.processIdentifier])
    emit([
        "type": "status",
        "message": "Helper started (bundle: \(Bundle.main.bundleIdentifier ?? "unknown"))",
        "osd": false
    ])

    let auth = await requestSpeechPermission()
    switch auth {
    case .authorized:
        emit(["type": "status", "message": "Speech Recognition permission: granted", "osd": false])
    case .denied:
        fail("Speech Recognition permission was denied. Enable it in System Settings → Privacy & Security → Speech Recognition.")
    case .restricted:
        fail("Speech Recognition is restricted on this Mac.")
    case .notDetermined:
        fail("Speech Recognition permission was not granted.")
    @unknown default:
        fail("Unknown Speech Recognition authorization state.")
    }

    do {
        if let ahead = args.lookahead {
            do {
                try await ahead.run(send: emit)
                outputQueue.sync {}
                exit(0)
            } catch {
                helperLog("Lookahead failed: \(error.localizedDescription)")
                if CommandLine.arguments.contains("--ahead-only") { fail(error.localizedDescription) }
                emit(["type":"fallback"])
            }
        }
        let speech = try SpeechEngine(localeIdentifier: args.locale)
        try speech.start()
        let capture = CoreAudioProcessCapture(targetBundleID: args.bundleID, speech: speech)
        try capture.start()

        let lifetime = AppLifetime(speech: speech, capture: capture)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { lifetime.shutdown() }
        term.resume()
        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intr.setEventHandler { lifetime.shutdown() }
        intr.resume()

        emit([
            "type": "ready",
            "pid": ProcessInfo.processInfo.processIdentifier,
            "locale": speech.localeIdentifier,
            "engine": "CoreAudio Process Tap + SFSpeechRecognizer(on-device)"
        ])

        helperLog("Helper is ready; entering lifetime keep-alive loop")
        while true {
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            _ = lifetime
            _ = term
            _ = intr
        }
    } catch {
        helperLog("Startup/capture error: \(String(reflecting: error))")
        let ns = error as NSError
        let message = error.localizedDescription
        if ns.domain == NSOSStatusErrorDomain && ns.code == Int(kAudioDevicePermissionsError) {
            fail("System Audio Recording permission is required. Enable it for IINA Apple Live Subtitles Helper in System Settings → Privacy & Security → Screen & System Audio Recording → System Audio Recording Only, then try again.")
        }
        if message.localizedCaseInsensitiveContains("permission") {
            fail("System Audio Recording permission is required. Enable it for the helper in Privacy & Security, then try again. (\(message))")
        }
        fail(message)
    }
}

dispatchMain()
