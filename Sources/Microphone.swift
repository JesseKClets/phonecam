import AVFoundation

/// Sends the microphone as 16-bit mono at 48 kHz in chunks of about 10 ms.
final class Microphone {
    /// Called on a private queue.
    var onPCM: ((Data) -> Void)?
    /// Called on the main queue.
    var onError: ((String?) -> Void)?

    private let queue = DispatchQueue(label: "phonecam.mic", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var running = false
    private var observers: [NSObjectProtocol] = []
    #if targetEnvironment(simulator)
    private var timer: DispatchSourceTimer?
    private var phase = 0.0
    #endif

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
            self?.queue.async {
                guard let self, self.running, note.object as? AVAudioEngine === self.engine else { return }
                self.restart()
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            guard AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self?.queue.async { if let self, self.running { self.restart() } }
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func setRunning(_ on: Bool) {
        queue.async { [weak self] in
            guard let self, on != self.running else { return }
            self.running = on
            if on { self.restart() } else { self.tearDown() }
        }
    }

    private func tearDown() {
        #if targetEnvironment(simulator)
        timer?.cancel()
        timer = nil
        #else
        guard let engine else { return }
        engine.stop()
        self.engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    #if targetEnvironment(simulator)
    /// The simulator has no dependable microphone, so it plays a 440 Hz tone.
    private func restart() {
        tearDown()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            var samples = [Int16](repeating: 0, count: 480)
            for index in samples.indices {
                samples[index] = Int16(sin(self.phase) * 12000)
                self.phase += 2 * .pi * 440 / 48000
            }
            self.onPCM?(samples.withUnsafeBytes { Data($0) })
        }
        timer.resume()
        self.timer = timer
    }
    #else
    private func restart() {
        engine?.stop()
        engine = nil
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .videoRecording, options: [.mixWithOthers, .defaultToSpeaker])
            try? session.setPreferredSampleRate(48000)
            try? session.setPreferredIOBufferDuration(0.01)
            try session.setActive(true)

            let engine = AVAudioEngine()
            let input = engine.inputNode
            let hardware = input.outputFormat(forBus: 0)
            guard hardware.sampleRate > 0, hardware.channelCount > 0,
                  let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hardware.sampleRate, channels: 1, interleaved: false),
                  let wire = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 1, interleaved: true),
                  let converter = AVAudioConverter(from: mono, to: wire)
            else { throw NSError(domain: "PhoneCam", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone found"]) }

            let sink = AVAudioSinkNode { [weak self] _, frames, list -> OSStatus in
                // Keep the first channel only.
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
                guard let first = buffers.first, let source = first.mData else { return noErr }
                let bytes = Data(bytes: source, count: min(Int(first.mDataByteSize), Int(frames) * 4))
                self?.queue.async { self?.convert(bytes, from: mono, with: converter, to: wire) }
                return noErr
            }
            engine.attach(sink)
            engine.connect(input, to: sink, format: hardware)
            engine.prepare()
            try engine.start()
            self.engine = engine
            report(nil)
        } catch {
            report("Microphone: \(error.localizedDescription)")
        }
    }

    private func convert(_ bytes: Data, from mono: AVAudioFormat, with converter: AVAudioConverter, to wire: AVAudioFormat) {
        let frames = AVAudioFrameCount(bytes.count / 4)
        guard running, frames > 0, let source = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: frames) else { return }
        source.frameLength = frames
        bytes.withUnsafeBytes { raw in
            source.floatChannelData![0].update(from: raw.bindMemory(to: Float.self).baseAddress!, count: Int(frames))
        }
        let capacity = AVAudioFrameCount(Double(frames) * wire.sampleRate / mono.sampleRate) + 32
        guard let target = AVAudioPCMBuffer(pcmFormat: wire, frameCapacity: capacity) else { return }
        var used = false
        var error: NSError?
        converter.convert(to: target, error: &error) { _, status in
            if used { status.pointee = .noDataNow; return nil }
            used = true
            status.pointee = .haveData
            return source
        }
        guard error == nil, target.frameLength > 0 else { return }
        onPCM?(Data(bytes: target.int16ChannelData![0], count: Int(target.frameLength) * 2))
    }
    #endif

    private func report(_ message: String?) {
        DispatchQueue.main.async { [weak self] in self?.onError?(message) }
    }
}
