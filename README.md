# Musa Walker

**A lightweight, native macOS companion app that brings your AI voice agent to life across one or more Macs.**

![Musa Walker Preview](docs/preview.png)

Musa Walker renders an articulated 60fps CoreAnimation character that skips smoothly across multiple Mac displays (synced over LAN or Tailscale), pauses periodically for natural idle gestures, and stops to face you with real-time audio-reactive lip-sync the moment a voice call starts.

---

## Features

- **Multi-Mac Seamless Runway:** Connect 1, 2, 3, or more Macs over Tailscale or LAN. One Mac runs as the `conductor` and coordinates a single virtual runway so the character walks cleanly off the right edge of Mac 1 onto the left edge of Mac 2 and Mac 3. Offline Macs drop out automatically so your character never disappears.
- **Live Voice-Call Lip-Sync (`ScreenCaptureKit`):** Isolates audio from Meta's **Muse** app (`com.meta.endo`) by default — or switches to **Any Voice Call** mode — so your companion stops on whichever Mac is active, turns to face you, listens attentively while you speak, and lip-syncs smoothly in real time when speaking back.
- **Auto-Tuck Native Call Window:** Automatically slides the native Muse window off-screen to a 4px corner sliver during calls (without hiding or suspending the Catalyst app, so calls never drop) and restores it when you toggle Musa off.
- **10 Prop-Free Idle Gestures:** Between skips, Musa pauses mid-screen to rotate through natural body & hand gestures: friendly wave, two-handed jump-wave, overhead stretch, shoulder shrug, groove dance, jumping jacks, bodyweight squats, curious look-around, vibing head-nod, and watch check.
- **Zero-Bloat Native Swift:** Pure `AppKit` + `QuartzCore` + `ScreenCaptureKit` + `CoreAudio` + `Network.framework`. No Electron, no background browser, tiny memory footprint.
- **Instant One-Click On/Off:** Click the **Musa** icon in your Dock or press **`⌘⇧H`** to toggle visibility across your entire fleet at once.

---

## Quick Start

### Requirements
- macOS 15.0 or newer (Apple Silicon or Intel)
- Xcode Command Line Tools (`swiftc`)

### Build & Run (Single Mac)

```bash
git clone https://github.com/rickndanger-ctrl/musa-walker.git
cd musa-walker
./build.sh
cp -R MusaWalker.app /Applications/
open /Applications/MusaWalker.app
```

> **Tip (Persistent macOS Permissions):** By default, `build.sh` ad-hoc signs the app (`SIGN_IDENTITY=-`). If you have an Apple Developer ID certificate, pass it so macOS remembers Screen & System Audio Recording permissions permanently across rebuilds:
>
> ```bash
> SIGN_IDENTITY="Developer ID Application: YOUR NAME (TEAMID)" ./build.sh
> ```

---

## Multi-Mac Setup (Tailscale / LAN)

On first launch, Musa Walker creates `~/.config/musa-walker/config.json`.

**On Mac 1 (Conductor):**
```json
{
  "role": "conductor",
  "screenId": "mac-1",
  "screens": ["mac-1", "mac-2", "mac-3"],
  "conductorHost": "127.0.0.1",
  "syncPort": 47777,
  "httpPort": 47778,
  "walkSpeed": 175,
  "heightFraction": 0.45,
  "stageMode": false
}
```

**On Mac 2 & Mac 3 (Clients):**
Set `"role": "client"`, give each Mac its `"screenId"` (`"mac-2"`, `"mac-3"`), and point `"conductorHost"` to Mac 1's Tailscale or LAN IP. Launch `MusaWalker.app` on each Mac — they auto-join the runway immediately.

---

## Controls & Shortcuts

| Control | Action |
| :--- | :--- |
| **Dock Icon** / **`⌘⇧H`** | Toggle Musa **On / Off** across all connected Macs |
| **`⌘⇧M`** | Toggle manual **Talk / Call Demo Mode** |
| **`⌘⇧S`** | Toggle **Transparent Overlay** vs **Full-Screen Studio Stage** |
| **Menu Bar Icon** | Size presets (`30%` – `82%`), `Muse App Only` vs `Any Voice Call`, `Auto-Tuck Native Muse Window`, `Enable Live Lip-Sync Audio` |

### Local HTTP Control API (Port `47778`)
Trigger Musa from external scripts, iOS Shortcuts, or voice relays:
- `GET  /status` — returns live audio capture and tracking status
- `POST /call/start` — pause walking and enter listening mode
- `POST /call/talk?level=0.8` — drive live mouth openness (`0.0`–`1.0`)
- `POST /call/stop` — end external call and resume strolling

---

## How "Trigger: Muse App Only" decides

Musa treats Muse as on a call when either of these is true:

1. Muse shows its call controls ("End call" / "Cancel voice call"). This check needs the Accessibility
   permission on that Mac; without it, only rule 2 applies there.
2. The per-app audio capture heard a voice in the last 5 seconds **and** Core Audio says a sound client
   owned by Muse is playing.

The second half of rule 2 was added on 2026-12-03. The capture for Muse also carried the Gemini app's
voice, because Muse, Gemini and Safari all play through a `com.apple.WebKit.GPU` helper process with the
same bundle id. With Muse silent, any of them could start a "call" on every screen. A helper is now
matched to its app by the process responsible for it (`VoiceMonitor.museAudioState()`).

`curl http://127.0.0.1:47778/status` shows the verdict: `museAudio` is `live`, `quiet` or `unknown`
(`unknown` = Core Audio gave no client list, and Musa behaves as it did before the check),
`callWindow` is rule 1, `call` is the verdict on this Mac, and `sinceVoice` is how many seconds ago the
capture last heard a voice (999 = not since launch). A small `sinceVoice` with `museAudio` `quiet` and
`call` false is another app talking and Musa correctly ignoring it.

Those four fields say when a call is on, so they are given only to the Mac asking itself: the
request must come from a loopback address, name `127.0.0.1`, `localhost` or `[::1]` in its Host
header, and carry no Origin header (`src/StatusAccess.swift`). Another device, or a web page, gets
`/status` without them. To read them on another Mac, run the `curl` there (for example over `ssh`).

Both rules are plain code (`src/MuseOnlyRule.swift`, `src/StatusAccess.swift`). `./test.sh` checks
them without audio hardware or a network, including the case above and its opposite (real Muse
sound must still count).

## Customizing Your Own Character

Replace the 6 transparent PNG layers in `assets/parts/` (`part_head.png`, `part_torso.png`, `part_arm_left.png`, `part_arm_right.png`, `part_leg_left.png`, `part_leg_right.png`) or adapt `extract_parts.py` to rig your own character art, then re-run `./build.sh`.

---

## License

MIT License — see [LICENSE](LICENSE).
