<p align="center">
  <img src="docs/logo.png" alt="Onyx Logo" width="108" />
</p>

<h1 align="center">Onyx</h1>

<p align="center">
  <strong>A fast, zero-Docker local AI studio for Windows.</strong><br/>
  Run native <code>llama-server</code> (<code>llama.cpp</code>), optional Ollama, or any external OpenAI-compatible router.<br/>
  Built on stock PowerShell 5.1, .NET 4.8, and vanilla JS. No containers, no Python, no npm, no telemetry.
</p>

<p align="center">
  <a href="https://github.com/DaniSaFernandes/onyx/releases/latest"><img alt="Latest Release" src="https://img.shields.io/github/v/release/DaniSaFernandes/onyx?color=10b981&label=release" /></a>
  <a href="LICENSE"><img alt="License: AGPL-3.0" src="https://img.shields.io/badge/license-AGPL--3.0-blue.svg" /></a>
  <img alt="Platform" src="https://img.shields.io/badge/platform-Windows%2010%2F11-60a5fa.svg" />
  <img alt="Runtime" src="https://img.shields.io/badge/runtime-PowerShell%205.1%20%2B%20llama.cpp%20%2F%20Ollama-22d3ee.svg" />
  <img alt="Docker" src="https://img.shields.io/badge/docker-none-a78bfa.svg" />
</p>

<p align="center">
  <img src="docs/demo.gif" alt="Onyx v1.8.1 demo: native llama-server, atomic multi_edit, Context Window Inspector, Model Library, and Unlimited Agent Steps" width="92%" />
</p>

---

## Why Onyx?

Most local AI web apps pull in Docker Desktop, Python virtual environments, Node build pipelines, or a database just to chat with a model on your own GPU. **Onyx** skips all of that. Double-click `Start-Onyx.bat` and you get a calm, responsive local AI studio that detects your hardware, checks real VRAM fit, and connects straight to **native `llama-server` (`llama.cpp`)**, **optional Ollama** (local or remote over Tailscale), or **external `llama-swap` / router URLs**.

| Feature | **Onyx** | Open WebUI | LM Studio | Ollama CLI |
| :--- | :---: | :---: | :---: | :---: |
| **Windows Setup** | Double-click `.bat` | Docker / Python | Large installer | CLI only |
| **Extra Dependencies** | **None (PS 5.1; llama.cpp or Ollama)** | Docker, Python, DB | Bundled Electron | Ollama only |
| **Quant Picker & Fit Math** | Built-in (HF GGUF + Ollama) | Manual | Built-in | Manual |
| **Context Inspector** | **Live `/tokenize` + `/slots` + `/compact`** | Basic counter | Basic counter | No |
| **Per-Model Saved Context** | Built-in dropdown | Manual per chat | Built-in | Modelfile |
| **Tailscale / iOS PWA** | Built-in HTTPS + SAN cert | Extra reverse proxy | LAN only | No UI |
| **Multi-User & Guest PIN** | Built-in (`403` RBAC) | Multi-user DB | No | No |
| **PC Agent (Undo + Plan)** | **31 tools + MCP + Unlimited (`∞`)** | Plugins/tools | MCP clients | No |

## What's New in v1.8.1

- **Unlimited Agent Steps (`∞`) + Safe Guardrails**: Pick `25`, `50`, `100`, `150` (new default), or **`∞ Unlimited`** in **Settings > General**. Live status shows `Step N · ∞`. Loop breakers and error-signature detectors stay active, an **18-step no-progress guard** pauses AFK runs that stop editing files or updating plans, billable cloud API models auto-cap at **50 steps** to protect credits, and paused runs show one-click **Continue (+50 steps)** / **Continue Unlimited** buttons.
- **Hardened `multi_edit` & Tool Alias Handling**: Fixed the PowerShell 5.1 `Dictionary.Contains()` crash across `multi_edit` and parameter alias normalization, added strict single-string empty-file handling and scalar argument validation, and preserved single-edit JSON arrays atomically.
- **Reliable PC + Phone Live Agent Sync**: Live thinking and tool steps stay synced across PC and mobile browsers via chat-scoped run lookup (`GET /api/agent/run?chatId=...`), event deduplication, and live `<think>` parsing on reconnect.
- **10-Language Coverage**: All new Unlimited step, warning, and Continue strings are translated across English, Português (PT/BR), Español, Français, Deutsch, Italiano, Nederlands, 简体中文, and 日本語.

