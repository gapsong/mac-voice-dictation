<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
    <img alt="Voice Dictation" src="docs/assets/logo-light.svg" width="560">
  </picture>
</h1>

<h3 align="center">Push-to-talk dictation for macOS, transcribed by Whisper on your own Mac.</h3>

<p align="center">
  <a href="https://github.com/gapsong/mac-voice-dictation/actions/workflows/tests.yml"><img alt="tests" src="https://github.com/gapsong/mac-voice-dictation/actions/workflows/tests.yml/badge.svg"></a>
  <img alt="macOS 13+" src="https://img.shields.io/badge/macOS-13%2B-000000?logo=apple&logoColor=white">
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-M1%20and%20later-0f172a">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-AppKit-F05138?logo=swift&logoColor=white">
  <img alt="offline" src="https://img.shields.io/badge/runs-offline-22d3ee">
  <img alt="Vibe coded with Claude Code" src="https://img.shields.io/badge/vibe%20coded%20with-Claude%20Code-D97757?logo=claude&logoColor=white">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-green"></a>
</p>

<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#troubleshooting">Troubleshooting</a> ·
  <a href="docs/DESIGN.md">Design</a> ·
  <a href="#status">Status</a>
</p>

**Hold a key, speak, release** - the text appears at your cursor, in any app.
Speech is transcribed by Whisper `large-v3-turbo` on your Mac's own GPU, through the companion [whisper-service](https://github.com/gapsong/whisper-service).
It takes about 0.2 s for a sentence, works offline, and your voice never leaves the Mac.
A small native Swift menu-bar app: no Electron, no account, no cloud, no subscription.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/live-preview-dark.gif">
    <img alt="The recording overlay corrects ‘whether’ to ‘weather’ and clears the draft on key release." src="docs/media/live-preview.gif" width="720">
  </picture><br>
  <em>Live preview: words stream in as you speak; corrected words flash and fade.</em>
</p>

> [!NOTE]
> **Vibe coded with Claude Code - and engineered like a real product.**
> The author sets the direction, the design and the quality bar; AI coding agents (Claude Code) write the code, the scripts, the tests and these docs.
> Every change runs through unit tests and CI, and the install path was tested end to end on a clean macOS VM.
> It is a tool the author uses every day, not a product with a line-by-line security audit.
>
> The app asks for **Microphone** and **Accessibility** access.
> Accessibility lets it watch global key events (for the hotkey) and send Cmd+V to other apps (for pasting).
> That is powerful access: read the code before you grant it, if that matters to you.
>
> Use it at your own risk.
> It comes with no warranty and no promise of support (see the [MIT license](LICENSE)).
> Issues and pull requests are welcome, but answers may be slow.

---

## Why this repo exists

Many dictation apps for the Mac are paid, closed source, or send your audio to a cloud.
This one is small, free, open and local, and built around four rules:

- **Hold to talk.**
  Key down records, key up pastes.
  There is no mode to toggle and nothing to forget to switch off.
- **Whisper quality.**
  `large-v3-turbo` handles German, English and technical words well, and it runs on the Mac's GPU fast enough to feel instant.
- **Nothing leaves the Mac.**
  By default the app talks only to a server on `127.0.0.1`.
  No account, no telemetry.
- **Works in every app.**
  It pastes the text like you would, so it works in any text field: editors, browsers, chat apps, terminals.

The Swift code is split so that the logic is unit-tested without a screen or a microphone.

## Engineering highlights

The app is small, but a few problems in it are not:

