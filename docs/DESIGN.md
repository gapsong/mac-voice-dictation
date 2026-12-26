# Design and internals

## Architecture

`DictationCore` owns the logic that can run without AppKit: key events, WAV encoding,
HTTP, filtering, preview timing, settings and diagnostics. `VoiceDictation` connects
that logic to the microphone, event tap, windows and pasteboard.

`DictationController` publishes one `AppStatus` through `observeStatus(_:)`.
The menu, overlay and status window subscribe. A separate callback carries draft text.
The menu and window share `DictationActions`. `UserDefaultsConfigStore` saves
`AppConfig` as JSON in `UserDefaults`. The dictionary is not part of `AppConfig`.

At launch, `AppDelegate` checks for another process with the same bundle ID.
If it finds one, it asks that process to activate and exits before installing a second tap.
Otherwise it requests microphone access. If it can’t arm the tap, it requests an
Accessibility prompt and retries once a second. Opening the status window temporarily
switches the app from accessory to regular mode. Closing it restores accessory mode.

## Hotkeys

`AppConfig.hotkeys` is an ordered array without duplicates. You can’t disable
the last configured key. A legacy `hotkey` becomes the old key plus F13. New saves
write `hotkeys` instead of `hotkey`.

`HotkeyMonitor` uses a listen-only `CGEventTap`. `HotkeyEdgeResolver` reads:

- the `0x800000` flag on `flagsChanged` for fn/Globe;
- key codes to distinguish left and right Option, right Command and right Control;
- `keyDown` and `keyUp` for F13–F19.

The first trigger owns the hold. A second key pressed during recording can’t end it
or take over when the owner is released. It needs a fresh press to start another hold.
Changing the armed keys cancels the hold because the old release may never arrive.
Recording starts on press. A release before 80 ms counts as a tap and skips transcription.

If macOS disables the event tap, the monitor re-enables it before sampling the physical
keys. Recording continues if the owner is still down. Otherwise the monitor reports
the missed key-up as `tap_disabled_release` and applies the same 80 ms threshold.

For a missing key, quit the app first. Run the installed binary in the foreground:

```sh
VOICEDICTATION_LOG_HOTKEYS=1 /Applications/VoiceDictation.app/Contents/MacOS/VoiceDictation
```

This prints key codes, flags, device hints and resolver decisions to stderr. It can
capture unrelated keystrokes. Test only the keys you need, then quit the process.
Check a known key first. A missing line only tells you the tap didn’t log the
event. Compare nonzero `device=` values with `hidutil list`.

## Live preview