## Screenshots

<p align="center">
  <img src="docs/preview-desktop.png" alt="Onyx v1.8.1 Desktop UI" width="76%" />
  &nbsp;&nbsp;
  <img src="docs/preview-mobile.png" alt="Onyx v1.8.1 Mobile iOS PWA" width="19%" />
</p>

## Core Features

### Native `llama-server` & Optional Ollama
- Choose your **Primary Backend** in **Settings > System & GPU**: **Native `llama-server`**, **Ollama** (local or remote/Tailscale via URL or `ONYX_OLLAMA_URL`), or **External `llama-server` / `llama-swap` / router URL**.
- Point to a custom `llama-server.exe` (such as `ik_llama.cpp`) with a live `--version` probe, scan multiple **external `.gguf` folders read-only** (auto-pairing sibling `mmproj` vision projectors), configure **per-model extra CLI args**, copy the **exact generated launch command**, watch live server logs, and tune `dry_multiplier`, `top_p`, `top_k`, `min_p`, `repeat_penalty`, and `seed`.
- Every Onyx-spawned `llama-server.exe` runs inside a **Win32 `KILL_ON_JOB_CLOSE` Job Object** with a stale-PID startup sweep so crashes never leave zombie processes holding VRAM.
- Official SHA-256-verified CUDA/Vulkan/CPU `llama.cpp` install right inside Settings if you do not have `llama-server.exe` yet.

### Context Window Breakdown Inspector & Branching
- Click the live topbar circular context gauge to inspect exact space used by **System Prompt, Persistent Memory, Active Tools & MCP, RAG/Web, Conversation History (user, assistant, tool results, images), Draft/Files, and Free Space**.
- Automatically upgrades estimates to **exact `/tokenize` counts** and shows **live `/slots` KV cache reuse** when running `llama-server`.
- Includes an overflow marker, **Jump / Remove** actions on the largest items, one-click **Compact Chat** (`/compact`), and **Fork** branching on any assistant message.

### Model Library & Exact 256 KB GGUF Quant Picker
- Browse **Hugging Face GGUF** and **Ollama** models with single-row filters (`All`, `Coding`, `General`, `Vision`, `Uncensored`), a `Fits my PC` toggle, and `Fit @ 4K to 32K`.
- Reads the first 256 KB of local `.gguf` files, Ollama blobs, or remote HF GGUFs for exact KV-cache fit math (including DeepSeek MLA).
- Automatically skips draft `MTP` shards, `LoRA` adapters, and `imatrix` sidecars while pairing vision `mmproj` files automatically.
- Save a dedicated **Context Length** (`Auto`, `4K` to `128K`) for every installed model inside `settings.json`.

### Optional 31-Tool PC Agent *(off by default, Admin/local only)*
- Four modes: `Chat`, `Plan` (strict read-only with PowerShell AST safety guard), `Confirm` (auto-runs reads, asks for edits), and `Turbo`.
- **31 built-in tools** plus **HTTP/SSE and local `stdio` MCP** with dynamic Turn-Contract tool scoping so smaller local models stay focused: `list_dir`, `glob_files`, `grep_search` (uses `rg`), `read_file`, `write_file`, `patch_file` (6-pass fuzzy matching preserving BOM/CRLF), atomic `multi_edit`, `append_to_file`, `move_file`, `delete_file`, `undo_last_edit`, `run_powershell` (persistent session, live streaming, Win32 Job Objects, cancel), `start_background`, `list_jobs`, `read_job_log`, `stop_job`, `git_status`, `git_diff`, `git_checkpoint`, `index_docs`, `search_docs`, `update_plan`, `update_notes`, `save_memory`, `delete_memory`, `load_skill`, `export_pdf`, `web_search`, `fetch_webpage` (SSRF-guarded), `open_path`, and `screenshot`.
- Working Folder lock, auto-injected `ONYX.md` / `AGENTS.md` + repo map, parallel read-only tool batches, Undo snapshots, post-edit syntax validation (`.ps1`, `.json`, `.js`, `.py`, `.html`), durable background execution, cross-device live sync, **Unlimited (`∞`) mode**, 18-step no-progress guard, billable cloud auto-cap, and one-click Continue.

