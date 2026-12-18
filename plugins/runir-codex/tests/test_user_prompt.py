import json
import os
import sys
from http.server import HTTPServer, BaseHTTPRequestHandler
from threading import Thread

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "hooks"))


class RecallHandler(BaseHTTPRequestHandler):
    called = False
    response_body = {"prependContext": "<memory>test</memory>", "count": 1}
    last_auth = None

    def do_POST(self):
        RecallHandler.called = True
        RecallHandler.last_auth = self.headers.get("Authorization")
        length = int(self.headers.get("Content-Length", 0))
        self.rfile.read(length)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(RecallHandler.response_body).encode())

    def log_message(self, *args):
        pass


class TestRecallGuard:
    def test_ack_skips_http(self, monkeypatch, capsys):
        monkeypatch.setenv("RUNIR_USER_ID", "testuser")
        event = {"prompt": "ok", "session_id": "s1", "cwd": "/test"}
        monkeypatch.setattr("sys.stdin", __import__("io").StringIO(json.dumps(event)))

        RecallHandler.called = False
        from runir_user_prompt import main
        result = main()

        assert result == 0
        assert RecallHandler.called is False

    def test_real_prompt_calls_server(self, monkeypatch, capsys):
        server = HTTPServer(("127.0.0.1", 0), RecallHandler)
        port = server.server_address[1]
        thread = Thread(target=server.handle_request, daemon=True)
        thread.start()

        monkeypatch.setenv("RUNIR_BASE", f"http://127.0.0.1:{port}")
        monkeypatch.setenv("RUNIR_USER_ID", "testuser")

        RecallHandler.called = False
        RecallHandler.last_auth = None
        event = {"prompt": "what are we working on?", "session_id": "s1", "cwd": "/test"}
        monkeypatch.setattr("sys.stdin", __import__("io").StringIO(json.dumps(event)))

        from runir_user_prompt import main
        result = main()

        thread.join(timeout=2)
        server.server_close()

        assert result == 0
        assert RecallHandler.called is True
        output = capsys.readouterr().out
        assert "additionalContext" in output
        assert RecallHandler.last_auth is None

    def test_api_key_adds_authorization_header(self, monkeypatch):
        server = HTTPServer(("127.0.0.1", 0), RecallHandler)
        port = server.server_address[1]
        thread = Thread(target=server.handle_request, daemon=True)
        thread.start()

        hook_token = "rhk_" + "a" * 64
        monkeypatch.setenv("RUNIR_BASE", f"http://127.0.0.1:{port}")
        monkeypatch.setenv("RUNIR_USER_ID", "testuser")
        monkeypatch.setenv("RUNIR_HOOK_TOKEN", hook_token)
        monkeypatch.delenv("RUNIR_API_KEY", raising=False)

        RecallHandler.called = False
        RecallHandler.last_auth = None
        event = {"prompt": "what are we working on?", "session_id": "s1", "cwd": "/test"}
        monkeypatch.setattr("sys.stdin", __import__("io").StringIO(json.dumps(event)))

        from runir_user_prompt import main
        result = main()

        thread.join(timeout=2)
        server.server_close()

        assert result == 0
        assert RecallHandler.called is True
        assert RecallHandler.last_auth == f"Bearer {hook_token}"

    def test_slash_command_skips(self, monkeypatch):
        monkeypatch.setenv("RUNIR_USER_ID", "testuser")
        event = {"prompt": "/help", "session_id": "s1", "cwd": "/test"}
        monkeypatch.setattr("sys.stdin", __import__("io").StringIO(json.dumps(event)))

        RecallHandler.called = False
        from runir_user_prompt import main
        main()

        assert RecallHandler.called is False

    def test_shell_command_skips(self, monkeypatch):
        monkeypatch.setenv("RUNIR_USER_ID", "testuser")
        event = {"prompt": "git status", "session_id": "s1", "cwd": "/test"}
        monkeypatch.setattr("sys.stdin", __import__("io").StringIO(json.dumps(event)))

        RecallHandler.called = False
        from runir_user_prompt import main
        main()

        assert RecallHandler.called is False

    def test_continue_passes_through(self, monkeypatch):
        server = HTTPServer(("127.0.0.1", 0), RecallHandler)
        port = server.server_address[1]
        thread = Thread(target=server.handle_request, daemon=True)
        thread.start()

        monkeypatch.setenv("RUNIR_BASE", f"http://127.0.0.1:{port}")
        monkeypatch.setenv("RUNIR_USER_ID", "testuser")

        RecallHandler.called = False
        event = {"prompt": "continue", "session_id": "s1", "cwd": "/test"}
        monkeypatch.setattr("sys.stdin", __import__("io").StringIO(json.dumps(event)))

        from runir_user_prompt import main
        main()

        thread.join(timeout=2)
        server.server_close()

        assert RecallHandler.called is True


class TestRunirAuthHelper:
    def test_resolve_hook_token_precedence_and_refusals(self, tmp_path, monkeypatch):
        from runir_auth import redact_secrets, resolve_hook_token

        env_tok = "rhk_" + "1" * 64
        file_tok = "rhk_" + "2" * 64
        store_tok = "rst_" + "3" * 64
        ctx_tok = "rctx_" + "4" * 64
        env_file = tmp_path / "codex.env"
        env_file.write_text(f"RUNIR_HOOK_TOKEN={file_tok}\nRUNIR_API_KEY=owner-secret\n", encoding="utf-8")

        # Process env wins over explicit RUNIR_ENV_FILE
        monkeypatch.setenv("RUNIR_HOOK_TOKEN", env_tok)
        monkeypatch.setenv("RUNIR_ENV_FILE", str(env_file))
        monkeypatch.setenv("RUNIR_API_KEY", "owner-env-secret")
        assert resolve_hook_token() == env_tok

        # Explicit RUNIR_ENV_FILE used when process env unset
        monkeypatch.delenv("RUNIR_HOOK_TOKEN", raising=False)
        assert resolve_hook_token() == file_tok

        # Malformed or wrong-prefix token rejected (no fallback to owner key or file)
        monkeypatch.setenv("RUNIR_HOOK_TOKEN", "rhk_short")
        assert resolve_hook_token() == ""
        monkeypatch.setenv("RUNIR_HOOK_TOKEN", store_tok)
        assert resolve_hook_token() == ""
        monkeypatch.setenv("RUNIR_HOOK_TOKEN", ctx_tok)
        assert resolve_hook_token() == ""

        # Owner RUNIR_API_KEY alone (env or file) rejected
        monkeypatch.delenv("RUNIR_HOOK_TOKEN", raising=False)
        env_file.write_text("RUNIR_API_KEY=owner-only-file-secret\n", encoding="utf-8")
        assert resolve_hook_token() == ""

        # Absent everywhere returns empty string
        monkeypatch.delenv("RUNIR_ENV_FILE", raising=False)
        monkeypatch.delenv("RUNIR_API_KEY", raising=False)
        assert resolve_hook_token() == ""

        # Redaction scrubs Bearer and all scoped token prefixes
        raw = f"Authorization: Bearer {env_tok} err {file_tok} {store_tok} {ctx_tok}"
        redacted = redact_secrets(raw)
        for secret in (env_tok, file_tok, store_tok, ctx_tok):
            assert secret not in redacted
        assert "[REDACTED]" in redacted
