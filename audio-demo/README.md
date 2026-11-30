# audio-demo

Make an audio demo of a Windows app: two AI hosts talking it through, with real screen reader
recordings of the app in use in between. One MP3, the kind of thing you'd post as a podcast episode.

The first one was a 25-minute tour of QuickMail (October 2026). The hosts were written by Claude and
voiced by [Kokoro](https://huggingface.co/hexgrad/Kokoro-82M), a free neural voice engine that runs
on your own PC. Windows Narrator, with the Microsoft Zira voice, read QuickMail running in a test
VM. The approach follows Quill's podcast pipeline (`docs/podcast/` in
[Community-Access/quill](https://github.com/Community-Access/quill)).

The same rig also tests apps: the `sr-test` skill drives an app with NVDA (or Narrator), takes
NVDA's own log of what it said, and checks it against the expected speech for each key press.

It's built to be driven by Claude Code through the `audio-demo` and `sr-test` skills, together with
[vmtest](../vmtest/) for the VM.

## Install

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1
```

You need x64 Python 3.12 and ffmpeg on PATH (`winget install Gyan.FFmpeg`). The installer
creates a Python environment and downloads the Kokoro model (about 340 MB) into
`%LOCALAPPDATA%\audio-demo`, along with Whisper's speech model (about 500 MB). It installs the
skill, and sets `AUDIODEMO_HOME` to the folder you run it from. So run it from the checkout you
keep, not from a temporary worktree. Nothing it does opens a window. `-WhatIf` shows what it would
do.

## What's here

| | |
|---|---|
| `skill\SKILL.md` | The audio-demo skill: the whole flow, and what goes wrong |
| `sr-test-skill\SKILL.md` | The sr-test skill: screen reader speech tests with expected speech |
| `skill\references\quickmail.md` | App-specific notes from the QuickMail demo, a model for other apps |
| `tools\setup-rig.ps1` | Turns a vmtest VM into a recording rig: VB-Audio Virtual Cable, ffmpeg, and Narrator or NVDA (`-ScreenReader`) |
| `tools\clip.ps1` | Records one clip in the VM from a steps file, brings it back with what was said (NVDA's log, or Whisper) |
| `tools\speechlog.py` | Reads NVDA's log: every utterance as text, timed against a clip's key presses |
| `tools\srcheck.py` | Checks what was said against a steps file's expectations; writes a report, or a baseline |
| `tools\test_srcheck.py` | Self-tests for the NVDA log parser and the checker (no VM or models needed) |
| `tools\results_view.py`, `tools\results-view.cmd` | `results-view <run folder>`: one accessible HTML page for a test run, from its `checks.json` (or by file names): a heading per check with its verdict, key by key tables of NVDA's and JAWS's speech, the native comparison, properties with and without JAWS, and links to the raw files. Standard library only; `--help` gives the `checks.json` format |
| `tools\test_results_view.py` | Self-tests for the viewer: the speech cleaner on real samples, both ways of pairing files, and the page's headings and tables |
| `tools\produce.py` | Builds the MP3 from the script, the host voices and the clips, with chapters, and optionally a transcript |
| `tools\test_produce.py` | Self-tests for the clip-start check, script parsing and chapter metadata (no models needed) |
| `tools\transcribe.py` | Whisper transcripts, to check what the screen reader said |
| `tools\samples.py` | A sample of every English voice, to choose hosts by ear |
| `tools\VmFiles.psm1` | Copies files out of the VM, which vmtest's `push` can't do in reverse |
| `vm\demo.ps1` | Runs in the VM: records the audio cable while sending the keys |
| `vm\install-vbcable.ps1` | Runs in the VM: installs the virtual audio cable silently |
| `vm\install-nvda.ps1` | Runs in the VM: installs NVDA silently, after checking its signature |
| `templates\` | A starting script and an example steps file |

## Why a virtual audio cable

A Hyper-V VM has no sound card, so a screen reader in it has nowhere to speak. VB-Audio Virtual
Cable (donationware, from [vb-audio.com](https://vb-audio.com/Cable/); downloaded at setup, not
kept in this repository) gives it a playback device, and ffmpeg records the other end. The
recordings are exactly what the screen reader produced, with nothing played aloud on anyone's
desk.
