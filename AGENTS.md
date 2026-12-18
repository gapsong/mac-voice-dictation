# Contributor rules

## Keep one home for each fact

- Put setup, user actions and privacy controls in the [README](README.md).
  Keep the light and dark preview GIFs above the first section.
- Explain implementation choices in [Design](docs/DESIGN.md). Keep rules here.
  Update the existing section instead of adding a feature recap to each file.
- Use synthetic examples. Never publish real logs, audio, transcripts or device IDs.

## Preserve behavior

- Keep testable decisions in `DictationCore` and AppKit in `VoiceDictation`.
  Use the shared status observers and settings actions. Don’t copy state into each window.
- Preserve single-key config migration and hold ownership. Cancel on re-arm.
  Check the [event trace](docs/DESIGN.md#hotkeys) before diagnosing a missing key.
- Keep the overlay non-activating. Never call `makeKeyAndOrderFront` on it.
  Only an accepted final result may reach `TextInserter`.
- Keep [preview](docs/DESIGN.md#live-preview) snapshots bounded. Test that busy ticks
  skip the copy and late replies can’t change a new draft. Never wait for a draft on release.
- Preserve the final health wait, retry budget and off-main encoding. Test cold
  starts and long holds when changing the client. Change the API in `whisper-service` first.
- Keep system certificate validation. Don’t add a trust-all delegate.
- Anchor silence patterns to the whole normalized utterance. Keep “Thank you.”,
  “Vielen Dank.” and ordinary sentences mentioning a broadcaster as passing cases.
- Preserve the [dedicated signing identity and fallback](docs/DESIGN.md#stable-code-signing).
  Don’t use the login keychain or ignore signing or search-list errors.
- After editing `Resources/AppIcon.svg`, run `Scripts/make-icon.sh` with `uv` and
  `iconutil`. Include the regenerated `.icns` and keep both README logos in sync.

## Verify changes

Use Swift Testing, not XCTest. Run the [local build and tests](README.md#build-and-test)
on macOS. Run `/bin/bash Tests/scripts/install.sh` and `/bin/bash Tests/scripts/make-dmg.sh`
separately from the repository root for the installer, signing and disk image checks. These use stand-ins, not the real keychain or app.
Report skipped checks separately. Quit the installed app before launching a local build.

Before release, check on a real Mac:

1. Follow [Install](README.md#install). Confirm permission warnings clear and the
   server check reports a state. Reopen the running app and close the status window.
   Check that no permanent Dock icon remains.
2. Copy a sample, focus a text field and dictate with each default key separately.
   Verify the overlay leaves focus, document and clipboard alone during recording.
   Check that recording gives way to transcription and insertion, then fades out.
   Expect one paste. Paste again by hand to verify clipboard restoration.
   Repeat with a target that copies a different sample on paste. After a second,
   paste by hand and check that the newer sample survived.
3. Speak long enough for drafts to wrap. Check that the latest words stay visible,
   corrections light up and the panel doesn’t shrink mid-draft. Release during a draft
   request and check for one paste. Repeat with Reduce Motion on.
   With preview off, expect status only and a normal paste.
4. Change hotkeys mid-hold. Expect no paste and no stale draft on the next hold.
   Restart after changing language, hotkeys, server, preview, logging and login settings.
   Verify the choices persist and restore the original settings.
5. Use an unreachable loopback port and synthetic input. Expect a visible error, no paste
   and no crash. Restore the working URL and verify recovery.
6. With the status window open, choose **Set Server URL...** in the menu bar.
   Use two test servers with different dictionaries and delayed replies. Check that the
   fields stay locked until the new words load and a late reply can’t replace them.
   Edit again during a save. Verify the newer text remains marked unsaved.
