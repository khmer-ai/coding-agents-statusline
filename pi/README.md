# pi statusline

A multi-line footer dashboard for the [pi coding agent](https://github.com/earendil-works/pi), inspired by the Claude Code statusline layout — model, context window, session stats, and system metrics at a glance on Linux.

## Preview

```text
🦊 Qwen4 35B :medium │ 📂 my-project │ ⛩️ edgexpert-91e6 │ 👨🏻‍💻 dgx │ 🌿 main +2 ~5
🗻 Context ▓▓▓▓░░░░░░░░░░░░░░░░ 16% 119k / 700k tokens
🍵 4m 22s │ ↑1598.1k ↓24.5k │ ♻️ 91% cache │ 🚀 52 t/s
🔥 GPU ▓▓▓▓▓▓▓▓░░ 96% │ 🍙 CPU 12% │ 🧠 RAM 82% │ ⚡ 39W
```

## Features

- **Line 1: Model & Environment**: model name with thinking level (e.g., `:medium`), project folder, host, user, and git branch with staged/modified counts (`+2 ~5`).
- **Line 2: Context Window Progress Bar**: visual fill bar with percentage and precise token counts (`119k / 700k tokens`).
- **Line 3: Session & Throughput Stats**: live session timer, session input/output token totals, prompt-cache hit rate, and live tokens/sec.
- **Line 4: System Metrics**: GPU utilization bar, CPU %, RAM %, and GPU power draw.
- Missing segments are omitted gracefully — the statusline adapts to what's available.
- Async git/GPU polling with caching — never blocks the UI.
- The `/statusline-toggle` command disables the statusline and restores pi's built-in footer.

## Requirements

- **pi ≥ 1.8.0** (Node.js).
- **Linux** for CPU/RAM stats (read from `/proc`).
- **NVIDIA GPU + `nvidia-smi`** for the GPU bar and power draw — both optional; segments omit themselves when unavailable.

## Installation

### Automatic Install (macOS / Linux)

Run the included installer:

```bash
./install.sh
```

The installer copies `statusline.ts` to `~/.pi/agent/extensions/claude-statusline.ts` (saving a timestamped backup of any existing file).

### Automatic Install (Windows)

Run the included PowerShell installer from PowerShell or `cmd.exe`:

```powershell
powershell -ExecutionPolicy Bypass -File install.ps1
```

The installer copies `statusline.ts` to `%USERPROFILE%\.pi\agent\extensions\claude-statusline.ts` (saving a timestamped backup of any existing file).

### Manual Install

1. Copy `statusline.ts` to `~/.pi/agent/extensions/claude-statusline.ts`.
2. Run `/reload` in pi, or restart pi. The new statusline renders immediately.

## Notes

- This is a pi extension (TypeScript), not a `settings.json` statusline command — it replaces pi's built-in footer while enabled.
- Toggle it off with `/statusline-toggle` to restore pi's built-in footer.
- Costs are not shown: pi commonly runs local models (e.g. SGLang), where cost is $0.
- Cache % = `cacheRead / (input + cacheRead + cacheWrite)`.