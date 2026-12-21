# Glide

Fast, local-first native Swift 6 macOS desktop & voice agent with first-class Raycast integration and an encrypted Tailscale iPhone mirror — powered by **[FluidInference/FluidAudio](https://github.com/FluidInference/FluidAudio)** (`Parakeet Ultra` CoreML on the Apple Neural Engine). Zero Electron, zero Python runtime, **0 LLM tokens** on direct commands.

Inspired by the strongest ideas from `opensky`, `altitude`, `localdive`, `opendive`, `OpenSkydive`, `freefall`, and [`benson`](https://github.com/kenveroworks/benson) (MIT).

## Measured Performance (Apple M1, 11 live commands)

| Path | Median | Tokens |
| :--- | ---: | ---: |
| **Text / Raycast / CLI → OS action** *(no STT)* | **10.8 ms** | 0 |
| **Voice PTT → OS action** *(incl. local ANE STT)* | **127.5 ms** *(120 ms median STT)* | 0 |
| **Self-test suite** (`make test`) | 227 passed, 0 failed | 0 |
| **Fuzz & live-socket suite** (`GlideSelfTest --fuzz`) | 3,866 passed, 0 failed | 0 |

*(Direct commands resolve on-device via T0–T2 without uploading pixels or calling an LLM. Open-ended multi-step visual tasks escalate to T4–T5 and are bounded by the configured local/cloud model's TTFT.)*

## 6-Tier Local-First Escalation Ladder

| Tier | Mechanism | Typical Cost |
| :--- | :--- | :--- |
| **T0** | Deterministic local grammar, multilingual scroll/nav, relative repeats (`again`), multi-step undo (`ActionJournal`), zero-token screen watchers (`LocalWatcherManager`), saved workflows, Raycast deeplinks | 0 tokens, ~0.1–3 ms |
| **T1** | Push-based `AXLiveCache` (`AXObserver` + `NSWorkspace`), verb-less unique-button matching, `AXMenuBar`, background `AXPress` | 0 tokens, ~5–16 ms |
| **T2** | macOS semantic bridge: `NSWorkspace`, AX window tiling, Apple Shortcuts, Spotlight (`mdfind`), `raycast://` | 0 tokens, ~5–40 ms |
| **T3** | `ScreenCaptureKit` (persistent idle `SCStream`, password managers excluded) + single-pass Apple Vision OCR on ANE with exact substring bounding boxes (`top.boundingBox(for:)`) and cursor-proximity tie-breaking | 0 tokens, ~50–90 ms |
| **T4** | Compact **delta-only** scrubbed AX+OCR digest + single-pass logprobs decider + streaming 1-line DSL (supports native OpenAI `/v1/responses` with `store: false`, `prompt_cache_key`, optional Fast Mode & persistent `wss://` WebSocket chaining, Anthropic prompt caching, Gemini, and local Ollama/LM Studio/MLX) | ~150–400 text tokens, **0 pixels** |
| **T5** | `Accelerate` (`vImage`) 8×6 tile-diff skips unchanged frames, masks `AXSecureTextField` and OCR-detected secrets directly in pixels (`PixelRedactor`), and sends **only the changed ROI crop** (max 512 px) | Minimal image tokens |

## Fast Local Speech-to-Text & Opt-In Voice Upgrades (Apple Neural Engine)

- **Default: `ultra` (Parakeet Ultra 0.6B)** — 25 European languages, runs on the ANE so CPU & GPU stay free.
- **Also supported:** `phonon2` (fastest English ANE encoder, macOS 15+), `phonon25`, `redux`, `bark3-clean`, `v2`, `v3`, `ja`, `110m`.
- **Decode-time custom vocabulary** boosts `Glide`, `Raycast`, and running macOS app names.
- **Auto-unloads after 3 idle minutes** to keep background RAM low.
- **Opt-in local voice upgrades** (all OFF by default, zero silent downloads, zero RAM when disabled):
  - **Silero VAD (`silero`):** CoreML neural voice activity detector via `FluidAudio.VadManager` (~2 MB).
  - **Neural Echo Cancellation (`aec`):** `FluidAudio.LocalVqeManager` + macOS 14.2+ Core Audio Process Tap (`SystemAudioLoopback`) cancels loud laptop-speaker audio, auto-skipping on headphones or quiet output (~19 MB).
  - **Smart Turn v3.2 (`smart-turn`):** CoreML prosodic end-of-turn detector (~16 MB, BSD-2-Clause, pinned HuggingFace revision with per-file SHA-256 verification).
  - **Voice ID (`voice-id`):** CoreML `wespeaker_v2` speaker verification on macOS 15+ (~8 MB, stores only a ~1 KB per-device centroid at mode `0600`, zero raw audio).

```bash
glide stt-setup ultra                   # or phonon2, redux, bark3-clean, v2, v3, ja, 110m
glide transcribe sample.wav
glide voice-setup silero                # or aec, smart-turn, voice-id
```

## Multi-Step Undo & Zero-Token Screen Watchers

- **Multi-Step Rewind (`ActionJournal`):** Tracks reversible task actions (app switches, opened URLs, typed text, clipboard edits) and unwinds them in reverse order via `"undo all of that"` / `"rewind that"` or `glide undo`.
- **Zero-Token Local Watchers (`LocalWatcherManager`):** Polls locally every 1.5s ($0 while waiting, auto-expires after 30 minutes, pauses while privacy-protected apps are frontmost):
  - Visual completion (dHash motion → 3 stable polls): `"tell me when this build finishes"`
  - OCR keyword trigger + follow-up command (gated by `SafetyGate`): `"click Join when the host starts"`
  - Cancel anytime with `"stop watching"`, `"cancel watchers"`, or `glide watch cancel`.

```bash
glide undo
glide watch "tell me when this build finishes"
glide watch cancel
```

## Tailscale / iPhone Remote Mirror (Optional)

Pilot your Mac from your iPhone over your encrypted Tailnet — no open ports, no relay servers, no App Store/Xcode needed:

- **Zero-config transport:** `Network.framework` (`NWListener`) single-port HTTP + WebSocket server bound strictly to `127.0.0.1` (for `tailscale serve` HTTPS/WSS + `Tailscale-User-Login` headers) or a strict Tailnet IP (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`). Wildcard `0.0.0.0` / LAN binds are rejected.
- **Keychain pairing token:** 60-bit `XXXX-XXXX-XXXX` token stored in Keychain, constant-time verified, `HttpOnly; SameSite=Strict` session cookies, brute-force rate limiting, and optional `remoteAllowedUsers` allowlist.
- **3-tier UI mirror:**
  1. **Tile-Diff (`tiles`, default):** Reuses `FrameDiffer`'s 8×6 grid; sends one base JPEG then only changed JPEG tile patches (**0 B/s** when idle).
  2. **Hardware Video (`video`):** Apple Silicon **VideoToolbox** H.264/HEVC (`VTCompressionSession`) → WebCodecs `VideoDecoder` straight onto `<canvas>` (0 fps when idle, automatic fallback to `tiles`).
  3. **Semantic Tap List (`semantic`):** Numbered `ScreenElement` JSON only (~1–3 KB/screen, **0 pixels**).
- **Embedded Safari PWA:** Served directly by `GlideApp` (`Add to Home Screen`) with pinch-to-zoom, tap-to-click, long-press right-click, swipe-to-scroll, optional `#` hint overlay, **push-to-talk 16 kHz PCM streaming** to your Mac's warm Parakeet Ultra ANE, inline **Allow Once / Deny** approval sheet (with swipe-to-dismiss), and an instant **Stop** kill switch.
- **macOS sleep & lock-screen handling (`MacPowerMonitor`):**
  - Holds `IOKit` `IOPMAssertion` (system + display) only while an iPhone client is connected (or Keep Awake is toggled on) and wakes the display on demand via `IOPMAssertionDeclareUserActivity`.
  - Detects `CGSSessionScreenIsLocked` / `com.apple.screenIsLocked`, pauses capture and rejects input cleanly, and links to macOS Screen Sharing (`vnc://`) over Tailscale for unlocking.

```bash
glide remote enable --serve   # starts 127.0.0.1:7842 + `tailscale serve --bg`
glide remote token            # prints the Keychain pairing code
glide remote doctor           # checks Tailscale, sleep/clamshell, lock state, and signing
```

## Build, Test & Install

### Precompiled Release (Apple Silicon)

Download `Glide-<version>-macos-arm64.zip` and `SHA256SUMS` from [GitHub Releases](https://github.com/wrong-nebula/glide/releases):

```bash
shasum -a 256 -c SHA256SUMS
unzip Glide-*-macos-arm64.zip
mv Glide.app /Applications/
xattr -dr com.apple.quarantine /Applications/Glide.app
ln -sf /Applications/Glide.app/Contents/Resources/bin/glide ~/.local/bin/glide
```

> Releases are currently ad-hoc signed (not notarized). Moving `Glide.app` to `/Applications` avoids macOS App Translocation; you may also approve it once under **System Settings → Privacy & Security → Open Anyway**. Because ad-hoc signatures change per build, macOS may ask to re-grant Accessibility/Screen Recording permissions after upgrading.

### From Source

Requires macOS 14+ and Swift 6 (Xcode Command Line Tools are enough — no full Xcode required).

```bash
make test       # run offline self-tests
make demo       # zero-permission Practice sandbox demo
make bench      # warm Tier-0 & Practice latency benchmark
make install    # builds Release dist/Glide.app -> ~/Applications & ~/.local/bin/glide
```

Release builds target `-mcpu=apple-m1` for portability across Apple Silicon Macs; set `GLIDE_NATIVE_CPU=1` for local host-tuned builds, or pass `--package` to emit a versioned zip and `SHA256SUMS`. To preserve macOS Accessibility/Screen Recording permissions across rebuilds instead of ad-hoc signing, pass a persistent signing identity (uses inside-out hardened-runtime signing with `scripts/Glide.entitlements`):

```bash
GLIDE_SIGN_IDENTITY="Your Signing Cert" ./scripts/build-app.sh
```

## Raycast Extension

See [`raycast-glide/`](./raycast-glide):

```bash
cd raycast-glide
npm install
npm run dev
```

Includes 11 commands (`Do with Glide`, `Ask Screen`, `Guide Me`, `Show Screen Numbers`, `Toggle Voice & Overlay`, `Tile Window`, `Workflows`, `App Notes`, `Doctor & Permissions`, `Stop Agent`, `Glide Status` menu bar) plus **6 Raycast AI Tools** usable via `@glide` in Quick AI and AI Chat.

## Safety & Privacy

- **Cloud sharing is OFF by default.** Nothing leaves your Mac until you explicitly set `allowCloud = true`.
- **No screen history on disk.** Only config, workflows, per-app notes, remembered preferences, and scrubbed telemetry JSONL are stored (mode `0600`).
- **Local Privacy Shield (`PrivacyPolicy` + `PixelRedactor` + `SecretScrubber`):**
  - Excludes password managers, 2FA authenticators (1Password, Bitwarden, Apple Passwords, Keychain Access, Dashlane, KeePassXC, LastPass, Proton Pass, NordPass, Enpass, RoboForm, Keeper, Signal, Authy, Ente Auth, Yubico Authenticator), `SecurityAgent`, and Glide itself (`sharingType = .none`) across `ScreenCaptureKit`, Accessibility, OCR, and `SafetyGate` — locally and on the remote iPhone mirror.
  - Scrubs API keys, JWTs, PEM blocks, credit cards, IBANs, SSNs, and credentialed URLs from AX/OCR digests and window titles via a zero-false-negative ~50 ns UTF-8 prefilter, and paints opaque black bars over `AXSecureTextField` frames and OCR-detected secrets directly in pixels before encoding.
- **Hardened deterministic `SafetyGate`** outside the model:
  - Hard-blocks password typing (`AXSecureTextField`), self-clicks, credential/Keychain dumps and Glide config tampering (even with quote/backslash/zero-width obfuscation), `openApp` flag/path traversal, unsafe browser URL schemes (`javascript:`, `data:`, `blob:`, `file:`, `chrome://`), and secret-bearing outbound URLs.
  - Flags 17-language sensitive UI actions (`send`, `delete`, `pay`, `publish`, `rm -rf`, `cmd+q`, etc.), tracks **session web-taint** to gate Terminal/Spotlight/URL exfil after browsing, and supports a SHA-256 exact-repeat session allowlist (never remembering web-tainted or high-privilege actions).
  - Instant kill switches: **`Esc Esc`**, **`Option + Esc`**, and a **physical mouse-move kill switch** (≥ 28 pt physical cursor movement while acting; synthetic Glide events are tagged and ignored), plus stale-target re-verification on `Allow Once`.

## License

[MIT](./LICENSE) — optional voice & privacy upgrades adapted from [Benson](https://github.com/kenveroworks/benson) (MIT); optional runtime-downloaded models carry their respective upstream licenses (FluidAudio / LocalVQE Apache-2.0, Smart Turn v3.2 BSD-2-Clause, `wespeaker_v2` CC-BY-4.0).
