<p align="center">
  <img src="docs/logo.png" alt="Onyx Logo" width="112" />
</p>

<h1 align="center">Onyx</h1>

<p align="center">
  <strong>Zero-Docker, hardware-aware local AI studio for Windows &amp; Ollama.</strong><br/>
  Matte-obsidian chat UI · 1-click recommended models · Remote Tailscale + iOS PWA · Isolated Guest access · Optional PC Agent
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: AGPL-3.0" src="https://img.shields.io/badge/license-AGPL--3.0-blue.svg" /></a>
  <img alt="Platform" src="https://img.shields.io/badge/platform-Windows%2010%2F11-60a5fa.svg" />
  <img alt="Runtime" src="https://img.shields.io/badge/runtime-PowerShell%205.1%20%2B%20Ollama-22d3ee.svg" />
  <img alt="Dependencies" src="https://img.shields.io/badge/docker-none-a78bfa.svg" />
</p>

---

## Why Onyx?

Most self-hosted LLM UIs require Docker, Python virtual environments, Node build steps, or databases. **Onyx** runs natively on any Windows 10/11 PC with just **PowerShell 5.1** and **Ollama** — zero containers, zero npm, zero telemetry leaving your machine.

On startup, Onyx automatically detects your **GPU (NVIDIA / AMD / Intel) or CPU-only mode**, **VRAM / RAM**, **CPU**, and **OS**, tunes its UI copy and context limits accordingly, and suggests the best official Ollama models for your exact PC tier — with **1-click install** and live progress bars (nothing is downloaded automatically without your click).

## Screenshots

<p align="center">
  <img src="docs/preview-desktop.png" alt="Onyx Desktop UI" width="76%" />
  &nbsp;&nbsp;
  <img src="docs/preview-mobile.png" alt="Onyx Mobile iOS PWA" width="19%" />
</p>

## Key Features

- **Hardware Auto-Detection & Tiered Model Manager**
  - Reads NVIDIA VRAM/temp/power/load via `nvidia-smi` (with Windows desktop VRAM reserve & usable-VRAM math), AMD/Intel VRAM via WMI + 64-bit registry fallback, CPU, RAM, and free disk space in your Ollama models directory (`fitStatus` + `< 2 GB` pull protection).
  - Reads live Ollama `/api/show` capabilities (`vision`, `tools`, `thinking`) and tracks per-model load outcomes (`loaded` / `failed`).
  - Recommends verified official Ollama models matched to your tier — with 1-click streaming install (`POST /api/models/pull`), custom tag pull, and delete.
  - Automatically routes attached images to an installed vision-capable model when your active model is text-only.
- **Multi-Language UI (Auto-Detected from Your PC)**
  - Automatically matches your Windows PC language (or browser locale for remote phones/guests) across **10 languages**: English, Português (Portugal), Português (Brasil), Español, Français, Deutsch, Italiano, Nederlands, 简体中文, and 日本語.
  - **English is always listed first** in the sidebar footer switcher, login overlay, and **Settings → General** for instant 1-click switching.
- **Calm, Native-Feeling Interface & iOS PWA**
  - Matte-obsidian UI with pinned & time-grouped conversations, inline rename, `Ctrl+K` Command Palette, IDE-style code block headers with copy buttons, toast notifications, and thinking-block scroll preservation.
  - Ready for **iOS Safari → Share → Add to Home Screen** with opaque `180×180` icon, `manifest.webmanifest`, `viewport-fit=cover`, and full notch/Home Indicator safe-area insets.
- **Secure Remote Access & Guest Isolation**
  - Ollama stays bound strictly to `127.0.0.1:11434`. Remote LAN/Tailscale traffic goes through Onyx's multi-threaded HTTP/HTTPS proxy (auto-generates a per-install TLS cert with dynamic SANs).
  - Random 6-digit **Admin PIN** generated on first launch (viewable locally inside **Settings → Remote & Guest**).
  - Optional **Guest PIN** mode: strictly chat-only (`403` enforced server-side on PC Agent, chats, audit log, model install/delete, VRAM unload, and shutdown), with toggles for uncensored models and web search.
  - Fail-closed CSRF `Origin` checks, constant-time SHA-256 PIN checks, persistent SHA-256-hashed sessions (`data/sessions.json`), brute-force lockout, rolling-bucket rate limits (`429`), security headers (`Referrer-Policy`, `Permissions-Policy`, conditional `HSTS` over HTTPS), `HttpOnly; SameSite=Lax` (and `Secure` over HTTPS) cookies, and an **Admin Recent Activity** audit viewer with secret redaction & 2 MB rotation.