- **Permissions that survive updates.**
  macOS forgets Microphone and Accessibility grants whenever an ad-hoc signed app is rebuilt.
  The build creates a persistent self-signed identity in its own keychain, so grants stay across updates, with no password prompt and no Xcode project.
  See [Stable code signing](docs/DESIGN.md#stable-code-signing).
- **Several hotkeys, one state machine.**
  fn/Globe and F13-F19 are armed at once, and a hold belongs to the key that started it.
  The logic is a pure, unit-tested state machine; the AppKit event tap is only a thin adapter.
  Why external keyboards can never send fn was measured at the HID level, not guessed.
  See [Hotkeys](docs/DESIGN.md#hotkeys).
- **No waiting for the model.**
  The app wakes the server on key-down, so the model loads while you speak.
  A health gate and bounded retries cover the race between "loading" and "ready".
  See [The warm-up race](docs/DESIGN.md#the-warm-up-race).
- **No hallucinated text.**
  On silence, Whisper invents subtitle credits like "Untertitelung des ZDF, 2020".
  whisper-service cuts recordings to speech with Silero VAD before Whisper runs, and the app drops the known artifacts as a second line of defense. The [local log](#local-dictation-log) shows which rule matched if the filter gets it wrong.
  See [Silence artifacts](docs/DESIGN.md#silence-artifacts).
- **The paste lands where you typed.**
  The recording overlay is a non-activating panel, so it never steals focus from the app you dictate into.
  See [The overlay must never take focus](docs/DESIGN.md#the-overlay-must-never-take-focus).
- **Small and tested.**
  Native Swift, headless unit tests, CI on every push to main and pull request, and no dependencies outside Apple's frameworks.

## How it works

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/flow-dark.svg">
    <img alt="Hold the key, record, release, filter, paste. The app warms the model with POST /start on key-down and sends the WAV with POST /transcribe to whisper-service on the same Mac." src="docs/assets/flow-light.svg" width="100%">
  </picture>
</p>

1. **Key down.**
   The app starts recording and, at the same moment, sends `POST /start` so the model warms up while you are still speaking.
2. **Recording.**
   A small overlay at the bottom of the screen shows a pulsing red dot and a [live preview](#live-preview) in blue as you speak.
3. **Key up.**
   The draft disappears and the overlay switches to “Transcribing…”. The complete recording goes to whisper-service as a 16 kHz mono WAV for the final transcription.
4. **Filter.**
   On silence, Whisper likes to answer with subtitle boilerplate such as "Untertitelung des ZDF, 2020".
   The app drops those and shows "No speech detected" instead of pasting junk.
5. **Paste.**
   The text goes to the pasteboard, the app sends Cmd+V to the focused app, and then puts your previous clipboard back.

The details (state model, hotkey state machine, server contract, signing) are in [docs/DESIGN.md](docs/DESIGN.md).

## Quick start

You need a Mac with Apple Silicon (M1 or later) and the Xcode Command Line Tools (`xcode-select --install`; full Xcode is not needed).

**1. The speech server** (one time, downloads the model, about 1.6 GB):

```sh
git clone https://github.com/gapsong/whisper-service.git
whisper-service/scripts/install.sh
```

**2. The app:**

```sh
git clone https://github.com/gapsong/mac-voice-dictation.git
mac-voice-dictation/Scripts/install.sh
```

This builds the app, installs it to `/Applications/VoiceDictation.app` and starts it.

**3. One-time macOS settings** (the install script lists them too):

- Allow the microphone when macOS asks.
- System Settings > Privacy & Security > **Accessibility**: turn on **VoiceDictation** (for the hotkey and for pasting).
- System Settings > Keyboard > "Press Globe key to": **Do Nothing**.

Now click into any text field, **hold fn/Globe**, speak, and release.
On an external keyboard, use **F13** instead - see [Hotkeys on external keyboards](#hotkeys-on-external-keyboards).

To update later: `git pull` in both folders and run both install scripts again.

## Usage

The app lives in the menu bar only (no Dock icon).
The icon shows the state: idle, recording, transcribing, inserting, error, or a missing permission.

From the menu you can:

- choose the **hotkeys** (several can be armed at once),
- choose the **language**: Auto-detect (the default), German, or English,
- set the **server URL**, if your Whisper server runs somewhere else,
- turn on **Launch at Login**,
- run **Check Server**, which shows whether the model is `sleeping` or `ready`,
- reveal the local log folder with **Show Dictation Log**,
- open the **status window**.

The status window shows the live status, both permissions (with Grant buttons), the server check, and all the settings.
If the menu-bar icon is hidden (for example behind the notch on a MacBook), open the app again from Finder or with `open /Applications/VoiceDictation.app`: the running app then shows this window.

Settings are kept across restarts and updates.

### Live preview

In the status window, **Live preview** is on by default, including after an update.
Choose how often to refresh it (1, 1.25, 1.5, 2 or 3 seconds; default 1.25).
New words fade in one by one in blue. When Whisper corrects a word, a soft highlight behind it fades away.
With **Reduce Motion** enabled in macOS, each draft appears immediately and corrections stay marked until the next draft.
Only the final text is pasted, once, on release.
Short holds, a warming model or a failed preview may leave the overlay showing just “Recording…”.

Each update sends at most the last 30 seconds to your configured server (local by default), even if you later cancel.
Only one preview runs at a time. A draft can roll past earlier words, but the final transcript uses the entire recording.
Choose a longer interval to reduce load. Switch it off to send audio only on release.

### Local dictation log

**On by default, including after an update.** The app stores transcripts (including the last draft and rejected text) and failed recordings **in plain form** on your Mac. The log and saved WAVs never leave the Mac through this feature. Logging adds no requests; normal dictation still uses your configured server. Treat the folder as sensitive and do not post it in issues.

Choose **Show Dictation Log** in the menu bar to reveal `~/Library/Logs/VoiceDictation/` in Finder.
`holds.jsonl` has one JSON line per hotkey hold, plus launches and duplicate exits. It rotates at 5 MB with one backup (`holds.jsonl.1`). Look for:

- `hotkey`, `committed`, `end_reason`, timestamps, process ID and bundle path: a short tap, cancellation or another copy of the app.
- `input`: microphone name/UID, start errors, sample count, duration, engine/configuration changes, and peak and RMS in dBFS. Zero samples means no buffer arrived; samples with both levels at −120 mean digital silence.
- `server`, `preview`, `final` and `timeline`: readiness and wait, draft counts and latency, the raw reply, filter rule, retries, errors and whether the paste was sent. See [field details](docs/DESIGN.md#local-hold-log).

Only committed holds without insertion save a WAV in `audio/` (newest 20, independently of log rotation). Successful holds, cancelled recordings and short taps keep no audio.
To stop new logging, uncheck **Keep a local dictation log** in the status window. Existing files are not erased. To delete them, turn logging off, then move the entire `VoiceDictation` log folder to the Trash and empty it.

## Hotkeys on external keyboards

**fn on a third-party keyboard does not reach macOS at all.**
Apple's fn/Globe key is special: it travels on a private Apple channel.
Other keyboards handle their fn key inside their own firmware and send nothing to the Mac, so no app can see it.

That is why the app also arms **F13** by default:

1. In your keyboard's own configurator (NuPhy Console, VIA, QMK, Logi Options+, …), remap a key you do not otherwise use - its fn, Right Control, or a spare macro key - to **F13**.
2. That is it. F13 is already armed, so holding the remapped key starts dictation.

F13-F19 work well because Apple keyboards do not have them and macOS binds nothing to them.
They are also plain keys: holding one does not change what your other keys type, unlike Right Option, which types `@`, `€` and `|` on a German layout.
F14-F19 and the modifier keys are selectable in the **Hotkeys** menu too.

## Permissions

The app needs two macOS permissions.
The menu shows a ⚠ item for each one that is missing.

1. **Microphone**, to record.
   macOS asks on the first start.
2. **Accessibility**, for the global hotkey and for the synthetic Cmd+V.
   macOS does not ask for this one.
   Turn it on in **System Settings > Privacy & Security > Accessibility**.
   The menu item "Grant Accessibility access" opens that page, and the app arms the hotkey as soon as access is granted.

The build signs the app with a stable local identity, so macOS keeps these grants when you update.

**Free up the Globe key.**
By default, macOS uses fn/Globe for the emoji picker or to switch input sources, which would fire every time you dictate.
Set **System Settings > Keyboard > "Press Globe key to" > "Do Nothing"**.
If you would rather keep that, turn fn off in the **Hotkeys** menu and use another key.

## What it deliberately is NOT

- **Not a cloud service.**
  There is no hosted backend and no account.
  You can point it at another server with the same API, but nothing does that by default.
- **Not live editing.**
  Drafts appear only in the overlay. The app never selects or replaces text in your document while you speak.
- **Not an AI writing tool.**
  It pastes what you said.
  It does not rewrite, summarize or reformat.
- **Not a signed download.**
  There is no notarized `.dmg`.
  You build the app from source with one script, and it is signed with a local self-signed identity.

## Troubleshooting

| What you see | What to do |
|---|---|
| "Server unreachable (whisper-service running?)" | Check `curl http://127.0.0.1:9876/health`. If it fails, run `whisper-service/scripts/install.sh` again. |
| The hotkey does nothing | Check that Accessibility is on for VoiceDictation. On an external keyboard, use F13 (see above). |
| The emoji picker opens when you press fn | Set "Press Globe key to" to "Do Nothing" (see [Permissions](#permissions)). |
| "No speech detected" | Check the [local dictation log](#local-dictation-log) for a silent input, an empty reply or a rejected transcript. |
| The text is in the wrong language | Auto-detect can guess wrong on very short phrases. Choose your language in the **Language** menu. |
| macOS asks for permissions again after an update | The build fell back to ad-hoc signing. Its output says why; see [Stable code signing](docs/DESIGN.md#stable-code-signing). |

To see the app's log, quit it and run it in the foreground:

```sh
/Applications/VoiceDictation.app/Contents/MacOS/VoiceDictation
```

To see what happens to every key press (useful when a key does nothing):

```sh
VOICEDICTATION_LOG_HOTKEYS=1 /Applications/VoiceDictation.app/Contents/MacOS/VoiceDictation
```

```
[hotkey] keyDown(keyCode: 105) flags=0x20800000 device=0x0 -> began
[hotkey] keyUp(keyCode: 105) flags=0x20800000 device=0x0 -> ended
[hotkey] keyDown(keyCode: 51) flags=0x100 device=0x100007c5b -> ignored
```

No line at all when you press the key means macOS never received it - that is the external-keyboard fn case above.

## Build from source

`Scripts/install.sh` does everything.
To only build or only test:

```sh
Scripts/build-app.sh    # swift build -c release, then assembles and signs build/VoiceDictation.app
Scripts/test.sh         # the unit tests (wraps swift test)
```

The project is a Swift Package plus a small bundling script, not an Xcode project, so it builds from the command line with only the Command Line Tools.
How the signing works, what the tests cover, and the manual end-to-end checklist are in [docs/DESIGN.md](docs/DESIGN.md).

## Status

- **Works:** daily use on the author's Macs (Apple Silicon, macOS 27), with Apple and external keyboards, in German and English.
- **Tested automatically:** the core logic (WAV encoding, the HTTP client and its retries, the hotkey state machine, the silence filter, the overlay model, preview scheduling, settings).
  CI builds the app and runs these tests on every push.
- **Tested by hand only:** the microphone, the global hotkey, the paste and the overlay.
  macOS does not allow these to run headlessly; [docs/DESIGN.md](docs/DESIGN.md#manual-end-to-end-check) has the checklist.
- **Not supported:** Intel Macs with the default server (whisper-service needs Apple Silicon), and macOS older than 13.

## Related

- [whisper-service](https://github.com/gapsong/whisper-service): the local Whisper server this app talks to.

## Author

Built by [@gapsong](https://github.com/gapsong), an ML engineer working on LLM compression and quantization ([QA-LoRA in 🤗 PEFT](https://github.com/huggingface/peft/pull/2571), [qpeft](https://github.com/gapsong/qpeft)).
Making large models run fast on small hardware is his field; this app is that idea applied to his own daily work.

## License

[MIT](LICENSE).
