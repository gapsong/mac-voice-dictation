# Design and internals

This page is for people who want to read or change the code.
For installing and using the app, see the [README](../README.md).

## Architecture

The code is split in two modules, so that everything worth testing can be tested without a screen, a microphone or macOS permissions.

- `Sources/DictationCore/` has no AppKit and is unit-tested headlessly:
  - `WavEncoder`: 16 kHz / mono / 16-bit PCM WAV.
  - `WhisperClient` and `WhisperRequestFactory`: the HTTP client for the server contract below.
  - `WhisperModels`: the response types.
  - `AppConfig` and `ConfigStore`: the settings, stored as one JSON blob in `UserDefaults`.
  - `AppStatus`: the one shared state enum.
  - `HoldTrace` and `HoldLog`: per-press diagnostics and local storage.
  - `OverlayViewModel`: maps `AppStatus` to the overlay's label, accent and pulse, plus the auto-hide timing.
  - `LivePreviewScheduler`: single-flight draft requests during a hold.
  - `HotkeyEdgeResolver`: the hold-to-talk state machine over the set of armed hotkeys.
  - `SilenceArtifactFilter`: drops Whisper's subtitle boilerplate on silence.
- `Sources/VoiceDictation/` is the AppKit app:
  - `AudioCapture`: `AVAudioEngine` input, converted to 16 kHz mono Int16.
  - `HotkeyMonitor`: the `CGEventTap` adapter plus a debounce over `HotkeyEdgeResolver`.
  - `TextInserter`: pasteboard, synthetic Cmd+V, then restore the previous pasteboard.
  - `Permissions` and `LaunchAtLogin` (`SMAppService`, macOS 13+).
  - `DictationController`: the orchestration.
  - `DictationActions`: the one shared set of settings changes, used by the menu and the settings window.
  - `StatusItemController` (menu), `OverlayController` (floating HUD), `SettingsWindowController` (status and settings window), `AppDelegate`.

### One state model, many surfaces

`DictationController` holds the single `AppStatus` and fans every change out to several observers through `observeStatus(_:)`.
The menu-bar icon, the overlay and the settings window each register one, so they always agree.
There is no second source of truth for the status.

### The overlay must never take focus

The recording HUD is an `NSPanel` with `[.borderless, .nonactivatingPanel]`.
This is a correctness rule, not a detail.
The app pastes with a synthetic Cmd+V into the frontmost app.
If the overlay became active, the frontmost app would change and the paste would land in the wrong place.
So the panel refuses key and main status, is shown with `orderFrontRegardless()` (never `makeKeyAndOrderFront`), ignores the mouse, and floats over full-screen apps and every Space.

The overlay is the main feedback channel because the notch on some MacBooks can hide the menu-bar icon.
For the same reason, opening the app again while it runs (`applicationShouldHandleReopen`) shows the settings window.

### Live preview

While recording, a separate clock ticks every 1.25 s by default. Busy ticks are skipped, not queued.
Each eligible tick copies at most the latest 30 seconds of PCM under the tap lock without draining the recording. Drafts require at least 0.8 s of audio.
`WhisperClient.preview` checks readiness, encodes the snapshot outside the lock and makes one `/transcribe` attempt.
The same silence filter applies, but failures leave the last good draft alone. Only the HUD receives drafts, never the clipboard or `AppStatus`.
The HUD measures the newest words that fit in 88 points in a separate cell. It reserves the tallest draft height until the preview clears.

`PreviewReveal` aligns that suffix with the words already visible, ignoring the leading truncation marker. Matching words keep their timing even when older words scroll away.
New words start 75 ms apart or faster so the last 180 ms fade finishes within 600 ms. Replacements, including case and punctuation edits, get a 700 ms highlight.
The HUD lays out the full draft up front and changes only attributed colours on a single display link (60 Hz timer on macOS 13). It stops when idle or cleared.
Reduce Motion skips the clock and shows a static correction highlight for one draft.

Release or cancellation clears the draft and cancels both tasks. Each request's cancellation flag identifies a superseded generation even if the server replies late.
On committed release, `FinalTranscription` switches to “Transcribing…” synchronously and encodes the complete PCM buffer off the main thread. It never waits for a draft.
Cancellation may not stop inference already in progress. The request timeout is `max(30, 0.25 × audio seconds + 10)` seconds: the upper observed processing rate plus room for a pending preview and transport. A three-minute recording gets 55 seconds.

## Local hold log

With `AppConfig.keepLocalLog` enabled (default, also for older settings), **Show Dictation Log** reveals `~/Library/Logs/VoiceDictation/`. `holds.jsonl` is UTF-8 JSON Lines. Its transcripts and `audio/` WAVs are **plain, local files**, never uploaded by the logger. This does not change the configured transcription destination. Uncheck **Keep a local dictation log** in Settings to discard active traces and stop new writes, then delete the folder in Finder to remove earlier records.