- **Optional PC Agent Mode v2** *(off by default — Admin/local only)*
  - Switch between `Chat`, `Plan` (strict read-only investigation + PowerShell AST safety guard), `Confirm` (read-only tools auto-run; mutating calls ask **Run** / **Allow in session** / **Cancel**), and `Turbo` (autonomous).
  - **18 native tools**: `list_dir`, `glob_files`, `grep_search`, `read_file`, `write_file`, `patch_file` (4-tier + relative-indent matching), `multi_edit` (atomic), `append_to_file`, `move_file`, `delete_file`, `run_powershell` (persistent `session_id` + UTF-8 defaults + process-tree timeout kill), `update_plan` (live checklist UI), `load_skill` (on-demand Markdown skills in `webui/skills/`), `export_pdf`, `web_search`, `fetch_webpage`, `open_path`, and `screenshot` (SHA-256 blob offload).
  - **Automatic snapshots & 1-click Undo** before every mutating edit/move/delete, plus **automatic syntax validation** after editing `.ps1`, `.json`, `.js`, and `.py` files.
  - **Doom-loop & reliability harness**: SHA-256 interaction hashing catches `A → B → A → B` oscillations, rejects truncated `done_reason === "length"` tool calls, pairs `tool_call_id`s, nudges plain-text tool calls once, enforces `<turn-budget>` awareness, compacts on assistant boundaries with folded code signatures, and runs **server-side** (`POST /api/agent/run`) so tasks survive phone lock or page reload.
  - Dynamically reports your real OS, hardware, and installed CLI tools (`python`, `node`, `git`, `winget`, `ollama`, `tailscale`) to the model.
  - Full SSRF protection on `fetch_webpage` (blocks loopback, private, link-local, metadata IPs, and unsafe redirects), process-tree kill on `run_powershell` timeout (`taskkill /T /F`), PS 5.1 UTF-8 output defaults, and temp-file spill for large command output (`> 7,000` chars).
- **Built-In Auto-Updater (GitHub Releases)**
  - Notifies you with a dismissible banner and Settings badge whenever a newer Onyx release is published, with a release notes preview and **Skip** option.
  - Optional **Auto-update automatically** toggle in **Settings → General** (off by default) and **Check on startup** toggle (on by default).
  - Verifies **SHA-256** checksums against GitHub release digests, enforces a strict GitHub HTTPS host allowlist and zip-slip protection, backs up the previous install, preserves `webui/data/` completely, restarts Onyx without stopping Ollama, and **rolls back automatically** if the health check fails.
- **v1.2 Reliability, Storage & OpenAI-Compatible API**
  - Explicit upstream stream cancellation (`POST /api/chat-cancel` with 30s tombstones) + idle-chunk watchdogs (`60s` chat / `90s` pull) so **Stop** immediately frees your GPU.
  - Per-chat atomic storage (`data/chats/<id>.json`) with automatic migration from legacy `chats.json`, tool-sequence repair (`Repair-ConversationToolSequence`), and upstream context compaction (`> 80%`) without mutating saved history.
  - Native Gzip compression + SHA-1 `ETag` / `304 Not Modified` for static assets, plus HTTP `Transfer-Encoding: chunked` request decoding for reverse proxies and SDKs.
  - Admin/local OpenAI-compatible endpoints (`GET /v1/models`, `POST /v1/chat/completions` with JSON and SSE streaming, `Authorization: Bearer <Admin PIN>`). Guests receive `403`.
- **Fast Thinking Loop-Breaker & System Controls**
  - Thinking starts **OFF** by default for fast direct answers; toggle on anytime from the composer.
  - Detects runaway repetition in reasoning tokens, aborts upstream immediately, and retries directly without polluting chat history.
  - One-click **Unload VRAM** and Admin-only **Shut Down All** (stops Ollama, unloads memory, disables Tailscale Funnel, and closes Onyx).
- **Offline Bundled Frontend Libraries**
  - `marked`, `DOMPurify`, and `highlight.js` are bundled locally in `webui/vendor/` — works 100% offline.

## Hardware Auto-Tuning Tiers

