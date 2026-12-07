import AVFoundation

/// Microphone capture, delivered as mono PCM16 at the provider's rate, with a health watch that
/// keeps the recording going when the device misbehaves.
///
/// This follows how the ChatGPT and Claude apps record through their browser engine: input-only
/// capture (AVCaptureSession here; AVAudioEngine also drives the output side and recorded nothing
/// from Bluetooth headphones), a fallback to the system default, and a watch on whether the
/// microphone is live, silent, or lost. Audio is sent as captured: Apple's voice isolation made
/// the recognizers invent text from background noise.
final class Mic: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    /// PCM bytes plus a 0...1 voice level, on the main queue.
    var onAudio: ((Data, Float) -> Void)? {
        didSet {
            guard let onAudio, !openingAudio.isEmpty else { return }
            let data = openingAudio
            openingAudio = Data()
            onAudio(data, openingLevel)
        }
    }
    private var openingAudio = Data()  // held locally until the hotkey gesture is confirmed
    private var openingLevel: Float = 0
    /// A problem the user should know about, such as a muted microphone, on the main queue.
    var onNotice: ((String) -> Void)?
    /// The audio is real sound: the silence a microphone delivers while it starts is over. On
    /// the main queue.
    var onLive: (() -> Void)?
    private(set) var isLive = false
    /// The microphone stopped working and nothing could replace it, on the main queue.
    var onInterrupted: (() -> Void)?
    /// The dictation span to attach mic logs and events to.
    var span: Span? {
        didSet {
            guard let span, let inUse else { return }
            let kind = Self.kind(of: inUse)
            span.setAttribute(key: "sayit2.mic.type", value: kind)
            Telemetry.event("recording from the \(kind) microphone", span: span)
        }
    }

    private let session = AVCaptureSession()
    /// Once the session runs, it is only touched on this queue: starting or stopping it while
    /// another thread changes its inputs raises an exception that ends the app.
    private let queue = DispatchQueue(label: "sayit2.microphone")
    private var observers: [NSObjectProtocol] = []
    private var pendingStart: DispatchWorkItem?
    /// The microphone left running after its dictation, its audio discarded, so that a dictation
    /// soon after starts on a running device: a stopped built-in microphone delivers about
    /// 0.2 s of silence when it starts. On the main queue.
    nonisolated(unsafe) private static var kept: Mic?
    private var release: DispatchWorkItem?
    private var warm = false   // started while a kept microphone was delivering sound
    /// The microphone recording, or about to after a recovery. On the main queue, for the
    /// disconnect notice.
    private var inUse: AVCaptureDevice?
    // Health, on the main queue.
    private var started = Date()
    private var lastAudio: Date?
    private var silentSince: Date?
    private var warnedSilent = false
    private var recoveries = 0
    private var interrupted = false
    // Input quality for the dictation span, on the main queue.
    private var peak: Int32 = 0
    private var clipped = 0
    private var samples = 0
    private var energy: Double = 0
    private var dropouts = 0
    /// How many buffers had each loudness, in 1 dB steps from 0 down to -120 dBFS, to estimate
    /// background noise (the quietest buffers) and speech level (the loudest) afterwards.
    private var loudness = [Int](repeating: 0, count: 121)
    /// When the previous buffer should have ended, on `queue`, to notice audio the device dropped.
    private var expectedNext: CMTime?
    // The start of the recording, for the dictation span: when the key went down and when the
    // audio began (system uptime), and how loud each of the first fifty 10 ms stretches was.
    private var keyDown: TimeInterval = 0
    private var openedAt: TimeInterval = 0
    private var firstSampleAt: TimeInterval?
    private var firstBufferAt: TimeInterval?
    private var liveAt: TimeInterval?
    private var opening: [Float] = []   // dBFS, on the main queue
    // The 10 ms stretch being measured, on `queue`.
    private var stretchSize = 160
    private var stretchFill = 0
    private var stretchEnergy: Float = 0
    private var stretchesLeft = 50

    /// Records from the system default microphone. `keyDown` is when the key was pressed.
    func start(sampleRate: Double, keyDown: TimeInterval) throws {
        self.keyDown = keyDown
        warm = Mic.kept?.isLive == true
        openedAt = ProcessInfo.processInfo.systemUptime
        stretchSize = Int(sampleRate / 100)
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw Problem(message: "Allow microphone access", retryable: false, errorType: "mic_permission")
        }
        guard let device = AVCaptureDevice.default(for: .audio) else {
            throw Problem(message: "No microphone", retryable: false, errorType: "no_microphone")
        }
        try use(device)
        inUse = device
        let output = AVCaptureAudioDataOutput()
        // macOS delivers exactly the wire format: the provider's rate, mono, 16-bit.
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            throw Problem(message: "Microphone unavailable", retryable: false, errorType: "mic_unavailable")
        }
        session.addOutput(output)
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .AVCaptureDeviceWasDisconnected, object: nil, queue: .main) { [weak self] note in
                guard let self, note.object as? AVCaptureDevice == self.inUse else { return }
                self.recover(because: "Microphone disconnected")
            },
            center.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: .main) { [weak self] _ in
                self?.recover(because: "Microphone stopped")
            },
        ]
        started = Date()
        let start = DispatchWorkItem { [session] in session.startRunning() }
        pendingStart = start
        queue.async(execute: start)  // can take a moment; keep the main thread free
    }

    /// Ends the recording. The microphone stays open for `keepOpen` seconds for a dictation
    /// that follows; what it captures meanwhile is discarded.
    func stop(keepOpen: TimeInterval) {
        guard !observers.isEmpty else { return }
        pendingStart?.cancel()
        pendingStart = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        openingAudio = Data()
        if keepOpen > 0 {
            if Mic.kept !== self { Mic.kept?.shutDown() }
            Mic.kept = self
            let release = DispatchWorkItem { [self] in shutDown() }
            self.release = release
            DispatchQueue.main.asyncAfter(deadline: .now() + keepOpen, execute: release)
        } else {
            shutDown()
        }
        guard samples > 0 else { return }
        // Level and clipping, as research on streaming recognition suggests: clipped or silent
        // input explains bad text better than any provider metric.
        span?.setAttribute(key: "sayit2.audio.peak_dbfs", value: 20 * log10(max(Double(peak), 1) / 32768))
        span?.setAttribute(key: "sayit2.audio.rms_dbfs", value: 10 * log10(max(energy / Double(samples), 1e-10)))
        span?.setAttribute(key: "sayit2.audio.clipped_ratio", value: Double(clipped) / Double(samples))
        span?.setAttribute(key: "sayit2.audio.dropouts", value: dropouts)
        let floor = loudness(at: 0.1), speech = loudness(at: 0.9), snr = speech - floor
        if let firstSampleAt, let firstBufferAt {
            // What a dictation loses at its start: the time from the key press to the first
            // sample, plus how long the device then delivers silence (below -90 dBFS, which no
            // room is) before it is live for good.
            let liveAfter = Double((opening.lastIndex { $0 < -90 } ?? -1) + 1) / 100
            span?.setAttribute(key: "sayit2.mic.start.event_delay_seconds", value: openedAt - keyDown)
            span?.setAttribute(key: "sayit2.mic.start.first_sample_seconds", value: firstSampleAt - keyDown)
            span?.setAttribute(key: "sayit2.mic.start.first_buffer_seconds", value: firstBufferAt - keyDown)
            span?.setAttribute(key: "sayit2.mic.start.live_seconds", value: firstSampleAt - keyDown + liveAfter)
            span?.setAttribute(key: "sayit2.audio.opening.muted_seconds", value: Double(opening.filter { $0 < -90 }.count) / 100)
            span?.setAttribute(key: "sayit2.audio.opening.live_after_seconds", value: liveAfter)
            span?.setAttribute(key: "sayit2.audio.opening.levels_dbfs", value: opening.map { String(Int($0.rounded())) }.joined(separator: " "))
            span?.setAttribute(key: "sayit2.mic.start.warm", value: warm)
            if let liveAt { span?.setAttribute(key: "sayit2.mic.start.pill_seconds", value: liveAt - keyDown) }
            // Speech already under way when the audio went live means its beginning was not
            // recorded: the 50 ms after the fade-in are well above the background. An estimate.
            let from = Int(liveAfter * 100) + 2
            if opening.count >= from + 5 {
                let early = Double(opening[from..<from + 5].reduce(0, +)) / 5
                span?.setAttribute(key: "sayit2.audio.opening.speech_at_start", value: early - loudness(at: 0.1, audible: true) >= 15)
            }
        }
        span?.setAttribute(key: "sayit2.audio.noise_floor_dbfs", value: floor)
        span?.setAttribute(key: "sayit2.audio.speech_dbfs", value: speech)
        span?.setAttribute(key: "sayit2.audio.snr_db", value: snr)
        // Rough bands for comparing recognition across rooms; not a calibrated measurement.
        span?.setAttribute(key: "sayit2.audio.noise", value: speech < -50 ? "weak_input" : snr >= 30 ? "low" : snr >= 20 ? "moderate" : "high")
    }

    private func shutDown() {
        release?.cancel()
        release = nil
        if Mic.kept === self { Mic.kept = nil }
        queue.async { [session] in session.stopRunning() }
    }

    /// The loudness below which `fraction` of the buffers fall, in dBFS.
    /// `audible` leaves out the silence a starting microphone delivers.
    private func loudness(at fraction: Double, audible: Bool = false) -> Double {
        let last = audible ? 90 : loudness.count - 1
        let total = loudness[...last].reduce(0, +)
        var seen = 0
        for bin in stride(from: last, through: 0, by: -1) {
            seen += loudness[bin]
            if Double(seen) >= fraction * Double(total) { return -Double(bin) }
        }
        return 0
    }

    /// Called regularly while recording. Lost means no audio for a while (3 s to get going at
    /// first, for Bluetooth headsets); silent means only exact zeros, such as a muted device.
    func checkHealth() {
        guard !observers.isEmpty, !interrupted else { return }
        let now = Date()
        if now.timeIntervalSince(lastAudio ?? started) > (lastAudio == nil ? 3 : 2) {
            recover(because: "Microphone not responding")
        } else if let silentSince, now.timeIntervalSince(silentSince) > 2, !warnedSilent {
            warnedSilent = true
            span?.addEvent(name: "mic_silent")
            Telemetry.event("microphone silent", severity: .warn, span: span)
            onNotice?("Microphone is muted or silent")
        }
    }

    /// The kind of device, for the log (device names are left out of it).
    private static func kind(of device: AVCaptureDevice) -> String {
        switch device.transportType {
        case Int32(bitPattern: kAudioDeviceTransportTypeBuiltIn): "built-in"
        case Int32(bitPattern: kAudioDeviceTransportTypeBluetooth), Int32(bitPattern: kAudioDeviceTransportTypeBluetoothLE): "Bluetooth"
        case Int32(bitPattern: kAudioDeviceTransportTypeUSB): "USB"
        default: "other"
        }
    }

    /// The session's own view of its microphone, on `queue`.
    private var current: AVCaptureDevice? { (session.inputs.first as? AVCaptureDeviceInput)?.device }

    private func use(_ device: AVCaptureDevice) throws {
        let unavailable = Problem(message: "Microphone unavailable", retryable: false, errorType: "mic_unavailable")
        // Open the new microphone first: if it cannot be opened, the one in use stays.
        guard let input = try? AVCaptureDeviceInput(device: device) else { throw unavailable }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.inputs.forEach(session.removeInput)
        guard session.canAddInput(input) else { throw unavailable }
        session.addInput(input)
    }

    /// Keeps recording: moves to the system default, or restarts the same device if it is the
    /// default. Gives up after two attempts in one dictation.
    private func recover(because reason: String) {
        guard !observers.isEmpty, !interrupted else { return }
        guard recoveries < 2 else {
            interrupted = true
            span?.addEvent(name: "mic_interrupted", attributes: ["reason": .string(reason)])
            Telemetry.event("microphone lost after \(self.recoveries) recoveries: \(reason)", severity: .error, span: span)
            onInterrupted?()
            return
        }
        recoveries += 1
        span?.setAttribute(key: "sayit2.mic.recoveries", value: recoveries)
        span?.addEvent(name: "mic_recovery", attributes: ["reason": .string(reason), "attempt": .int(recoveries)])
        Telemetry.event("\(reason), recovery \(self.recoveries)", severity: .warn, span: span)
        let fallback = AVCaptureDevice.default(for: .audio)
        inUse = fallback ?? inUse
        started = Date()
        lastAudio = nil
        let activeSpan = span
        queue.async { [self] in
            session.stopRunning()
            expectedNext = nil   // the gap while switching is not a dropout
            if let fallback, fallback != current, (try? use(fallback)) != nil {
                let kind = Self.kind(of: fallback)
                activeSpan?.setAttribute(key: "sayit2.mic.type", value: kind)
                Telemetry.event("switched to the system default: \(kind)", severity: .warn, span: activeSpan)
            }
            session.startRunning()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var pcm = Data(count: CMBlockBufferGetDataLength(block))
        guard !pcm.isEmpty, pcm.withUnsafeMutableBytes({ bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
        }) == kCMBlockBufferNoErr else { return }
        var energy: Float = 0
        var silent = true
        var peak: Int32 = 0
        var clipped = 0
        var stretches: [Float] = []
        pcm.withUnsafeBytes { bytes in
            for sample in bytes.bindMemory(to: Int16.self) {
                if sample != 0 { silent = false }
                let magnitude = abs(Int32(sample))
                peak = max(peak, magnitude)
                if magnitude >= 32767 { clipped += 1 }
                let value = Float(sample) / 32768
                energy += value * value
                guard stretchesLeft > 0 else { continue }
                stretchEnergy += value * value
                stretchFill += 1
                if stretchFill == stretchSize {
                    stretches.append(10 * log10(max(stretchEnergy / Float(stretchSize), 1e-12)))
                    stretchEnergy = 0
                    stretchFill = 0
                    stretchesLeft -= 1
                }
            }
        }
        // A buffer that starts well after the previous one ended means the device dropped audio.
        let start = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        var dropped = false
        if let expected = expectedNext, start.isValid, duration.isValid,
           CMTimeGetSeconds(start - expected) > CMTimeGetSeconds(duration) {
            dropped = true
        }
        expectedNext = start.isValid && duration.isValid ? start + duration : nil
        let count = pcm.count / 2
        let decibels = 10 * log10(max(energy / Float(count), 1e-10))
        let level = min(max((decibels + 55) / 40, 0), 1)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.observers.isEmpty else { return }
            self.lastAudio = Date()
            if self.firstBufferAt == nil, start.isValid {
                self.firstSampleAt = CMTimeGetSeconds(start)   // the host clock, the same as system uptime
                self.firstBufferAt = ProcessInfo.processInfo.systemUptime
                Mic.kept?.shutDown()   // this recording keeps the device running from here
            }
            self.opening += stretches
            // Live on a running device at once; otherwise once sound follows the starting
            // silence, or 0.1 s passed without any. After 0.5 s in any case (a muted microphone).
            if !self.isLive, self.warm || self.opening.count >= 50
                || (self.opening.last ?? -120) >= -90 && (self.opening.count >= 10 || self.opening.contains { $0 < -90 }) {
                self.isLive = true
                self.liveAt = ProcessInfo.processInfo.systemUptime
                self.onLive?()
            }
            self.silentSince = silent ? (self.silentSince ?? Date()) : nil
            self.peak = max(self.peak, peak)
            self.clipped += clipped
            self.samples += count
            self.energy += Double(energy)
            if dropped { self.dropouts += 1 }
            self.loudness[min(max(Int(-decibels.rounded()), 0), 120)] += 1
            if let onAudio = self.onAudio {
                onAudio(pcm, level)
            } else {
                self.openingAudio.append(pcm)
                self.openingLevel = level
            }
        }
    }
}