- `app_start` identifies the PID, bundle path, version and other running instances with the same bundle ID. A duplicate also writes `app_exit_duplicate` before terminating without a tap.
- `hold` identifies the UUID, process, bundle, hotkey, UTC millisecond start/end, debounce decision and end reason. `ended_at` marks release or cancellation, not completion. `timeline` uses monotonic milliseconds from the start through the final controller status. A press while busy gets a separate trace, never the previous hold's result.
- `input` reports the default device name and UID queried at key-down, capture errors, configuration notifications and whether the engine was already stopped at release. No automatic recovery. Levels use mono 16 kHz Int16 samples divided by 32768, with a −120 dBFS floor. Check `sample_count` and `duration_s` before interpreting silence.
- `server.host_port` excludes credentials and URL paths. `ready_at_key_down` is the readiness reported by the existing `/start` request; `start_reply_received: false` means unknown, not evidence of a cold model. `warm_up_seconds` measures the final health gate if waiting was needed.
- `preview` counts actual transcription attempts (not health probes), displayed replies and busy ticks. It retains only the last displayed text and maximum completed request latency. The final does not wait for a draft.
- `final` includes WAV bytes sent, attempts, last HTTP status, server `ms` as `server_ms`, client latency including retries, raw text before trimming, filter verdict and matched pattern (`empty_normalized` includes empty replies), error case and user message. `inserted` and character count describe a posted paste, not confirmation from another app. Optional fields are omitted when unavailable.

`HoldLog` chains background jobs for level calculation, WAV retention, encoding and writes. A cross-process lock covers rotation and append. Before a line would exceed 5 MB, `holds.jsonl` replaces `holds.jsonl.1`. Only committed holds without insertion save `audio/<hold_id>.wav` (`audio_file`); zero samples produce a header-only WAV. Keep the 20 newest by modification time, independent of JSON rotation. A write failure reports once via the `HoldLog` system logger, never as dictation status.

## Hotkeys

`AppConfig.hotkeys` is a set: several hold-to-talk keys are armed at the same time.
The default is fn/Globe plus F13.
There are three kinds of trigger:

- `.modifierFlag(mask:)` for fn/Globe.
  macOS reports fn as the `.maskSecondaryFn` flag, not as a key code, so its state is read from the flag.
- `.modifierKey(keyCode:)` for Right/Left Option, Right Command and Right Control.
  These share a flag bit with their sibling key, so they are matched by key code.
- `.regularKey(keyCode:)` for normal keys, which is the F13-F19 path.

A hold belongs to the key that started it.
While one key is held, the other keys are ignored, and key auto-repeat is absorbed.
`HotkeyMonitor` is only the event tap and the debounce.
The decision logic lives in `DictationCore.HotkeyEdgeResolver`, because the AppKit target cannot be unit-tested with only the Command Line Tools.

Older configs stored one `hotkey`.
`AppConfig` still decodes that key and migrates it to `[old key, F13]`, so an update never loses the user's hotkey.

### Why fn does not work on external keyboards

Apple's fn/Globe key travels on a private Apple HID usage page.
A third-party keyboard handles its own fn key inside its firmware, as a layer switch, and sends nothing to the Mac.
No app can see a key that never arrives.
Measured on a NuPhy Air75 V2 with a session-level event tap: 666 key events, every letter, Shift, Command and Space, and no fn flag at all.

F13-F19 are in the standard USB HID keyboard page, missing from Apple keyboards, and unbound in macOS.
They are plain keys, so holding one does not change what other keys type (unlike Right Option, which types `@`, `€` and `|` on a German layout).

## Silence artifacts

Whisper was trained on subtitled video.
On near-silence it does not return an empty string, it returns the text that ends a subtitle track: "Untertitelung des ZDF, 2020" in German, "Subtitles by the Amara.org community" or "Thanks for watching!" in English.
The server reports this as a normal successful transcription.

`SilenceArtifactFilter` rejects these whole utterances, and the app shows "No speech detected".
Two rules keep the filter safe:

- The patterns must match the whole normalized utterance.
  "Das lief gestern im ZDF" is real speech and must pass.
- Short polite phrases like "Vielen Dank." or "Thank you." are not filtered, even though Whisper also produces them on silence.
  A user may dictate exactly those words, and silently dropping real speech is the worse failure.

## Server contract