See [Audio capture](#audio-capture) for device choice and engine reuse.
Empty holds under 350 ms with a running engine return to Ready without a WAV.
`AudioCapture` converts microphone buffers to mono 16-bit PCM at 16 kHz.
Drafts and finals boost quiet PCM toward −20 dBFS RMS (up to +40 dB, with a −1 dBFS peak ceiling).
Once capture starts, the controller sends `/start` while recording continues.
`LivePreviewScheduler` ticks every 1.25 s by default. Other choices are 1, 1.5, 2 and 3 s.
Older settings without an interval use the default.

Each scheduler allows one pending draft. A busy tick skips the copy.
Otherwise `AudioCapture` takes a snapshot under lock without draining the recording.
Drafts need at least 0.8 s of audio. `WhisperClient.preview` checks readiness once.
If ready, it encodes outside the lock and tries transcription once.
Failures leave the last draft in place. A short hold may show only “Recording…”.

The overlay fits the last 320 characters or fewer into 88 points of height.
It keeps the tallest draft height until cleared. `PreviewReveal` ignores the leading
ellipsis and preserves timing on words that stay visible. New words start at most
75 ms apart and fade in over 180 ms, finishing within 600 ms. Corrections get a 700 ms
highlight. With Reduce Motion, words appear immediately and corrections stay marked
for one draft. During animation, only text and highlight colors change per frame.
The overlay uses a display link on macOS 14 and later and a 60 Hz timer on macOS 13.

Release and cancellation stop the ticker, cancel the request and clear the draft.
After a reply, the scheduler checks for cancellation before freeing the request slot
or updating the panel. The server may still be working when final transcription starts.

## Audio capture

At key-down, `InputPolicy` picks the capture device. It uses the system default input
unless that is a Bluetooth headset and another microphone exists: then USB, other wired,
then built-in. Opening a headset mic switches it to the low-quality call profile.
Virtual and aggregate devices are never picked in place of the default. The app never
changes the system default. Turn the policy off with **Avoid Bluetooth microphones**.

`AudioCapture` rebinds that device and reads its format on every start. It reuses the
previous engine only while `EngineFreshness` says it is fresh for the same device.
Default input and output listeners and engine configuration changes mark it stale,
also while idle: on macOS the engine is tied to the default output, and switching the
output (putting on AirPods) can leave a reused engine delivering exact zeros. Binding
and starting post configuration changes of their own, so changes before the first
buffer don’t count; rebuilding for those would cost every hold a new engine.

`DigitalSilence` checks the first 250 ms of each hold (about three taps): a live mic
always carries some noise, so a full window of exact zeros means a dead route.
The capture builds a new engine once per hold and keeps recording on the old one until
the new one runs. Bluetooth inputs never rebuild mid-hold, because their call profile
often starts with zeros. The guard never ends a hold. At release, a capture of at least
250 ms made only of exact zeros fails with “Microphone delivers silence” without a server
request. Any nonzero sample sends the whole capture, leading zeros included.

### Calls

While another process runs voice processing on the built-in mic (a FaceTime or Zoom
call), macOS exposes that mic to every other app as a raw array of three discrete
channels (layout tag `0x0093xxxx`), about 50 dB quieter
([Mozilla bug 1896938](https://bugzilla.mozilla.org/show_bug.cgi?id=1896938), comments 22, 62
and 72). `AVAudioConverter`’s implicit mix to mono keeps only the left channel of stereo
and turns discrete or surround layouts into an all-zero matrix, with no error. So
`CaptureConverter` reads channel 0 of every multi-channel input.

`CapturePlan` picks the capture mode from the `InputShape`. A built-in input with more
than one discrete channel means a call: the hold records at once in `call_boost`, channel 0
with a fixed 40 dB gain in float before the Int16 conversion. Request normalization alone
(at most 40 dB on Int16) can’t recover −72 dBFS. The gain applies only to this shape, so
room noise elsewhere is never boosted more than before. An all-zero hold with a call shape
fails with a message that names the call; the once-per-hold rebuild after a silent first
window still applies.

Version 1.0.1 first tried our own voice processing during a call. In a live FaceTime test
on macOS 27 its engine start failed every time (`engineStartFailed`, avfaudio −10875,
`kAudioUnitErr_FailedInitialization`). The boosted channel-0 path then recovered real
speech (about −25 dBFS RMS after normalization), but “Recording…” appeared after a median
1,059 ms instead of 71 ms, so the first second of speech could be lost. Voice processing
was removed; the boost is the first and only call path.

While a hold runs during a call, `OutputDucker` lowers the default output’s main volume
(`kAudioHardwareServiceDeviceProperty_VirtualMainVolume`, output scope, read and written
through the `AudioObject` calls) to 30 % of its
level, so the other side’s voice gets quieter while the user dictates. `OutputDuck` decides
from the exposure and the volume: no call, no settable volume (HDMI, many interfaces) or
volume 0 means nothing is touched, and the target is never above the current level.
Before lowering, a marker {device UID, from, to} goes to `UserDefaults`. At every hold end
(key-up, cancel, app exit) `OutputRestore` restores `from` on the marker’s device, even if
the default output changed mid-hold, but only if the volume is still within 0.01 of `to`:
a volume the user moved meanwhile is kept. A marker left by a crash gets the same rule at
the next launch. A failed restore write keeps the marker for that retry. Input volume is
never touched.

### Music from the speakers

With `cancelMusic` on (default off; old settings without the key load as off), every hold
also records the Mac's own output so the server can subtract it from the microphone.
`EchoReferencePlan` decides once, at key-down, on the recorder's own queue after "Recording…":
setting off reads nothing (`disabled`); an output other than the built-in speakers
(`OutputRoute` from the transport type and the `ispk`/`hdpn` data source) is
`unsupported_output`, because headphones keep the music out of the mic and wireless or
external outputs add delay and drift; macOS before 14.2 is `unsupported_os`; a denied
"System Audio Recording" grant is `permission_denied`. macOS has no public permission
check, so `Permissions` calls the private `TCCAccessPreflight`/`TCCAccessRequest` through
`dlopen`; without them the state is unknown and the tap still starts (a denied tap delivers
zeros). Turning the option on requests the grant, so the prompt never interrupts a hold.
A route change mid-hold changes nothing: the tap is never started, stopped or rebuilt
before key-up.

`SystemAudioTap` creates a global stereo process tap that excludes the app itself
(`CATapDescription(stereoGlobalTapButExcludeProcesses:)`, unmuted, private), a private
aggregate device clocked by the default output with the tap and drift compensation,
auto-start off so it runs even before anything plays, and an IOProc on its own queue.
`EchoMix` averages the channels (the converter's own mix keeps only the left one) and
`ReferenceConverter` resamples with the microphone's `CaptureConverter`. Each side keeps
the host time of its first buffer. At key-up `EchoUpload` places the reference on the
microphone's timeline (zeros before a late start and after an early end, lead and tail
cut) and the final request becomes a stereo WAV: channel 0 exactly the mono request,
channel 1 the reference, header `X-Echo-Reference: system-output`. The server searches the
remaining acoustic delay (0 to 500 ms). Drafts stay mono. Anything missing (tap failure,
no samples, no host time, no overlap) sends the mono request and logs why.

An old server either answers 400 or averages both channels and replies without `echo`,
which transcribes the music. `TranscribeBody.fallback` resends the mono WAV once in both
cases and logs `server_unsupported`. The reference is never normalized, saved or logged.

## Server contract

The client uses an ephemeral `URLSession` with system trust. `Info.plist` enables
`NSAllowsLocalNetworking`, not a global transport exception. Responses are JSON.

| Request | Contract |
| --- | --- |
| `GET /health` | `state` is `sleeping` or `ready`. `model` and `ready` are optional. An explicit `ready` overrides `state`. |
| `POST /start` | Requests warm-up. Same response shape as health. Failure here does not cancel recording. |
| `POST /transcribe` | `Content-Type: audio/wav` in the capture format. `X-Language` is `auto`, `de` or `en`. The reply needs `text`; `language` and `ms` are optional. With [music removal](#music-from-the-speakers) the final request is stereo with `X-Echo-Reference: system-output`; the reply then adds `echo` (`applied`, `reason`, `reduction_db`, `lag_ms`). |
| `GET /dictionary`, `PUT /dictionary` | Both return a `words` array and a `replacements` map. PUT sends the same JSON shape. A 404 suggests updating the server. Dictation works without this endpoint. |

### The warm-up race

On a committed release with samples, `FinalTranscription` shows “Transcribing…” and
encodes the WAV off the main thread. The model may still be loading after `/start`.
The client polls `/health`. If the first probe fails or returns not ready before the deadline,
the overlay shows “Warming up server…”. Health probes pause 0.4 s between attempts
and share one 15 s monotonic deadline.
When the deadline expires, the client still tries transcription unless cancelled.

HTTP 500 and 503 map to `notReady` for transcription. Only these errors trigger retries
on the final request. The client waits 0.5, 1 and 2 s between attempts (four attempts
in all). It treats 502 as backend failure.
The session request timeout is 30 s. Each transcription sets its own timeout to
`max(30, 0.25 × audio seconds + 10)` seconds, allowing for a pending preview and
transport. Three minutes of audio gets 55 s per attempt, not a total time limit.

## Silence artifacts

Draft and final replies pass through `SilenceArtifactFilter.matchingPattern`. It replaces
non-alphanumeric characters with spaces, lowercases the text and collapses whitespace.
Empty results and whole phrases like “Thanks for watching!” count as no speech.
Sound cues also need a bracket, parenthesis or musical note in the original text:
“[music]” is rejected, but “music” passes. Credit patterns match short, complete lines
like “Subtitles by Sam Lee”, not continuations like “Subtitles by Sam Lee need editing”.
A rejected final shows “No speech detected”; a rejected draft leaves the last good one in place.

## The overlay must never take focus

`TextInserter` sends Cmd+V to the frontmost app. The borderless, non-activating
`NSPanel` refuses key and main status, ignores clicks and uses `orderFrontRegardless()`.
It floats across Spaces and full-screen apps without becoming the paste target.

The controller trims accepted text before insertion. A posted keystroke is not
confirmation that the target app accepted the text.

## Local hold log

For location, retention and deletion see [Local dictation log](../README.md#local-dictation-log).
`HoldLog` writes JSON Lines without network requests. Missing optional fields are omitted.
`SavedSettings` sets the default from what the install saved: nothing (written at first launch) or unreadable settings mean off, settings from before the option mean on.

- `app_start` lists the process, bundle, version and other instances. A detected duplicate
  also writes `app_exit_duplicate` before exiting if logging is enabled.
- `hold` records a UUID, process, hotkey, UTC timestamps, `committed` and `end_reason`.
  `committed` is true on release at or beyond the tap threshold.
  `ended_at` marks release or cancellation. `timeline` measures status changes in
  monotonic milliseconds from trace creation. A busy press gets its own trace.
- `input` includes the default device name and UID, capture errors, configuration changes
  and engine state. Check `sample_count` and `duration_s` first. With samples, peak and
  RMS both at the −120 dBFS floor indicate digital silence. Compare `capture_device_name`
  and `capture_device_uid` from the audio unit with the default. `gain_db` is the final
  request’s boost; levels and saved WAVs are raw. `capture_reason` says why that device
  was chosen, `output_device_name` is the default output at key-down, `engine` is `reused`
  or why a new one was built, and `recovered: digital_silence` marks a rebuild mid-hold.
  `channels` and `layout_tag` give the input format; `capture_mode` is `plain` or
  `call_boost` (see [Calls](#calls); 1.0.1 logged `voice_processing` and `plain_fallback`).
  `output_duck` is `none`, `unsupported` or `ducked` at key-down, then `restored`,
  `kept_user_change` or `restore_failed` after the hold. `echo_reference` is the
  [music removal](#music-from-the-speakers) outcome: an off reason, `captured`,
  `failed:<code>` or `server_unsupported`.
- `server.host_port` omits credentials and paths. `ready_at_key_down` reflects the
  `/start` reply. If `start_reply_received` is false, readiness is unknown.
  `warm_up_seconds` measures the wait for final readiness, not server inference.
- `preview` counts attempts, displayed replies and busy ticks. Its maximum request
  latency excludes health probes. `last_text` is the latest draft shown.
- `final` records WAV size, attempt count and the last attempt’s HTTP status if available.
  `server_ms` and `echo` (what the server did with the reference) come from the reply. Client latency includes retries. `raw_text` is the
  untrimmed reply. Check `filter_verdict`, `matched_pattern` and `error` for rejections
  or failures. `inserted` and `inserted_char_count` refer to posting the paste.

`audio_file` gives the relative path of a saved WAV. Zero samples yield a header only.

Background jobs run in order. A file lock covers rotation and append. WAV pruning
uses modification time independently of log rotation. Disabling logging discards
active traces and invalidates queued work. The first write error goes to the system
logger, not the dictation status.

## Stable code signing

An ad-hoc rebuild can reset permissions. The bundle script instead reuses
`VoiceDictation Self-Signed` in `~/Library/Keychains/voicedictation-signing.keychain-db`.
A dedicated keychain lets the script set key access without the login password. It
adds the keychain to the user’s search list if missing, preserving path boundaries
and order. Lookup omits `-v` so an untrusted self-signed identity is visible.
Signing by hash avoids ambiguous names.

PKCS#12 export uses a nonempty transport password and tries `-legacy` first for import
compatibility. It retries without that flag for tools that don’t support it. If the
identity can’t be created or imported, the script warns and selects ad-hoc signing.
A failed search-list read or update, or a failed `codesign` with either identity,
stops the build.

`Scripts/make-dmg.sh` refuses a bundle that fails `codesign --verify --deep --strict` and
packages it with an `/Applications` link into an unsigned UDZO image. Without a Developer ID
and notarization, signing the image wouldn’t change Gatekeeper’s verdict.

## Tests

The core tests cover configuration, key transitions, audio encoding, requests, retries,
filtering, preview scheduling and rendering logic, dictionary parsing and log storage.
The local test wrapper adds framework and runtime search paths when it finds the
Command Line Tools copy of `Testing.framework`. CI builds the bundle and runs `swift test`
on pull requests and pushes to `main`. The live health test prints a skip message for
an unreachable server or a 502, then returns normally. It expects a model on success.
