# Orby

A local-first macOS voice assistant powered by **Ollama** — zero API keys required.  
Hold `Fn` to talk, press `Fn + Space` for live type mode, and enjoy a full-screen **Spotify Night-Sky** lyrics constellation visualizer.

## ✨ Live Interactive Demos

Try Orby's visuals right in your browser (no macOS, Ollama, or Spotify needed):

- **[Demo Hub](https://shastolen.github.io/Orby/)**
- **[Orby Faces Demo](https://shastolen.github.io/Orby/faces.html)** — Switch between **Sara**, **Sha**, and **Yellow**; test all 28 emotions, 7 motion animations, assistant states, gaze tracking, and click-to-poke reactions.
- **[Spotify Night Sky Demo](https://shastolen.github.io/Orby/night-sky.html)** — Interactive HTML5 Canvas lyrics constellation visualizer with 3 built-in sample tracks, synced lyrics, 9 color palettes, shooting stars, and live controls.

## 🚀 Quick Start (macOS)

1. Install [Ollama](https://ollama.com) and pull a model (for example `ollama pull llama3.2`).
2. Clone or download this repository.
3. Double-click **`Orby.command`** — the only file you launch.
   - First launch compiles `Sources/*.swift` (~1 minute) into `~/.orby/Orby.app`.
   - Subsequent launches open instantaneously.
   - A one-time setup window guides you through macOS permissions.

## 🗂 Project Structure

```text
Orby/
├── Orby.command          # Only file you launch (compiles Sources/ & bundles Resources/)
├── Sources/
│   ├── main.swift        # App lifecycle, floating windows, Ears/Mouth, PTT, HUD, persistence
│   ├── AI.swift          # FastPath instant commands, Type mode dictation, Fn+Space tap, smartCommand
│   ├── Automation.swift  # CGEvent keyboard/mouse, app lookup, file ops, Safari tabs, execTool
│   ├── Permissions.swift # Unified macOS permissions setup window & requests
│   ├── WebTools.swift    # HTTP helpers, web search, OCR / screen capture, camera, WebIntent
│   └── Spotify.swift     # Full-screen Spotify night-sky overlay window & native bridge
├── Resources/
│   ├── index.html        # Resource overview & links to interactive demos
│   ├── setup.html        # First-launch permissions setup UI
│   ├── ball.html         # Animated characters (Sara · Sha · Yellow) & local Ollama agent loop
│   ├── chat.html         # Chat & settings drawer UI
│   └── spot.html         # Spotify night-sky constellation lyrics visualizer
└── docs/                 # Standalone GitHub Pages demos (no native bridge required)
    ├── index.html
    ├── faces.html
    └── night-sky.html
```

## ⌨️ Controls

| Shortcut | Action |
|---|---|
| Hold `Fn` | Push-to-talk from anywhere |
| `Fn + Space` | Toggle live dictation (type mode) |
| `⌥ Space` | Open/toggle chat window |
| Menu bar → **Spotify night sky** | Launch the full-screen lyrics constellation visualizer |

## Requirements

- macOS 12.0+
- Xcode Command Line Tools (`xcode-select --install`) — prompted automatically if missing
- [Ollama](https://ollama.com) running locally on `http://localhost:11434`
- Optional: Spotify desktop app (plus optional free Spotify Developer Client ID for Web API search/library/playlists)
