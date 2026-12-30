<p align="center">
  <img src="docs/logo.png" alt="Onyx Logo" width="112" />
</p>

<h1 align="center">Onyx</h1>

<p align="center">
  <strong>Zero-Docker, hardware-aware local AI studio for Windows &amp; Ollama.</strong><br/>
  Matte-obsidian chat UI · Local + Cloud APIs · Knowledge Workspaces (PDF/DOCX/XLSX/PPTX) · Multi-User Teams &amp; Guest · Remote Tailscale + iOS PWA · Optional 29-tool PC Agent + MCP
</p>

<p align="center">
  <a href="https://github.com/DaniSaFernandes/onyx/releases/latest"><img alt="Latest Release" src="https://img.shields.io/github/v/release/DaniSaFernandes/onyx?color=10b981&label=release" /></a>
  <a href="LICENSE"><img alt="License: AGPL-3.0" src="https://img.shields.io/badge/license-AGPL--3.0-blue.svg" /></a>
  <img alt="Platform" src="https://img.shields.io/badge/platform-Windows%2010%2F11-60a5fa.svg" />
  <img alt="Runtime" src="https://img.shields.io/badge/runtime-PowerShell%205.1%20%2B%20Ollama-22d3ee.svg" />
  <img alt="Docker" src="https://img.shields.io/badge/docker-none-a78bfa.svg" />
</p>

<p align="center">
  <img src="docs/demo.gif" alt="Onyx Demo — Model Picker, HF GGUF Search, Working Folder Lock, Smart Auto Tool Toggles, RAG, MCP, and iOS PWA" width="92%" />
</p>

---

## Why Onyx?

Most self-hosted LLM UIs require Docker, Python virtual environments, Node build steps, or databases. **Onyx** runs natively on any Windows 10/11 PC with just **PowerShell 5.1** and **Ollama** — zero containers, zero npm, zero telemetry leaving your machine.

On startup, Onyx automatically detects your **GPU (NVIDIA / AMD / Intel) or CPU-only mode**, **VRAM / RAM**, **CPU**, and **OS**, tunes its UI copy and context limits accordingly, and suggests the best official Ollama models for your exact PC tier — with **1-click install** and live progress bars (nothing is downloaded automatically without your click).

### Onyx vs. Alternatives

| Feature | **Onyx** | Open WebUI | LM Studio | Ollama CLI |
| :--- | :---: | :---: | :---: | :---: |
| **Setup on Windows** | Double-click `.bat` | Docker / Python | Installer (~hundreds MB) | CLI only |
| **External Dependencies** | **None (PS 5.1 + Ollama)** | Docker, Python, DB | Bundled Electron app | Ollama only |
| **Hardware-Tiered Model Picker** | Built-in + 1-click pull | Manual | Built-in | Manual |
| **Tailscale / iOS Standalone PWA** | Built-in HTTPS + SAN cert | Extra reverse proxy | LAN only | No UI |
| **Chat-Only Guest PIN Mode** | Built-in (`403` RBAC) | Multi-user DB | No | No |
| **PC Agent (Undo + AST Plan Mode)** | **29 tools + MCP, optional** | Via plugins/tools | MCP clients | No |

## Key Features

- **Hardware Auto-Detection & Tiered Model Manager**
  - Reads NVIDIA VRAM/temp/power/load via `nvidia-smi` (with live Windows desktop VRAM reserve & usable-VRAM math), AMD/Intel VRAM via WMI + 64-bit registry fallback, CPU, RAM, and free disk space in your Ollama models directory (`fitStatus` + `< 2 GB` pull protection).
  - Reads live Ollama `/api/show` capabilities (`vision`, `tools`, `thinking`) and tracks per-model load outcomes (`loaded` / `failed`).
  - Recommends verified official Ollama models matched to your tier — with 1-click streaming install (`POST /api/models/pull`), custom tag pull, and delete.
  - Automatically routes attached images to an installed vision-capable model when your active model is text-only.
