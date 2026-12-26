"""Central path definitions for the personal assistant.

Every project-relative path is derived from a single ``PROJECT_ROOT`` so the
modules no longer each re-derive it with a different ``.parent`` count.
``MEMORY_ROOT`` and ``LOG_ROOT`` honor ``MEMORY_DIR`` / ``LOGS_DIR`` from the
environment (loaded from ``.env``) and fall back to the project-relative
defaults when those are absent.
"""

from __future__ import annotations

import os
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parent


def _load_env() -> None:
    """Load KEY=VALUE pairs from .env into os.environ (without overwriting)."""
    env_path = PROJECT_ROOT / ".env"
    if not env_path.exists():
        return
    for line in env_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        key = key.strip()
        value = value.strip().strip('"').strip("'")
        os.environ.setdefault(key, value)


_load_env()


def _env_path(env_key: str, default: Path) -> Path:
    """Return the env value for ``env_key`` (expanded) or the project default."""
    value = os.environ.get(env_key)
    return Path(value).expanduser() if value else default


# Data directories — overridable via .env / environment.
MEMORY_ROOT = _env_path("MEMORY_DIR", PROJECT_ROOT / "memory")
LOG_ROOT = _env_path("LOGS_DIR", PROJECT_ROOT / "logs")

# Project-relative config and asset files.
SYSTEM_PROMPT_PATH = PROJECT_ROOT / "SystemPrompt.txt"
APP_CATALOG_PATH = PROJECT_ROOT / "app_registry.json"
MCP_CONFIG_PATH = PROJECT_ROOT / "mcp_servers.json"
ENV_PATH = PROJECT_ROOT / ".env"

# Obsidian vault lives under the memory root.
VAULT_ROOT = MEMORY_ROOT / "obsidian" / "personal"
