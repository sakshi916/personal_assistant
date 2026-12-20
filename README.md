# Assistant

A local, AI-powered personal assistant for macOS. A native SwiftUI app talks to a
small Python daemon over a loopback HTTP connection; the daemon runs the same
assistant "brain" that the terminal CLI uses. All model inference runs locally
through Ollama — nothing is sent to a cloud API.

## Architecture

Three independent processes, decoupled by a loopback HTTP bridge:

```
┌──────────────────────────────────────────────────────────────────────┐
│  Assistant.app  (SwiftUI, pure UI client)                              │
│  ┌────────────────────────────┐   ┌───────────────────────────────┐  │
│  │  Chat window               │   │  Voice popup (menu bar)        │  │
│  │  - Markdown rendering      │   │  - WhisperKit transcription    │  │
│  │  - New chat button         │   │  - TTS narration               │  │
│  │  - Disconnected banner     │   │  - Cmd+L to stop narration     │  │
│  └─────────────┬──────────────┘   └───────────────┬───────────────┘  │
│                │  URLSession (Bearer token)        │                   │
│                └──────────────┬─────────────────────┘                 │
│                               │  HTTP 127.0.0.1:8765                  │
└───────────────────────────────┼───────────────────────────────────────┘
                                │
                                ▼
┌──────────────────────────────────────────────────────────────────────┐
│  assistant_api.py  (loopback-only HTTP daemon)                        │
│  /health  /sessions  /sessions/{id}/messages  /shutdown               │
│  - Bearer-token auth, local-origin only, CORS rejected                 │
│  - one session per conversation; per-session history + tool context    │
│  - reads token from ~/.config/personal-assistant/config.json           │
└───────────────────────────────┬───────────────────────────────────────┘
                                │  calls run_assistant()
                                ▼
┌──────────────────────────────────────────────────────────────────────┐
│  assistant.py  (the "brain" — shared by daemon AND CLI)               │
│  - Ollama local inference                                             │
│  - app registry + per-app tools (Notes, Obsidian, Calendar, Browser)  │
│  - memory (personSummary + indexed retrieval)                          │
│  - MCP server connections (opencollab-mcp, …)                         │
│  - local audit logs under logs/                                       │
└──────────────────────────────────────────────────────────────────────┘
```

| Process | What it is | Knows about |
|---|---|---|
| **App** (`macos/`, `Assistant.app`) | Pure UI client: chat window + menu-bar voice popup. | Only *where* the daemon is and *how to authenticate* (host/port/token). |
| **Daemon** (`assistant_api.py`) | Loopback-only HTTP server, started with `start`. | The assistant brain — calls `assistant.run_assistant()`. |
| **CLI** (`assistant.py` / `main.py`) | Interactive terminal. | The same brain, run directly. |

The daemon and CLI share the same module defaults, so they read/write the **same**
memory and logs. The app never touches either.

## Setup

```sh
# 1. Install Python dependencies
uv sync

# 2. Build + install the app
./macos/build_app.sh
open "dist/Assistant.dmg"   # drag Assistant.app onto Applications

# 3. Add the start/stop aliases to ~/.zshrc, then `source ~/.zshrc`:
alias start='/Users/sakshilunawat/personal_assistant/daemon/start.sh'
alias stop='/Users/sakshilunawat/personal_assistant/daemon/stop.sh'
chmod +x daemon/start.sh daemon/stop.sh
```

Install Ollama and a model separately before chatting. The app does not query
Ollama's API or download a model on startup; the daemon uses Ollama's local API
to generate a reply when you send a message.

## Running

The app connects to the **daemon** (`assistant_api.py`), not to `main.py` —
starting the CLI does **not** make the app connect.

```sh
start          # writes config.json if missing, launches the daemon in the background, prints its PID
# then launch Assistant.app from Applications / Spotlight / the Dock
stop           # kills the daemon and any stray assistant_api.py process
stop && start  # restart (e.g. after editing code or a token mismatch)
```

The daemon is a plain background process — **not** a login item, so it does not
auto-start on Mac login. Logs go to `~/Library/Logs/PersonalAssistant/daemon.log`.
`start` writes `~/.config/personal-assistant/config.json` (host/port/token, mode
0600) if missing; the daemon reads its token from that same file, so a restart
always picks up the token the app uses.

## The app

- **Chat window** — replies render as formatted Markdown (paragraphs, lists,
  tables, fenced code blocks). Remote Markdown images are not loaded.
- **Voice popup** — click the menu-bar waveform, then **Start speaking** /
  **Finish speaking**. Transcription uses WhisperKit on-device; the first voice
  turn downloads the multilingual base model into
  `~/Library/Application Support/PersonalAssistant/WhisperKit` (one-time, needs
  internet). Siri, Dictation, and macOS Speech Recognition are not used.
- **Connection state** — a background health monitor pings `/health` every 5
  seconds; if the daemon goes down, the composer shows a **Disconnected** banner
  with a **Reconnect** button.
