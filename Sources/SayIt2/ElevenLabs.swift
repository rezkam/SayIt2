import Foundation

/// Scribe sends a base commit first, then optional timestamps and text transformations.
@MainActor
final class ElevenLabsStream: Transcriber {
    private struct Segment {
        let original: String
        let receivedAt = Date()
        var covered: Int?
        var replacement: String?
    }

    private let config: Config
    private let previousText: String
    private var initialContext = ""
    private var keytermLibrary: [String] = []
    private var ready = false
    private var automatic = false
    private var replacementEvent: String?
    private var segments: [Segment] = []
    private var partial = ""
    private var sent = 0
    private var lastCommit = 0
    private var wireSent = 0        // bytes on the wire, including padding; Scribe counts these
    private var wireCommitted = 0   // wireSent at the last commit this client sent
    private var pendingCommit: Int?
    private var rollingTimeout: Task<Void, Never>?
    private var retryCommit: Task<Void, Never>?
    private var finishRetried = false
    private var nextRollingCommit = Date.distantPast
    private var turnProbability = 0.0
    private var finishing = false
    private var stopCommitSent = false
    private var deadline: Task<Void, Never>?
    private var settle: Task<Void, Never>?
    private var ended = false
    private var sawCommit = false
    private var missedRedaction = false
    private var redacting: Bool { replacementEvent == "redacted_transcript" }
    override var isReady: Bool { ready }
    override var acceptsAudio: Bool { automatic || pendingCommit == nil }

    init(config: Config, previousText: String) {
        self.config = config
        self.previousText = String(previousText.suffix(49))
    }

    override func request() throws -> URLRequest {
        let options = config.parameters(for: .elevenlabs)
        func value(_ name: String) -> String? { options.first { $0.name == name }?.value }
        func enabled(_ name: String) -> Bool { value(name)?.lowercased() == "true" }
        func invalid(_ message: String) -> Problem { Problem(message: message, retryable: false, errorType: "invalid_config") }
        let strategy = value("commit_strategy") ?? "manual"
        let edit = value("transcript_edit")
        let redact = value("entity_redaction") != nil
        let diarize = enabled("diarize")
        let inferNames = enabled("infer_speaker_names")
        let model = value("model_id")
        let hints = config.vocabularyHints
        var keyterms: [String] = []
        keytermLibrary = []
        if model == "scribe_v3_live" || model == "scribe_v2_realtime" {
            if hints.count <= 50, hints.reduce(0, { $0 + $1.count }) <= 1000 {
                keyterms = hints
            } else if model == "scribe_v3_live", hints.count <= 10_000,
                      hints.allSatisfy({ $0.count <= 50 }), hints.reduce(0, { $0 + $1.utf8.count }) <= 2_000_000 {
                keytermLibrary = hints
            } else {
                throw invalid("Shorten the shared vocabulary for the selected ElevenLabs model")
            }
        }
        initialContext = previousText.isEmpty ? (value("previous_text") ?? "") : previousText
        guard ["manual", "vad", "turn_prediction"].contains(strategy), (edit?.count ?? 0) <= 2000 else {
            throw invalid("Check the ElevenLabs commit strategy and editing instruction")
        }
        if edit != nil, redact || value("entity_detection") != nil {
            throw invalid("ElevenLabs editing cannot be combined with entity detection or redaction")
        }
        if enabled("filter_background_audio"), enabled("include_timestamps") || diarize {
            throw invalid("ElevenLabs background filtering cannot be combined with timestamps or speaker labels")
        }
        if inferNames, !diarize || redact {
            throw invalid("ElevenLabs speaker names need speaker labels and no redaction")
        }
        if model == "scribe_v2_realtime", strategy == "turn_prediction" || enabled("multilang_mode") || diarize {
            throw invalid("Selected \(Provider.elevenlabs.name) options require \(Provider.elevenlabs.modelName("scribe_v3_live"))")
        }
        if let interval = value("keepalive_interval_ms"), !(Int(interval).map { (500...10000).contains($0) } ?? false) {
            throw invalid("ElevenLabs keepalive interval must be 500 to 10,000 ms")
        }
        if let seconds = value("vad_silence_threshold_secs"), !(Double(seconds).map { (0.192...3).contains($0) } ?? false) {
            throw invalid("ElevenLabs VAD silence threshold must be 0.192 to 3 seconds")
        }
        automatic = strategy != "manual"
        span?.setAttribute(key: "sayit2.stream.commit_strategy", value: strategy)
        replacementEvent = redact ? "redacted_transcript" : edit != nil ? "edited_transcript" : nil
        let query = options.filter { !["previous_text", "token"].contains($0.name) } +
            keyterms.map { URLQueryItem(name: "keyterms", value: $0) }
        if redact { logTranscripts = false }
        var url = URLComponents(string: config.url(for: .elevenlabs))
        url?.queryItems = query
        let encodedQuery = url?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        url?.percentEncodedQuery = encodedQuery
        guard let endpoint = url?.url, let key = config.key(for: .elevenlabs) else { throw invalid("Check the ElevenLabs key in Settings") }
        var request = URLRequest(url: endpoint)
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        return request
    }

