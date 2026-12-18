<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
    <img alt="Voice Dictation" src="docs/assets/logo-light.svg" width="560">
  </picture>
</h1>

Voice Dictation is a push-to-talk app for the macOS menu bar.
It uses a local Whisper server by default and pastes the result into the focused field.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/live-preview-dark.gif">
    <img alt="The recording overlay updates the draft as you speak and clears it on release." src="docs/media/live-preview.gif" width="720">
  </picture>
</p>

## Requirements

- macOS 13 or later and a microphone.
- For a source install, Xcode Command Line Tools. Run `xcode-select --install` if needed.
  Full Xcode is optional.
- A compatible Whisper server. The default URL is `http://127.0.0.1:9876`.
  The local server below needs an M-series Mac.

## Install

### Server

In Terminal, install `whisper-service` unless you already have a server.
The first install downloads the model (about 1.6 GB).

```sh
git clone https://github.com/gapsong/whisper-service.git
whisper-service/scripts/install.sh
```

### App from a disk image

Download `VoiceDictation-<version>.dmg` from
[Releases](https://github.com/gapsong/mac-voice-dictation/releases), open it and drag
**VoiceDictation** onto **Applications**. The image doesn’t include the [server](#server).

The app is self-signed, not notarized, so macOS blocks the first launch. Since macOS 15,
Control-click **Open** no longer bypasses this. After the blocked attempt, go to
**System Settings → Privacy & Security → Security**, click **Open Anyway** for VoiceDictation
and enter your password. See Apple’s
[Open a Mac app from an unknown developer](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unidentified-developer-mh40616/mac).

### App from source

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
To update the local server, run `git pull && scripts/install.sh` in `whisper-service`.

## Permissions

- **Microphone:** allow access when prompted so the app can record.
- **Accessibility:** enable **VoiceDictation** in **System Settings → Privacy & Security → Accessibility**.
  This lets the app listen for the global hotkey and send **Cmd+V**.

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

### Local dictation log

**Logging is on by default.** The app stores transcripts and audio from failed holds
in plain form on your Mac. This includes rejected final replies and the last displayed
draft when available. Keep these files private. Don’t post them in issues.

Choose **Show Dictation Log** in the menu bar to reveal the folder in Finder.
The log is `~/Library/Logs/VoiceDictation/holds.jsonl`. Before a new line would take it
over 5 MB, the app moves the log to `holds.jsonl.1`, replacing the previous backup.
For holds that end on release without a paste being sent, the app saves a WAV in `audio/`.
If the microphone stops unexpectedly or captures nothing, the app skips the paste but still saves the WAV.
It keeps the newest 20 WAVs. Short taps and cancellations save no audio.

To stop logging, uncheck **Keep a local dictation log** in the status window.
This leaves existing files in place. To delete them, quit the app, move the entire
`VoiceDictation` log folder to the Trash and empty it.

## Troubleshooting

- **Could not read saved settings:** unlike a fresh install, the app starts with logging
  and live preview off. Review your settings before dictating.
- **Hotkey does nothing:** check [permissions](#permissions) and the **Hotkeys** menu.
  If your external keyboard handles fn internally, map a spare key to F13 in its configurator.
- **Server unreachable:** choose **Check Server**. For the default server, run
  `curl http://127.0.0.1:9876/health`. If it can’t connect, run `scripts/install.sh` in `whisper-service`.
- **No speech detected:** check the [local log](#local-dictation-log) for low input levels, an empty reply or a filter match.
  If the input was silent, check which microphone is selected.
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
