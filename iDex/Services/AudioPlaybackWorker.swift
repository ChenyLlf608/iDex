import AVFoundation
import Foundation
import os

nonisolated protocol DeviceAudioPlayback: Sendable {
    /// Returns only after the output engine has rendered its first buffer.
    func activate() async -> Bool
    func deactivate() async
    func play(_ cue: DeviceSound, request: AudioPlaybackRequest)
    func playCry(dexID: Int, request: AudioPlaybackRequest, completion: @escaping @Sendable () -> Void)
    func stopSound()
    func speak(_ text: String, languageCode: String, request: AudioPlaybackRequest)
    func stopSpeaking()
}

/// Invalidated immediately by mute, suspend, or a newer request, even while a
/// native audio call occupies the serial queue. The UI never waits for it.
nonisolated final class AudioPlaybackRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let speechActivity: (@Sendable (Bool) -> Void)?
    private let trace: (@Sendable (String) -> Void)?

    init(speechActivity: (@Sendable (Bool) -> Void)? = nil,
         trace: (@Sendable (String) -> Void)? = nil) {
        self.speechActivity = speechActivity
        self.trace = trace
    }

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }

    func reportSpeechActivity(_ speaking: Bool) {
        guard !isCancelled else { return }
        speechActivity?(speaking)
    }

    /// Report a stage of the reading. Diagnostic only: the narration pipeline
    /// has several places where it can fall silent without raising an error,
    /// and on a sideloaded build there is no console to read.
    func note(_ step: String) {
        trace?(step)
    }
}

