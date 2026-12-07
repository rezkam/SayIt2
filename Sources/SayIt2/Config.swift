import Foundation

/// Something went wrong in a way worth telling the user about.
struct Problem: Error {
    let message: String
    var retryable = true
    var errorType: String? = nil
    /// The ChatGPT sign-in was rejected as expired; renewing it may fix this.
    var renewLogin = false
}

/// A transcription model: `id` goes to the provider, the logs, and the usage keys; `name` is shown.
struct Model {
    let id: String, name: String
}

/// The one list of providers and their models. `id` is what the config, the logs, the telemetry,
/// and the usage keys hold; `name` is what the menu and the dashboard show.
enum Provider: String, CaseIterable {
    case chatgpt, deepgram, elevenlabs

    var id: String { rawValue }
    var name: String {
        switch self {
        case .chatgpt: "ChatGPT"
        case .deepgram: "Deepgram"
        case .elevenlabs: "ElevenLabs"
        }
    }
    /// The models Settings offers, the default first. ChatGPT's stream takes no model: its
    /// identifier is short for the one the ChatGPT app's feature flags gave for streaming
    /// dictation, and only labels telemetry and usage.
    var models: [Model] {
        switch self {
        case .chatgpt: [Model(id: "realtime-whisper", name: "Realtime-Whisper")]
        case .deepgram: [Model(id: "nova-3", name: "Nova-3"), Model(id: "nova-3-medical", name: "Nova-3 Medical"),
                         Model(id: "nova-3-pharma", name: "Nova-3 Pharma")]
        case .elevenlabs: [Model(id: "scribe_v3_live", name: "Scribe v3 Live"), Model(id: "scribe_v2_realtime", name: "Scribe v2 Realtime")]
        }
    }
    var defaultModel: String { models[0].id }
    /// The name to show for a model; a model not listed above shows its identifier.
    func modelName(_ id: String) -> String { models.first { $0.id == id }?.name ?? id }
    /// The providers and models as JSON, for the dashboard.
    static var catalog: [[String: Any]] {
        allCases.map { provider in
            ["id": provider.id, "name": provider.name, "modelKey": "\(provider.id).\(provider.modelParameter)",
             "models": provider.models.map { ["id": $0.id, "name": $0.name] }]
        }
    }
    var modelParameter: String { self == .elevenlabs ? "model_id" : "model" }
    var defaultURL: String {
        switch self {
        case .chatgpt: ""
        case .deepgram: "wss://api.deepgram.com/v1/listen"
        case .elevenlabs: "wss://api.elevenlabs.io/v1/speech-to-text/realtime"
        }
    }
    var fixedParameters: [String: String] {
        switch self {
        case .chatgpt: [:]
        case .deepgram: ["encoding": "linear16", "sample_rate": "16000", "channels": "1"]
        case .elevenlabs: ["audio_format": "pcm_16000", "sample_rate": "16000", "channels": "1"]
        }
    }
    /// Wire sample rate: the rates the reference apps were captured using.
    var sampleRate: Double { self == .chatgpt ? 48000 : 16000 }
    /// Bytes per audio message: 2,048 samples for ChatGPT, 100 ms for Deepgram and ElevenLabs.
    var frameBytes: Int { self == .chatgpt ? 4096 : 3200 }
    /// Most audio messages sent per 40 ms tick, which caps how fast a replay after a reconnect
    /// runs. ChatGPT's recognizer gave up on a long replay at 8.5x real time and kept up at 3.2x.
    var framesPerTick: Int {
        switch self {
        case .chatgpt: 3
        case .deepgram: 8
        case .elevenlabs: 1
        }
    }
}

/// All settings, read from the plain text file ~/.config/sayit2/config before every dictation.
struct Config {
    var provider = Provider.chatgpt
    private var keys: [Provider: String] = [:]
    private var urls: [Provider: String] = [:]
    private var options: [Provider: [URLQueryItem]] = [:]

