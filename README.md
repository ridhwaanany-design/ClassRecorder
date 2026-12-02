<p align="center"><img src="website/icon.png" width="128" alt="ClassRecorder icon"></p>

<h1 align="center">ClassRecorder</h1>
<p align="center"><b>Record your classes on a Mac — screen, camera and sound — beautifully.</b><br>
Native macOS app · menu bar timer you can't miss · built-in library and editor · AI-controllable</p>

<p align="center"><a href="https://classrecorder-app.netlify.app">Website</a> · <a href="#install-from-source-free">Build from source (free)</a> · <a href="#ai-agents">AI agents</a></p>

<p align="center">
  <img src="website/screens/record.png" width="49%" alt="Recording options: screen, screen + camera, camera or audio, with live microphone levels">
  <img src="website/screens/library.png" width="49%" alt="The recordings library with thumbnails, details and actions">
</p>
<p align="center">
  <img src="website/screens/editor.png" width="70%" alt="The editor: waveform, trim, cut, remove silences and speed">
</p>

---

## What it does

- **Four ways to record** — Screen · Screen + Camera (your face in a draggable bubble) · Camera (in-person class via webcam or iPhone Continuity Camera) · Audio only.
- **Sound that's actually there** — microphone and system audio (Zoom, Teams, browser) together, mixed into one track or kept separate; live level meters and a warning if the mic goes silent.
- **High definition** — up to native Retina resolution, 15–60 fps, HEVC or H.264, with an honest "GB per hour" estimate.
- **Impossible to forget it's recording** — a red `● 12:34` pill in the menu bar, a floating timer with Pause / Stop / Mute, a 3-2-1 countdown, and macOS's own recording indicator.
- **Won't lose your class** — files are written in fragments, so even a crash or power cut leaves a playable recording (recovered automatically on next launch). Screen capture reconnects itself if macOS interrupts it. Quitting mid-class saves first. The Mac won't idle-sleep while recording, and it stops safely if the disk fills up.
- **Recordings library** — every recording with thumbnail, date, length, size and resolution; play, rename, share, reveal, delete.
- **Fast editing** — trim, cut, clip, **remove silences** automatically, and **speed up** (1.25×–2×, natural pitch). Cuts don't re-encode, so an hour-long class saves in seconds.
- **Compress** — one click to 1080p HEVC, share-anywhere MP4, 720p, 540p, or audio-only M4A, with estimated sizes.
- **Transcripts, on your Mac** — every class transcribed on this Mac, by Apple's speech recognition or, for the best accuracy, OpenAI's Whisper (an optional one-time 574 MB download that understands accents and classes mixing English with Arabic terms; an hour in about three minutes), a timestamp on every line you can click to jump the video, search across everything you've recorded, subtitles (SRT/VTT). Optionally listens for a second language: Arabic quotations are written in Arabic script, not transliteration.
- **Class notes by Apple Intelligence** — the model reads the whole class first, cleans up the transcript in several passes (every edit checked so nothing is dropped or invented), then writes notes: sections with timestamps, key points, definitions, diagrams, takeaways and review questions. Export as Markdown or a PDF. Nothing is uploaded.
- **Easy sharing** — Share menu with AirDrop, Mail and Messages; "share a smaller copy" compresses on the fly; drag a recording out of the library; ⌘C to copy it.
- **AI-friendly** — a `classrecorder` CLI and an MCP server (31 tools, plus transcripts and notes as resources and study prompts) let Claude, ChatGPT, Codex or any script record, search, transcribe, make notes and edit.
- **Global shortcuts** — ⌥⇧⌘R start/stop, ⌥⇧⌘P pause, ⌥-click the menu bar icon.

## Get it

