# SayIt2: mandates

SayIt2 is a minimal macOS menu bar dictation app. It exists because the previous app became
unreliable and too complicated. Read this file before changing anything; it says what the app
must stay. The code and `README.md` describe how it works.

## The guiding principle

Build the smallest app that reliably does exactly what is listed here, and nothing more.
Reliability, simplicity, and consistency come before features. It should be as dependable as
dictation in the ChatGPT desktop app.

## Mandates

0. **Never lose text.** Whatever ends a dictation (release, tap, error, timeout, dropped
   connection, expired sign-in, microphone loss, focus away, the target app quitting), the
   words recognized so far must reach the text field. Text waits for its field up to
   `text.insert_timeout` (60 s by default). Only a dictation in which nothing was recognized,
   one the user ends with Esc, text whose field did not get focus back in that time, or text
   superseded by a new dictation may end without inserting anything. Text that is not inserted
   remains available in Recent Texts.
   When redaction is enabled, unredacted text is withheld and marked if redaction fails.
1. **Small and readable.** Native Swift and AppKit. No layers of abstraction. One file per
   concern. A protocol, service, or helper type needs at least two real users. The whole app is about 4,000 lines of Swift (plus `Resources/dashboard.html` and `Resources/observability.js`); keep it near that.
2. **No tests.** No test files, test targets, test tooling, or test harnesses in the repository.
   The user tests by hand. Verify a change by building it and, where needed, by a one-off check
   outside the repository that is deleted afterwards.
3. **No feature creep.** Do not add a feature, setting, or option that is not listed below
   without asking first. Do not keep something only because an earlier version had it.
4. **Delete over patch.** When an approach stops being used, remove its code, comments, and
   documentation in the same change. No dead code, no compatibility shims, no leftovers.
5. **Settings live in one text file.** No native AppKit settings window. All settings are stored
   in `~/.config/sayit2/config`, explained in its template, editable through the local browser
   dashboard (**Settings…** in the menu) or directly in the file, and apply on the next dictation.
6. **Silent and private.** No sounds. No audio history. Only two actions write to the clipboard:
   picking an item in the Recent Texts menu and clicking Copy on that entry in the dashboard.
   SayIt2 never reads the clipboard or uses it for insertion or failure recovery. Usage data
   (durations, counts, provider, model, target app bundle ID) is written locally under
   `~/.local/share/sayit2/`. Transcript text is written only when `telemetry.transcripts = true`
   is set in the config, into the local logs (`~/.local/share/sayit2/telemetry.sqlite`).
   Telemetry never leaves the Mac: there is no exporter and no telemetry network call.
   The text of the last 100 dictations is kept in `~/.local/share/sayit2/recent.json` (0600)
   for the recent texts, until cleared in the dashboard.
   Never write keys or personal data anywhere but the config file, SayIt2's ChatGPT sign-in
   file (`~/.config/sayit2/chatgpt.json`), and `~/.local/share/sayit2/`.
7. **Keep the docs true.** A change in behaviour updates this file and `README.md`
   in the same commit.
8. **Every build is versioned, and releases are tested first.** Bump `VERSION` for each build
   handed to the user. Builds are signed with the Developer ID certificate and notarized.
   Releases follow `scripts/release.sh`: `rc` installs a release candidate, the user tries it,
   and only then `publish` releases that tested `rc` build (requiring `rc` for that commit first).
   Never publish without the user's go-ahead.

## Features (the contract)

