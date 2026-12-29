<p align="center">
  <img src="docs/app-icon.png" alt="MeMeet App Icon" width="112" height="112" />
</p>

<h1 align="center">MeMeet</h1>

<p align="center">
  <strong>A native macOS app for instant voice dictation and dual-channel meeting transcription — 100% local on your Mac.</strong>
</p>

MeMeet combines ultra-fast on-device speech recognition ([tinyasr](https://github.com/dkaraush/tinyasr) INT4 or pluggable **Whisper / MLX HTTP** backends), native dual-channel meeting capture & `.m4a` recording without virtual audio drivers (**Core Audio Process Tap** with per-app filtering), on-device speaker diarization on the Apple Neural Engine (**CoreML WeSpeaker**), adaptive self-learning with analytics & JSON backup, and streaming hybrid AI summaries, per-meeting chat, and cross-meeting **Ask All Meetings** Q&A (**Offline Ollama / LM Studio / MLX** or **Cloud APIs**).

<p align="center">
  <img src="docs/screenshots/memeet-summary.png" alt="MeMeet — Meeting Summary" width="960" />
</p>

---

## Features

### Dual-Channel Meeting Capture, `.m4a` Playback & Floating Overlay
- **No BlackHole & no Screen Recording permission required:** captures your microphone (**Me**) and system audio (**Remote participants**) on separate channels natively via **Core Audio Process Tap** (macOS 14.2+), with automatic recovery when switching AirPods or audio output devices mid-call.
- **Microphone Picker & System Audio Per-App Filter:** choose any connected input device (with clean fallback to system default) and optionally restrict Process Tap capture to specific call apps (Zoom, Google Chrome, Slack, etc.).
- **Real Auto-LID in Meetings:** speech-gated on-device language detection (`tinylid`) with a rolling pre-roll buffer automatically picks the right language per channel without dropping opening words.
- **Meeting `.m4a` Audio Recording, Click-to-Play & Offline Re-Transcribe:** automatically saves a mixed AAC `.m4a` recording alongside each call. Play it back inline with speed controls (`0.75×`–`2×`), click any transcript segment to seek directly to that timestamp with live active-segment highlighting, or re-transcribe and re-diarize offline anytime.
- **Always-on-top Meeting Overlay:** compact floating control pill with elapsed timer, dual-channel level indicators, pause/resume, stop, minimize-to-button mode, and an upward-expanding live transcript & notes drawer.
- **One-click Copy & Export:** copy or export formatted Markdown summaries and transcripts (`.md`) from the meeting header menu.

<table>
  <tr>
    <td width="64%" valign="top">
      <img src="docs/screenshots/memeet-transcript.png" alt="Dual-channel diarized meeting transcript" />
      <p align="center"><sub>Dual-channel timeline with inline audio playback, speaker filters, and transcript search</sub></p>
    </td>
    <td width="36%" valign="top">
      <img src="docs/screenshots/memeet-meeting-overlay.png" alt="Always-on-top floating meeting overlay" />
      <p align="center"><sub>Floating live transcript overlay over Zoom, Meet, or Slack</sub></p>
    </td>
  </tr>
</table>

### Local Speaker Diarization & Voice Profiles
- **CoreML WeSpeaker ResNet34 on Apple Neural Engine:** automatically separates remote speakers in system audio into distinct color-coded speaker clusters.
- **Remember Colleagues (`People`):** click any unnamed speaker (`Speaker 2`) in a transcript to rename, merge clusters, or enable **Remember voice** — their 256-dim voice profile is stored in local SQLite so MeMeet recognizes them automatically on future calls and injects their names into Context Biasing.

### Streaming Meeting Summaries, Ask All Meetings & Instant FTS5 Search
- **Real-Time SSE Token Streaming:** watch responses stream token-by-token (with one-click Stop) across **Meeting Summary**, **Meeting Chat**, and **Ask All Meetings** — supported for Ollama/LM Studio/MLX, OpenAI, OpenRouter, Anthropic (Claude), and Google Gemini.
- **Ask All Meetings (Global Cross-Meeting Chat):** ask questions spanning your entire meeting history with hybrid semantic + SQLite FTS5 retrieval, persistent multi-turn chat threads, and clickable source meeting citation pills that jump straight to the referenced call.
- **SQLite FTS5 Instant Search:** BM25-ranked full-text search across meeting titles, summaries, individual transcript segments, and dictation history right from the toolbar.
- **Offline or Cloud — your choice:** connect to a local OpenAI-compatible server (**Ollama**, **LM Studio**, **MLX**) for 100% offline processing, or use **OpenAI**, **OpenRouter**, **Anthropic (Claude)**, or **Google Gemini** with API keys stored securely in **macOS Keychain**.

<p align="center">
  <img src="docs/screenshots/memeet-chat.png" alt="MeMeet — Meeting Chat" width="720" />
</p>

### Voice Command, Live Action Mode & Opt-In Vision Fallback
- **Live Action Mode (`⌃ ⌥ Space`):** continuous hands-free pure action mode powered by neural End-of-Utterance detection, instant voice confirmations (`"Yes"` / `"Cancel"` / `"Second"` / word from candidate title), barge-in cancellation (`"Stop"`), and a dedicated live HUD pill.
- **Zero-Latency Local Routing (CoreML E5 on ANE):** instant offline execution for navigation (`scroll`, hotkeys), background media/volume controls, app launching, cross-window & browser tab switching, in-app search, Apple Shortcuts, and Accessibility UI controls — no Screen Recording permission required.
- **Click & Hold UI Elements:** press or **press-and-hold** any visible macOS / Chrome / Electron control (`"Hold Camera"` → stays held in Live Mode with an amber `HOLD` badge until you say `"Release"` / `"Отпусти"`, press `Esc`, or hit the safety auto-release timeout).
- **Opt-In Vision Fallback for Complex UIs:** disabled by default so zero Screen Recording access is needed out of the box. When explicitly enabled in **Settings → AI & Models**, the multi-step voice agent can capture the frontmost window and use a multimodal LLM (`inspect_screen_vision` / `click_screen_point`) when Accessibility trees are sparse or custom-rendered (Canvas/WebGL/Electron).
- **Partial-Match Proposals, Deep AX Search & Alias Memory:** fuzzy/bilingual substring matching across installed apps, shortcuts, and deep UI trees (up to 3,600 nodes), with ranked confirmation proposals that automatically learn your preferred target aliases so repeated commands execute immediately.
- **Multi-Step Voice Agent & MCP Support:** Observe → Act → Verify loop with safety checkpoints, meeting context RAG (`[[FETCH_MEETING]]`), and local MCP stdio tool servers.

### Voice Dictation, Tactile Earcons, Learning Analytics & Knowledge Backup
- **Ultra-compact Floating HUD:** bottom-center dark capsule with a native **120 FPS Canvas** 9-band FFT waveform, live streaming caption above the pill, and automatic macOS system audio ducking during dictation (configurable 0–100%, 5% default).
- **Granola-Style Tactile Micro-Earcons:** subtle, synthesized acoustic micro-clicks and soft taps (22–75 ms) on dictation start/insert/cancel and Live Mode events, with an enable toggle, volume slider, and per-cue preview buttons in Settings.
- **Smart Dictation Insertion:** reads the focused caret context (~2–5 ms via Accessibility) to close bare sentences with `. ` so thoughts never glue together, continue seamlessly in lowercase after a trailing space (preserving acronyms like `API` / `TinyASR` and English `I`), and **deduplicate overlapping lead-in phrases** when you pause and restart dictation repeating the last words.
- **Push-to-Talk & Hands-Free:** hold a key (`Right ⌥`) to dictate or toggle hands-free (`⌥ Space`), lock Push-to-Talk into hands-free by tapping `Space`, or cancel cleanly with `Esc`. Automatically pastes into the active text field (or falls back to clipboard if no text input is focused).
- **Smart Context, Auto-Learn & Learning Analytics:** reads active window context and your unified **Dictionary** into `tinyasr`'s Aho-Corasick Context Biasing during beam search. Whenever you fix a word after pasting or inside MeMeet, `EditWatcher` saves the replacement pair automatically and flashes a compact learned-diff pill with one-click undo. View KPI metrics, top replacements, and per-app breakdown in **Dictionary**.
- **Knowledge JSON Backup/Import & Opt-In Learning Clips:** export your Dictionary, correction rules, learned aliases, and 256-dim speaker voice profiles to a portable JSON file (import via **Merge** or **Replace**), plus an opt-in local archive of corrected audio clips for future tuning.
- **Audio File Import:** import and transcribe `.wav`, `.m4a`, or `.mp3` files directly.

<p align="center">
  <img src="docs/screenshots/memeet-dictations.png" alt="MeMeet — Dictations History and Save & Learn" width="960" />
</p>

<p align="center">
  <img src="docs/screenshots/memeet-hud.png" alt="Floating Dictation HUD" width="440" />
  &nbsp;&nbsp;
  <img src="docs/screenshots/memeet-learned-hud.png" alt="Auto-Learned Replacement HUD Pill" width="360" />
</p>

### Model Manager, Pluggable ASR Backends & Native macOS Experience
- **In-App Local Model Manager:** inspect installed models (`en-ru-uk.tzf`, `silero_vad`, `tinylid`, `tinypar`, CoreML WeSpeaker, Multilingual E5 Small) and download, switch, or remove additional TinyASR language packs directly in **Settings → AI & Models**.
- **Pluggable ASR Backend (`TinyASR` or `Whisper HTTP`):** stay on zero-latency local `TinyASR` by default, or switch to any OpenAI-compatible HTTP transcription endpoint (**MLX-Audio**, **whisper.cpp server**, or **OpenAI Whisper**) with one-click connection testing.
- **First-Launch Onboarding, Launch at Login & Update Checker:** guided setup wizard for permissions and hotkeys, native **Launch at Login** (`SMAppService`), and built-in **GitHub Releases** update checks.
- **English (default) & Russian UI:** switch the app language anytime in **Settings → General → App Language** without restarting, independently of speech recognition language (`Auto (RU/EN)`, `English`, or `Russian`).

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/screenshots/memeet-settings.png" alt="MeMeet General Settings" />
      <p align="center"><sub>General settings: Audio devices, Per-app filter, Earcons, Launch at Login & Updates</sub></p>
    </td>
    <td width="50%" valign="top">
      <img src="docs/screenshots/memeet-settings-ai.png" alt="MeMeet AI and Models Settings" />
      <p align="center"><sub>AI & Models: Offline/Cloud LLM, ASR Backend, Model Manager & opt-in Vision Fallback</sub></p>
    </td>
  </tr>
</table>

---

## Installation (macOS)

### Requirements
- **macOS 14.2+** (required for native system audio capture via Core Audio Process Tap; voice dictation works on macOS 14.0+).
- **Apple Silicon (M1 / M2 / M3 / M4)** for prebuilt release binaries (Intel Macs can [build from source](#building-from-source)).
- All core on-device models (`tinyasr en-ru-uk`, `silero_vad`, `tinylid`, `tinypar`, CoreML WeSpeaker, and Multilingual E5 Small) are **bundled inside `MeMeet.app`** — no separate downloads required.

### Step 1. Download and Install
1. Open **[GitHub Releases](https://github.com/servertdot/memeet/releases/latest)** and download **`MeMeet-0.4.0-arm64.dmg`** (or `.zip`).
2. Open the `.dmg` and drag **`MeMeet.app`** into your **`Applications`** folder (`/Applications`).

### Step 2. Activate the App with `xattr` (Required)

> [!IMPORTANT]
> MeMeet is distributed with an ad-hoc code signature (without paid Apple Developer ID notarization). When downloaded from the internet, macOS Gatekeeper attaches the `com.apple.quarantine` extended attribute and may block launch with *"MeMeet is damaged and can't be opened"* or *"Apple could not verify MeMeet"*.

To activate MeMeet, open **Terminal** and run `xattr` to clear the quarantine attribute:

```bash
xattr -cr /Applications/MeMeet.app
```

Then launch the app normally from Applications / Launchpad or via Terminal:

```bash
open /Applications/MeMeet.app
```

### Step 3. Grant macOS Permissions
On first launch, MeMeet's **Onboarding Wizard** walks you through permissions (you can also check or re-open setup anytime in **Settings → Permissions**):

| Permission | Purpose |
|---|---|
| **Microphone** | Voice dictation and capturing your voice ("Me") during meetings |
| **System Audio Recording Only** | Capturing remote participants via Core Audio Process Tap (no Screen Recording permission needed) |
| **Accessibility** | Global hotkeys, auto-paste into active apps, Smart Context reading, and Auto-Learn edit detection |
| **Screen Recording *(Optional)*** | Strictly optional — only requested if you enable **Vision Fallback** in **Settings → AI & Models** |

---

## Default Keyboard Shortcuts

All shortcuts can be customized in **Settings → Hotkeys** (`⌘ ,`):

| Shortcut | Action |
|---|---|
| `Right ⌥` *(hold)* | **Push-to-Talk:** hold to speak, release to insert text |
| `Right ⌥` + `Space` | Lock active Push-to-Talk recording into **Hands-Free** mode |
| `⌥ Space` | **Hands-Free (Toggle):** start/finish dictation (can also finish with a single modifier tap or `✓`) |
| `⌃ ⌥ Space` | **Live Action Mode:** toggle continuous hands-free voice command & UI control mode |
| `Esc` | Cancel dictation / release held UI / stop active agent (configurable in Settings) |
| `⌘ B` | Toggle sidebar visibility |
| `⌘ ⇧ D` | Start / stop dictation from the Menu Bar |
| `⌘ ,` | Open **Settings** |

---

## Privacy

- **Audio never leaves your Mac (default):** speech recognition (`tinyasr` INT4 `en-ru-uk`), VAD (`silero_vad`), language detection (`tinylid`), paragraphing (`tinypar`), speaker diarization (`CoreML WeSpeaker`), and semantic routing (`CoreML E5`) all run **100% locally on-device**.
- Dictation history, meetings, `.m4a` meeting recordings, transcripts, global & per-meeting chats, FTS5 search indexes, personal dictionary, correction rules, and voice profiles are stored locally under `~/Library/Application Support/MeMeet/`.
- Network requests are only made when you explicitly use **Hybrid Cloud API**, a remote **Whisper HTTP** endpoint, download additional model packs, or check GitHub Releases for updates; API keys are stored securely in **macOS Keychain**.

---

## Building from Source

Requirements: macOS 14+, Apple Silicon or Intel (`x86_64`), Xcode / Swift 6+, Rust (`cargo`).

```bash
# 1. Build libtinyasr.a (with extended context-phrase limit patch)
./scripts/build-tinyasr.sh

# 2. Download local ASR / VAD / LID / Diarization models (~58 MB)
./scripts/download-models.sh

# 3. Run unit tests (Swift Testing)
swift test

# 4. Build MeMeet.app and launch
./scripts/bundle-app.sh
open build/MeMeet.app
```

To package reproducible macOS release artifacts (`.dmg`, `.zip`, and `SHA256SUMS.txt`) with ad-hoc signing:

```bash
./scripts/package-release.sh 0.4.0
```

See [PLAN.md](PLAN.md) for the detailed architecture and roadmap.

---

## License

MeMeet uses [tinyasr](https://github.com/dkaraush/tinyasr) (GPLv3) and is therefore licensed under the compatible **GNU GPL v3.0 or later**.