- **Multi-Language UI (Auto-Detected from Your PC)**
  - Automatically matches your Windows PC language (or browser locale for remote phones/guests) across **10 languages**: English, Português (Portugal), Português (Brasil), Español, Français, Deutsch, Italiano, Nederlands, 简体中文, and 日本語.
  - **English is always listed first** in the sidebar footer switcher, login overlay, and **Settings → General** for instant 1-click switching.
- **Calm, Native-Feeling Interface & iOS PWA**
  - Matte-obsidian UI with pinned & time-grouped conversations, inline rename, `Ctrl+K` Command Palette, IDE-style code block headers with copy buttons, toast notifications, and thinking-block scroll preservation.
  - Ready for **iOS Safari → Share → Add to Home Screen** with opaque `180×180` icon, `manifest.webmanifest`, `viewport-fit=cover`, and full notch/Home Indicator safe-area insets.
- **Multi-Provider Cloud & Remote APIs** *(optional — Admin/local only)*
  - Connect **OpenAI**, **Anthropic (Claude)**, **OpenRouter**, **Groq**, **DeepSeek**, **Google Gemini**, or any **Custom OpenAI-Compatible** server (LM Studio, llama-server, vLLM) right inside **Settings → Providers**.
  - Clickable model toggle chips with live search filter, **Test & Load** discovery, custom request headers & timeout controls, friendly HTTP `401`/`402`/`403`/`404`/`429` hints, automatic reasoning-model `temperature` handling (`o1`/`o3`/`o4`/`deepseek-reasoner`), and NTFS-ACL-protected key storage (secrets are always masked as `••••••` in the browser).
- **Knowledge Workspaces & Document Chat (PDF / DOCX / XLSX / PPTX / URL / OCR)**
  - Create shared or private workspaces, drag-and-drop documents or import web pages via **+ URL** (SSRF-guarded) with **SHA-256 duplicate detection** and **1-click Re-index** (hybrid Ollama embeddings + lexical fallback).
  - Pure PowerShell extraction with PDF `ToUnicode` CMap decoding, automatic **Native Windows OCR** (`Windows.Media.Ocr` + `Windows.Data.Pdf`) fallback for scanned PDFs and 1-click **OCR** on attached images, clickable inline **citation pills** that open the exact source paragraph, and per-user workspace access control.
- **Redesigned Model Browser, Quantization Picker & Per-Model Context**
  - Clean single-row filters (`All / Coding / General / Vision / Uncensored`), `Fits my PC`, `Fit @ 4K–32K`, Ollama & Hugging Face GGUF sources, and calm cards showing instant GPU fit dots.
  - Clicking any model opens a dedicated **Versions / Quantization picker** with `★ Best for your PC` highlight, plain-language quality hints, live VRAM fit bars, automatic exclusion of MTP/`mmproj` sidecar files, and inline download progress.
  - **Installed Models** appear first in **Settings → Models** with an inline **saved context window** (`Auto / 4K–128K`) persisted per model in `settings.json` (`modelContexts`).
- **Image Generation (`/imagine`) & 1-Click Backup / Restore**
  - Generate images right in chat with `/imagine` via **OpenAI**, a saved OpenAI-compatible provider, **Automatic1111**, or **ComfyUI** (auto checkpoint discovery), with keys stored NTFS-ACL protected in `data/image_gen.json`.
  - Export and restore full Onyx backups (`.zip`) in **Settings → General**, with optional secret stripping, zip-slip / `.ps1` blocking, and automatic pre-restore backup (never exports `sessions.json` or TLS certs).
- **GPU & Model Controls + Exact Fit Calculator**
  - Live **GPU layers**, **CPU threads**, **Keep-Alive**, **KV Cache precision** (`f16` / `q8_0` / `q4_0`), **Flash Attention**, and optional sampler overrides with clear **Next reply** / **Restart** badges and **Reset Auto**.
  - Exact GQA KV-cache VRAM estimates for installed models and a **Fit @ 4K / 8K / 16K / 32K** selector right inside the Model Browser.