The app talks to [whisper-service](https://github.com/gapsong/whisper-service) on `http://127.0.0.1:9876` by default.
Any server that implements these three endpoints works; set its URL in the settings.
Plain HTTP is allowed for local addresses only (`NSAllowsLocalNetworking` in `Resources/Info.plist`).
A remote server must use HTTPS with a certificate the system trusts.

| Endpoint | Method | Notes |
|---|---|---|
| `/health` | GET | `{"model","state","ready"}`, `state` is `sleeping` or `ready`. The server starts asleep. |
| `/start` | POST | Starts loading the model and returns the health body. Sent on key-down, so the model warms while you speak. |
| `/transcribe` | POST | `Content-Type: audio/wav`, body is a mono / 16-bit / 16 kHz WAV, header `X-Language: de\|en\|auto`. Returns `{"text","language","ms"}`. |

### The warm-up race

After `/start`, the model needs a moment to load.
A `/transcribe` before that does not return a clean 503, it returns HTTP 500.
So the app does two things:

- Before sending the final audio it polls `GET /health` with one 15 s monotonic deadline, including the first probe. A non-ready response switches the HUD to “Warming up server…” while it waits.
- `WhisperClient` treats both 500 and 503 as "not ready" and retries a bounded number of times with exponential backoff.

`HealthResponse.ready` is optional: `{"state":"ready"}` without the flag still counts as ready.
Final transcription errors (502, empty text, timeout, unreachable server) become a visible status, never a crash.

## Stable code signing

macOS remembers Microphone and Accessibility grants by the app's code-signing identity.
Plain ad-hoc signing (`codesign --sign -`) gives every build a new identity, so macOS would forget the grants after each update.

`Scripts/build-app.sh` therefore signs with a persistent self-signed identity:

- On the first build it creates a certificate named `VoiceDictation Self-Signed` in a small dedicated keychain, `~/Library/Keychains/voicedictation-signing.keychain-db`, with a known local passphrase.
  It never touches the login keychain, so it never asks for your password.
- Every later build reuses that identity, so the grants survive updates.
- If the identity cannot be created, the script falls back to ad-hoc signing with a warning.
  The app still runs, but you may have to grant the permissions again after an update.

Only `build-app.sh` signs.
`swift build` and `swift test` use the linker's automatic ad-hoc signature and never touch a keychain.

## App icon

`Resources/AppIcon.svg` is the source of the icon: a speech bubble in which a sound wave turns into lines of text.
`Scripts/make-icon.sh` renders it into every size macOS needs and writes `Resources/AppIcon.icns` (it needs `uv`).
The build only copies the committed `.icns`, so building needs no extra tools.
The README logo in `docs/assets/` repeats the icon shapes; keep it in step when the icon changes.

## Tests

```sh
Scripts/test.sh
```

The script wraps `swift test`.
With only the Command Line Tools, newer Swift toolchains do not find the bundled `Testing.framework` by themselves ("no such module 'Testing'"), so the script points them at it.
The tests use Swift Testing (`import Testing`), because `XCTest` is not part of the Command Line Tools.

They cover the WAV encoder, request shaping, client behavior (502, empty text, retries on 500 and 503, health polling), the overlay view model, preview gating and cancellation, the hotkey state machine, the silence filter and config persistence.
A live `/health` smoke test runs against a local whisper-service when one is running, and skips otherwise.

## Manual end-to-end check

The microphone, the global hotkey and the paste cannot be tested headlessly.
Before a release, check them by hand on a real Mac:

1. `Scripts/install.sh`.
2. Grant Microphone and Accessibility, and check that the warning items in the menu go away.
3. `curl http://127.0.0.1:9876/health` answers, and "Check Server" shows `sleeping` or `ready`.
4. Click into a text field, hold fn/Globe, speak, release: the text is pasted.
5. While you hold the key, the "Recording" overlay shows at the bottom of the screen, then "Transcribing" and "Inserting", then it fades out.
   With Live preview on, speak for several seconds: blue words should appear in sequence and corrections briefly light up. Check that wrapping keeps the latest words visible without the panel shrinking. Repeat with Reduce Motion on: no stagger or fading text. Focus, clipboard and document must stay unchanged until release. Expect one final paste, even if a draft was in flight.
   Re-arm hotkeys mid-hold: the draft must clear without pasting. Start another hold and check that no stale text reappears.
   Disable Live preview and confirm the status-only HUD and normal final paste.
6. Copy something, dictate, then press Cmd+V: your original clipboard is back.
7. With the app running, open it again (`open /Applications/VoiceDictation.app`): the settings window appears, and no Dock icon stays after you close it.
8. Change hotkeys, language, server URL, preview settings and launch at login, quit, start again: the settings are kept.
9. Stop whisper-service (`launchctl bootout gui/$(id -u)/com.gapsong.whisper-service`) and dictate: the app shows "Server unreachable" and does not crash.
   Start the server again with its `scripts/install.sh`.