### Knowledge Workspaces, OCR, Cloud APIs & Everyday Tools
- **Workspaces & Citations**: Drag-and-drop **PDF**, **DOCX**, **XLSX**, **PPTX**, Markdown, text, and code, plus SSRF-guarded **+ URL** import, pure-PS `ToUnicode` PDF decoding, and clickable citation pills.
- **Native Windows OCR**: Built-in `Windows.Media.Ocr` + `Windows.Data.Pdf` adds a 1-click **OCR** button on attached images and automatically extracts text from scanned PDFs.
- **Multi-Provider Cloud & Remote APIs**: Optional OpenAI, Anthropic (Claude), OpenRouter, Groq, DeepSeek, Google Gemini, or custom OpenAI-compatible servers with NTFS-ACL key storage (always masked in the browser).
- **Image Gen (`/imagine`) & Backup/Restore**: Generate images via OpenAI, Automatic1111, or ComfyUI; export/restore `.zip` backups with optional secret stripping and automatic pre-restore safety copies.
- **Deep Research (`/research`)**, **Blind A/B Arena with Elo ratings**, **Rule-Backed Persistent Memory**, **Voice Mode (STT + TTS)**, **Live HTML/SVG Sandbox Preview**, **`Ctrl+K` Command Palette**, **10 Languages**, and **iOS Safari PWA over Tailscale HTTPS**.
- **Team Accounts & Security**: Admin/Member PBKDF2-SHA256 accounts, optional chat-only **Guest PIN** (`403` enforced server-side), loopback-only passwordless local access, fail-closed CSRF `Origin` checks, CSP, `DOMPurify`, constant-time PIN checks, SHA-256 hashed sessions, rate limiting, audit log, OpenAI-compatible `/v1/models` + `/v1/chat/completions`, and a SHA-256-verified auto-updater with rollback.

## Hardware Auto-Tuning Tiers

| Tier | Detected Memory | Recommended Models | Default Context |
| :--- | :--- | :--- | :---: |
| **Ultra** | `24 GB+` VRAM | `qwen3:32b`, `gemma3:27b`, `deepseek-r1:32b`, `gpt-oss:20b` | `32K` |
| **High** | `14 to 22 GB` VRAM | `gpt-oss:20b`, `gemma3:12b`, `qwen3:14b`, `qwen2.5-coder:14b` | `24K` |
| **Mid-Range** | `8 to 12 GB` VRAM | `qwen3:8b`, `gemma3:4b`, `qwen2.5-coder:7b`, `deepseek-r1:8b` | `12K` |
| **Entry** | `4 to 7 GB` VRAM or `14 GB+` RAM | `qwen3:4b`, `gemma3:4b`, `llama3.2:3b`, `qwen2.5-coder:3b` | `8K` |
| **Compact** | CPU / Low RAM | `qwen3:1.7b`, `llama3.2:1b`, `gemma3:1b` | `4K` |

## Quick Start

