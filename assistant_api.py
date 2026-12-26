"""Loopback-only HTTP bridge for the native macOS assistant client."""

from __future__ import annotations

import hmac
import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import threading
from typing import Any
from urllib.parse import urlsplit
import uuid

import app_tools
import assistant

MAX_REQUEST_BYTES = 64 * 1024
DEFAULT_PORT = 8765



class _Session:
    def __init__(self) -> None:
        self.history: list[dict[str, Any]] = [
            {"role": "system", "content": assistant.build_system_prompt()}
        ]
        self.tool_context = app_tools.ToolContext()
        self.lock = threading.Lock()


class _Job:
    """In-memory job record for async message processing."""

    __slots__ = ("status", "result", "error", "created_at")

    def __init__(self) -> None:
        self.status: str = "running"
        self.result: str | None = None
        self.error: str | None = None
        self.created_at: float = 0.0


class _AssistantServerState:
    daemon_threads = True
    allow_reuse_address = True

    def _initialize_state(self, token: str) -> None:
        self.token = token
        self.sessions: dict[str, _Session] = {}
        self.sessions_lock = threading.Lock()
        self.jobs: dict[str, _Job] = {}
        self.jobs_lock = threading.Lock()
        self._start_job_cleanup()

    def _start_job_cleanup(self) -> None:
        """Periodically remove finished jobs older than 30 minutes."""
        def _cleanup() -> None:
            while True:
                import time
                time.sleep(60)
                cutoff = time.time() - 1800  # 30 min TTL
                with self.jobs_lock:
                    stale = [
                        jid for jid, job in self.jobs.items()
                        if job.status != "running" and job.created_at < cutoff
                    ]
                    for jid in stale:
                        del self.jobs[jid]

        t = threading.Thread(target=_cleanup, daemon=True)
        t.start()


class _AssistantHTTPServer(_AssistantServerState, ThreadingHTTPServer):
    def __init__(self, address: tuple[str, int], token: str) -> None:
        self._initialize_state(token)
        super().__init__(address, _AssistantRequestHandler)


class _AssistantRequestHandler(BaseHTTPRequestHandler):
    server: _AssistantHTTPServer
    protocol_version = "HTTP/1.1"

    def do_GET(self) -> None:
        if not self._authorized():
            return
        if self.path == "/health":
            self._send_json(200, {"status": "ok"})
            return
        # GET /jobs/{job_id}
        prefix = "/jobs/"
        if self.path.startswith(prefix):
            job_id = self.path[len(prefix):]
            self._get_job(job_id)
            return
        self._send_json(404, {"error": "Not found"})

    def do_POST(self) -> None:
        if not self._authorized():
            return
        if not self._valid_local_request():
            self._send_json(403, {"error": "Requests must come from this Mac"})
            return

        try:
            body = self._read_json_object()
        except (ValueError, json.JSONDecodeError) as error:
            self._send_json(400, {"error": str(error)})
            return

        if self.path == "/sessions":
            self._create_session()
            return
        if self.path == "/shutdown":
            threading.Thread(target=self.server.shutdown, daemon=True).start()
            self._send_json(200, {"status": "shutting_down"})
            return

        prefix = "/sessions/"
        suffix = "/messages"
        if self.path.startswith(prefix) and self.path.endswith(suffix):
            session_id = self.path[len(prefix) : -len(suffix)]
            self._send_message(session_id, body)
            return

        self._send_json(404, {"error": "Not found"})

    def _authorized(self) -> bool:
        if not self._valid_local_request():
            self._send_json(403, {"error": "Requests must come from this Mac"})
            return False
        if self.headers.get("Origin") or self.headers.get("Access-Control-Request-Method"):
            self._send_json(403, {"error": "Cross-origin requests are not allowed"})
            return False
        supplied = self.headers.get("Authorization", "")
        expected = f"Bearer {self.server.token}"
        if not hmac.compare_digest(supplied, expected):
            self._send_json(401, {"error": "Unauthorized"})
            return False
        return True

    def _valid_local_request(self) -> bool:
        host = self.headers.get("Host", "")
        try:
            hostname = urlsplit(f"//{host}").hostname
        except ValueError:
            return False
        return (
            self.client_address[0] == "127.0.0.1"
            and hostname in {"127.0.0.1", "localhost"}
        )

    def _read_json_object(self) -> dict[str, Any]:
        raw_length = self.headers.get("Content-Length")
        if raw_length is None:
            raise ValueError("Content-Length is required")
        try:
            length = int(raw_length)
        except ValueError as error:
            raise ValueError("Content-Length must be an integer") from error
        if length < 0 or length > MAX_REQUEST_BYTES:
            raise ValueError("Request body exceeds the allowed size")
        try:
            value = json.loads(self.rfile.read(length))
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise ValueError("Request body must be valid JSON") from error
        if not isinstance(value, dict):
            raise ValueError("Request body must be a JSON object")
        return value

    def _create_session(self) -> None:
        try:
            session = _Session()
        except Exception as error:
            self._send_json(500, {"error": f"Could not initialize assistant: {error}"})
            return
        session_id = str(uuid.uuid4())
        with self.server.sessions_lock:
            self.server.sessions[session_id] = session
        self._send_json(201, {"session_id": session_id})

    def _send_message(self, session_id: str, body: dict[str, Any]) -> None:
        text = body.get("text")
        if not isinstance(text, str) or not text.strip():
            self._send_json(400, {"error": "'text' must be a non-empty string"})
            return
        if len(text) > 16_000:
            self._send_json(400, {"error": "'text' exceeds 16000 characters"})
            return
        with self.server.sessions_lock:
            session = self.server.sessions.get(session_id)
        if session is None:
            self._send_json(404, {"error": "Session not found"})
            return

        # Create a job and process in the background.
        import time
        job_id = str(uuid.uuid4())
        job = _Job()
        job.created_at = time.time()
        with self.server.jobs_lock:
            self.server.jobs[job_id] = job

        # Return immediately so the client can poll.
        self._send_json(202, {"job_id": job_id})

        # Run the assistant in a background thread.
        def _process() -> None:
            with session.lock:
                history_length = len(session.history)
                session.history.append({"role": "user", "content": text})
                try:
                    answer = assistant.run_assistant(
                        session.history, tool_context=session.tool_context
                    )
                    job.status = "done"
                    job.result = answer
                except Exception as error:
                    del session.history[history_length:]
                    job.status = "error"
                    job.error = f"Assistant request failed: {error}"

        threading.Thread(target=_process, daemon=True).start()

    def _get_job(self, job_id: str) -> None:
        with self.server.jobs_lock:
            job = self.server.jobs.get(job_id)
        if job is None:
            self._send_json(404, {"error": "Job not found"})
            return
        payload: dict[str, Any] = {"status": job.status}
        if job.status == "done":
            payload["result"] = job.result
        elif job.status == "error":
            payload["error"] = job.error
        self._send_json(200, payload)

    def _send_json(self, status: int, value: dict[str, Any]) -> None:
        payload = json.dumps(value, ensure_ascii=False).encode("utf-8")
        # Always close the connection after each response. This avoids
        # keep-alive races where the client's URLSession closes the
        # socket while the server thread is still waiting for the next
        # request on the same connection.
        self.close_connection = True
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(payload)
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True

    def handle_one_request(self) -> None:
        try:
            super().handle_one_request()
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True

    def log_message(self, format: str, *args: Any) -> None:
        super().log_message(format, *args)


