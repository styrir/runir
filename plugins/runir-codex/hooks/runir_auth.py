#!/usr/bin/env python3
"""Scoped hook credential resolution and log redaction for Codex hooks.

Reads RUNIR_HOOK_TOKEN (`rhk_<64-hex>`) from process env first, then explicit
RUNIR_ENV_FILE if set. Never falls back to owner RUNIR_API_KEY and never
invents a default env-file path.
"""

from __future__ import annotations

import os
import re
from typing import Mapping, Optional

HOOK_TOKEN_RE = re.compile(r"^rhk_[0-9a-f]{64}$")
BEARER_REDACT_RE = re.compile(r"(?i)(bearer)\s+[^\s\"']+")
SCOPED_TOKEN_REDACT_RE = re.compile(r"\b(?:rhk|rst|rctx)_[0-9a-f]{64}\b")


def read_dotenv_value(file_path: str, key: str) -> str:
    if not file_path or not key:
        return ""
    prefix = f"{key}="
    try:
        with open(file_path, encoding="utf-8") as handle:
            for line in handle:
                trimmed = line.strip()
                if not trimmed or trimmed.startswith("#") or not trimmed.startswith(prefix):
                    continue
                raw = trimmed[len(prefix) :].strip()
                if len(raw) >= 2 and raw[0] == raw[-1] and raw[0] in "\"'":
                    raw = raw[1:-1]
                return raw.strip()
    except OSError:
        return ""
    return ""


def resolve_hook_token(env: Optional[Mapping[str, str]] = None) -> str:
    """Return validated scoped hook token (`rhk_<64-hex>`) or empty string."""
    source = os.environ if env is None else env
    raw = (source.get("RUNIR_HOOK_TOKEN") or "").strip()
    if not raw:
        env_file = (source.get("RUNIR_ENV_FILE") or "").strip()
        if env_file:
            raw = read_dotenv_value(env_file, "RUNIR_HOOK_TOKEN")
    return raw if HOOK_TOKEN_RE.match(raw) else ""


def redact_secrets(text: str) -> str:
    """Redact Bearer headers and scoped token literals before debug logging."""
    redacted = BEARER_REDACT_RE.sub(r"\1 [REDACTED]", text)
    return SCOPED_TOKEN_REDACT_RE.sub("[REDACTED]", redacted)
