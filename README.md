# SayIt2

A minimal macOS menu bar dictation app. Hold Right Option and speak as soon as the pill
appears above the Dock. That means the microphone is recording real sound (one that was off
starts with a moment of silence), even if the provider is still connecting. Your words appear in the pill and are inserted when you stop.
No window, no sounds. Your clipboard stays unchanged unless you pick a Recent Texts menu item or click Copy in the dashboard.

- **Hold** Right Option to dictate, release to finish.
- **Double-tap** Right Option for hands-free, tap once more to finish.
- **Esc** while recording cancels it: nothing is inserted. Esc still reaches the app in front.
- **Recent Texts** in the menu lists the last 10 dictations; pick one to copy it to the
  clipboard. **Show All…** opens the dashboard's Recent tab with up to 100, each with a Copy
  button, and Clear. They are kept in `~/.local/share/sayit2/recent.json`, readable only by you.
- If dictation fails, SayIt2 still tries to insert the words it recognized. If it cannot type them, you can retrieve them from **Recent Texts**.
- Pick **ChatGPT**, **Deepgram Nova-3**, or **ElevenLabs Scribe** in the menu bar menu. SayIt2 records from the
  system default microphone and recovers to the current default if it is unplugged.
- If focus has left the text field when the text is ready (another app, window, or field),
  SayIt2 waits for that field to regain focus. After `text.insert_timeout` seconds (60 by
  default), or when you start another dictation, it stops waiting. Text that only becomes ready
  during a newer dictation waits until that dictation's text is ready. The text stays in **Recent Texts**.

## Install

Download `SayIt2-<version>.dmg` from the latest GitHub release, open it, and drag SayIt2 to
Applications. On first launch, grant Accessibility (for the hotkey and inserting text) and
Microphone access. New versions are offered in the menu ("Update to SayIt2 X.Y.Z…").

## Build

```sh
bash scripts/build-app.sh              # build and sign build/SayIt2.app
bash scripts/build-app.sh --notarize   # also notarize with Apple
bash scripts/release.sh rc             # notarized release candidate, installed to /Applications
bash scripts/release.sh publish        # release the tested rc build on GitHub (run rc first)
```

Requires Xcode and macOS 26 or newer. The first line of the menu shows the version and build number.

## Settings

Everything is stored in one plain text file, `~/.config/sayit2/config`. Open **Settings…**
(`Cmd+,`) in the menu bar to edit settings per provider in your default browser, or edit the
file directly. Saved changes apply on the next dictation.

- **ChatGPT** uses SayIt2's own ChatGPT sign-in. In **Settings…**, under ChatGPT account, click
  **Sign in with ChatGPT** and finish on the ChatGPT page that opens in your browser. It can be a
  different account from the one in the ChatGPT app or codex. The menu offers ChatGPT only
  while SayIt2 is signed in. The tokens are kept in
  `~/.config/sayit2/chatgpt.json`, readable only by you, and SayIt2 renews them when they
  expire. **Switch account** and **Sign out** are in the same place. The sign-in uses port
  1455, like `codex login`, so finish any codex sign-in first. When the account's dictation
  allowance runs out, the pill says "ChatGPT dictation limit reached"; switch provider or
  account. This is a private interface and may stop working. SayIt2 does not send vocabulary
  hints to it.
- **Deepgram** needs `deepgram.api_key`. Options such as model, language, and formatting go
  to the live streaming API. Vocabulary hints come from the shared list below.

- **ElevenLabs** needs `elevenlabs.api_key` and defaults to `scribe_v3_live`. Set it up
  under **Settings… > ElevenLabs**. Use `transcript_edit` to give the model a formatting
  instruction for each committed segment. It is experimental, adds cost, and cannot be
  combined with entity detection or redaction. Live text is unedited, and a missing edit
  falls back to the original. With redaction on, SayIt2 hides unredacted text in the pill,
  skips raw message logging, and inserts `[redaction unavailable]` if redaction fails.
  Manual commits are the default. Voice activity and turn prediction segment text on the
  server. If an automatic stream drops after a commit, SayIt2 inserts the recognized text
  without replaying the audio, since the service does not give an exact replay boundary.
  Scribe needs at least 0.3 s of new audio for the final commit, so SayIt2 adds silence to
  very short dictations. If Scribe still rejects the final commit, SayIt2 inserts the words
  it recognized instead of retrying.
  The Settings page exposes the realtime options, including model, language, segmentation,
  and metadata. Leave the primary language blank for automatic detection; set it
  to `en` for English or `fa` for Persian if you want one language. Use multilingual mode
  on Scribe v3 Live when switching languages within one dictation. `no_verbatim` removes
  fillers and disfluencies; it is not a punctuation control. SayIt2 does not automatically
  replace Scribe's punctuation.

