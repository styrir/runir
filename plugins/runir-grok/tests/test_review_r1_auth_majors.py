"""Review r1 majors: shell-safe env wiring + no invented userId (ops-3kp)."""

from __future__ import annotations

import importlib.util
import shlex
import sys
from pathlib import Path

import pytest

PLUGIN_ROOT = Path(__file__).resolve().parents[1]
INSTALL_SCRIPT = PLUGIN_ROOT / "scripts" / "install_hooks.py"
VERIFY_SCRIPT = PLUGIN_ROOT / "scripts" / "verify_hooks.py"


def _load(path: Path, name: str):
    # Always reload so identity rewires are visible within one pytest session.
    if name in sys.modules:
        del sys.modules[name]
    # Ensure plugin lib is importable (verify/install path-load runir_core).
    lib = str(PLUGIN_ROOT / "lib")
    if lib not in sys.path:
        sys.path.insert(0, lib)
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


@pytest.fixture
def install_mod():
    return _load(INSTALL_SCRIPT, "runir_grok_install_hooks_r1fix")


@pytest.fixture
def verify_mod():
    return _load(VERIFY_SCRIPT, "runir_grok_verify_hooks_r1fix")


def test_env_wiring_uses_shlex_single_quotes(tmp_path, install_mod):
    env_file = tmp_path / "runir.env"
    env_file.write_text("RUNIR_API_KEY=x\n", encoding="utf-8")
    resolved = env_file.resolve()
    frag = install_mod.env_wiring_fragment(resolved)
    # JSON-escaped form may have \\ but after loads path is single-quoted.
    assignment = f"RUNIR_ENV_FILE={shlex.quote(str(resolved))} "
    # Unescape JSON for comparison of intent.
    unescaped = frag.replace("\\\\", "\\").replace('\\"', '"')
    assert unescaped == assignment
    assert unescaped.startswith("RUNIR_ENV_FILE='") or unescaped.startswith(
        "RUNIR_ENV_FILE="
    )
    assert f'RUNIR_ENV_FILE="{resolved}"' not in unescaped


def test_parse_env_file_accepts_single_double_and_bare(verify_mod):
    path = "/Users/me/Code/runir/.env"
    # Bare / shlex.quote of safe path (no metachar → no quotes).
    assert (
        verify_mod.parse_env_file_from_command(
            f'/usr/bin/env RUNIR_ENV_FILE={shlex.quote(path)} python3 "x.py"'
        )
        == path
    )
    # Single-quoted (metachar path form).
    assert (
        verify_mod.parse_env_file_from_command(
            f"/usr/bin/env RUNIR_ENV_FILE='{path}' python3 \"x.py\""
        )
        == path
    )
    # Double-quoted legacy.
    assert (
        verify_mod.parse_env_file_from_command(
            f'/usr/bin/env RUNIR_ENV_FILE="{path}" python3 "x.py"'
        )
        == path
    )
    assert verify_mod.parse_env_file_from_command("/usr/bin/env python3 x.py") is None


def test_live_recall_probe_missing_user_id_exits_3_no_owner(verify_mod, monkeypatch):
    """Must not invent userId=owner when RUNIR_USER_ID unresolved (review r1 major)."""

    # If probe wrongly builds payload with owner, request would be attempted.
    def _boom(*_a, **_k):
        raise AssertionError("HTTP must not run when user id missing")

    monkeypatch.setattr(verify_mod.urllib.request, "build_opener", _boom)
    code, live = verify_mod.live_recall_probe("fake-key", None, "process_env")
    assert code == 3
    assert live.get("reason") == "missing_user_id"
    assert live.get("authed") is False
    assert (
        "owner" not in (live.get("hint") or "").lower()
        or "invent" in (live.get("hint") or "").lower()
    )

    code2, live2 = verify_mod.live_recall_probe("fake-key", "   ", "env_file_arg")
    assert code2 == 3
    assert live2.get("reason") == "missing_user_id"


def test_resolve_live_credential_prefers_process_env_over_wiring(
    tmp_path, verify_mod, monkeypatch
):
    """Review r2 major: API key stays process-first; identity detects conflict.

    Stale inherited RUNIR_API_KEY must not be masked by installed wiring's
    fresher file key (otherwise verify --live can pass while hooks fail).
    User id process≠file is a conflict (Rúnir-pzt.1) — never silent process win.
    """
    env_path = tmp_path / "wired.env"
    wired_tok = "rhk_" + "a" * 64
    proc_tok = "rhk_" + "b" * 64
    env_path.write_text(
        f"RUNIR_HOOK_TOKEN={wired_tok}\nRUNIR_USER_ID=wired-user\n",
        encoding="utf-8",
    )
    cmd = f'RUNIR_ENV_FILE={shlex.quote(str(env_path))} python3 "x.py"'
    monkeypatch.setenv("RUNIR_HOOK_TOKEN", proc_tok)
    monkeypatch.setenv("RUNIR_USER_ID", "process-user")
    monkeypatch.delenv("RUNIR_ENV_FILE", raising=False)
    api_key, user_id, source = verify_mod.resolve_live_credential(cmd, None)
    assert source == "process_env"
    assert api_key == proc_tok
    # Identity conflict: process-user ≠ wired-user → None (fail loud).
    assert user_id is None
    effective = verify_mod.resolve_live_identity(cmd, None)
    assert effective.source == "conflict"

    # Agreeing identities still return the shared id.
    env_path.write_text(
        f"RUNIR_HOOK_TOKEN={wired_tok}\nRUNIR_USER_ID=process-user\n",
        encoding="utf-8",
    )
    api_key2, user_id2, source2 = verify_mod.resolve_live_credential(cmd, None)
    assert source2 == "process_env"
    assert api_key2 == proc_tok
    assert user_id2 == "process-user"