- **Voice Mode, Full-Text Search, Live Preview, Prompts & Compare**
  - Browser voice input with live interim preview & language selector, plus text-to-speech playback with speed control (`0.8×–1.5×`) and clean stop button.
  - Full-text chat search with `<mark>` snippet highlights (server-side for Admin/Team, client-side for Guests), `Ctrl+K` content hits, and jump-to-message flash highlight.
  - **Live HTML/SVG Preview** inside a strictly isolated `sandbox="allow-scripts"` iframe with **Mobile (`390px`)/Desktop** toggle, **Light/Dark** background switch, and a live JS runtime error strip.
  - **Prompt Library (`/`)** with editable/restorable starters and `{{clipboard}}` / `{{cursor}}` placeholders, plus **Side-by-Side Model Compare** with live `t/s`, elapsed time, collapsible thinking, and isolated per-pane errors.
  - Enhanced **Windows System Tray** with live VRAM tooltip, `DestroyIcon` cleanup, **Start with Windows** toggle, **Restart Server**, and smarter Tailscale URL detection.
- **Multi-User Team Accounts & Guest Isolation**
  - Create **Admin** or **Member** accounts with salted PBKDF2-SHA256 passwords, per-user private chat history, self-service password changes, self-delete/self-disable guards, and granular permissions (Web Search, Uncensored, Cloud APIs, PC Agent, Allowed Workspaces).
  - Random 6-digit **Admin PIN** generated on first launch (viewable locally inside **Settings → Remote & Guest**).
  - Optional **Guest PIN** mode: strictly chat-only (`403` enforced server-side on PC Agent, chats, audit log, blobs, model install/delete, VRAM unload, and shutdown), with toggles for uncensored models and web search.
  - DNS Rebinding guard (loopback-only `Host` check for passwordless local Admin), rightmost `X-Forwarded-For` + `CF-Ray` anti-spoofing, fail-closed CSRF `Origin` checks, `Content-Security-Policy` headers, `DOMPurify` sanitization on persisted HTML, constant-time SHA-256 PIN checks, persistent SHA-256-hashed sessions (`data/sessions.json`), brute-force lockout, rolling-bucket rate limits (`429`), `HttpOnly; SameSite=Lax` (and `Secure` over HTTPS) cookies, and an **Admin Recent Activity** audit viewer with smart secret redaction & 2 MB rotation.
- **Optional PC Agent Mode v2** *(off by default — Admin/local only)*
  - Switch between `Chat`, `Plan` (strict read-only investigation + hardened PowerShell AST safety guard), `Confirm` (read-only tools auto-run; mutating calls ask **Run** / **Allow in session** / **Cancel** with `confirmId` anti-race checks), and `Turbo` (autonomous).
  - **29 native tools** + optional **HTTP/SSE & local `stdio` MCP**: `list_dir`, `glob_files`, `grep_search` (auto-uses `rg` when installed), `read_file`, `write_file`, `patch_file` (6-pass matching: `exact`, `trim_end`, `trim_both`, `unicode_norm`, `relative_indent`, `whitespace_ignored` with BOM/CRLF preservation), `multi_edit` (atomic), `append_to_file`, `move_file` (dual undo backup), `delete_file`, `undo_last_edit`, `run_powershell` (persistent `session_id`, live streaming output, Win32 Job Object supervision, UTF-8 defaults, bounded 4 MB stdout / 1 MB stderr capture, mid-execution cancel & timeout kill), `start_background`, `list_jobs`, `read_job_log`, `stop_job`, `git_status`, `git_diff`, `git_checkpoint` (non-destructive `refs/onyx-checkpoints/*`), `index_docs` & `search_docs` (local RAG: hybrid Ollama embeddings + BM25 fallback), `update_plan` (live checklist UI), `update_notes` (pinned scratchpad surviving compaction), `load_skill` (on-demand Markdown skills in `webui/skills/`), `export_pdf`, `web_search`, `fetch_webpage`, `open_path`, and `screenshot` (SHA-256 blob offload).
  - **Per-chat Working Folder, Repo Map & Project Rules**: Choose a project directory per chat (with optional folder lock fencing mutating file tools), auto-inject `ONYX.md` / `AGENTS.md` + a compact directory/symbol map, run consecutive read-only tool batches in parallel, and auto-escalate thinking mode for 1 retry step after 2 consecutive tool failures.
  - **Automatic snapshots & 1-click Undo** before every mutating edit/move/delete, plus **automatic syntax validation** after editing `.ps1`, `.json`, `.js`, `.py`, and `.html` files.
  - **Durable background execution & reliability harness**: Runs server-side in a bounded worker pool (`POST /api/agent/run`, up to 3 concurrent runs) so tasks survive phone lock or page reload. Includes SHA-256 doom-loop detection, text & thinking repetition loop breakers, truncated `done_reason === "length"` rejection, `tool_call_id` pairing, index-0 boundary-aligned context compaction, and `ReDoS`-guarded `grep_search`.
  - Dynamically reports your real OS, hardware, and installed CLI tools (`python`, `node`, `git`, `winget`, `ollama`, `tailscale`) to the model.
  - Full SSRF protection on `fetch_webpage` (blocks loopback, private, link-local, metadata, IPv6 NAT64/Teredo/IPv4-compatible IPs, binary MIME types, and unsafe redirects).