CONFIG_DIR = Path.home() / ".config" / "personal-assistant"
CONFIG_FILE = CONFIG_DIR / "config.json"


def _read_config_file() -> dict[str, Any] | None:
    """Read ~/.config/personal-assistant/config.json, or None if absent/invalid.

    This file is the single source of truth for host/port/token: the app reads
    it to discover how to reach the daemon, so the daemon must read the same
    file to avoid the two drifting apart (which would surface as 401s).
    """
    if not CONFIG_FILE.exists():
        return None
    try:
        data = json.loads(CONFIG_FILE.read_text())
    except (ValueError, OSError):
        return None
    return data if isinstance(data, dict) else None


def _write_config_file(port: int, token: str) -> None:
    """Ensure ~/.config/personal-assistant/config.json exists (mode 0600).

    The app reads this file to discover host/port/token. The install script
    writes it first, but the daemon also ensures it exists as a fallback.
    """
    if CONFIG_FILE.exists():
        return
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(
        {"host": "127.0.0.1", "port": port, "token": token},
        indent=2,
    )
    CONFIG_FILE.write_text(payload)
    CONFIG_FILE.chmod(0o600)
    print(f"Wrote config: {CONFIG_FILE}", flush=True)


def main() -> None:
    config = _read_config_file()

    # Port: env override wins, else the config file, else the default.
    if "PERSONAL_ASSISTANT_API_PORT" in os.environ:
        try:
            port = int(os.environ["PERSONAL_ASSISTANT_API_PORT"])
        except ValueError as error:
            raise SystemExit("PERSONAL_ASSISTANT_API_PORT must be an integer") from error
    else:
        port = config.get("port", DEFAULT_PORT) if config else DEFAULT_PORT
    if not isinstance(port, int) or not 1 <= port <= 65535:
        raise SystemExit("PERSONAL_ASSISTANT_API_PORT must be between 1 and 65535")

    # Token: the config file is the source of truth (the app reads it too), so
    # the daemon and app can never disagree. Env is only a fallback when the
    # file is absent, in which case we write the file to keep them in sync.
    token = ""
    if config and isinstance(config.get("token"), str):
        token = config["token"]
    if not token:
        token = os.environ.get("PERSONAL_ASSISTANT_API_TOKEN", "")
    if len(token) < 32:
        raise SystemExit(
            "No token found in config file or PERSONAL_ASSISTANT_API_TOKEN "
            "(must contain at least 32 characters)"
        )
    _write_config_file(port, token)
    server = _AssistantHTTPServer(("127.0.0.1", port), token)
    print(f"Assistant API listening on http://127.0.0.1:{port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
