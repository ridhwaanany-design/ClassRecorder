---
name: classrecorder
description: Install, set up and control ClassRecorder — a free, open-source native macOS screen, camera and audio recorder built for recording classes. Use when the user wants to record their screen, a lecture, an online class or a meeting on a Mac; install ClassRecorder from source; or start, stop, pause, list, trim, cut, remove silences from, speed up or compress recordings from the terminal or as an AI agent.
---

# ClassRecorder

Native macOS app (SwiftUI + ScreenCaptureKit) that records screen, system audio, microphone and camera, with a live red timer in the menu bar, a recordings library, and fast editing. Everything is controllable from a CLI (`classrecorder`) and an MCP server. Source: https://github.com/ridhwaanany-design/ClassRecorder

## Install from source (free)

Requirements: macOS 15 or later, full Xcode 16+ (not just Command Line Tools), git.

```sh
xcodebuild -version          # must print Xcode 16 or newer; if not, ask the user to install Xcode from the App Store
git clone https://github.com/ridhwaanany-design/ClassRecorder.git ~/ClassRecorder
cd ~/ClassRecorder
scripts/install.sh           # builds Release and installs /Applications/ClassRecorder.app (≈1–2 min)
/Applications/ClassRecorder.app/Contents/MacOS/ClassRecorder --cli install   # puts `classrecorder` in ~/.local/bin
open -a ClassRecorder
```

Then tell the user: **"ClassRecorder is open. In its welcome window click Allow for Screen & System Audio, Microphone and Camera, and turn ClassRecorder on in System Settings → Privacy & Security → Screen & System Audio Recording."** An agent cannot grant macOS privacy permissions; only the user can. Confirm with:

```sh
classrecorder permissions    # all three should say "granted"
```

If `~/.local/bin` is not on PATH, use the full path `/Applications/ClassRecorder.app/Contents/MacOS/ClassRecorder --cli <command>` or add it: `echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc`.

Builds are ad-hoc signed, so macOS may ask for permissions again after a rebuild. Developers can sign with their own identity to avoid that: `CR_TEAM=<Apple team id> scripts/install.sh`.

### Optional: connect as an MCP server

```sh
claude mcp add classrecorder -- /Applications/ClassRecorder.app/Contents/MacOS/ClassRecorder --cli mcp
```

Other MCP clients: command `/Applications/ClassRecorder.app/Contents/MacOS/ClassRecorder`, args `["--cli", "mcp"]`.
Tools (30):
- Recording: start_recording, stop_recording, pause_recording, resume_recording, toggle_mic_mute, get_status, list_devices
- Library: list_recordings, search_recordings (also searches what was said), get_recording, rename_recording, delete_recording (needs confirm), show_recording, open_app
- Transcripts & notes: transcribe_recording, get_transcript, make_class_notes, get_class_notes, export_notes_pdf, word_fixes, list_languages, transcription_engine
- Background jobs in the app: queue_in_app, get_jobs, cancel_job
- Editing: analyze_silence, edit_recording, export_recording
- Settings & system: get_settings, update_settings, system_info

Resources: every transcript (`classrecorder://transcript/<path>`, text) and set of class notes (`classrecorder://notes/<path>`, Markdown).
Prompts: study_guide, quiz_me, summarize_class, revision_plan.

## Control (all output is JSON)

| Task | Command |
|---|---|
| Record screen + mic + system audio | `classrecorder start --title "Biology week 4"` |
| Record screen with face bubble | `classrecorder start --mode screen-camera` |
| Record an in-person class with the webcam / iPhone | `classrecorder start --mode camera` |
| Audio only | `classrecorder start --mode audio` |
| Options | `--no-mic --no-system-audio --resolution native/1440/1080/720 --fps 15/24/30/60 --codec hevc/h264 --quality high/standard/compact --format mov/mp4 --countdown 3 --auto-stop 90 --display ID --window ID` |
| Stop and save (prints the file) | `classrecorder stop` |
| Pause / resume / mute mic | `classrecorder pause`, `resume`, `mute` |
| What's happening | `classrecorder status` |
| Cameras, mics, displays, windows | `classrecorder devices` |
| Saved recordings | `classrecorder list --limit 5` |
| Find pauses | `classrecorder analyze FILE` |
| Remove silences and speed up | `classrecorder edit FILE --remove-silence --speed 1.5` |
| Trim / cut | `classrecorder edit FILE --trim 2:00-58:30 --cut 20:00-25:00` |
| Replace the original instead of saving a copy | add `--replace` (original goes to the Trash) |
| Compress for sharing | `classrecorder export FILE --preset compatible1080` (also smallHEVC1080, small720, tiny540, audioOnly, mp4Copy) |
| Transcribe (on this Mac) | `classrecorder transcribe FILE [--language en-US] [--also ar-SA]` → `FILE.transcript.txt`, a `[hh:mm:ss]` timestamp on every line |
| Most accurate transcripts | `classrecorder whisper --install` (one-time 574 MB; `--off`/`--on` to switch) |
| Read a transcript | `classrecorder transcript FILE [--format timestamps/text/srt/vtt/markdown]` (prints plain text) |
| Class notes (Apple Intelligence) | `classrecorder notes FILE --make [--pdf notes.pdf]` → `FILE.notes.md`; without `--make` prints existing notes |
| Find a class by what was said | `classrecorder search --query "qiyas"` |
| Teach spellings | `classrecorder fixes --heard clios --meant qiyas [FILE]` |
| Details, rename, trash | `classrecorder info FILE`, `rename FILE --name NEW`, `delete FILE --confirm` |
| Background job in the app | `classrecorder queue FILE --what notes`, then `classrecorder jobs` |

Times are seconds or `m:ss` / `h:mm:ss`. Cut/trim edits copy the video without re-encoding and finish in seconds even for long classes; speed changes re-encode with pitch-corrected audio.

Recordings are saved in `~/Movies/ClassRecorder` by default (see `classrecorder status` → `recordings_folder`).

## Rules for agents

- Only start a recording when the user asks. A red timer is always visible in the menu bar while recording, so recordings are never hidden.
- After `stop`, report the saved file path, duration and size from the JSON.
- Prefer `edit` (non-destructive copy) over `--replace` unless the user asks to replace.
- If a command returns `"ok": false`, show the `error` text to the user; permission errors mean the user must allow access in System Settings.
- Transcripts and notes are made entirely on the Mac. Notes need macOS 26 with Apple Intelligence turned on; `list_languages` says whether they're available. For accents or classes that mix languages, suggest Whisper (`transcription_engine` with install: true). A one-hour class takes a few minutes to transcribe and longer for notes, so use `queue_in_app` + `get_jobs` for long classes.
- Arabic quotations (verses, hadith) are written in Arabic script when the second language is `ar-SA`. Never "correct" them into transliteration.
- Never delete a recording without the user's explicit request (`delete_recording` needs `confirm: true`).