**App**
- Menu bar app only: no window, no Dock icon. No launch at login.
- Targets macOS 26+ (macOS 26 and 27 only), so system SQLite 3.51+ functions such as `median()` and `percentile_cont()` are always available.
- Menu: version and build, status or hint line, provider choice (each provider with its selected
  model, such as Deepgram Nova-3; ChatGPT only while signed in), Recent Texts (the last 10 dictations' text, newest first,
  shown only when there is one; picking one copies it to the clipboard; Show All… opens the
  dashboard's Recent tab), Dashboard…, Settings…, permission shortcuts only while a permission is missing, Check for Updates…,
  Quit. When a daily check finds a newer release, "Update to SayIt2 X.Y.Z…" appears at the top
  of the menu. The menu bar icon does not change and no window pops up on its own.
- Installed from a notarized DMG on GitHub releases; updates through Sparkle, signed with the
  update key in the login Keychain (Sparkle account `sayit2`).
- Telemetry without an SDK: `Telemetry.swift` (spans, derived metric samples, logs),
  `TelemetryStore.swift` (the SQLite database and read-only queries), and `Usage.swift`, all
  local; see Telemetry and usage records below.

**Hotkey**
- Right Option is the only shortcut. Hold to dictate, release to finish. Double-tap for
  hands-free, tap once more to finish. Timings follow ChatGPT's desktop app: 100 ms to confirm
  a hold, 400 ms between the taps of a double-tap. Hold-mode releases wait for
  `hotkey.release_debounce_ms` (100 ms by default, 0 to disable) before ending the recording so
  brief key bounces do not split a dictation, keeping the 200 ms post-release mic tail unchanged.
  The microphone starts opening on key-down.
  Opening audio stays in memory until the gesture is confirmed; an unconfirmed tap or Option
  shortcut discards it without contacting a transcription provider. The recording pill and
  menu bar bars appear only once the microphone delivers real sound: on a microphone that was
  off, after the silence it starts with.
- Another key pressed with Right Option (an Option symbol) cancels silently if nothing was
  recognized yet; otherwise the dictation finishes and inserts its text.
- No time limit on a dictation.
- Esc while recording (held or hands-free) ends the dictation at once and inserts nothing,
  even if words were recognized. Esc is only observed, not consumed: the app in front still
  receives it. After recording has stopped, Esc does nothing.
- Never capture, consume, or repurpose any other key, including Enter.

**Providers**
- ChatGPT streaming, with SayIt2's own ChatGPT sign-in, which can be a different account from
  the ChatGPT app's. It is started from the dashboard's Settings with ChatGPT's browser sign-in
  (the OAuth flow codex uses: PKCE, the browser returns to `localhost:1455`) and kept in
  `~/.config/sayit2/chatgpt.json` (mode 0600, the access and refresh tokens only). SayIt2
  renews it only when the token has expired or the server rejects it, one renewal at a time
  (refresh tokens are single use), and saves the renewed tokens. The dashboard shows the
  account's email and plan and offers Switch account and Sign out.
- ChatGPT's dictation usage limit ends the dictation without retrying, with the message
  "ChatGPT dictation limit reached". Any error the server marks not retryable is not retried.
- Deepgram Nova-3 streaming, with its API key and every parameter in the config file.
  `interim_results=true` (needed for live words) and `smart_format=true` by default.
- ElevenLabs Scribe streaming, defaulting to `scribe_v3_live`, with its key and options in
  the config file. Sends raw PCM16 16 kHz mono in 100 ms chunks. Manual commits are the
  default; provider-side VAD and turn prediction are optional commit strategies, not ways
  to end a dictation. A missing edit falls back to the original. Redaction mode hides raw
  partials and skips raw provider logs. If redaction fails, it inserts a marker instead of
  unredacted text. Metadata is not typed.
- After a dictation the microphone stays open for `mic.keep_open_seconds` (30 by default, 0 to
  disable) so the next dictation records its first word; an unconfirmed tap keeps it open for
  at most 0.5 s, for a double-tap. Audio captured in that time is discarded, never sent or
  stored. The orange microphone indicator stays on meanwhile.
- Microphone: the system default. If it is lost mid-dictation, recording switches to the current
  system default without a message. Only real problems, such as a muted microphone, are shown.
- Audio formats match the working reference apps: ChatGPT PCM16 48 kHz mono, Base64 in JSON;
  Deepgram PCM16 16 kHz mono, binary frames. macOS delivers the capture at that rate.
- Microphone handling follows the ChatGPT and Claude apps: input-only capture, a fallback to
  the system default, a device lost mid-dictation replaced without ending the dictation, a
  health watch (no audio: recover; only zeros: tell the user). Audio is sent as captured: no noise suppression, gain or
  echo cancellation (see the measured facts).
- English and Persian, detected automatically unless the provider settings constrain the language.

**Text**
- While speaking, the live words are shown only in the pill. Nothing touches the text field.
  Brief ElevenLabs interim contractions are held in the preview, without changing the text
  the provider returned or the fallback text.
- When done, the provider's final text is inserted once and wins over the live text. SayIt2
  preserves punctuation and does not perform local text replacements. Server-side editing is
  separate and labeled in the provider settings.
- Vocabulary hints are one shared list in Settings → General (`vocabulary.hint`, one word
  or phrase per line). Only models with supported vocabulary APIs receive it: Deepgram Nova-3
  and older keyword-capable models, and ElevenLabs Scribe v3 Live and v2 Realtime. ChatGPT
  gets no hints. Hints are never applied locally, and per-provider hint entries are ignored.
- On stop, ChatGPT waits for `transcript.final` and session close; Deepgram sends `CloseStream`
  and waits for final results followed by `Metadata`; ElevenLabs asks for a final commit and
  waits for `committed_transcript` and any enabled edit or redaction. The final commit is
  topped up with silence to Scribe's 0.3 s minimum, and a rejected final commit ends the
  dictation with the words recognized so far instead of a retry. Scribe automatic modes
  also allow a short drain for a racing segment. A missing final has a bounded wait and uses
  the best available text as an error fallback, never as a confirmed final.
- Insertion uses Unicode key events, never the clipboard, and goes to the text field that had
  focus when dictation started. If focus is elsewhere, it waits until that field is back. If
  that field no longer exists, it inserts into whatever field of the app has focus. If the
  target app quit, it waits for that app to be opened again and to finish launching. Every
  wait ends after `text.insert_timeout` seconds; then the text is discarded with a short
  message in the pill. Text is not queued: starting another dictation discards text still
  waiting for its field. Text that becomes ready while a newer dictation is still recording
  or being transcribed (after a slow replay, for example) is inserted if its field has focus,
  and otherwise waits for it until the newer dictation's text is ready.
- If a dictation fails, SayIt2 still attempts to insert the best text received. A failure,
  focus wait, timeout, or superseded insertion never changes the clipboard.
- Every dictation with text is kept in the recent texts: inserted, failed, discarded, or
  cancelled with Esc (the words shown when Esc was pressed).

**Look**
- The pill: black, just above the Dock, with five white bars that follow the voice and the live
  words beside them. It grows upward up to four lines and always keeps the newest words visible.
  Persian is drawn in Vazirmatn, right to left.
- Menu bar icon: monochrome `Si²` mark at rest, four bars that move with the voice while
  recording, never red.
- No animations or controls beyond these.

**Reliability**
- Retries replay buffered audio and must never lose or duplicate text. After an ElevenLabs
  automatic commit, a dropped connection ends the dictation with recognized text instead of
  replaying audio without a dependable boundary.
- Connection failures, timeouts, expired sign-ins, and microphone loss always return the app to
  a clean idle state with a short message in the pill.
- A lost connection that is retried shows "Connection lost, reconnecting" while recording. If
  the audio is still being sent again at release, the pill says about how long catching up
  takes. ChatGPT confirms text only at the end of a session, so a drop replays the whole
  dictation at 3.2x.

**Telemetry and usage records**
- One SQLite database in the system library, `~/.local/share/sayit2/telemetry.sqlite`, rows kept
  90 days and logs capped at the newest 200,000 rows (pruned at launch and hourly while
  running): OpenTelemetry-shaped `spans`, `span_events`, and `logs` (hex IDs, nanosecond times,
  attributes as JSON), and Prometheus-style `samples` (metric name, labels, value, and the trace
  as exemplar), with the views `sessions` (one row per dictation), `streams` (one per
  connection), and `series`. Anyone can query it with `sqlite3`.
- Daily usage in `~/.local/share/sayit2/usage_stats.json` (per day, by model, language, hour,
  trigger, and app; never pruned).
- Providers and models are listed once, in `Provider` (`Config.swift`), each with an identifier
  and a display name. The config, logs, telemetry, and usage keys (`provider/model`, such as
  `deepgram/nova-3`) hold identifiers; the menu and the dashboard show display names, which the
  dashboard reads from the app (`catalog.js`). A model outside the list shows its identifier.
- **Dashboard…** and **Settings…** in the menu start a loopback-only HTTP server
  (`Dashboard.swift`, on `127.0.0.1` with per-launch token, Host, and Origin checks) serving
  `Resources/dashboard.html` with four tabs: Stats (live `usage_stats.json`), Recent (all kept
  texts with time, provider, and outcome, a Copy button each, and Clear, through `GET recent`,
  `POST recent/copy`, and `POST recent/clear`), Observability, and
  Settings (`~/.config/sayit2/config` editing and the ChatGPT sign-in, through
  `POST chatgpt/sign-in` and `POST chatgpt/sign-out`), in the default browser.
- The Observability tab (`Resources/observability.js`, charts by the vendored uPlot 1.6.32, MIT)
  reads the database through `POST query`, which runs one read-only statement (an authorizer
  refuses writes, ATTACH, and PRAGMA; queries stop after 5 s). Pages: Overview (takeaways naming
  the best group per category, golden signal cards, scorecard), Latency, Traffic, Errors,
  Saturation, Accuracy (rewrites, rewrite size, input and noise, and a breakdown of any signal
  across a second dimension), Traces (search, waterfall, milestones, attributes, logs), Metrics
  (aggregate a metric by a label, with exemplar traces), and SQL. Every page filters by
  provider and time range and compares by provider, model, microphone type, noise level, or
  language. Groups need 5 samples to be ranked; differences under 5% tie.
- Instrumentation covers each dictation end to end under one trace: `sayit2.dictation` (root,
  including start failures and microphone milestones), `sayit2.stream` (per provider attempt,
  with HTTP status, WebSocket close code, handshake time, time to first text from the first
  audio sent, and replayed audio), `sayit2.auth.renew` (ChatGPT OAuth refresh), and
  `sayit2.insert` (text insertion and focus wait). The root also records the streaming signals
  research on streaming recognition recommends watching client side: release to final text,
  the largest send backlog, how much the final text differs from the live text at release,
  and input peak, loudness, clipping, and dropouts. It also records how a recording starts:
  the time from the key press to the app handling it, to the first captured sample, and to
  audio that is no longer silent (below -90 dBFS), with the loudness of each of the first
  fifty 10 ms stretches, whether the microphone was still open from the dictation before,
  when the pill appeared, and whether speech was already under way when the audio went live
  (an estimate of a cut first word). Rewrites are counted the same way for every
  provider: each time the shown text changes words it already showed (case and punctuation
  ignored), with the words changed, the largest rewrite, and sizes of 1, 2 to 3, and 4 or more
  words. Noise is estimated from per-buffer loudness: background is the quietest 10% of the
  audio, speech the loudest 10%; the gap gives low (30 dB or more), moderate (20 to 30), or
  high noise, or weak input when speech is below -50 dBFS. These bands are rough, not
  calibrated. Microphones are recorded by type only, never by name. Logs carry trace context
  and severity levels; metric samples and usage are derived from ended spans in one table.
- Telemetry must never block, delay, or fail a dictation.

## Out of scope

Local transcription models, batch transcription, app-side voice activity detection, more shortcuts, Enter handling, other Escape handling, native AppKit settings screens, customization beyond
the config file, audio history (transcript text is opt-in only via `telemetry.transcripts`), launch at login, automated tests, sounds.

## Measured facts the code relies on

Measured with synthetic speech and one public-domain Persian clip, not a real voice.

- ChatGPT stream: PCM16 48 kHz mono, Base64 in JSON. One session ran 12.4 minutes of continuous
  audio and returned the complete final 0.6 s after close; `session_ttl_ms` acts as an idle
  timeout, not a cap. Replaying 140 s at 8.5x failed with no final; 2x to 3.2x worked, so
  replays are capped near 3.2x.
- ChatGPT model: no dictation request or response names one. The feature flags sent to the
  ChatGPT app named `gpt-realtime-whisper-dictation-chatgpt-ev3` for streaming dictation, so
  telemetry and usage label ChatGPT sessions `realtime-whisper`. That the server uses it
  is inferred.
- Deepgram: `linear16` 16 kHz mono binary frames. `interim_results=false` (the default) gives
  no live text. `language=multi` with hints `en` and `fa` detected both. Finals sometimes miss
  words at stretch boundaries, not repeatable run to run. Replays run at about 1.3x real time.
- Both servers answer WebSocket pings while a receive is pending (used for liveness).
- The ChatGPT server once ended a sign-in five days before the token's own expiry, which is why
  SayIt2 renews it.
- Microphone capture uses AVCaptureSession (input only), like the browser engines the ChatGPT
  and Claude apps record with. AVAudioEngine also drives the output side; with Bluetooth
  headphones as speaker and microphone it kept reporting configuration changes and recorded
  0 s of audio. AVCaptureSession delivered audio after 0.06 s on the same headset, already in
  the wire format (48 or 16 kHz mono PCM16).
- Like Claude's app, a microphone unplugged mid-dictation is replaced by the system default and
  recording continues, and SayIt2 watches microphone health as Claude's app does.
- Apple's voice isolation effect (`AUSoundIsolation`) removed 45 to 49 dB of synthetic noise and
  left clean synthetic speech intact, but on real room noise from a Bluetooth headset ChatGPT
  invented text from the processed audio (2 of 6 recordings, with or without added gain) and
  from none of 5 raw recordings. A user dictation with it produced unrelated text. Removed.
- The built-in microphone, started from off, delivers its first sample 50 to 110 ms after the
  start call, then fades to exact silence for about 110 ms and fades back in: usable audio
  begins 230 to 280 ms after the key press, whatever the capture API, sample rate, or session
  reuse (16 of 16 starts, and 5 each per variant). Started while another capture session has
  the device running, it delivers sound from 40 to 52 ms with no silence. The device stops
  with the last session: a 0.3 s gap brings the silence back. This is why the microphone
  stays open after a dictation.
- Recording from Bluetooth headphones' microphone puts them in call mode (playback drops from
  44.1 kHz until recording ends). Expected for every app.
