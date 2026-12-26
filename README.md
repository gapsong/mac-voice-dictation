<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
    <img alt="Voice Dictation" src="docs/assets/logo-light.svg" width="560">
  </picture>
</h1>

<p align="center"><b>Dictation that never leaves your Mac.</b><br>
No cloud. No account. No telemetry. Open source (MIT).</p>

Voice Dictation is a push-to-talk app for the macOS menu bar.
It uses a local Whisper server by default and pastes the result into the focused field.
See [Privacy](#privacy) for exactly what is stored and sent where.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/live-preview-dark.gif">
    <img alt="The recording overlay updates the draft as you speak and clears it on release." src="docs/media/live-preview.gif" width="720">
  </picture>
</p>

## Requirements

- macOS 13 or later and a microphone.
- A compatible Whisper server. The default URL is `http://127.0.0.1:9876`.
  The local server below needs an Apple Silicon Mac and about 3.5 GB of disk.

## Install

### Server

In Terminal, install `whisper-service` unless you already have a server.
This line needs no Git, Homebrew or developer tools:

```sh
cd ~ && curl -fsSL https://github.com/gapsong/whisper-service/archive/refs/heads/main.tar.gz | tar xz && mv whisper-service-main whisper-service && whisper-service/scripts/install.sh
```

It downloads the model (about 1.6 GB) and Python packages (about 1.3 GB), so it takes
several minutes. It ends with `==> ready: whisper-service answers on http://127.0.0.1:9876`.
A `Failed to patch the install name` warning is harmless.

- Keep the folder at `~/whisper-service`. The server runs from there.
- macOS reports that `python` can run in the background. **Login Items & Extensions**
  lists it as an item from an unidentified developer. That is the server. Leave it on.
- To update, run `rm -rf ~/whisper-service`, then the same line again.
  The downloaded model stays.

On a Mac without Command Line Tools, `git` only opens their installer, which can appear
behind Terminal. If you have Git, you can use `git clone https://github.com/gapsong/whisper-service.git`
in `~` instead and update with `git pull && scripts/install.sh`.

### App from a disk image

Download `VoiceDictation-<version>.dmg` from
[Releases](https://github.com/gapsong/mac-voice-dictation/releases), open it and drag
**VoiceDictation** onto **Applications**. The image doesn’t include the [server](#server).

The app is self-signed, not notarized, so macOS blocks the first launch.
Since macOS 15, Control-click **Open** no longer bypasses this.

1. Open VoiceDictation. macOS shows **“VoiceDictation” Not Opened**.
   Click **Done**. **Move to Trash** is the default button, so don’t press Return.
2. Open **System Settings → Privacy & Security** and scroll down to **Security**.
   Next to **“VoiceDictation” was blocked to protect your Mac.**, click **Open Anyway**.
3. In **Open “VoiceDictation”?**, click **Open Anyway** again (not the default **Move to Trash**)
   and enter your password.

If macOS says the app can’t be opened because it was not downloaded from the App Store,
**Allow applications from** is set to **App Store**. This is common on managed Macs.
Change it to **App Store & Known Developers** first. This needs an administrator.
See Apple’s
[Open a Mac app from an unknown developer](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unidentified-developer-mh40616/mac).

### App from source

This needs Xcode Command Line Tools. Run `xcode-select --install` if needed.
Full Xcode is optional.

```sh
git clone https://github.com/gapsong/mac-voice-dictation.git
cd mac-voice-dictation
Scripts/install.sh
```

The installer builds and verifies the new app before asking the old one to quit.
If the old app won’t quit, installation stops without replacing it. Quit it and retry.
On success, the installer opens the new `/Applications/VoiceDictation.app`.
If replacement and rollback both fail, move `previous.app` from the printed path back to
`/Applications/VoiceDictation.app`.

To update the app, run `git pull && Scripts/install.sh` in `mac-voice-dictation`.
To update the local server, see [Server](#server).

## Permissions

- **Microphone:** allow access when prompted so the app can record.
- **Accessibility:** enable **VoiceDictation** in **System Settings → Privacy & Security → Accessibility**.
  This lets the app listen for the global hotkey and send **Cmd+V**.
- **System Audio Recording** (only for [music removal](#music-from-the-speakers)): macOS asks when you
  turn the option on. Change it later in **System Settings → Privacy & Security → Screen & System Audio Recording**.

On first launch, both prompts appear at once. The Accessibility prompt can hide behind the
status window. Choose **Open System Settings**, switch on **VoiceDictation** and enter your
password. You don’t need to restart the app. The status window then shows **Ready**.

Use **Grant** in the status window to fix a missing permission.
If Globe opens the emoji picker or switches input sources, go to **System Settings → Keyboard**.
Set **Press Globe key to** to **Do Nothing**, or disable fn in **Hotkeys**.

## Usage

Click in a text field and hold **fn/Globe** or **F13**. Both are enabled by default.
The startup hint names the first enabled key. Speak, then release the key that started
recording. Keep the field focused until the text appears. Only the final text is pasted.
The app tries to restore your clipboard unless you’ve copied something newer.

Choose **Open Status Window…** in the menu bar to change hotkeys, language, server URL
or **Launch at Login**. If the icon is hidden, reopen VoiceDictation from Applications.

Use an HTTP or HTTPS URL with a host, no query or fragment, and a port from 1 to 65535
if specified. A remote server receives your audio. Use HTTPS and a server you trust.
A server change applies to dictation on the next hold.

Use **Edit Dictionary…** to save words and replacements on the server. Switching servers
reloads the dictionary and disables editing until it loads. If you type while saving,
your newer edits stay in the editor. Save again to send them.

**Live preview is on by default.** Drafts appear in the recording overlay. Each update
sends up to the last 30 seconds of audio to your server, even if you later cancel.
The final request uses the full recording.
In the status window, choose a longer interval for fewer updates or turn off **Live preview**
to send audio only on release.

### Music from the speakers

To dictate while music plays from the Mac’s built-in speakers, turn on **Remove Music from Speakers**
in the menu bar or the status window (off by default, macOS 14.2 or later). While you hold the key, the app
also records what the Mac itself plays and sends it to the server next to your voice, which subtracts it.
This needs a server that supports it; an older server gets the normal recording again. Headphones,
Bluetooth, AirPlay and external speakers are left alone. Live drafts still contain the music; the final
text doesn’t.

### Local dictation log

**Logging is off by default on new installs.** An update keeps your choice; settings
saved before this option existed keep logging on. The log helps diagnose holds that paste nothing: it shows
input levels, the server reply and why a result was rejected. To turn it on, check
**Keep a local dictation log** in the status window.

When on, the app stores transcripts and audio from failed holds
in plain form on your Mac. This includes rejected final replies and the last displayed
draft when available. Keep these files private. Don’t post them in issues.

Choose **Show Dictation Log** in the menu bar to reveal the folder in Finder. It stays empty while logging is off.
The log is `~/Library/Logs/VoiceDictation/holds.jsonl`. Before a new line would take it
over 5 MB, the app moves the log to `holds.jsonl.1`, replacing the previous backup.
For holds that end on release without a paste being sent, the app saves a WAV in `audio/`.
If the microphone stops unexpectedly or captures nothing, the app skips the paste but still saves the WAV.
It keeps the newest 20 WAVs. Short taps and cancellations save no audio.

To stop logging, uncheck **Keep a local dictation log** in the status window.
This leaves existing files in place. To delete them, quit the app, move the entire
`VoiceDictation` log folder to the Trash and empty it.

## Privacy

- **Audio and text stay on your Mac.** The app sends audio only to the server URL in its settings.
  The default is the local [whisper-service](https://github.com/gapsong/whisper-service) on `127.0.0.1`.
  If you enter another server, your audio goes there instead.
- **No account, no analytics, no crash reporting.** The app has no other network code; see
  `Sources/DictationCore/WhisperClient.swift`.
- **Internet is needed only to install.** The server installer downloads uv, Python packages and the
  Whisper model from Hugging Face. After that, the server runs offline and sends no audio anywhere.
- **What stays on disk:** your custom dictionary in `~/.config/whisper-service` and, if you turn it on,
  the [local dictation log](#local-dictation-log) (off by default, plain text transcripts and
  failed-hold audio). Turn the log off or delete it as described there.
- **System audio** (only with **Remove Music from Speakers** on): recorded only while you hold the key,
  sent only with that hold’s audio to the same server, never written to disk, not even in the log.
- **Clipboard:** the app pastes through the clipboard and restores your previous content afterwards.
  A clipboard manager can still record the dictated text.

## Troubleshooting

- **Could not read saved settings:** the app starts with logging and live preview off.
  Review your settings before dictating.
- **Hotkey does nothing:** check [permissions](#permissions) and the **Hotkeys** menu.
  If your external keyboard handles fn internally, map a spare key to F13 in its configurator.
- **Server unreachable:** choose **Check Server**. For the default server, run
  `curl http://127.0.0.1:9876/health`. If it can’t connect, run `~/whisper-service/scripts/install.sh`.
  A `state` of `sleeping` is normal: the model unloads after 30 idle minutes and reloads on the next hold.
- **No speech detected:** turn on the [local log](#local-dictation-log) if it is off and dictate again.
  Then check it for low input levels, an empty reply or a filter match.
  If the input was silent, check which microphone is selected.
- **Dictating during FaceTime/Zoom calls:** while a call uses the built-in mic, macOS gives other apps only a much quieter copy of it. The app boosts that copy, so recording starts immediately. While you hold the key during a call, playback is lowered to 30 % and restored on release (unless you changed the volume meanwhile). If a hold still records only silence, the app says the call is using the microphone: try again or pick another mic.
- **Bluetooth headset:** the app records from another microphone and leaves the system input alone. To use the headset mic, uncheck **Avoid Bluetooth microphones**.
- **Quiet external mic:** the app boosts quiet audio, but raising **Input volume** in **System Settings → Sound → Input** can still help.
- **Wrong language:** switch **Language** from **Auto-detect** (the default) to German or English.
- **Permissions requested again after an update:** check the build output for signing warnings.
  Recheck both [permissions](#permissions).

## Build and test

From the app repository, without installing:

```sh
Scripts/build-app.sh  # Output: build/VoiceDictation.app
Scripts/test.sh       # Run the core tests
Scripts/make-dmg.sh   # Package the signed build: build/VoiceDictation-<version>.dmg
```

See [Design and internals](docs/DESIGN.md) for the key trace, server API, log fields and signing.

## License

[MIT](LICENSE)
