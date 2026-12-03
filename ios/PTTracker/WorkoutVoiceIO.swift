@preconcurrency import AVFoundation
import AudioToolbox
import OSLog
import UIKit

enum WorkoutFeedbackMode: String, CaseIterable, Identifiable {
    case spoken = "Spoken replies"
    case sounds = "Sounds only"
    case silent = "Silent"

    static let key = "workout-feedback-mode"
    var id: Self { self }
}

struct WorkoutSpeechWindow {
    enum End: Equatable { case process, noAnswer }

    static let quietTime: Duration = .seconds(2)
    private(set) var level: Float = -160
    private(set) var lastAudibleAt: ContinuousClock.Instant?

    mutating func updateLevel(_ level: Float, at instant: ContinuousClock.Instant) {
        self.level = level
        // Use a conservative floor so soft words and sentence endings keep the mic open.
        if level > -50 { lastAudibleAt = instant }
    }

    func end(at instant: ContinuousClock.Instant, started: ContinuousClock.Instant, answer: Bool, held: Bool) -> End? {
        let elapsed = instant - started
        let initialWindow: Duration = answer ? .seconds(6) : .seconds(7)
        if elapsed >= .seconds(60) {
            return answer && lastAudibleAt == nil ? .noAnswer : .process
        }
        if let lastAudibleAt {
            return !held && instant - lastAudibleAt >= Self.quietTime ? .process : nil
        }
        if !held, elapsed >= initialWindow { return answer ? .noAnswer : .process }
        return nil
    }
}

@MainActor
final class WorkoutVoiceIO: NSObject, @preconcurrency AVSpeechSynthesizerDelegate, @preconcurrency AVAudioPlayerDelegate {
    enum Cue {
        case listening, success, question, error

        var sound: SystemSoundID {
            switch self {
            case .listening: 1103
            case .success: 1057
            case .question: 1111
            case .error: 1053
            }
        }
    }

    private let speech = AVSpeechSynthesizer()
    private var currentSpeech: AVSpeechUtterance?
    private var afterSpeech: (() -> Void)?
    private var voiceOverTask: Task<Void, Never>?
    private var playback: AVAudioPlayer?
    private var afterPlayback: (() -> Void)?
    private var engine: AVAudioEngine?
    private var recording: WorkoutRecording?

    override init() {
        super.init()
        speech.delegate = self
    }

    private var mode: WorkoutFeedbackMode {
        UserDefaults.standard.string(forKey: WorkoutFeedbackMode.key).flatMap(WorkoutFeedbackMode.init) ?? .spoken
    }

    static func requestMicrophone() async -> Bool {
        if AVAudioApplication.shared.recordPermission == .granted { return true }
        return await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
    }

    func cue(_ cue: Cue) {
        guard mode != .silent else { return }
        AudioServicesPlaySystemSound(cue.sound)
        switch cue {
        case .listening: UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .success: UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .error: UINotificationFeedbackGenerator().notificationOccurred(.error)
        case .question: break
        }
    }

    func speak(_ text: String, force: Bool = false, then completion: (() -> Void)? = nil) {
        stopOutput()
        guard recording == nil else { return }
        if UIAccessibility.isVoiceOverRunning {
            if completion == nil {
                UIAccessibility.post(notification: .announcement, argument: text)
            } else {
                voiceOverTask = Task { @MainActor in
                    let finished = NotificationCenter.default.notifications(named: UIAccessibility.announcementDidFinishNotification)
                    UIAccessibility.post(notification: .announcement, argument: text)
                    for await notification in finished {
                        if Task.isCancelled { return }
                        if notification.userInfo?[UIAccessibility.announcementStringValueUserInfoKey] as? String == text {
                            completion?()
                            return
                        }
                    }
                }
            }
            return
        }
        guard mode == .spoken || force else { completion?(); return }
        do {
            try configureAudio()
        } catch {
            completion?()
            return
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.12
        currentSpeech = utterance
        afterSpeech = completion
        speech.speak(utterance)
    }

    func stopOutput() {
        voiceOverTask?.cancel()
        voiceOverTask = nil
        afterSpeech = nil
        currentSpeech = nil
        if speech.isSpeaking { speech.stopSpeaking(at: .immediate) }
        playback?.stop()
        playback = nil
        afterPlayback = nil
        if recording == nil { deactivateAudio() }
    }

    func record(to url: URL) throws {
        stopOutput()
        try configureAudio()

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        do {
            guard format.channelCount > 0, format.sampleRate > 0 else {
                throw VoiceTranscriptionError.unavailable
            }
            let recording = try WorkoutRecording(url: url, format: format)
            self.engine = engine
            self.recording = recording
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { @Sendable buffer, _ in
                recording.append(buffer)
            }
            try engine.start()
        } catch {
            stopRecording()
            throw error
        }
    }

    func inputActivity() -> WorkoutSpeechWindow { recording?.activity ?? WorkoutSpeechWindow() }

    func stopRecording() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        recording?.close()
        recording = nil
        deactivateAudio()
    }

    func play(_ url: URL, then completion: (() -> Void)? = nil) throws {
        stopOutput()
        guard recording == nil else { throw VoiceTranscriptionError.unavailable }
        try configureAudio()
        let player = try AVAudioPlayer(contentsOf: url)
        player.delegate = self
        guard player.play() else {
            deactivateAudio()
            throw VoiceTranscriptionError.unavailable
        }
        playback = player
        afterPlayback = completion
    }

    private func configureAudio() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
    }

    private func deactivateAudio() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard utterance === currentSpeech else { return }
        let completion = afterSpeech
        currentSpeech = nil
        afterSpeech = nil
        deactivateAudio()
        completion?()
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard player === playback else { return }
        let completion = afterPlayback
        playback = nil
        afterPlayback = nil
        deactivateAudio()
        completion?()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        audioPlayerDidFinishPlaying(player, successfully: false)
    }
}

// The recording and its activity clock use the same microphone buffers.
private final class WorkoutRecording: @unchecked Sendable {
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var window = WorkoutSpeechWindow()

    init(url: URL, format: AVAudioFormat) throws {
        file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
    }

    var activity: WorkoutSpeechWindow { lock.withLock { window } }

    func append(_ buffer: AVAudioPCMBuffer) {
        let instant = ContinuousClock.now
        lock.withLock {
            guard let file, let samples = buffer.floatChannelData?.pointee, buffer.frameLength > 0 else { return }
            var energy: Float = 0
            for frame in 0..<Int(buffer.frameLength) {
                let sample = samples[frame * buffer.stride]
                energy += sample * sample
            }
            let level = 10 * log10(max(energy / Float(buffer.frameLength), 1e-16))
            window.updateLevel(level, at: instant)
            do {
                try file.write(from: buffer)
            } catch {
                Logger(subsystem: "MotionLog", category: "WorkoutAudio").error("Could not write recording samples: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func close() {
        lock.withLock { file = nil }
    }
}