    override func send(audio: Data) {
        let first = sent == 0
        sent += audio.count
        var frame = audio
        if frame.count < Provider.elevenlabs.frameBytes {
            frame.append(Data(count: Provider.elevenlabs.frameBytes - frame.count))
        }
        let uncommitted = sent - lastCommit
        let commit = !automatic && pendingCommit == nil && Date() >= nextRollingCommit &&
            (uncommitted >= 28 * 32000 || (uncommitted >= 20 * 32000 && turnProbability >= 0.9))
        if commit {
            // Do not send the next segment's audio until this byte boundary is confirmed.
            pendingCommit = sent
            rollingTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self else { return }
                self.end(Problem(message: "ElevenLabs did not confirm a segment", errorType: "segment_timeout"))
            }
        }
        sendChunk(frame, commit: commit, first: first)
    }

    private func sendChunk(_ audio: Data, commit: Bool, first: Bool = false) {
        var message: [String: Any] = ["message_type": "input_audio_chunk", "sample_rate": 16000,
                                      "audio_base_64": audio.base64EncodedString(), "commit": commit]
        if first {
            if !initialContext.isEmpty { message["previous_text"] = initialContext }
            if !keytermLibrary.isEmpty { message["keyterm_library"] = keytermLibrary }
        }
        guard let json = try? JSONSerialization.data(withJSONObject: message) else { return }
        send(.string(String(decoding: json, as: UTF8.self)))
        wireSent += audio.count
        if commit { wireCommitted = wireSent }
    }

    /// Scribe rejects a commit with less than 0.3 s of uncommitted audio (`commit_throttled`)
    /// and closes the session, so a final commit is topped up with silence. In automatic mode the
    /// server commits on its own and its boundary is unknown, so a full 0.3 s is added.
    private func commitFinal() {
        let minimum = 3 * Provider.elevenlabs.frameBytes
        var uncommitted = automatic ? 0 : wireSent - wireCommitted
        while uncommitted < minimum {
            sendChunk(Data(count: Provider.elevenlabs.frameBytes), commit: false)
            uncommitted += Provider.elevenlabs.frameBytes
        }
        sendChunk(Data(), commit: true)
    }

    override func finish() {
        finishing = true
        span?.addEvent(name: "finish_requested")
        if sent == 0 { return end(nil) }
        requestStopCommit()
        deadline = Task { [weak self] in
            let limit = self?.replacementEvent == nil ? 8 : 13
            try? await Task.sleep(for: .seconds(limit))
            guard !Task.isCancelled, let self else { return }
            let missingFinal = !self.stopCommitSent || self.pendingCommit != nil || !self.partial.isEmpty
            self.end(missingFinal ? Problem(message: "ElevenLabs did not confirm the final text", retryable: false, errorType: "finish_timeout") : nil)
        }
        finishIfDrained()
    }

    private func requestStopCommit() {
        guard finishing, !stopCommitSent, pendingCommit == nil else { return }
        stopCommitSent = true
        if lastCommit < sent {
            pendingCommit = sent
            commitFinal()
        }
    }

    private func finishIfDrained() {
        guard stopCommitSent, pendingCommit == nil, partial.isEmpty else { return }
        if !automatic, segments.isEmpty { return end(nil) }
        guard settle == nil else { return }
        // Edits can follow the base commit. In automatic mode, another segment can also
        // cross the stop request; Scribe has no separate end-of-stream event.
        let delay = automatic ? 1.5 : 0
        let editDelay = segments.first.map { max(0, 5 - Date().timeIntervalSince($0.receivedAt)) } ?? 0
        settle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(delay, editDelay)))
            guard !Task.isCancelled, let self else { return }
            self.settle = nil
            self.flush()
            if self.pendingCommit == nil, self.partial.isEmpty, self.segments.isEmpty { self.end(nil) }
            else { self.finishIfDrained() }
        }
    }

    private func retryStopCommit() {
        guard finishing, pendingCommit != nil, !finishRetried else { return }
        finishRetried = true
        retryCommit = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self, self.pendingCommit != nil else { return }
            self.commitFinal()
        }
    }

    override func received(_ message: [String: Any]) {
        let type = message["message_type"] as? String ?? ""
        let raw = message["text"] as? String ?? ""
        let text = raw.allSatisfy(\.isWhitespace) ? "" : raw
        switch type {
        case "session_started":
            ready = true
            if let id = message["session_id"] as? String, !id.isEmpty {
                span?.setAttribute(key: "sayit2.provider.session_id", value: id)
            }
            span?.addEvent(name: "session_started")
        case "partial_transcript":
            // Empty keepalives do not supersede the last recognized words.
            if !text.isEmpty {
                settle?.cancel()
                settle = nil
                partial = text
                if automatic, stopCommitSent, pendingCommit == nil, !finishRetried {
                    pendingCommit = sent
                    retryStopCommit()
                }
            }
            turnProbability = message["turn_probability"] as? Double ?? 0
        case "committed_transcript":
            if text.isEmpty, !partial.isEmpty {
                // An empty commit cannot confirm words, or release their audio for replay.
                // Ask once more; after a second empty answer, keep the live words as the fallback.
                if finishing, finishRetried {
                    return end(Problem(message: "ElevenLabs did not confirm the final text", retryable: false, errorType: "finish_timeout"))
                }
                retryStopCommit()
                return
            }
            settle?.cancel()
            settle = nil
            rollingTimeout?.cancel()
            retryCommit?.cancel()
            // Once automatic text is committed, the connection is no longer replayable.
            // Release delivered audio rather than retaining it for the whole dictation.
            if !text.isEmpty { sawCommit = true }
            let covered: Int? = automatic ? (sawCommit ? sent : 0) : pendingCommit
            if let boundary = pendingCommit {
                if !automatic { lastCommit = boundary }
                pendingCommit = nil
            }
            if covered == nil {
                // An unsolicited commit has no known audio boundary. Do not replay it.
                segments.append(Segment(original: text))
                partial = ""
                return end(Problem(message: "ElevenLabs committed audio unexpectedly", retryable: false, errorType: "unsolicited_commit"))
            }
            segments.append(Segment(original: text, covered: covered))
            partial = ""
            turnProbability = 0
            requestStopCommit()
        case "edited_transcript", "redacted_transcript":
            if type == replacementEvent {
                let candidates = segments.indices.filter { segments[$0].replacement == nil }
                let index = candidates.first { segments[$0].original == text }
                    ?? candidates.first { segments[$0].original.split(whereSeparator: \.isWhitespace) == text.split(whereSeparator: \.isWhitespace) }
                if let index {
                    segments[index].replacement = message[type == "edited_transcript" ? "edited_text" : "redacted_text"] as? String
                }
            }
        case "committed_transcript_with_timestamps", "diarized_transcript", "speakers_merged", "speaker_names", "committed_transcript_entities": break
        case "commit_throttled":
            span?.addEvent(name: "commit_throttled")
            Telemetry.event("ElevenLabs commit throttled", severity: .warn, span: span)
            if finishing, stopCommitSent {
                // Scribe closes the session after this, and replaying the same audio repeats it.
                // End here so the words recognized so far are kept instead of retried away.
                return end(Problem(message: "ElevenLabs did not confirm the final text", retryable: false, errorType: "commit_throttled"))
            }
            rollingTimeout?.cancel()
            pendingCommit = nil
            nextRollingCommit = Date().addingTimeInterval(1.2)
            requestStopCommit()
        case "warning":
            let detail = (message["warning"] as? String ?? message["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let note = String(detail.prefix(240))
            span?.addEvent(name: "provider_warning", attributes: note.isEmpty ? [:] : ["message": .string(note)])
            Telemetry.event("ElevenLabs warning\(note.isEmpty ? "" : ": \(note)")", severity: .warn, span: span)
            return
        case "auth_error", "quota_exceeded", "unaccepted_terms", "invalid_request", "input_error", "chunk_size_exceeded":
            return fail(type, detail: message["error"] as? String, retryable: false)
        case "insufficient_audio_activity":
            return fail(type, detail: message["error"] as? String, retryable: false)
        case "rate_limited", "queue_overflow", "resource_exhausted", "transcriber_error", "session_time_limit_exceeded", "error":
            return fail(type, detail: message["error"] as? String, retryable: true)
        default:
            if type.hasSuffix("_error") || message["error"] != nil {
                let code = type.isEmpty ? "provider_error" : type
                let retryable = !["auth", "invalid", "quota", "terms"].contains { code.contains($0) }
                let detail = message["error"] as? String ?? (message["error"] as? [String: Any])?["message"] as? String ?? message["message"] as? String
                return fail(code, detail: detail, retryable: retryable)
            }
            return
        }
        flush()
        finishIfDrained()
    }

    private func flush(force: Bool = false) {
        while let segment = segments.first,
              force || (segment.covered != nil && (segment.original.isEmpty || replacementEvent == nil ||
                  segment.replacement != nil || Date().timeIntervalSince(segment.receivedAt) >= 5)) {
            segments.removeFirst()
            let withheld = redacting && !segment.original.isEmpty && segment.replacement == nil
            if withheld { missedRedaction = true }
            let output = segment.replacement ?? (withheld ? "[redaction unavailable]" : segment.original)
            onFinal?(output, segment.covered ?? lastCommit)
        }
        let live = redacting
            ? segments.map { $0.replacement ?? ($0.original.isEmpty ? "" : "[redacting…]") } + (partial.isEmpty ? [] : ["[redacting…]"])
            : segments.map { $0.replacement ?? $0.original } + [partial]
        onInterim?(live.filter { !$0.isEmpty }.joined(separator: " "))
    }

    override func end(_ problem: Problem?) {
        guard !ended else { return }
        ended = true
        deadline?.cancel()
        settle?.cancel()
        rollingTimeout?.cancel()
        retryCommit?.cancel()
        flush(force: true)
        var problem = problem
        if redacting, !partial.isEmpty {
            missedRedaction = true
            onFinal?("[redaction unavailable]", lastCommit)
            onInterim?("")
        }
        if missedRedaction { problem = Problem(message: "ElevenLabs redaction unavailable", retryable: false, errorType: "redaction_unavailable") }
        // Scribe does not document an exact automatic-commit audio byte offset. Replaying
        // after a committed segment could insert it twice, so keep recognized text and stop.
        if automatic, sawCommit { problem?.retryable = false }
        super.end(problem)
    }

    private func fail(_ type: String, detail: String?, retryable: Bool) {
        let note = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        Telemetry.event("ElevenLabs error (\(type))\(note.isEmpty ? "" : ": \(String(note.prefix(160)))")", severity: .error, span: span)
        let message = switch type {
        case "auth_error": "Check the ElevenLabs key in Settings"
        case "quota_exceeded": "ElevenLabs quota exceeded"
        case "unaccepted_terms": "Accept the Scribe terms in ElevenLabs"
        case "insufficient_audio_activity": "ElevenLabs ended the stream after silence"
        case "invalid_request", "input_error", "chunk_size_exceeded": "ElevenLabs rejected the config or audio"
        case "rate_limited": "ElevenLabs rate limited"
        default: "ElevenLabs connection interrupted"
        }
        end(Problem(message: message, retryable: retryable, errorType: type))
    }

    override func closed(status: Int, closeCode: Int, reason: String?) -> Problem {
        switch status {
        case 401, 403: return Problem(message: "Check the ElevenLabs key in Settings", retryable: false, errorType: "auth_error")
        case 402: return Problem(message: "ElevenLabs quota exceeded", retryable: false, errorType: "quota_exceeded")
        case 400, 422: return Problem(message: "ElevenLabs rejected the config", retryable: false, errorType: "invalid_request")
        case 429: return Problem(message: "ElevenLabs rate limited", errorType: "rate_limited")
        case 500...599: return Problem(message: "ElevenLabs server error", errorType: "server_error")
        default: break
        }
        switch closeCode {
        case 1002, 1003, 1008: return Problem(message: "ElevenLabs rejected the stream", retryable: false, errorType: "ws_\(closeCode)")
        case 1009: return Problem(message: "ElevenLabs audio chunk too large", retryable: false, errorType: "ws_1009")
        default: return Problem(message: "ElevenLabs connection lost", errorType: closeCode > 0 ? "ws_\(closeCode)" : "connection_lost")
        }
    }
}