- **New chat** — the header button starts a fresh session.

## The daemon

A loopback-only HTTP server (`assistant_api.py`) bridging the app to the
assistant brain. All endpoints require `Authorization: Bearer <token>` and a
local `127.0.0.1`/`localhost` origin; cross-origin requests are rejected.

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/health` | Liveness probe (used by the app's health monitor). |
| `POST` | `/sessions` | Create a session; returns a `session_id`. |
| `POST` | `/sessions/{id}/messages` | Send a turn; returns the assistant's reply. |
| `POST` | `/shutdown` | Stop the server. |

Each session holds its own conversation history and tool context.

## The CLI

```sh
uv run python main.py
```

Runs the same `run_assistant()` brain as the daemon, interactively.

## Configuration

The app and daemon meet at a shared config file:

```
~/.config/personal-assistant/config.json   (mode 0600)
{ "host": "127.0.0.1", "port": 8765, "token": "<64-char secret>" }
```

- **Written** by `start` (and re-ensured by the daemon on startup).
- **Read** by the app to discover host/port/token, and by the daemon as the
  source of truth for the token, so the two can never disagree.
- The token is generated once (64 chars) and reused across reinstalls.

Optional env overrides (not needed for normal use):
`PERSONAL_ASSISTANT_API_HOST`, `PERSONAL_ASSISTANT_API_PORT`,
`PERSONAL_ASSISTANT_API_TOKEN` (override the file — handy for testing/CI).

## Capabilities

At the start of a chat session the assistant sees the app catalog in
[app_registry.json](app_registry.json) and selects one app; that app's tools stay
available on follow-up turns until the user switches apps. Requests that clearly
need multiple apps should be handled separately.

1. **Apple Notes** — CRUD.
2. **Obsidian vault** — create, read, exact-passage edit, search, list, show, and
   confirmed deletion. Vault at `memory/obsidian/personal`; paths are relative to
   it. Edits replace an exact passage that must occur once; folder deletion is
   recursive and needs confirmation; the vault root and hidden config are
   protected.
3. **Calendar** — events go to the system-default calendar via Calendar.app;
   reminders are native Calendar alerts. Daily progress logs live in
   `memory/daily_progress.json`; date-range summaries combine those logs with
   events from Calendar.app.
4. **Browser** — Brave Search (up to five results) and the YouTube Data API for
   metadata-based recommendations. Set `BRAVE_SEARCH_API_KEY` and
   `YOUTUBE_API_KEY` in the daemon's environment to enable them;
   `GOOGLE_SAFE_BROWSING_API_KEY` checks URLs against Google's malware and
   social-engineering lists (without it, page reads and Safari opens report that
   reputation was not checked). Pages are fetched as bounded HTML text only;
   non-HTML downloads, local/private URLs, and unsafe URLs are blocked. Safari
   opening uses `osascript` and may need permission to control Safari.
5. **MCP servers** — the assistant can connect to external MCP servers defined in
   [mcp_servers.json](mcp_servers.json) (transport, command/args, optional env
   vars like `GITHUB_TOKEN`). On first tool call the client lazily spawns the
   server, does the MCP handshake, and caches the connection; servers are
   terminated when the harness exits. Currently configured: **opencollab-mcp**
   (GitHub issues, PRs, code search via stdio).

**Memory** is available in every turn. At the start of each session,
`memory/personSummary.txt` is included in the system prompt; other indexed
memories can be retrieved on demand. Files and folders can be deleted with
explicit confirmation; deletions are confined to the memory folder and remove
matching index entries. The memory root and its reserved root files cannot be
deleted. See [memory/README.md](memory/README.md).

The assistant interprets relative dates/times using the server's configured local
timezone; calendar default dates and memory/audit timestamps use that same
timezone, and stored timestamps include their UTC offset.

During voice replies, press **Command+L** to stop narration and continue
listening. macOS may require Accessibility permission for the app to detect the
key.

## Data and logs

The daemon and CLI share the same paths (both resolve relative to the project
root, so they are CWD-independent):

| Data | Path |
|---|---|
| Memory | `memory/` |
| Logs | `logs/` |
| Daemon stdout/stderr | `~/Library/Logs/PersonalAssistant/daemon.log`, `daemon.err.log` |
| WhisperKit model | `~/Library/Application Support/PersonalAssistant/WhisperKit` |

Memory and app tool calls are audited locally under `logs/`. Each memory/app log
records tool inputs (string arguments capped at 100 characters) and tool
results; user and assistant chat messages are not logged. Because tool results
and non-text arguments may contain personal data, treat these local logs as
sensitive. Logs rotate at 10 MiB and retain five backups. See
[memory/README.md](memory/README.md).

## Uninstall

```sh
stop
rm -f ~/.config/personal-assistant/config.json   # delete the token (optional)
```

The app can be removed by deleting `Assistant.app` from Applications.