1. **Choose a backend**: Use built-in **Native `llama-server`** (1-click official `llama.cpp` install or your own `.exe`) **or** install **[Ollama](https://ollama.com/download)** (optional, local or remote/Tailscale).
2. **Download the latest release `.zip`** from [GitHub Releases](https://github.com/DaniSaFernandes/onyx/releases/latest) (includes a `.sha256` checksum), or clone:
   ```powershell
   git clone https://github.com/DaniSaFernandes/onyx.git
   cd onyx
   ```
3. **Double-click `Start-Onyx.bat`** (or run `.\start-onyx.ps1`).
4. Open `http://127.0.0.1:8080`, head to **Settings > Models**, and pick a model that fits your PC.

### Optional: Silent Windows Autostart
```powershell
powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1
# Remove anytime:
powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1 -Uninstall
```

### Optional: Phone Access via Tailscale
1. Install [Tailscale](https://tailscale.com/) on your PC and phone (same tailnet).
2. Open **Settings > Remote & Guest** locally to copy your **Tailscale HTTPS URL** and **Admin PIN** (or configure a chat-only **Guest PIN**).
3. In **iOS Safari**, open the URL and tap **Share > Add to Home Screen** for a fullscreen app.

## Security & Auditability

Every line of Onyx is plain, readable PowerShell and vanilla JS with zero compiled blobs or obfuscation:

- **`Start-Onyx.bat` / `start-onyx.ps1`**: Boots `webui/serve-ui.ps1` (HTTP `8080` / HTTPS `8443`). When `primaryBackend` is `ollama` (and not remote), sets scoped `OLLAMA_ORIGINS` and ensures Ollama is running on `127.0.0.1:11434`. Never modifies the registry, installs drivers, downloads models automatically, or adds startup entries unless you run `install-autostart.ps1`.
- **Local data**: Everything stays inside `webui/data/` (gitignored): `admin_pin.txt`, `guest_config.json`, `sessions.json`, `onyx-ssl.pfx`, `audit.log`, `settings.json`, `providers.json`, `users.json`, `image_gen.json`, `workspaces/`, `chats/`, `blobs/`, `agent_snapshots/`, `bg_jobs/`, and `rag_index/`.
- **Verify release integrity**:
  ```powershell
  Get-FileHash .\Onyx-v1.8.1-Windows.zip -Algorithm SHA256
  ```
- **Agent & remote safety**: PC Agent is **OFF by default** and blocked (`403`) for Guests. Loopback (`127.0.0.1`) skips PIN login; every LAN, Tailscale, or proxied request requires authentication. Change your Admin PIN before exposing Onyx publicly.

## Project Structure

```text
onyx/
├── Start-Onyx.bat           # Double-click portable launcher
├── start-onyx.ps1           # Auto-tunes and starts Onyx (optional Ollama)
├── install-autostart.ps1    # Optional Windows Startup VBS installer
├── webui/
│   ├── serve-ui.ps1         # Multi-threaded HTTP/HTTPS coordinator + TLS SAN cert + tray
│   ├── server-lib.ps1       # Hardware detection, GPU fit math, RBAC, updater, model proxy
│   ├── agent-engine.ps1     # 31-tool PC Agent, Unlimited steps, fuzzy patch, atomic multi_edit, MCP
│   ├── llama-gguf.ps1       # GGUF 256 KB header KV parser, mmproj pairing & llama-server manager
│   ├── workspace-intel.ps1  # Persistent memory, Deep Research & Blind Arena Elo
│   ├── providers.ps1        # Multi-provider cloud API proxy (OpenAI-compatible & Anthropic SSE)
│   ├── docs-rag.ps1         # Pure-PS PDF/DOCX/XLSX/PPTX extraction, ToUnicode CMap & Workspaces
│   ├── users.ps1            # Multi-user team accounts (PBKDF2-SHA256) & workspace RBAC
│   ├── extras.ps1           # Native Windows OCR, URL import, Backup/Restore (.zip) & /imagine
│   ├── updater.ps1          # Detached SHA-256-verified self-updater with auto-rollback
│   ├── i18n.js              # 10-language localization packs
│   ├── index.html           # Single-file Obsidian UI & iOS PWA
│   └── vendor/              # Offline marked, DOMPurify & highlight.js
├── docs/                    # README logo, demo GIF & screenshots
└── LICENSE                  # AGPL-3.0
```

## License

Licensed under **AGPL-3.0**. See [LICENSE](LICENSE).
