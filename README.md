# IINA Apple Live Subtitles

[简体中文](README.zh-CN.md) · [Changelog](CHANGELOG.md)

On-device Apple Speech captions for IINA. Toggle with **⌘⇧L**. Choose the spoken
language in plugin preferences. Auto uses the Mac locale.

## Playback and controls

- Local files process from the playhead to the end, then fill earlier gaps in reverse. Energy saver adds a break between non-urgent chunks. The helper uses FFmpeg at
  `/opt/homebrew/bin/ffmpeg` or `/usr/local/bin/ffmpeg` to decode the selected
  internal audio stream in six-second windows with 0.8 seconds of context.
  Speech runs on-device on temporary mono WAVs. First playback and uncached
  seeks may miss early words while the first window is processed.
- The plugin follows mpv playback time and subtitle delay. Seeking reprioritizes
  work. Pausing leaves file recognition running until complete.
  Timed text is cached in `~/Library/Caches/IINAAppleLiveSubtitles/` by file
  path, size, modification date, audio stream and locale. Turn off caching to
  bypass existing entries and stop writing new ones. Remove that directory
  with the plugin stopped to erase saved transcripts.
- Use the SRT menu item to reveal an export of the current session's processed
  windows in Finder. Gaps remain where audio has not yet been processed.
- Streams, external audio, missing FFmpeg and file recognition failures use
  live capture. Live mode freezes the current caption on pause. Both modes
  split on punctuation, timing gaps, duration and width.
- Tap left/right to seek ±5 seconds. Hold for 300 ms for 0.5× / 3× respectively.
  Release restores the original speed. This works independently of captions.
  Disable arrow handling in preferences to restore IINA's own bindings.
- Restart captions after changing recognition or segmentation preferences.
  Run `node --test tests/plugin.test.js` for simulated player tests.

## Arrow key setup

If holding an arrow repeatedly seeks, duplicate the default profile in IINA
Settings → Key Bindings. Select the copy and remove only `RIGHT seek 5` and
`LEFT seek -5`. IINA 1.4.4 can route these menu shortcuts before plugin
listeners. Leave modified shortcuts such as Alt+Right intact. The plugin
handles both taps and holds. To undo this, disable arrow handling and select
your original profile.

## How it works

- **`plugin/`** — an IINA plugin (`main.js`) that launches the helper app, listens for its
  atomic JSON batches through a temporary file, and forwards caption text to the mpv-side renderer via script
  messages. It also exposes preferences (recognition language, autostart, subtitle-track
  integration).
- **`helper/`** — a small Swift command-line app (packaged as a `.app` bundle so macOS
  attributes permission prompts to it, not to IINA) that:
  - Decodes local audio with FFmpeg for on-device file transcription.
  - In live mode, captures IINA's own audio output using the Core Audio **Process Tap** API
    (`AudioHardwareCreateProcessTap`, macOS 14.2+), via a private aggregate device.
  - Feeds that audio into `SFSpeechRecognizer` with `requiresOnDeviceRecognition = true`.
  - In live mode, restarts the recognition task roughly every 55 seconds (refreshes the growing transcript
    and segments long videos), watches for the default system output device changing mid
    playback, and periodically checks for prolonged silence/all-zero audio buffers.
- **`renderer/`** — an mpv Lua script that owns an `ass-events` OSD overlay and builds ASS
  override tags from IINA's current subtitle style (font, size, color, position, margins,
  alignment), including manual CJK-aware line wrapping (libass disables Unicode-aware wrapping
  for native ASS content by default, so space-less CJK captions need to be wrapped by hand).

## Requirements

- macOS 14.4 or later (Core Audio Process Tap API).
- [IINA](https://iina.io) installed in `/Applications` (the build packs the plugin using
  IINA's own `iina-plugin` CLI).
- Xcode command line tools (`xcrun`, `swiftc`, `codesign`).
- FFmpeg for local lookahead. Without it, the plugin uses live mode.

## Building

```sh
./build.sh
```

This compiles the Swift helper, installs it (and the Lua renderer) to
`~/Library/Application Support/iina-apple-live-subtitles/`, stages and packs the IINA plugin,
and leaves a single installable package at:

```
build/iina-apple-live-subtitles.iinaplugin-<version>.iinaplgz
```

The build cleans its staging area and keeps previously packaged versions.

## Versioning

The project version lives in a single place: the `VERSION` file at the repo root (plain
semantic version, e.g. `1.0.0`). `build.sh` reads it and stamps it into the helper's
`Info.plist` (`CFBundleShortVersionString`/`CFBundleVersion`) and the plugin's `Info.json`
(`version`) at build time — the version fields committed in those source files are placeholders
(`0.0.0`) and are not meant to be edited by hand. To cut a new version, edit `VERSION` and
rebuild.

## Installing

**Build on each Mac and repeat both installation steps when upgrading.**
The archive contains the IINA plugin only. The build installs the matching
Swift helper and Lua renderer separately.

1. Run `./build.sh`.
2. Open the produced `.iinaplgz` with IINA, or install it via
   IINA → Settings → Plugins → Install Package.
3. Start a video and press **⌘⇧L** to toggle live subtitles.
4. Grant the Speech Recognition permission when macOS asks.
5. Grant the System Audio Recording permission to the helper app if macOS asks for it.

No Screen Recording permission is required.

## Notes

- All processing is on-device; nothing is uploaded anywhere.
- The recognition language is configurable in the plugin's preferences page; the selected
  language must support on-device recognition on your Mac.