/// Each delegate belongs to one utterance, so a replaced utterance's delayed
/// cancellation cannot extinguish the next reading's light.
nonisolated final class SpeechPlaybackObserver: NSObject, AVSpeechSynthesizerDelegate {
    private let utteranceID: ObjectIdentifier
    private let request: AudioPlaybackRequest

    init(utterance: AVSpeechUtterance, request: AudioPlaybackRequest) {
        utteranceID = ObjectIdentifier(utterance)
        self.request = request
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        if ObjectIdentifier(utterance) == utteranceID { request.reportSpeechActivity(true) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        if ObjectIdentifier(utterance) == utteranceID { request.reportSpeechActivity(false) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        if ObjectIdentifier(utterance) == utteranceID { request.reportSpeechActivity(false) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didPause utterance: AVSpeechUtterance) {
        if ObjectIdentifier(utterance) == utteranceID { request.reportSpeechActivity(false) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didContinue utterance: AVSpeechUtterance) {
        if ObjectIdentifier(utterance) == utteranceID { request.reportSpeechActivity(true) }
    }
}

/// One live output engine serves every chime and bundled Pokémon cry. A foreground warmup starts the
/// actual hardware, so the first short cue doesn't depend on speech priming it.
/// Native setup and speech calls stay off the UI and cooperative executors.
nonisolated final class AudioPlaybackWorker: DeviceAudioPlayback, @unchecked Sendable {
    private static let logger = Logger(subsystem: "zihanghuang.iDex", category: "audio")
    private let queue = DispatchQueue(label: "app.idex.audio", qos: .userInitiated)
    private let soundVolume: Float
    private let speechVolume: Float
    private let rendered = AudioRenderProgress()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var buffers: [DeviceSound: AVAudioPCMBuffer] = [:]
    private var currentRequest: AudioPlaybackRequest?
    private var currentCue: DeviceSound?
    private var synthesizer: AVSpeechSynthesizer?
    private var speechObserver: SpeechPlaybackObserver?
    /// Ordered narration candidates per language, best first.
    private var voiceCandidates: [String: [AVSpeechSynthesisVoice]] = [:]
    /// Voices iOS will not let this app capture. Rebuilt each launch, because
    /// which voices are restricted changes with the system, not with the app.
    private var unusableVoices: Set<String> = []
    /// Speech is rendered offline and played as one buffer, so it needs its own
    /// node: scheduling it on the cue player would cut a cry short.
    private var speechPlayer: AVAudioPlayerNode?
    private var speechRequest: AudioPlaybackRequest?
    /// Playback state of the rendered reading. The synthesizer's own
    /// `isSpeaking` only covers its direct output, which the retro path bypasses.
    private var speechPlaying = false
    private let retroVoice = RetroVoiceProcessor(preset: .classic)
    /// Diagnostic build: route narration through the standalone synthesizer
    /// proven audible, instead of the capture-and-effects path.
    ///
    /// Off while the effects path is being traced on device; the trace reports
    /// each stage with its measured numbers, which is the only way to tell
    /// these stages apart on a sideloaded build.
    private let plainSpeechDiagnostic = false
    private var diagnosticSynthesizer: AVSpeechSynthesizer?

    init(soundVolume: Float = 0.32, speechVolume: Float = 0.9) {
        self.soundVolume = soundVolume
        self.speechVolume = speechVolume
    }

    func activate() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                let session = AVAudioSession.sharedInstance()
                do {
                    try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                } catch {
                    Self.logger.error("Audio configuration failed: \(error.localizedDescription, privacy: .public)")
                    continuation.resume(returning: false)
                    return
                }
                session.activate(options: []) { active, error in
                    self.queue.async {
                        guard active, error == nil else {
                            Self.logger.error("Audio activation failed: \(error?.localizedDescription ?? "not activated", privacy: .public)")
                            continuation.resume(returning: false)
                            return
                        }
                        do {
                            try self.startEngine()
                            self.waitForOutput(until: .now.advanced(by: .seconds(2)), completion: continuation)
                        } catch {
                            Self.logger.error("Audio engine failed: \(error.localizedDescription, privacy: .public)")
                            self.failActivation(continuation)
                        }
                    }
                }
            }
        }
    }

    private func startEngine() throws {
        if engine == nil {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: DeviceSoundWave.sampleRate, channels: 1) else {
                throw PlaybackError.invalidFormat
            }
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            let chimes = AVAudioMixerNode()
            let chimeGain = AVAudioMixerNode()
            let speech = AVAudioPlayerNode()
            let speechGain = AVAudioMixerNode()
            engine.attach(player)
            engine.attach(chimes)
            engine.attach(chimeGain)
            engine.attach(speech)
            engine.attach(speechGain)
            try engine.connectNode(player, to: chimes, format: format)
            try engine.connectNode(chimes, to: chimeGain, format: format)
            try engine.connectNode(chimeGain, to: engine.mainMixerNode, format: format)
            // The reading joins the graph past the cue tap, so its level stays
            // independent of the chime gain the tests mute.
            try engine.connectNode(speech, to: speechGain, format: format)
            try engine.connectNode(speechGain, to: engine.mainMixerNode, format: format)
            // Observe real rendered PCM before the final gain. Tests mute that
            // gain while still proving a cue reached the live render graph.
            let progress = rendered
            try chimes.installAudioTap(onBus: 0, bufferSize: 256, format: format) { buffer, _ in
                progress.record(buffer)
            }
            chimeGain.outputVolume = soundVolume
            speechGain.outputVolume = speechVolume
            engine.mainMixerNode.outputVolume = 1
            for cue in DeviceSound.allCases {
                let samples = DeviceSoundWave.samples(for: cue)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                      let channel = buffer.floatChannelData?[0] else { throw PlaybackError.invalidFormat }
                buffer.frameLength = AVAudioFrameCount(samples.count)
                samples.withUnsafeBufferPointer { source in
                    if let base = source.baseAddress { channel.update(from: base, count: source.count) }
                }
                buffers[cue] = buffer
            }
            self.engine = engine
            self.player = player
            self.speechPlayer = speech
        }
        guard let engine, let player else { throw PlaybackError.invalidFormat }
        if !engine.isRunning {
            rendered.reset()
            engine.prepare()
            try engine.start()
            // No tone is scheduled during startup: output begins with silence.
            try player.playAudio()
            try speechPlayer?.playAudio()
        }
    }

    private func waitForOutput(until deadline: ContinuousClock.Instant, completion: CheckedContinuation<Bool, Never>) {
        if rendered.snapshot.frames > 0 {
            completion.resume(returning: true)
        } else if ContinuousClock.now >= deadline {
            Self.logger.error("Audio output did not begin rendering")
            failActivation(completion)
        } else {
            queue.asyncAfter(deadline: .now() + .milliseconds(10)) {
                self.waitForOutput(until: deadline, completion: completion)
            }
        }
    }

    private func failActivation(_ continuation: CheckedContinuation<Bool, Never>) {
        player?.stop()
        engine?.stop()
        AVAudioSession.sharedInstance().deactivate(options: [.notifyOthersOnDeactivation]) { _, _ in
            continuation.resume(returning: false)
        }
    }

    func deactivate() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.currentRequest = nil
                self.currentCue = nil
                self.player?.stop()
                self.engine?.stop()
                AVAudioSession.sharedInstance().deactivate(options: [.notifyOthersOnDeactivation]) { _, error in
                    if let error { Self.logger.error("Audio deactivation failed: \(error.localizedDescription, privacy: .public)") }
                    continuation.resume()
                }
            }
        }
    }

    func play(_ cue: DeviceSound, request: AudioPlaybackRequest) {
        queue.async {
            guard !request.isCancelled else { return }
            let interval = DexPerformance.begin("Audio Chime Start")
            defer { DexPerformance.end("Audio Chime Start", interval) }
            do {
                try self.startEngine()
                guard !request.isCancelled, let player = self.player, let buffer = self.buffers[cue] else { return }
                try self.schedule(buffer, on: player, cue: cue, request: request)
            } catch {
                Self.logger.error("Chime playback failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func playCry(dexID: Int, request: AudioPlaybackRequest, completion: @escaping @Sendable () -> Void) {
        queue.async {
            guard !request.isCancelled else { return }
            do {
                try self.startEngine()
                guard let player = self.player else { throw PlaybackError.invalidFormat }
                let buffer = try Self.cryBuffer(dexID: dexID)
                guard !request.isCancelled else { return }
                try self.schedule(buffer, on: player, request: request, completion: completion)
            } catch {
                Self.logger.error("Cry playback failed for dex \(dexID): \(error.localizedDescription, privacy: .public)")
                // A missing or unreadable asset must not prevent the entry reading.
                if !request.isCancelled { completion() }
            }
        }
    }

    /// Files are already mono 22,050 Hz PCM. Decode on the audio queue and retain
    /// only the scheduled buffer, without loading the whole catalog into memory.
    static func cryBuffer(dexID: Int, bundle: Bundle = .main) throws -> AVAudioPCMBuffer {
        guard let url = bundle.url(forResource: String(format: "pokemon-cry-%03d", dexID), withExtension: "wav") else {
            throw PlaybackError.missingCry
        }
        let file = try AVAudioFile(forReading: url)
        guard file.processingFormat.sampleRate == DeviceSoundWave.sampleRate,
              file.processingFormat.channelCount == 1,
              file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw PlaybackError.invalidFormat
        }
        try file.read(into: buffer)
        return buffer
    }

    private func schedule(_ buffer: AVAudioPCMBuffer, on player: AVAudioPlayerNode, cue: DeviceSound? = nil,
                          request: AudioPlaybackRequest, completion: (@Sendable () -> Void)? = nil) throws {
        player.stop() // Discard previous audio; keep the engine running.
        currentRequest = request
        currentCue = cue
        player.scheduleBuffer(buffer, atTime: nil, options: cue == .scan ? .loops : [], completionCallbackType: .dataPlayedBack) { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard self.currentRequest === request else { return }
                self.currentRequest = nil
                self.currentCue = nil
                if !request.isCancelled { completion?() }
            }
        }
        try player.playAudio()
    }

    func stopSound() {
        queue.async {
            self.currentRequest = nil
            self.currentCue = nil
            self.player?.stop()
        }
    }

    func speak(_ text: String, languageCode: String, request: AudioPlaybackRequest) {
        if plainSpeechDiagnostic {
            speakPlainly(text, languageCode: languageCode, request: request)
            return
        }
        queue.async {
            guard !request.isCancelled else { return }
            let interval = DexPerformance.begin("Audio Speech Startup")
            defer { DexPerformance.end("Audio Speech Startup", interval) }
            let synthesizer: AVSpeechSynthesizer
            if let existing = self.synthesizer {
                synthesizer = existing
                synthesizer.stopSpeaking(at: .immediate)
            } else {
                synthesizer = AVSpeechSynthesizer()
                synthesizer.usesApplicationAudioSession = true
                self.synthesizer = synthesizer
            }
            self.speechPlayer?.stop()
            self.speechRequest = request
            self.speechPlaying = false
            guard !request.isCancelled else { return }
            self.render(text: text, languageCode: languageCode, attempt: 0,
                        on: synthesizer, request: request)
        }
    }

    /// Diagnostic path: the shortest route from text to audible speech.
    ///
    /// Deliberately shares nothing with the retro path. Its own synthesizer on
    /// the system audio session (`usesApplicationAudioSession = false`), the
    /// system's default voice for the language rather than a chosen one, and
    /// `speak` rather than `write`, so no capture, resampling, effect chain,
    /// engine node or mixer gain of this class is involved.
    private func speakPlainly(_ text: String, languageCode: String, request: AudioPlaybackRequest) {
        queue.async {
            guard !request.isCancelled else { return }
            let synthesizer: AVSpeechSynthesizer
            if let existing = self.diagnosticSynthesizer {
                synthesizer = existing
                synthesizer.stopSpeaking(at: .immediate)
            } else {
                synthesizer = AVSpeechSynthesizer()
                self.diagnosticSynthesizer = synthesizer
            }
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = AVSpeechSynthesisVoice(language: languageCode)
            utterance.volume = 1
            guard !request.isCancelled else { return }
            let observer = SpeechPlaybackObserver(utterance: utterance, request: request)
            self.speechObserver = observer
            synthesizer.delegate = observer
            Self.logger.notice("Diagnostic plain speech: \(languageCode, privacy: .public), voice \(utterance.voice?.identifier ?? "system default", privacy: .public)")
            synthesizer.speak(utterance)
        }
    }

    /// Silence ahead of the reading, so it does not tread on the cry that
    /// confirms a scan.
    private static let speechLeadIn = 0.2
    /// How long synthesis may take before the reading is spoken plainly
    /// instead. An entry is a couple of sentences; this is generous.
    private static let renderTimeout: DispatchTimeInterval = .seconds(5)
    /// Peak amplitude below which a rendering counts as silent.
    private static let silenceFloor: Float = 0.001

    /// Narration candidates, best first: male voices ahead of the rest, and
    /// within each the smoothest quality installed. The electronic character is
    /// supplied deliberately by `RetroVoiceProcessor`, so the source should be
    /// as fluent as possible rather than as synthetic as possible.
    ///
    /// A list rather than one choice, because the best voice is also the most
    /// likely to be one iOS refuses to let this app capture.
    private static func narrationVoices(for languageCode: String) -> [AVSpeechSynthesisVoice] {
        let available = AVSpeechSynthesisVoice.speechVoices()
        let prefix = languageCode.prefix(2).lowercased()
        let sameLanguage = available.filter { $0.language.lowercased().hasPrefix(prefix) }
        guard !sameLanguage.isEmpty else {
            return [AVSpeechSynthesisVoice(language: languageCode)].compactMap { $0 }
        }
        let exact = sameLanguage.filter { $0.language.caseInsensitiveCompare(languageCode) == .orderedSame }
        let pool = exact.isEmpty ? sameLanguage : exact
        return pool.sorted { left, right in
            let leftMale = left.gender == .male, rightMale = right.gender == .male
            if leftMale != rightMale { return leftMale }
            return fluency(left) > fluency(right)
        }
    }

    /// Candidates still worth trying this launch.
    private func usableVoices(for languageCode: String) -> [AVSpeechSynthesisVoice] {
        let all = voiceCandidates[languageCode] ?? Self.narrationVoices(for: languageCode)
        voiceCandidates[languageCode] = all
        return all.filter { !unusableVoices.contains($0.identifier) }
    }

    private static func fluency(_ voice: AVSpeechSynthesisVoice) -> Int {
        switch voice.quality {
        case .premium: return 3
        case .enhanced: return 2
        default: return 1
        }
    }

    /// Rate sits just above the system default. The effect chain costs some
    /// intelligibility, but a slow reading sounded laboured rather than retro.
    private static func utterance(text: String, languageCode: String,
                                  voice: AVSpeechSynthesisVoice?) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = languageCode.hasPrefix("zh") ? 0.52 : 0.54
        // The band-pass already removes the fundamental, so lowering the pitch
        // any further only muddies a male voice.
        utterance.pitchMultiplier = 0.95
        utterance.volume = 1
        return utterance
    }

    /// Synthesis is written to buffers instead of spoken directly: the retro
    /// chain needs the whole reading before it can normalize it, and playing
    /// one finished buffer also removes the stutter of streamed synthesis.
    ///
    /// Capture is not available for every voice. iOS reports no error for the
    /// ones it withholds — it returns correctly sized silence, or never calls
    /// back at all — so both outcomes have to be treated as a failure of this
    /// voice and retried with the next, ending in a plain reading rather than
    /// in silence.
    private func render(text: String, languageCode: String, attempt index: Int,
                        on synthesizer: AVSpeechSynthesizer, request: AudioPlaybackRequest) {
        let candidates = usableVoices(for: languageCode)
        guard index < candidates.count else {
            if !candidates.isEmpty || index > 0 {
                Self.logger.error("No voice could be captured; reading without the effect chain")
            }
            request.note("无可捕获音色→普通朗读")
            speakDirectly(text: text, languageCode: languageCode,
                          voice: voiceCandidates[languageCode]?.first,
                          on: synthesizer, request: request)
            return
        }
        let voice = candidates[index]
        request.note("音色\(index + 1)/\(candidates.count) \(voice.identifier.split(separator: ".").last ?? "?")")
        let attempt = SpeechAttempt()
        synthesizer.write(Self.utterance(text: text, languageCode: languageCode, voice: voice)) { [weak self] buffer in
            guard let self, let pcm = buffer as? AVAudioPCMBuffer else { return }
            guard pcm.frameLength == 0 else {
                attempt.collector.append(pcm)
                return
            }
            // A zero-length buffer terminates synthesis for this utterance.
            guard attempt.settle() else { return }
            attempt.collector.finish()
            let rendered = attempt.collector.drain()
            self.queue.async {
                self.finishRender(rendered.samples, sourceRate: rendered.rate, voice: voice,
                                  text: text, languageCode: languageCode, attempt: index,
                                  on: synthesizer, request: request)
            }
        }
        queue.asyncAfter(deadline: .now() + Self.renderTimeout) { [weak self] in
            guard let self, attempt.settle() else { return }
            attempt.collector.finish()
            Self.logger.error("Speech synthesis did not return for \(voice.identifier, privacy: .public)")
            request.note("合成超时")
            self.retire(voice, text: text, languageCode: languageCode, attempt: index,
                        on: synthesizer, request: request)
        }
    }

    private func finishRender(_ samples: [Float], sourceRate: Double, voice: AVSpeechSynthesisVoice,
                              text: String, languageCode: String, attempt index: Int,
                              on synthesizer: AVSpeechSynthesizer, request: AudioPlaybackRequest) {
        guard !request.isCancelled, speechRequest === request else {
            request.note("请求已失效")
            return
        }
        var peak: Float = 0
        for sample in samples { peak = max(peak, abs(sample)) }
        request.note("捕获\(samples.count)样本 @\(Int(sourceRate))Hz 峰值\(String(format: "%.3f", peak))")
        guard !samples.isEmpty, peak >= Self.silenceFloor else {
            // Scheduling this would light the reading indicator and play
            // nothing, which is how this failure hid in the first place.
            Self.logger.error("\(voice.identifier, privacy: .public) rendered silence; trying another voice")
            request.note("静音→换音色")
            retire(voice, text: text, languageCode: languageCode, attempt: index,
                   on: synthesizer, request: request)
            return
        }
        playRendered(samples, sourceRate: sourceRate, request: request)
    }

    /// Drop a voice for the rest of this launch and retry with the next.
    private func retire(_ voice: AVSpeechSynthesisVoice, text: String, languageCode: String,
                        attempt index: Int, on synthesizer: AVSpeechSynthesizer,
                        request: AudioPlaybackRequest) {
        guard !request.isCancelled, speechRequest === request else { return }
        unusableVoices.insert(voice.identifier)
        // The retired voice has left the list, so the same index is the next
        // candidate rather than the one that just failed.
        render(text: text, languageCode: languageCode, attempt: index,
               on: synthesizer, request: request)
    }

    private func playRendered(_ samples: [Float], sourceRate: Double, request: AudioPlaybackRequest) {
        do {
            try startEngine()
            guard let speechPlayer,
                  let format = AVAudioFormat(standardFormatWithSampleRate: DeviceSoundWave.sampleRate, channels: 1)
            else { throw PlaybackError.invalidFormat }
            var voiced = RetroVoiceProcessor.resample(samples, from: sourceRate, to: DeviceSoundWave.sampleRate)
            var resampledPeak: Float = 0
            for sample in voiced { resampledPeak = max(resampledPeak, abs(sample)) }
            retroVoice.process(&voiced, sampleRate: DeviceSoundWave.sampleRate)
            var processedPeak: Float = 0
            for sample in voiced { processedPeak = max(processedPeak, abs(sample)) }
            request.note("重采样\(voiced.count)样本 峰值\(String(format: "%.3f", resampledPeak))→音效后\(String(format: "%.3f", processedPeak))")
            var frames = [Float](repeating: 0, count: Int(Self.speechLeadIn * DeviceSoundWave.sampleRate))
            frames.append(contentsOf: voiced)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames.count)),
                  let channel = buffer.floatChannelData?[0] else { throw PlaybackError.invalidFormat }
            buffer.frameLength = AVAudioFrameCount(frames.count)
            frames.withUnsafeBufferPointer { source in
                if let base = source.baseAddress { channel.update(from: base, count: source.count) }
            }
            guard !request.isCancelled else { return }
            speechPlayer.stop()
            speechPlaying = true
            request.reportSpeechActivity(true)
            speechPlayer.scheduleBuffer(buffer, atTime: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] in
                guard let self else { return }
                self.queue.async {
                    request.note("播放完毕")
                    guard self.speechRequest === request else { return }
                    self.speechRequest = nil
                    self.speechPlaying = false
                    request.reportSpeechActivity(false)
                }
            }
            try speechPlayer.playAudio()
            request.note("引擎\(engine?.isRunning == true ? "运行中" : "未运行") 节点\(speechPlayer.isPlaying ? "播放中" : "未播放") 增益\(String(format: "%.2f", speechVolume))")
        } catch {
            Self.logger.error("Speech playback failed: \(error.localizedDescription, privacy: .public)")
            request.note("播放异常 \(error.localizedDescription)")
            speechPlaying = false
            request.reportSpeechActivity(false)
        }
    }

    /// An utterance consumed by `write` cannot be spoken again, so the fallback
    /// builds its own.
    private func speakDirectly(text: String, languageCode: String, voice: AVSpeechSynthesisVoice?,
                               on synthesizer: AVSpeechSynthesizer, request: AudioPlaybackRequest) {
        guard !request.isCancelled else { return }
        let utterance = Self.utterance(text: text, languageCode: languageCode, voice: voice)
        utterance.volume = speechVolume
        utterance.preUtteranceDelay = Self.speechLeadIn
        let observer = SpeechPlaybackObserver(utterance: utterance, request: request)
        speechObserver = observer
        synthesizer.delegate = observer
        synthesizer.speak(utterance)
    }

    func stopSpeaking() {
        queue.async {
            self.speechRequest = nil
            self.speechPlaying = false
            self.speechPlayer?.stop()
            self.synthesizer?.stopSpeaking(at: .immediate)
            self.diagnosticSynthesizer?.stopSpeaking(at: .immediate)
        }
    }

    /// A nonblocking snapshot also waits for previously enqueued commands.
    func status() async -> Status {
        await withCheckedContinuation { continuation in
            queue.async {
                let progress = self.rendered.snapshot
                continuation.resume(returning: Status(
                    cachedSoundCount: self.buffers.count,
                    hasSpeechSynthesizer: self.synthesizer != nil || self.diagnosticSynthesizer != nil,
                    soundIsPlaying: self.currentRequest != nil && (self.player?.isPlaying ?? false),
                    speechIsSpeaking: self.speechPlaying || (self.synthesizer?.isSpeaking ?? false)
                        || (self.diagnosticSynthesizer?.isSpeaking ?? false),
                    renderedFrames: progress.frames,
                    renderedSignalFrames: progress.signalFrames,
                    outputPorts: AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue },
                    isOnMainThread: Thread.isMainThread,
                    hasSwiftTask: withUnsafeCurrentTask { $0 != nil }
                ))
            }
        }
    }

    private enum PlaybackError: Error { case invalidFormat, missingCry }

    nonisolated struct Status: Sendable {
        let cachedSoundCount: Int
        let hasSpeechSynthesizer: Bool
        let soundIsPlaying: Bool
        let speechIsSpeaking: Bool
        let renderedFrames: Int
        let renderedSignalFrames: Int
        let outputPorts: [String]
        let isOnMainThread: Bool
        let hasSwiftTask: Bool
    }
}