| | |
|---|---|
| **Ready-to-use app** (supports development) | One download, signed and ready — see the [website](https://classrecorder-app.netlify.app). |
| **Build from source** (free) | Below. Takes about two minutes with Xcode. |

### Install from source (free)

Requires macOS 15+ and Xcode 16+.

```sh
git clone https://github.com/ridhwaanany-design/ClassRecorder.git
cd ClassRecorder
scripts/install.sh                     # builds and installs /Applications/ClassRecorder.app
open -a ClassRecorder                  # allow Screen Recording, Microphone and Camera when asked
```

Builds are ad-hoc signed, so macOS may ask for permissions again after you rebuild. To keep them, sign with your own Apple Development identity: `CR_TEAM=<your team id> scripts/install.sh`.

**Let an AI do it:** paste this into Claude Code, Codex or any coding agent —

> Install ClassRecorder for me by following https://classrecorder-app.netlify.app/skill.md

## AI agents

```sh
/Applications/ClassRecorder.app/Contents/MacOS/ClassRecorder --cli install   # adds `classrecorder` to ~/.local/bin
classrecorder start --mode screen --title "Biology week 4"
classrecorder status
classrecorder stop
classrecorder edit "~/Movies/ClassRecorder/Biology week 4 ….mov" --remove-silence --speed 1.5
classrecorder export FILE --preset small720
classrecorder transcribe FILE --also ar-SA        # on-device; Arabic quotations in Arabic script
classrecorder whisper --install                   # optional: Whisper for the most accurate transcripts
classrecorder notes FILE --make --pdf notes.pdf   # Apple Intelligence class notes
classrecorder search --query "photosynthesis"
```

MCP (Claude Code): `claude mcp add classrecorder -- /Applications/ClassRecorder.app/Contents/MacOS/ClassRecorder --cli mcp`

The full agent guide is [`skill/SKILL.md`](skill/SKILL.md) (also served at [/skill.md](https://classrecorder-app.netlify.app/skill.md)). Automation URLs require a private token stored in `~/Library/Application Support/ClassRecorder/automation/token`, so web pages can't trigger recordings, and the red menu bar timer always shows.

## How it's built

| Piece | File |
|---|---|
| Live capture → crash-safe fragmented QuickTime writer, pause/mute retiming | `ClassRecorder/Core/RecordingWriter.swift`, `PauseTimeline.swift` |
| ScreenCaptureKit (screen + system audio) with auto-reconnect | `ClassRecorder/Capture/ScreenCaptureSource.swift`, `Core/RecordingSession.swift` |
| Camera + microphone (host-clock aligned, mic hot-swap) | `ClassRecorder/Capture/CaptureDeviceSource.swift` |
| Recording state machine shared by every button, hotkey and the CLI | `ClassRecorder/Core/RecorderController.swift` |
| Audio mixdown, compression presets | `ClassRecorder/Core/MediaTranscoder.swift` |
| Editor: edit plans, silence detection, passthrough rendering | `ClassRecorder/Core/Editor.swift`, `UI/EditorView.swift` |
| CLI, MCP server, URL automation | `ClassRecorder/App/CLI.swift`, `Core/Automation.swift` |
| Transcription (SpeechAnalyzer, second-language pass, word fixes) | `ClassRecorder/Core/Transcriber.swift`, `Core/Transcript.swift` |
| Whisper (whisper.cpp on the GPU, model download, hallucination guards) | `ClassRecorder/Core/Whisper.swift`, `Packages/WhisperBinary` |
| Class notes (multi-pass Apple Intelligence pipeline, Markdown/HTML/PDF) | `ClassRecorder/Core/NotesEngine.swift`, `Core/LectureNotes.swift`, `UI/NotesViews.swift` |
| Sharing | `ClassRecorder/UI/Sharing.swift` |
| Menu bar item, floating controls, camera bubble | `ClassRecorder/UI/StatusItemController.swift`, `UI/OverlayWindows.swift` |

## Testing

```sh
xcodebuild -project ClassRecorder.xcodeproj -scheme ClassRecorder test     # unit tests; live speech/notes tests skip if unavailable
scripts/selftest.sh /tmp/cr-selftest                                         # end-to-end inside the installed app
```

The unit tests drive the real writer, transcoder, editor, library and MCP server with synthetic video and audio: pause/resume timing, mic mute, crash recovery, mono-to-stereo mixing, silence removal, speed changes, cancellation. The self-test records every mode for real (screen, separate tracks, screen + camera, camera, audio, single window, countdown cancel, 60 s stability run), then checks each file's duration, tracks, resolution, codec, frame count, picture and sound, and screenshots the menu bar. Its recordings contain whatever is on your screen; keep them private.

## License

MIT. ClassRecorder is free and open source; buying the ready-to-use app supports its development.

Whisper transcription uses [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (MIT) and OpenAI's [Whisper](https://github.com/openai/whisper) large-v3-turbo model (MIT), downloaded only if you choose to.