def test_resolve_live_credential_falls_back_to_wiring_when_no_process_key(
    tmp_path, verify_mod, monkeypatch
):
    env_path = tmp_path / "wired.env"
    wired_tok = "rhk_" + "c" * 64
    env_path.write_text(
        f"RUNIR_HOOK_TOKEN={wired_tok}\nRUNIR_USER_ID=wired-user\n",
        encoding="utf-8",
    )
    cmd = f'RUNIR_ENV_FILE={shlex.quote(str(env_path))} python3 "x.py"'
    monkeypatch.delenv("RUNIR_HOOK_TOKEN", raising=False)
    monkeypatch.delenv("RUNIR_API_KEY", raising=False)
    monkeypatch.delenv("RUNIR_USER_ID", raising=False)
    api_key, user_id, source = verify_mod.resolve_live_credential(cmd, None)
    assert source == "installed_wiring"
    assert api_key == wired_tok
    assert user_id == "wired-user"


def test_core_resolve_hook_token_and_redaction(tmp_path, monkeypatch):
    lib_dir = str(PLUGIN_ROOT / "lib")
    if lib_dir not in sys.path:
        sys.path.insert(0, lib_dir)
    import runir_core as core

    env_tok = "rhk_" + "a" * 64
    file_tok = "rhk_" + "b" * 64
    store_tok = "rst_" + "c" * 64
    ctx_tok = "rctx_" + "d" * 64
    env_file = tmp_path / "grok.env"
    env_file.write_text(f"RUNIR_HOOK_TOKEN={file_tok}\nRUNIR_API_KEY=owner-secret\n", encoding="utf-8")

    # Process env wins over explicit RUNIR_ENV_FILE
    monkeypatch.setenv("RUNIR_HOOK_TOKEN", env_tok)
    monkeypatch.setenv("RUNIR_ENV_FILE", str(env_file))
    monkeypatch.setenv("RUNIR_API_KEY", "owner-env-secret")
    assert core.resolve_hook_token() == env_tok

    # Explicit RUNIR_ENV_FILE used when process env unset
    monkeypatch.delenv("RUNIR_HOOK_TOKEN", raising=False)
    assert core.resolve_hook_token() == file_tok

    # Malformed or wrong-prefix token refused
    for bad in ("rhk_bad", store_tok, ctx_tok, "owner-plain"):
        monkeypatch.setenv("RUNIR_HOOK_TOKEN", bad)
        assert core.resolve_hook_token() is None

    # Owner key alone refused
    monkeypatch.delenv("RUNIR_HOOK_TOKEN", raising=False)
    env_file.write_text("RUNIR_API_KEY=owner-only\n", encoding="utf-8")
    assert core.resolve_hook_token() is None

    # Absent everywhere returns None
    monkeypatch.delenv("RUNIR_ENV_FILE", raising=False)
    monkeypatch.delenv("RUNIR_API_KEY", raising=False)
    assert core.resolve_hook_token() is None

    # Redaction scrubs Bearer and all scoped prefixes
    msg = f"Authorization: Bearer {env_tok} store={store_tok} ctx={ctx_tok}"
    redacted = core.redact_secrets(msg)
    for secret in (env_tok, store_tok, ctx_tok):
        assert secret not in redacted
    assert "[REDACTED]" in redacted


def test_automatic_hook_never_passes_owner_key_to_memory_bridge(hook, tmp_path, monkeypatch):
    """Automatic Grok TUI hook strips credentials on spawn and passes api_key='' to sync_once."""
    monkeypatch.setenv("GROK_HOME", str(tmp_path))
    monkeypatch.setattr(hook, "STATE_DIR", tmp_path / "state" / "runir")
    (tmp_path / "state" / "runir").mkdir(parents=True, exist_ok=True)
    monkeypatch.setattr(hook, "RUNIR_USER_ID", "u1")
    monkeypatch.setenv("RUNIR_API_KEY", "owner-secret-must-not-pass")
    monkeypatch.setenv("RUNIR_HOOK_TOKEN", "rhk_" + "e" * 64)
    monkeypatch.setenv("RUNIR_STORE_TOKEN", "rst_" + "f" * 64)
    monkeypatch.setenv("RUNIR_CONTEXT_TOKEN", "rctx_" + "0" * 64)
    monkeypatch.setenv("RUNIR_ENV_FILE", str(tmp_path / "owner.env"))

    captured_spawn_env: dict = {}
    monkeypatch.setattr(
        hook.subprocess,
        "Popen",
        lambda args, **kw: captured_spawn_env.update(kw.get("env") or {}),
    )
    hook.spawn_bridge_sync()
    for var in (
        "RUNIR_API_KEY",
        "RUNIR_HOOK_TOKEN",
        "RUNIR_STORE_TOKEN",
        "RUNIR_CONTEXT_TOKEN",
        "RUNIR_ENV_FILE",
    ):
        assert var not in captured_spawn_env

    seen_kwargs: dict = {}
    bridge = type(
        "B",
        (),
        {
            "sync_once": staticmethod(
                lambda **kw: (seen_kwargs.update(kw) or {"status": "preserved", "publishedIds": []})
            ),
            "read_managed_ids": staticmethod(lambda p: []),
        },
    )
    monkeypatch.setattr(hook, "_load_memory_bridge", lambda: bridge)
    hook.native_publish_or_spawn({"sessionId": "s-owner-guard", "promptId": "p1", "prompt": "hi"})
    assert seen_kwargs.get("api_key") == ""