/// One synthesis attempt with one voice. Either the terminator arrives or the
/// deadline does; this decides which got there first, so a late callback
/// cannot schedule a reading the timeout already gave up on.
nonisolated private final class SpeechAttempt: @unchecked Sendable {
    let collector = SpeechSampleCollector()
    private let lock = NSLock()
    private var settled = false

    /// True only for the first caller.
    func settle() -> Bool {
        lock.withLock {
            if settled { return false }
            settled = true
            return true
        }
    }
}

/// Collects the buffers `AVSpeechSynthesizer.write` delivers. The callback
/// arrives on the synthesizer's own queue, so the samples are guarded and the
/// terminator is latched: a repeated zero-length buffer must not schedule the
/// same reading twice.
nonisolated private final class SpeechSampleCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var rate = DeviceSoundWave.sampleRate
    private var finished = false

    /// Stops further accumulation. True only for the first caller.
    @discardableResult
    func finish() -> Bool {
        lock.withLock {
            if finished { return false }
            finished = true
            return true
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        var chunk = [Float](repeating: 0, count: frames)
        if let channel = buffer.floatChannelData?[0] {
            for index in 0..<frames { chunk[index] = channel[index] }
        } else if let channel = buffer.int16ChannelData?[0] {
            for index in 0..<frames { chunk[index] = Float(channel[index]) / 32_768 }
        } else {
            return
        }
        lock.withLock {
            guard !finished else { return }
            rate = buffer.format.sampleRate
            samples.append(contentsOf: chunk)
        }
    }

    func drain() -> (samples: [Float], rate: Double) { lock.withLock { (samples, rate) } }
}

/// A small tap on the chime mixer confirms hardware output is running. This
/// observes only app playback; it never records microphone input.
nonisolated private final class AudioRenderProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    private var signalFrames = 0

    func record(_ buffer: AVReadOnlyAudioPCMBuffer) {
        let count = buffer.frameLength
        var hasSignal = false
        if case .float(let channel) = buffer.channelData(0) {
            for index in 0..<count where abs(channel[index]) > 0.0001 {
                hasSignal = true
                break
            }
        }
        lock.withLock {
            frames += count
            if hasSignal { signalFrames += count }
        }
    }

    func reset() { lock.withLock { frames = 0; signalFrames = 0 } }
    var snapshot: (frames: Int, signalFrames: Int) { lock.withLock { (frames, signalFrames) } }
}
