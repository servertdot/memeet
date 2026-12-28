# MeMeet

**A native macOS app for instant voice dictation and dual-channel meeting transcription — 100% local on your Mac.**

MeMeet combines ultra-fast on-device speech recognition ([tinyasr](https://github.com/dkaraush/tinyasr), INT4), native dual-channel meeting capture without virtual audio drivers (**Core Audio Process Tap**), on-device speaker diarization on the Apple Neural Engine (**CoreML WeSpeaker**), adaptive self-learning for your vocabulary, and hybrid AI meeting notes & chat (**Offline Ollama / LM Studio / MLX** or **Cloud APIs**).

<p align="center">
  <img src="docs/screenshots/memeet-summary.png" alt="MeMeet — Meeting Summary" width="960" />
</p>

---

## Features

### Dual-Channel Meeting Capture & Floating Overlay
- **No BlackHole & no Screen Recording permission required:** captures your microphone (**Me**) and system audio (**Remote participants**) on separate channels natively via **Core Audio Process Tap** (macOS 14.2+), with automatic recovery when switching AirPods or audio output devices mid-call.
- **Always-on-top Meeting Overlay:** compact floating control pill with elapsed timer, dual-channel level indicators, pause/resume, stop, minimize-to-button mode, and an upward-expanding live transcript & notes drawer.
- **One-click Copy & Export:** copy or export formatted Markdown summaries and transcripts (`.md`) from the meeting header menu.

<table>
  <tr>
    <td width="64%" valign="top">
      <img src="docs/screenshots/memeet-transcript.png" alt="Dual-channel diarized meeting transcript" />
      <p align="center"><sub>Dual-channel timeline with speaker filters and instant transcript search</sub></p>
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

### Meeting Summaries & Multi-Turn Meeting Chat (Offline & Hybrid AI)
- **Rich Markdown Summaries:** generates clean, structured meeting notes with Key Decisions, Action Items checklists, and Details & Context.
- **Meeting Chat:** ask follow-up questions about any recorded call with full transcript & summary context, multi-turn thread history persisted in SQLite, and one-click prompt suggestions.
- **Offline or Cloud — your choice:** connect to a local OpenAI-compatible server (**Ollama**, **LM Studio**, **MLX**) for 100% offline processing, or use **OpenAI**, **OpenRouter**, **Anthropic (Claude)**, or **Google Gemini** with API keys stored securely in **macOS Keychain**.

<p align="center">
  <img src="docs/screenshots/memeet-chat.png" alt="MeMeet — Meeting Chat" width="720" />
</p>

### Voice Dictation, Floating HUD & Adaptive Self-Learning
- **Ultra-compact Floating HUD:** bottom-center dark capsule with a 9-band vDSP FFT waveform (~47 FPS), live streaming caption above the pill, and automatic macOS system audio ducking during dictation (configurable 0–100%, 5% default).
- **Push-to-Talk & Hands-Free:** hold a key (`Right ⌥`) to dictate or toggle hands-free (`⌥ Space`), lock Push-to-Talk into hands-free by tapping `Space`, or cancel cleanly with `Esc`. Automatically pastes into the active text field (or falls back to clipboard if no text input is focused).
- **Smart Context & Auto-Learn:** reads active window context and your **Personal Dictionary** into `tinyasr`'s Aho-Corasick Context Biasing during beam search. Whenever you fix a word after pasting or inside MeMeet, `EditWatcher` and the diff-learning engine save the replacement pair (`Corrections`) automatically and flash a compact learned-diff pill.
- **Audio File Import:** import and transcribe `.wav`, `.m4a`, or `.mp3` files directly.

<p align="center">
  <img src="docs/screenshots/memeet-dictations.png" alt="MeMeet — Dictations History and Save & Learn" width="960" />
</p>

<p align="center">
  <img src="docs/screenshots/memeet-hud.png" alt="Floating Dictation HUD" width="440" />
  &nbsp;&nbsp;
  <img src="docs/screenshots/memeet-learned-hud.png" alt="Auto-Learned Replacement HUD Pill" width="360" />
</p>

### Customizable Settings & Interface Languages
- **English (default) & Russian UI:** switch the app language anytime in **Settings → General → App Language** without restarting.
- **Independent Speech Recognition Language:** `Auto (RU/EN)` via `tinylid`, `English (EN)`, or `Russian (RU)` — including mixed bilingual technical speech.

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/screenshots/memeet-settings.png" alt="MeMeet General Settings" />
      <p align="center"><sub>General settings: App Language, Recognition Language, Audio Ducking & Auto-Learn</sub></p>
    </td>
    <td width="50%" valign="top">
      <img src="docs/screenshots/memeet-settings-ai.png" alt="MeMeet AI and Models Settings" />
      <p align="center"><sub>AI & Models: Offline LLM, OpenAI/OpenRouter/Claude/Gemini & on-device model status</sub></p>
    </td>
  </tr>
</table>

---

## Installation (macOS)

### Requirements
- **macOS 14.2+** (required for native system audio capture via Core Audio Process Tap; voice dictation works on macOS 14.0+).
- **Apple Silicon (M1 / M2 / M3 / M4)** for prebuilt release binaries (Intel Macs can [build from source](#building-from-source)).
- All on-device models (`tinyasr en-ru-uk`, `silero_vad`, `tinylid`, `tinypar`, and CoreML WeSpeaker) are **bundled inside `MeMeet.app` (~65 MB)** — no separate downloads required.

### Step 1. Download and Install
1. Open **[GitHub Releases](https://github.com/servertdot/memeet/releases/latest)** and download **`MeMeet-0.1.0-arm64.dmg`** (or `.zip`).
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
On first use, MeMeet will prompt for the required macOS permissions (you can also check their status in **Settings → Permissions**):

| Permission | Purpose |
|---|---|
| **Microphone** | Voice dictation and capturing your voice ("Me") during meetings |
| **System Audio Recording Only** | Capturing remote participants via Core Audio Process Tap (no Screen Recording permission needed) |
| **Accessibility** | Global hotkeys, auto-paste into active apps, Smart Context reading, and Auto-Learn edit detection |

---

## Default Keyboard Shortcuts

All shortcuts can be customized in **Settings → Hotkeys** (`⌘ ,`):

| Shortcut | Action |
|---|---|
| `Right ⌥` *(hold)* | **Push-to-Talk:** hold to speak, release to insert text |
| `Right ⌥` + `Space` | Lock active Push-to-Talk recording into **Hands-Free** mode |
| `⌥ Space` | **Hands-Free (Toggle):** start/finish dictation (can also finish with a single modifier tap or `✓`) |
| `Esc` | Cancel current dictation without pasting (optional, configurable in Settings) |
| `⌘ ⇧ D` | Start / stop dictation from the Menu Bar |
| `⌘ ,` | Open **Settings** |

---

## Privacy

- **Audio never leaves your Mac:** speech recognition (`tinyasr` INT4 `en-ru-uk`), VAD (`silero_vad`), language detection (`tinylid`), paragraphing (`tinypar`), and speaker diarization (`CoreML WeSpeaker`) all run **100% locally on-device**.
- Dictation history, meetings, transcripts, chats, personal dictionary, correction rules, and voice profiles are stored locally in SQLite at `~/Library/Application Support/MeMeet/`.
- Network requests are only made if you explicitly enable **Hybrid Cloud API** for LLM summaries, meeting chat, or dictation polishing; API keys are stored in **macOS Keychain**.

---

## Building from Source

Requirements: macOS 14+, Apple Silicon or Intel (`x86_64`), Xcode / Swift 6+, Rust (`cargo`).

```bash
# 1. Build libtinyasr.a (with extended context-phrase limit patch)
./scripts/build-tinyasr.sh

# 2. Download local ASR / VAD / LID / Diarization models (~58 MB)
./scripts/download-models.sh

# 3. Run unit tests
swift test

# 4. Build MeMeet.app and launch
./scripts/bundle-app.sh
open build/MeMeet.app
```

To package reproducible macOS release artifacts (`.dmg`, `.zip`, and `SHA256SUMS.txt`) with ad-hoc signing:

```bash
./scripts/package-release.sh 0.1.0
```

See [PLAN.md](PLAN.md) for the detailed architecture and roadmap.

---

## License

MeMeet uses [tinyasr](https://github.com/dkaraush/tinyasr) (GPLv3) and is therefore licensed under the compatible **GNU GPL v3.0 or later**.