    func key(for provider: Provider) -> String? { keys[provider] }
    func url(for provider: Provider) -> String { urls[provider] ?? provider.defaultURL }
    var missingKeyHint: String? {
        guard provider != .chatgpt, key(for: provider) == nil else { return nil }
        return "Add the \(provider.name) key in Settings"
    }
    func model(for provider: Provider) -> String {
        options[provider]?.first { $0.name == provider.modelParameter }?.value ?? provider.defaultModel
    }
    func parameters(for provider: Provider) -> [URLQueryItem] {
        var items = options[provider] ?? []
        if !items.contains(where: { $0.name == provider.modelParameter }) {
            items.append(URLQueryItem(name: provider.modelParameter, value: provider.defaultModel))
        }
        items += provider.fixedParameters.sorted { $0.key < $1.key }.compactMap { name, value in
            if provider == .elevenlabs, name != "audio_format" { return nil }
            return URLQueryItem(name: name, value: value)
        }
        return items
    }
    private(set) var vocabularyHints: [String] = []

    /// When true, raw provider messages and final transcripts are written to the local logs.
    var telemetryTranscripts = false
    /// Seconds finished text waits for its text field to have focus again before it is discarded.
    var insertTimeout: TimeInterval = 60
    /// Seconds a hold-mode Right Option release must last before ending the recording.
    var releaseDebounce: TimeInterval = 0.1
    /// Seconds the microphone stays open after a dictation, so the next one starts without delay.
    var micKeepOpen: TimeInterval = 30

    static let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/sayit2/config")

