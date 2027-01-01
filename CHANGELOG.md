# Changelog

## 1.2.0

- Process local audio from the playhead to the end, then fill earlier gaps in reverse. Seeking reprioritizes missing segments.
- Replace the fixed lookahead duration with three background processing levels. Energy saver is the default.
- Replace the long-lived FIFO reader with acknowledged JSON batches to avoid repeated pipe reads in IINA.
- Show temporary playback speed and restore the previous speed when the arrow key is released. Default IINA seek bindings can intercept these keys. See the [keyboard setup](README.md#arrow-key-setup).

## 1.1.0

- Add local FFmpeg decoding, timestamped transcript caching and partial SRT export.
- Split captions using timing, punctuation and length. Clear stale text after speech stops.
- Add configurable tap-to-seek and hold-to-change-speed controls.
- Buffer incoming audio during live recognition restarts and correct interleaved audio level measurements.

## 1.0.0

- Capture IINA audio with Core Audio Process Tap, transcribe on device with Apple Speech and render captions using an mpv ASS overlay.
