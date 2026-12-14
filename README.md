# Web Video Watch

[简体中文](README.zh-CN.md) · [Agent instructions](SKILL.md) · [MIT](LICENSE)

Give a video-capable agent a short, audible clip of what’s playing in a browser on macOS. For example, ask it to **find the moment a photo turns into a mask and quote the narration**. The agent can inspect the first clip while the next one records.

Web Video Watch defaults to a hidden, disposable in-app browser tab. It can return a single JPEG or stream short HEVC clips to a video-capable agent. For existing windows, the standalone CLI still supports ScreenCaptureKit.

## Background viewing

Use the [skill example](SKILL.md) with an in-app browser handle and local Node runtime. The helper never requests foreground focus, fullscreen or pointer control. It checks browser visibility, page identity and player bounds around each capture. Close the temporary tab in a finally block. A single player must fit inside a 1:1 viewport.

- `frame()` crops the temporary tab viewport in memory and returns only the player JPEG.
- `record({seconds: 6, fps: 8, onEvent})` timestamps frames on arrival and streams events via onEvent. Target cadence defaults to 5 fps, up to 15 subject to browser throughput. Adaptive cadence is specific to native window recording. Acknowledge the clips after use.
- Audio capture is off by default. Web pages can still make sound. Optional `audioWindow` takes the ID of a verified ChatGPT window, with only the temporary tab open. Audio is app-scoped. Leave it off if other sources could be audible.

## Install

Requires macOS 14+, hardware HEVC encoding, Xcode Command Line Tools, Python 3.9+ and FFmpeg for audio checks. Tested on Apple silicon running macOS 27.2. Earlier supported API versions have not been tested.

```sh
# Install missing dependencies as needed
xcode-select --install
brew install ffmpeg

# Install as a Codex skill, or clone elsewhere for CLI use
git clone https://github.com/Asterracy/web-video-watch.git ~/.codex/skills/web-video-watch
cd ~/.codex/skills/web-video-watch
./scripts/watch windows
```

The first run compiles Swift locally. Allow the host app (for example Terminal) to record the screen and system audio in System Settings → Privacy & Security. Reopen the app if needed. A skill host also needs browser control and a video tool that reads HEVC MP4s.

## Capture an existing window

Start playback and verify the window ID and size from `windows`. The following example assumes a 1512 × 949 window with ID 123. Replace all values for your player. Crop coordinates are **window-local logical points** from the upper left, in x, y, width, height order. Browser chrome and scaling can offset page coordinates. Check a two-second sample locally before sharing.

```sh
./scripts/watch record --window 123 --size 1512x949 --crop 0,50,1512,848 --seconds 30
```

| Mode | Maximum long edge | Maximum fps | Use |
| --- | ---: | ---: | --- |
| auto (default) | 960 | 15 | Motion-adaptive, around 4 fps on slow scenes |
| talk | 768 | 5 | Talks and slides |
| detail | 1536 | 30 | Short actions and small text |

Use `--mode talk` or `--mode detail`. Static windows may produce fewer frames. Audio is mono AAC at 24 kHz. Set `--mute` for video only. Sessions last 1–600 seconds with a 2-second lead clip followed by 15-second clips. Explicit `--segment` (2–60 seconds) sets all lengths unless overridden by `--first` (1–60 seconds). Event elapsedMs measures recorder time, excluding page load.

Read stdout line by line. Expect `session`, `started`, one or more `ready` events, then `done`. Check the exit code and handle errors. A failed capture can remove previously emitted files.

- Read only finalized files at each `ready.path`. Sort by `start`, measured in seconds from capture start. Account for seeking, buffering and playback speed when mapping back to the source.
- Check `audio` for signal, silent, missing, unverified or off. Signal indicates level only. Check `dropped` for encoder backpressure.
- After analysis, run `./scripts/watch ack "$CLIP"` with the absolute path from the event. The agent must call this for immediate cleanup.

## Privacy and limits

Record only permitted material. Stop if playback protection blocks capture. For native window capture keep the same tab selected. Fullscreen and foreground focus are unnecessary. A window resize interrupts capture, but changing tabs inside the same window can expose unrelated content. Audio can include other tabs from the same app. No microphone is requested.

The recorder runs locally. A downstream model may upload clips. Check the content and the model's data handling before passing it on. Files live under `~/Library/Caches/web-video-watch`. A helper expires each session after the requested capture duration plus 30 seconds and `--ttl` (default 1800 seconds). Later invocations sweep abandoned sessions older than 71 minutes. Deleting a local file does not remove remote copies.

## Verification

One 20-second browser playback test using our own animated promo produced four clips totaling 1.33 MB in auto mode with a six-second segment setting. All four decoded with audio. A video model recognized the mask transition and speech in the first clip. Size and latency vary with content and hardware.

A separate six-second hidden-tab test at 732 × 412 targeting 8 fps delivered the initial two-second clip 2.31 seconds after recording began, with audio capture off.

Run `node --test tests/hidden.test.mjs` and `python3 -m unittest discover -s tests -v` for isolated CLI tests. They require no screen permission. To test capture, play a video you own, check a short recording with sound and another with the player muted, then acknowledge both paths.