- **Built-In Auto-Updater (GitHub Releases)**
  - Notifies you with a dismissible banner and Settings badge whenever a newer Onyx release is published, with a release notes preview and **Skip** option.
  - Optional **Auto-update automatically** toggle in **Settings → General** (off by default) and **Check on startup** toggle (on by default).
  - Verifies **SHA-256** checksums against GitHub release digests, enforces a strict GitHub HTTPS host allowlist and zip-slip protection, backs up the previous install, preserves `webui/data/` completely, restarts Onyx without stopping Ollama, and **rolls back automatically** if the health check fails.
- **Performance, Storage & OpenAI-Compatible API**
  - HTTP/1.1 **Keep-Alive** (up to 32 requests/socket), cached static assets, Gzip compression, RFC-compliant weak `ETag` / `304 Not Modified`, `HEAD` support, and `ConnectionLimit = 64` so concurrent streams and telemetry never deadlock Ollama.
  - Explicit upstream stream cancellation (`POST /api/chat-cancel`), idle-chunk watchdogs (`60s` chat / `90s` pull), and **automatic HTTP 500/502/503 self-healing** (progressive backoff + safe `num_ctx` step-down on transient Ollama runner restarts).
  - Per-chat atomic storage (`data/chats/<id>.json`), `GET /api/chats?meta=1` & `GET /api/chat?id=...`, `POST /api/blobs/upload` for attached images, and Admin/local OpenAI-compatible endpoints (`GET /v1/models`, `POST /v1/chat/completions` with SSE streaming, `tools`, `image_url`, `max_tokens`, `top_p`, `stop`, and `seed`).
- **Offline Bundled Frontend Libraries**
  - `marked`, `DOMPurify`, and `highlight.js` are bundled locally in `webui/vendor/` — works 100% offline.

## Screenshots

<p align="center">
  <img src="docs/preview-desktop.png" alt="Onyx Desktop UI" width="76%" />
  &nbsp;&nbsp;
  <img src="docs/preview-mobile.png" alt="Onyx Mobile iOS PWA" width="19%" />