- Retries: a replay can produce live text and still fail again, so the reconnect count per
  dictation (at most three) is never reset; otherwise a failing dictation looped forever.
- When the account's dictation allowance is used up, the ChatGPT server ends the session with
  a fatal `codex_dictation_usage_limit_reached` error marked not retryable, then refuses new
  connections with HTTP 403 and an empty body. Seen on a free plan account; the server gives no
  reset time, and the Codex usage endpoint does not report this limit.
- Scribe answers a commit with less than 0.3 s of uncommitted audio with `commit_throttled`
  ("You need at least 0.3s of uncommitted audio before committing") and closes the session
  with code 1000. Padding frames count toward it. Seen from 2026-12-01 on a 0.18 s dictation
  and on a second commit sent after an empty `committed_transcript`; replaying the same audio
  failed the same way on every retry. Commits under 0.3 s were accepted before that date.
- OpenAI's sign-in page accepts codex's client id and `localhost:1455` redirect with any
  `originator`; SayIt2 sends `codex_cli_rs`. Port 1455 is shared with `codex login`.

## Tried and rejected

Do not bring these back without the user asking.

| Approach | Why it was dropped |
| --- | --- |
| Typing live into the text field with corrections | Visible backspacing and garbled text; replaced by one insertion at the end |
| Checking the cursor position before corrections | Misfired in terminals such as Ghostty and glued corrections onto words ("badter") |
| Putting back words Deepgram's final text skipped | The user prefers Deepgram's final text as is |
| Stripping punctuation from ChatGPT text | The user wants text exactly as the provider returns it |
| Deepgram key in the Keychain, set through a dialog | Replaced by the config file, which holds every setting |
| Pill under the notch at the top of the screen | Moved to the bottom, above the Dock |
| Red menu bar icon while recording | The icon stays black |
| Auto-stop at 4 min 45 s for ChatGPT | Measured: sessions run past 5 minutes; stopping cut off speech |
| Abandoning text after 2 minutes, or when dictating in another app | Lost text; replaced by a configurable wait (60 s default) and discarding only when a new dictation starts |
| Typing into whatever field has focus instead of the original one | The user wants text only in the field where dictation started |
| Replaying audio at 8.5x after a ChatGPT reconnect | ChatGPT's recognizer failed on long replays; capped at 3.2x |
| A dot on the menu bar icon for an available update | Did not read as "new version"; updates show only in the menu |
| Noise suppression (Apple voice isolation) and gain control | Made ChatGPT invent text from background noise |
| AVAudioEngine for microphone capture | Recorded nothing from Bluetooth headphones; replaced by AVCaptureSession |
| Clipboard and paste for insertion | Unicode key events reach every app tried and leave the clipboard alone |
| Using the ChatGPT app's or codex's sign-in | Tied SayIt2 to that account and its dictation limit; SayIt2 owns its sign-in, which can be another account |

## Working in this repository

- No pull requests. Commit in a worktree, then push the commits straight to `main` as a
  fast-forward. Never open a PR in this repository.
- Build: `bash scripts/build-app.sh` (add `--notarize` for a build to hand over). Release:
  `bash scripts/release.sh rc`, then `bash scripts/release.sh publish` after the user's approval. Builds use
  `xcrun`; the other Swift toolchain on PATH fails against the current SDK.
- Launch the installed build through Finder or `open`, never by running the binary directly.
- Signing identity and notary profile come from environment variables; never store them,
  keys, or personal data in the repository.
- No em dashes in code, comments, docs, or commit messages.