**Settings → General** holds settings shared across providers, including Typing Wait, Hold Release
Debounce (`hotkey.release_debounce_ms`, 100 ms by default), Keep Microphone Open
(`mic.keep_open_seconds`, 30 by default: the microphone stays open that long after a dictation
so the next one records its first word; the audio is discarded, the orange microphone
indicator stays on, and Bluetooth headphones stay in call mode; 0 disables it), and
one list of **Shared Vocabulary Hints** for models that support them.
Enter one word or phrase per line, or repeat `vocabulary.hint = example term` in the config.
SayIt2 sends the list to Deepgram Nova-3 and its older keyword-capable models, and to
ElevenLabs Scribe v3 Live and v2 Realtime. Scribe v3 Live uses its keyterm library for longer
lists. Provider limits and charges may apply. ChatGPT gets no hints, and hints never rewrite
text locally. Old provider-specific hint entries are ignored; move their values to the shared
list if you want to keep using them.

SayIt2 does not perform local text replacements. Provider-side edits, such as Deepgram's
`replace` and ElevenLabs' `transcript_edit`, are labeled in their provider tabs.

## Telemetry and usage

SayIt2 writes local telemetry and daily usage counters under `~/.local/share/sayit2/`.
Nothing is ever sent anywhere.

- `~/.local/share/sayit2/telemetry.sqlite` holds OpenTelemetry-shaped traces (`sayit2.dictation`,
  `sayit2.stream`, `sayit2.auth.renew`, `sayit2.insert`), trace-linked logs, and Prometheus-style
  metric samples (name, labels, value, exemplar trace), kept for 90 days (logs: at most the newest 200,000 rows). The views `sessions`
  and `streams` give one row per dictation and per connection.
  Each dictation also records how its recording started: the time from the key press to the
  first captured sample and to audio that is no longer silent (`mic_first_sample_s`,
  `mic_live_s`, `opening_muted_s`, and `opening_levels_dbfs` in `sessions`), whether the
  microphone was still open (`mic_warm`), when the pill appeared (`pill_s`), and whether you
  were already speaking when the audio went live (`speech_at_start`, an estimate).
- `~/.local/share/sayit2/usage_stats.json` keeps daily totals of recordings, audio seconds,
  words, and characters, broken down by model, language, hour of day, trigger mode, and target
  app bundle ID. Open **Dashboard…** in the menu bar to view a live yearly heatmap, peak hours,
  per-day stats, and settings in your default browser (served on `127.0.0.1` only).
  The files keep provider and model identifiers (such as `deepgram/nova-3`); the menu and the
  dashboard show their display names (Deepgram Nova-3).
- The dashboard's **Observability** tab compares ChatGPT, Deepgram, and ElevenLabs on the four
  golden signals (latency, traffic, errors, saturation) plus accuracy and input signals,
  filtered by provider and time range. **Compare by** regroups every page by provider, model,
  microphone type, noise level, or language. Overview names the best group per category and
  shows a full scorecard. Accuracy shows how often and how much each provider rewrites text it
  already showed (1-word fixes or bigger changes), and a breakdown such as providers against
  noise levels. Latency shows p50 to p99 per stage over time and every dictation's latency. Errors
  breaks failures down by type, HTTP and WebSocket code, and outcome. Traces lets you open any
  dictation and follow it end to end. Metrics aggregates any metric by any label, and SQL runs
  your own read-only queries.
- No audio is ever saved. Transcript text and raw provider messages are omitted by default; set
  `telemetry.transcripts = true` in `~/.config/sayit2/config` to include them in the local
  logs for debugging.

Example with `sqlite3` to compare release-to-text latency per provider:

```sh
sqlite3 ~/.local/share/sayit2/telemetry.sqlite "SELECT provider, count(*), median(release_s), percentile_cont(release_s, 0.95) FROM sessions WHERE outcome = 'completed' GROUP BY provider"
```

Example with `jq` to print audio seconds per day per model:

```sh
jq -r '.days | to_entries[] | .key as $d | .value.byModel | to_entries[] | "\($d)\t\(.key)\t\(.value.seconds)"' ~/.local/share/sayit2/usage_stats.json
```

## Limits

- Live text is provisional. ElevenLabs may shorten a draft as it revises it; the pill holds
  brief contractions. A nonempty final from any provider can still be shorter and is used as
  returned. On stop, SayIt2 waits for each provider's final response before typing. If the
  provider fails or never confirms it, SayIt2 inserts what it has and shows a short error.
- If you move the cursor before the text arrives, it is inserted at the new position.
- If the original text field no longer exists when the text arrives, it is inserted into whatever
  field of that app has focus.
- Text still waiting for its field is lost if SayIt2 itself quits, when its wait runs out, or when
  another dictation starts.
- Dictating with Bluetooth headphones' microphone switches them to call mode, which lowers
  playback quality until the dictation ends (true of every app). Choose the built-in microphone
  in macOS settings to keep music quality.
- Apps that read raw key codes instead of text (remote desktop, virtual machines, some games)
  may not receive the text.