</p>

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
2. **Download the latest release `.zip`** from [GitHub Releases](https://github.com/DaniSaFernandes/onyx/releases/latest) (each release includes a **SHA-256 checksum**) — or clone:
   ```powershell
   git clone https://github.com/DaniSaFernandes/onyx.git
   cd onyx
   ```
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

## What These Scripts Touch (and How to Audit)

Running unsigned `.bat` / `.ps1` scripts on Windows understandably calls for scrutiny. **Every single line of Onyx is plain, readable PowerShell and vanilla JS** with no compiled binaries or obfuscation:

- **What `Start-Onyx.bat` / `start-onyx.ps1` does**: Sets scoped `OLLAMA_ORIGINS`, ensures Ollama is running on `127.0.0.1:11434`, and launches `webui/serve-ui.ps1` (HTTP `8080` / HTTPS `8443`). It does **not** touch the Windows Registry, install system drivers, download models automatically, or add startup entries (autostart is strictly opt-in via `install-autostart.ps1`).
- **What gets written on disk**: Only runtime state inside `webui/data/` (gitignored) — `admin_pin.txt`, `guest_config.json`, `sessions.json` (SHA-256 hashed tokens), `onyx-ssl.pfx` + `ssl_pass.txt`, `audit.log`, `update_config.json`, `settings.json`, `mcp_servers.json` (optional), `chats/*.json`, `blobs/`, `agent_snapshots/`, `agent_notes/`, `bg_jobs/`, `rag_index/`, and `shell_sessions/` — plus short-lived temp artifacts in `%TEMP%\onyx_*` that are automatically swept on startup.
- **Why Windows SmartScreen may warn**: Because releases are not code-signed with a paid EV certificate. You can verify the downloaded archive matches the SHA-256 digest published on the release page:
  ```powershell
  Get-FileHash .\Onyx-v1.7.0-Windows.zip -Algorithm SHA256
  ```
- **PC Agent safety**: Agent mode is **OFF by default**, blocked (`403`) for Guests, and includes a strict read-only `Plan` mode (AST-checked) plus automatic Undo snapshots before any edit. Only enable `Turbo` mode for prompts and models you trust.
- **Remote security**: Localhost (`127.0.0.1`) skips PIN login; every remote LAN/Tailscale/proxied request requires authentication. Change your Admin PIN before exposing Onyx through a public tunnel such as `tailscale funnel`.

## Project Structure

```text
onyx/
├── Start-Onyx.bat           # Double-click portable launcher
├── start-onyx.ps1           # Auto-tunes & starts Ollama + Onyx server
├── install-autostart.ps1    # Optional Windows Startup VBS installer
├── webui/
│   ├── serve-ui.ps1         # Multi-threaded HTTP/HTTPS coordinator + dynamic TLS SAN cert + system tray
│   ├── server-lib.ps1       # Hardware detection, GPU fit math, RBAC, updater, model pull proxy, chat storage
│   ├── agent-engine.ps1     # Agent Engine v2 (29 tools, fuzzy patch, undo, RAG, Job Objects, MCP)
│   ├── providers.ps1        # Multi-provider cloud API proxy (OpenAI-compatible & Anthropic SSE)
│   ├── docs-rag.ps1         # Pure-PS PDF/DOCX/XLSX/PPTX extraction, ToUnicode CMap & Knowledge Workspaces
│   ├── users.ps1            # Multi-user team accounts (PBKDF2-SHA256) & workspace RBAC
│   ├── extras.ps1           # Native Windows OCR, URL import, Backup/Restore (.zip), and /imagine image gen
│   ├── skills/              # On-demand Markdown workflow skills loaded via load_skill
│   ├── updater.ps1          # Detached SHA-256-verified self-updater with backup & auto-rollback
│   ├── index.html           # Single-file obsidian Web UI / iOS PWA
│   ├── i18n.js              # Multi-language UI dictionary & PC locale resolver (10 languages, English first)
│   ├── manifest.webmanifest # PWA manifest
│   ├── icons/               # Full-bleed PNG & SVG app icons
│   ├── vendor/              # Offline marked, DOMPurify, highlight.js
│   └── data/                # Local gitignored state (PIN, per-chat JSON, hashed sessions, TLS cert, audit log)
└── docs/                    # Logo, demo GIF, and screenshots
```

## Feedback, Bugs & Contributing

Found a bug, hit a quirk with a specific GPU/Ollama model, or have an idea to make Onyx better?
- Open an issue in **[GitHub Issues](https://github.com/DaniSaFernandes/onyx/issues)** — bug reports and feature suggestions are very welcome.
- Watch **[Releases](https://github.com/DaniSaFernandes/onyx/releases)** to stay updated on new builds (or enable update checks right inside Onyx).
- If Onyx saves you from spinning up Docker on Windows, consider leaving a **★ Star** to help others find it.

## License

Copyright © 2026 DaniSaFernandes.

This project is licensed under the **GNU Affero General Public License v3.0 (AGPLv3)** — see the [LICENSE](LICENSE) file for the full terms.

Any derivative work or modified version (including versions offered as a service over a network) must also be licensed under AGPLv3 with source code made available.