| Tier | Detected Memory | Recommended Ollama Models | Default Context |
| :--- | :--- | :--- | :---: |
| **Ultra** | `24 GB+` VRAM | `qwen3:32b`, `gemma3:27b`, `deepseek-r1:32b`, `gpt-oss:20b` | `32K` |
| **High** | `14–22 GB` VRAM | `gpt-oss:20b`, `gemma3:12b`, `qwen3:14b`, `qwen2.5-coder:14b` | `24K` |
| **Mid-Range** | `8–12 GB` VRAM | `qwen3:8b`, `gemma3:4b`, `qwen2.5-coder:7b`, `deepseek-r1:8b` | `12K` |
| **Entry** | `4–7 GB` VRAM or `14 GB+` RAM | `qwen3:4b`, `gemma3:4b`, `llama3.2:3b`, `qwen2.5-coder:3b` | `8K` |
| **Compact** | CPU / Low RAM | `qwen3:1.7b`, `llama3.2:1b`, `gemma3:1b` | `4K` |

## Quick Start

1. **Install [Ollama](https://ollama.com/download)** on Windows 10/11.
2. **Download or clone Onyx**:
   ```powershell
   git clone https://github.com/DaniSaFernandes/onyx.git
   cd onyx
   ```
   *(Or grab the latest `.zip` from [Releases](https://github.com/DaniSaFernandes/onyx/releases).)*
3. **Double-click `Start-Onyx.bat`** (or run `.\start-onyx.ps1`).
4. Onyx opens at `http://127.0.0.1:8080` — if you have no models yet, open **Settings → Models** and click **Install** on a recommended model for your PC.

### Optional: Silent Start with Windows
```powershell
powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1
# Remove anytime:
powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1 -Uninstall
```

### Optional: Mobile Access with Tailscale (iPhone / Android)
1. Install [Tailscale](https://tailscale.com/) on your PC and phone (same tailnet).
2. Open **Settings → Remote & Guest** locally in Onyx to copy your auto-detected **Tailscale HTTPS URL** and **Admin PIN** (or create a restricted **Guest PIN**).
3. On **iOS Safari**, open the URL, tap **Share → Add to Home Screen** — Onyx installs as a fullscreen standalone app with its obsidian crystal icon.

## Security Notes

- Local access (`127.0.0.1`) skips PIN login; every remote LAN/Tailscale/proxied request requires authentication.
- Change your Admin PIN before exposing Onyx through a public tunnel such as `tailscale funnel`.
- Runtime data (`webui/data/`: chats, PINs, guest settings, audit log, generated TLS cert) is gitignored and never leaves your PC.
- **PC Agent mode** runs real commands and file operations on your PC. Leave it on `Chat` or `Confirm` unless you explicitly trust the prompt and model in `Turbo` mode.

## Project Structure

```text
onyx/
├── Start-Onyx.bat           # Double-click portable launcher
├── start-onyx.ps1           # Auto-tunes & starts Ollama + Onyx server
├── install-autostart.ps1    # Optional Windows Startup VBS installer
├── webui/
│   ├── serve-ui.ps1         # Multi-threaded HTTP/HTTPS coordinator + dynamic TLS SAN cert
│   ├── server-lib.ps1       # Hardware detection, RBAC, updater, model pull proxy, chat storage
│   ├── agent-engine.ps1     # Agent Engine v2 (19 tools, fuzzy patch, undo, Plan mode, durable runner)
│   ├── skills/              # On-demand Markdown workflow skills loaded via load_skill
│   ├── updater.ps1          # Detached SHA-256-verified self-updater with backup & auto-rollback
│   ├── index.html           # Single-file obsidian Web UI / iOS PWA
│   ├── i18n.js              # Multi-language UI dictionary & PC locale resolver (10 languages, English first)
│   ├── manifest.webmanifest # PWA manifest
│   ├── icons/               # Full-bleed PNG & SVG app icons
│   ├── vendor/              # Offline marked, DOMPurify, highlight.js
│   └── data/                # Local gitignored state (PIN, per-chat JSON, hashed sessions, TLS cert, audit log)
└── docs/                    # README logo and screenshots
```

## License

Copyright © 2026 DaniSaFernandes.

This project is licensed under the **GNU Affero General Public License v3.0 (AGPLv3)** — see the [LICENSE](LICENSE) file for the full terms.

Any derivative work or modified version (including versions offered as a service over a network) must also be licensed under AGPLv3 with source code made available.