    /// Reads the file, creating it with every option listed if it does not exist yet.
    static func load() -> Config {
        if !FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: file.path, contents: Data(template.utf8), attributes: [.posixPermissions: 0o600])
        }
        return parse((try? String(contentsOf: file, encoding: .utf8)) ?? "")
    }

    static func parse(_ text: String) -> Config {
        var config = Config()
        for (key, value) in entries(text) {
            if key == "provider" {
                config.provider = Provider(rawValue: value) ?? config.provider
            } else if key == "vocabulary.hint", !value.isEmpty {
                config.vocabularyHints.append(value)
            } else if key == "text.insert_timeout" {
                if let seconds = TimeInterval(value), seconds > 0 { config.insertTimeout = seconds }
            } else if key == "hotkey.release_debounce_ms" {
                if let ms = TimeInterval(value), (0...1000).contains(ms) { config.releaseDebounce = ms / 1000 }
            } else if key == "mic.keep_open_seconds" {
                if let seconds = TimeInterval(value), (0...600).contains(seconds) { config.micKeepOpen = seconds }
            } else if key == "telemetry.transcripts" {
                config.telemetryTranscripts = value.lowercased() == "true"
            } else if let dot = key.firstIndex(of: "."), let provider = Provider(rawValue: String(key[..<dot])), provider != .chatgpt {
                // Reserve native hint parameters so custom options cannot bypass the shared list.
                if ["deepgram.keyterm", "deepgram.keywords", "elevenlabs.keyterms", "elevenlabs.keyterm_library"].contains(key) { continue }
                let name = String(key[key.index(after: dot)...])
                if name == "api_key" {
                    config.keys[provider] = value.isEmpty ? nil : value
                } else if name == "url" {
                    if provider == .deepgram, !value.isEmpty { config.urls[provider] = value }
                } else if !value.isEmpty, provider.fixedParameters[name] == nil {
                    config.options[provider, default: []].append(URLQueryItem(name: name, value: value))
                }
            }
        }
        return config
    }

    /// All active `key = value` pairs in the config file, creating it from the template if missing.
    static func allEntries() -> [[String]] {
        _ = load()
        return entries((try? String(contentsOf: file, encoding: .utf8)) ?? "").map { [$0.key, $0.value] }
    }

    static func set(_ key: String, to value: String) -> Bool { update([key: [value]]) }

    /// Updates each key in `changes` in place (an empty array removes its active lines), keeping
    /// comments and unrelated keys intact. Returns false without writing if the file cannot be read.
    static func update(_ changes: [String: [String]]) -> Bool {
        _ = load()
        let target = file.resolvingSymlinksInPath()
        guard let text = try? String(contentsOf: target, encoding: .utf8) else { return false }
        var lines = text.components(separatedBy: "\n")
        for key in changes.keys.sorted() {
            let k = key.trimmingCharacters(in: .whitespaces)
            guard !k.isEmpty, !k.hasPrefix("#"), !k.contains("="), !k.contains(where: \.isNewline) else { continue }
            let values = (changes[key] ?? [])
                .map { $0.components(separatedBy: .newlines).joined().trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let index = lines.firstIndex { entries($0).first?.key == k }
            lines.removeAll { entries($0).first?.key == k }
            guard !values.isEmpty else { continue }
            let pos = index ?? (lines.last == "" ? lines.count - 1 : lines.count)
            lines.insert(contentsOf: values.map { "\(k) = \($0)" }, at: pos)
        }
        let temp = target.deletingLastPathComponent().appendingPathComponent(".config.\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: Data(lines.joined(separator: "\n").utf8), attributes: [.posixPermissions: 0o600]),
              rename(temp.path, target.path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            return false
        }
        return true
    }

    /// `key = value` pairs, skipping blank lines and lines that start with `#`.
    private static func entries(_ text: String) -> [(key: String, value: String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 && !parts[0].hasPrefix("#") ? (parts[0], parts[1]) : nil
        }
    }

    private static let template = """
    # SayIt2 settings. Saved changes apply to the next dictation.
    # Lines starting with # are ignored.

    # Which service transcribes: chatgpt, deepgram, or elevenlabs. The menu bar menu changes this line.
    provider = chatgpt

    # ---------- ChatGPT ----------
    # Uses SayIt2's own ChatGPT sign-in: Settings, ChatGPT account. The menu offers
    # ChatGPT only while signed in. This stream does not receive vocabulary hints.

    # ---------- Shared vocabulary hints ----------
    # One word or phrase per line. Sent only to models with supported vocabulary APIs.
    # Provider limits and charges may apply.
    # vocabulary.hint = example term

    # ---------- Typing ----------
    # The text is typed only into the field where the dictation started. If focus is elsewhere
    # when the text is ready, it waits this many seconds for that field, then the text is
    # discarded. Starting another dictation also discards text that is still waiting.
    text.insert_timeout = 60

    # ---------- Hotkey ----------
    # Milliseconds a hold-mode Right Option release must last before ending the recording.
    # Filters brief key bounces without splitting a dictation. Set 0 to disable.
    hotkey.release_debounce_ms = 100

    # ---------- Microphone ----------
    # Seconds the microphone stays open after a dictation. A microphone that was off records
    # silence for its first quarter second or so, which cuts off the first word; one that is
    # still open records at once. Audio captured in this time is discarded. The orange
    # microphone indicator stays on, and Bluetooth headphones stay in call mode. Set 0 to disable.
    mic.keep_open_seconds = 30

    # ---------- Deepgram ----------
    deepgram.api_key =

    # Server. Regional servers take the same key and keep processing in that region:
    # wss://api.eu.deepgram.com/v1/listen, wss://api.au.deepgram.com/v1/listen,
    # wss://api.in.deepgram.com/v1/listen
    deepgram.url = wss://api.deepgram.com/v1/listen

    # Every other deepgram.* line is sent to Deepgram as a query parameter of its
    # live streaming API. Remove the leading # to use one.
    # Reference: https://developers.deepgram.com/reference/speech-to-text/listen-streaming
    # If Deepgram refuses a value, the pill says "Deepgram rejected the config".

    # \(Provider.deepgram.defaultModel) is the general model. Also: \(Provider.deepgram.models.dropFirst().map(\.id).joined(separator: ", ")).
    # A misspelled name is refused. Flux models are not supported: they use a different
    # endpoint and protocol.
    deepgram.model = \(Provider.deepgram.defaultModel)
    # multi detects the language as you speak (English, Persian and 53 others).
    # Or set one language, for example en or fa.
    deepgram.language = multi
    # Languages to expect, one line each. Only used with language = multi, where they
    # bias detection without restricting it. A code multi does not support is refused.
    deepgram.language_hint = en
    deepgram.language_hint = fa
    # Live text while you speak. With false, text only appears in finished chunks.
    deepgram.interim_results = true
    # Milliseconds of silence that end a phrase. Deepgram's default is 10.
    deepgram.endpointing = 300

    # Formatting. Without any of these, Deepgram returns plain lowercase text.
    # Punctuation, capitals, and formatted numbers and dates. Includes punctuate,
    # so do not enable both:
    deepgram.smart_format = true
    # Punctuation and capitals only:
    # deepgram.punctuate = true
    # Numbers as digits:
    # deepgram.numerals = true
    # Spoken commands such as "comma" and "new line" (needs punctuate):
    # deepgram.dictation = true
    # deepgram.profanity_filter = true

    # Replace one term with another:
    # deepgram.replace = say it:SayIt
    # deepgram.search = phrase

    # Privacy.
    # Remove sensitive values: true, pci, numbers, aggressive_numbers, ssn
    # deepgram.redact = pci
    # deepgram.redact_usage = true
    # Opt out of Deepgram's model improvement program:
    # deepgram.mip_opt_out = true

    # Other.
    # deepgram.detect_entities = true
    # deepgram.utterance_end_ms = 1000
    # deepgram.vad_events = true
    # deepgram.tag = sayit2
    # deepgram.extra = key:value
    # deepgram.version = latest

    # Set by SayIt2 to match the audio it sends, and ignored here:
    # encoding = linear16, sample_rate = 16000, channels = 1.
    # Not useful for typing dictation: callback, callback_method, multichannel,
    # diarize_model (speaker labels).

    # ---------- ElevenLabs ----------
    elevenlabs.api_key =
    # Default: \(Provider.elevenlabs.defaultModel). Older realtime models may not support every option.
    # elevenlabs.model_id = \(Provider.elevenlabs.defaultModel)
    # Automatic language detection if unset. With a primary language, repeat
    # secondary_languages to restrict recognition. Multilingual mode (v3 Live)
    # is for switching languages mid-dictation, not just selecting one language.
    # elevenlabs.language_code = en
    # elevenlabs.secondary_languages = fa
    # elevenlabs.multilang_mode = true
    # elevenlabs.include_language_detection = true
    # Optional first-chunk context sent to ElevenLabs. Keep it under 50 characters.
    # elevenlabs.previous_text = example context
    # elevenlabs.no_verbatim = true
    # Defaults to manual. Also accepts vad and turn_prediction. If an automatic stream
    # disconnects after recognizing a committed segment, it inserts its text without replay.
    # elevenlabs.commit_strategy = manual
    # elevenlabs.vad_threshold = 0.4
    # elevenlabs.vad_silence_threshold_secs = 1.5
    # elevenlabs.min_speech_duration_ms = 100
    # elevenlabs.min_silence_duration_ms = 100
    # Background filtering cannot be combined with timestamps or speaker labels.
    # elevenlabs.filter_background_audio = true
    # elevenlabs.include_timestamps = true
    # elevenlabs.diarize = true
    # Speaker names require diarize=true and cannot be combined with redaction.
    # elevenlabs.infer_speaker_names = true
    # Editing cannot be combined with entity detection or redaction.
    # elevenlabs.transcript_edit = Write dates in ISO 8601 format
    # elevenlabs.entity_detection = all
    # elevenlabs.entity_redaction = pii
    # elevenlabs.entity_redaction_mode = enumerated_entity_type
    # elevenlabs.keepalive_interval_ms = 1000
    # Other elevenlabs.* settings are passed as query options. The server URL and audio
    # format (16 kHz mono PCM) are fixed.

    # ---------- Telemetry ----------
    # When true, the exact provider messages and the final text are written to
    # the logs in ~/.local/share/sayit2/telemetry.sqlite for debugging; off by default.
    # telemetry.transcripts = false
    # Traces, metrics, and logs always stay on this Mac; the dashboard's Observability tab reads them.

    """
}
