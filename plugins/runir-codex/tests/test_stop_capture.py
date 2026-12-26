import io
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from threading import Thread
import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "hooks"))


def _make_transcript_line(role: str, text: str) -> str:
    return json.dumps({
        "type": "response_item",
        "payload": {
            "type": "message",
            "role": role,
            "content": [{"text": text}],
        },
    })


def _write_transcript(path: str, messages: list) -> None:
    with open(path, "w") as f:
        for role, text in messages:
            f.write(_make_transcript_line(role, text) + "\n")


class CaptureHandler(BaseHTTPRequestHandler):
    captured_body = None
    response_body = {"skipped": False, "factsFound": 1, "outcomes": {"create": 1}}
    status_code = 200
    last_auth = None

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        CaptureHandler.last_auth = self.headers.get("Authorization")
        CaptureHandler.captured_body = json.loads(self.rfile.read(length))
        self.send_response(CaptureHandler.status_code)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(CaptureHandler.response_body).encode())

    def log_message(self, *args):
        pass


class TestIncrementalCapture:
    def _start_server(self):
        server = HTTPServer(("127.0.0.1", 0), CaptureHandler)
        port = server.server_address[1]
        t = Thread(target=server.serve_forever, daemon=True)
        t.start()
        return server, port

    def test_first_capture_sends_all_messages(self, tmp_path, monkeypatch):
        CaptureHandler.captured_body = None
        CaptureHandler.status_code = 200
        CaptureHandler.response_body = {"skipped": False, "factsFound": 1, "outcomes": {"create": 1}}

        wm_dir = str(tmp_path / "wm")
        monkeypatch.setattr("watermark.WATERMARK_DIR", wm_dir)

        transcript = tmp_path / "transcript.jsonl"
        _write_transcript(str(transcript), [
            ("user", "hello"),
            ("assistant", "hi there"),
            ("user", "do X"),
            ("assistant", "done X"),
        ])

        server, port = self._start_server()
        try:
            monkeypatch.setenv("RUNIR_BASE", f"http://127.0.0.1:{port}")
            monkeypatch.setenv("RUNIR_USER_ID", "test-user")

            event = {
                "session_id": "sess-1",
                "cwd": "/tmp",
                "transcript_path": str(transcript),
            }
            monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(event)))

            import runir_stop_capture
            monkeypatch.setattr(runir_stop_capture, "RUNIR_BASE", f"http://127.0.0.1:{port}")
            monkeypatch.setattr(runir_stop_capture, "RUNIR_USER_ID", "test-user")

            result = runir_stop_capture.main()
            assert result == 0
        finally:
            server.shutdown()

        assert CaptureHandler.captured_body is not None
        assert len(CaptureHandler.captured_body["messages"]) == 4
        assert CaptureHandler.last_auth is None

        from watermark import load_watermark
        assert load_watermark("sess-1") == 4

    def test_api_key_adds_authorization_header(self, tmp_path, monkeypatch):
        CaptureHandler.captured_body = None
        CaptureHandler.last_auth = None
        CaptureHandler.status_code = 200
        CaptureHandler.response_body = {"skipped": False, "factsFound": 1, "outcomes": {"create": 1}}

        wm_dir = str(tmp_path / "wm")
        monkeypatch.setattr("watermark.WATERMARK_DIR", wm_dir)

        transcript = tmp_path / "transcript.jsonl"
        _write_transcript(str(transcript), [
            ("user", "hello"),
            ("assistant", "hi there"),
        ])

        server, port = self._start_server()
        hook_token = "rhk_" + "b" * 64
        try:
            monkeypatch.setenv("RUNIR_BASE", f"http://127.0.0.1:{port}")
            monkeypatch.setenv("RUNIR_USER_ID", "test-user")
            monkeypatch.setenv("RUNIR_HOOK_TOKEN", hook_token)
            monkeypatch.delenv("RUNIR_API_KEY", raising=False)

            event = {
                "session_id": "sess-auth",
                "cwd": "/tmp",
                "transcript_path": str(transcript),
            }
            monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(event)))

            import runir_stop_capture
            monkeypatch.setattr(runir_stop_capture, "RUNIR_BASE", f"http://127.0.0.1:{port}")
            monkeypatch.setattr(runir_stop_capture, "RUNIR_USER_ID", "test-user")
            monkeypatch.setattr(runir_stop_capture, "RUNIR_HOOK_TOKEN", hook_token)

            result = runir_stop_capture.main()
            assert result == 0
        finally:
            server.shutdown()

        assert CaptureHandler.last_auth == f"Bearer {hook_token}"

    def test_second_capture_sends_only_new(self, tmp_path, monkeypatch):
        CaptureHandler.captured_body = None
        CaptureHandler.status_code = 200
        CaptureHandler.response_body = {"skipped": False, "factsFound": 1, "outcomes": {"create": 1}}

        wm_dir = str(tmp_path / "wm")
        monkeypatch.setattr("watermark.WATERMARK_DIR", wm_dir)

        # Pre-seed watermark at 4
        from watermark import save_watermark
        os.makedirs(wm_dir, exist_ok=True)
        save_watermark("sess-2", 4)

        transcript = tmp_path / "transcript.jsonl"
        _write_transcript(str(transcript), [
            ("user", "hello"),
            ("assistant", "hi there"),
            ("user", "do X"),
            ("assistant", "done X"),
            ("user", "now do Y"),
            ("assistant", "done Y"),
        ])

        server, port = self._start_server()
        try:
            import runir_stop_capture
            monkeypatch.setattr(runir_stop_capture, "RUNIR_BASE", f"http://127.0.0.1:{port}")
            monkeypatch.setattr(runir_stop_capture, "RUNIR_USER_ID", "test-user")

            event = {
                "session_id": "sess-2",
                "cwd": "/tmp",
                "transcript_path": str(transcript),
            }
            monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(event)))

            result = runir_stop_capture.main()
            assert result == 0
        finally:
            server.shutdown()

        assert CaptureHandler.captured_body is not None
        messages = CaptureHandler.captured_body["messages"]
        assert len(messages) == 2
        assert messages[0]["content"] == "now do Y"

    def test_no_new_messages_skips_http(self, tmp_path, monkeypatch):
        CaptureHandler.captured_body = None
        CaptureHandler.status_code = 200
        CaptureHandler.response_body = {"skipped": False, "factsFound": 1, "outcomes": {"create": 1}}

        wm_dir = str(tmp_path / "wm")
        monkeypatch.setattr("watermark.WATERMARK_DIR", wm_dir)

        from watermark import save_watermark
        os.makedirs(wm_dir, exist_ok=True)
        save_watermark("sess-3", 4)

        transcript = tmp_path / "transcript.jsonl"
        _write_transcript(str(transcript), [
            ("user", "hello"),
            ("assistant", "hi there"),
            ("user", "do X"),
            ("assistant", "done X"),
        ])

        server, port = self._start_server()
        try:
            import runir_stop_capture
            monkeypatch.setattr(runir_stop_capture, "RUNIR_BASE", f"http://127.0.0.1:{port}")
            monkeypatch.setattr(runir_stop_capture, "RUNIR_USER_ID", "test-user")

            event = {
                "session_id": "sess-3",
                "cwd": "/tmp",
                "transcript_path": str(transcript),
            }
            monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(event)))

            result = runir_stop_capture.main()
            assert result == 0
        finally:
            server.shutdown()

        assert CaptureHandler.captured_body is None

    def test_failure_does_not_advance_watermark(self, tmp_path, monkeypatch):
        CaptureHandler.captured_body = None
        CaptureHandler.status_code = 500
        CaptureHandler.response_body = {"error": "internal server error"}

        wm_dir = str(tmp_path / "wm")
        monkeypatch.setattr("watermark.WATERMARK_DIR", wm_dir)

        transcript = tmp_path / "transcript.jsonl"
        _write_transcript(str(transcript), [
            ("user", "hello"),
            ("assistant", "hi there"),
        ])

        server, port = self._start_server()
        try:
            import runir_stop_capture
            monkeypatch.setattr(runir_stop_capture, "RUNIR_BASE", f"http://127.0.0.1:{port}")
            monkeypatch.setattr(runir_stop_capture, "RUNIR_USER_ID", "test-user")

            event = {
                "session_id": "sess-4",
                "cwd": "/tmp",
                "transcript_path": str(transcript),
            }
            monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(event)))

            result = runir_stop_capture.main()
            assert result == 0
        finally:
            server.shutdown()
            CaptureHandler.status_code = 200
            CaptureHandler.response_body = {"skipped": False, "factsFound": 1, "outcomes": {"create": 1}}

        from watermark import load_watermark
        assert load_watermark("sess-4") == 0

    def test_transcript_shorter_than_watermark_resets(self, tmp_path, monkeypatch):
        CaptureHandler.captured_body = None
        CaptureHandler.status_code = 200
        CaptureHandler.response_body = {"skipped": False, "factsFound": 1, "outcomes": {"create": 1}}

        wm_dir = str(tmp_path / "wm")
        monkeypatch.setattr("watermark.WATERMARK_DIR", wm_dir)

        from watermark import save_watermark
        os.makedirs(wm_dir, exist_ok=True)
        save_watermark("sess-5", 100)

        transcript = tmp_path / "transcript.jsonl"
        _write_transcript(str(transcript), [
            ("user", "fresh start"),
            ("assistant", "ok"),
        ])

        server, port = self._start_server()
        try:
            import runir_stop_capture
            monkeypatch.setattr(runir_stop_capture, "RUNIR_BASE", f"http://127.0.0.1:{port}")
            monkeypatch.setattr(runir_stop_capture, "RUNIR_USER_ID", "test-user")

            event = {
                "session_id": "sess-5",
                "cwd": "/tmp",
                "transcript_path": str(transcript),
            }
            monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(event)))

            result = runir_stop_capture.main()
            assert result == 0
        finally:
            server.shutdown()

        assert CaptureHandler.captured_body is not None
        assert len(CaptureHandler.captured_body["messages"]) == 2

    def test_last_assistant_fallback_when_no_transcript(self, tmp_path, monkeypatch):
        CaptureHandler.captured_body = None
        CaptureHandler.status_code = 200
        CaptureHandler.response_body = {"skipped": False, "factsFound": 1, "outcomes": {"create": 1}}

        wm_dir = str(tmp_path / "wm")
        monkeypatch.setattr("watermark.WATERMARK_DIR", wm_dir)

        server, port = self._start_server()
        try:
            import runir_stop_capture
            monkeypatch.setattr(runir_stop_capture, "RUNIR_BASE", f"http://127.0.0.1:{port}")
            monkeypatch.setattr(runir_stop_capture, "RUNIR_USER_ID", "test-user")

            event = {
                "session_id": "sess-6",
                "cwd": "/tmp",
                "last_assistant_message": "I completed the task",
            }
            monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(event)))

            result = runir_stop_capture.main()
            assert result == 0
        finally:
            server.shutdown()

        assert CaptureHandler.captured_body is not None
        messages = CaptureHandler.captured_body["messages"]
        assert len(messages) == 1
        assert messages[0]["role"] == "assistant"
        assert messages[0]["content"] == "I completed the task"

    def test_repeated_last_assistant_fallback_captures_new_outputs(self, tmp_path, monkeypatch):
        CaptureHandler.captured_body = None
        CaptureHandler.status_code = 200
        CaptureHandler.response_body = {"skipped": False, "factsFound": 1, "outcomes": {"create": 1}}

        wm_dir = str(tmp_path / "wm")
        monkeypatch.setattr("watermark.WATERMARK_DIR", wm_dir)

        server, port = self._start_server()
        try:
            import runir_stop_capture
            monkeypatch.setattr(runir_stop_capture, "RUNIR_BASE", f"http://127.0.0.1:{port}")
            monkeypatch.setattr(runir_stop_capture, "RUNIR_USER_ID", "test-user")

            first_event = {
                "session_id": "sess-6b",
                "cwd": "/tmp",
                "last_assistant_message": "I completed the first task",
            }
            monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(first_event)))
            first_result = runir_stop_capture.main()
            assert first_result == 0
            assert CaptureHandler.captured_body is not None
            assert CaptureHandler.captured_body["messages"][0]["content"] == "I completed the first task"

            CaptureHandler.captured_body = None
            second_event = {
                "session_id": "sess-6b",
                "cwd": "/tmp",
                "last_assistant_message": "I completed the second task",
            }
            monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(second_event)))
            second_result = runir_stop_capture.main()
            assert second_result == 0
        finally:
            server.shutdown()

        assert CaptureHandler.captured_body is not None
        assert CaptureHandler.captured_body["messages"][0]["content"] == "I completed the second task"

    def test_duplicate_last_assistant_fallback_is_deduped(self, tmp_path, monkeypatch):
        CaptureHandler.captured_body = None
        CaptureHandler.status_code = 200
        CaptureHandler.response_body = {"skipped": False, "factsFound": 1, "outcomes": {"create": 1}}

        wm_dir = str(tmp_path / "wm")
        monkeypatch.setattr("watermark.WATERMARK_DIR", wm_dir)

        server, port = self._start_server()
        try:
            import runir_stop_capture
            monkeypatch.setattr(runir_stop_capture, "RUNIR_BASE", f"http://127.0.0.1:{port}")
            monkeypatch.setattr(runir_stop_capture, "RUNIR_USER_ID", "test-user")

            event = {
                "session_id": "sess-6c",
                "cwd": "/tmp",
                "last_assistant_message": "I completed the same task",
            }
            monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(event)))
            first_result = runir_stop_capture.main()
            assert first_result == 0
            assert CaptureHandler.captured_body is not None

            CaptureHandler.captured_body = None
            monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(event)))
            second_result = runir_stop_capture.main()
            assert second_result == 0
        finally:
            server.shutdown()

        assert CaptureHandler.captured_body is None

    @pytest.mark.parametrize("reason", ["noise-bank", "already captured"])
    def test_terminal_skip_advances_watermark(self, tmp_path, monkeypatch, reason):
        CaptureHandler.captured_body = None
        CaptureHandler.status_code = 200
        CaptureHandler.response_body = {"skipped": True, "reason": reason}

        wm_dir = str(tmp_path / "wm")
        monkeypatch.setattr("watermark.WATERMARK_DIR", wm_dir)

        transcript = tmp_path / "transcript.jsonl"
        _write_transcript(str(transcript), [
            ("user", "hello"),
            ("assistant", "hi"),
        ])

        server, port = self._start_server()
        try:
            import runir_stop_capture
            monkeypatch.setattr(runir_stop_capture, "RUNIR_BASE", f"http://127.0.0.1:{port}")
            monkeypatch.setattr(runir_stop_capture, "RUNIR_USER_ID", "test-user")

            event = {
                "session_id": "sess-7",
                "cwd": "/tmp",
                "transcript_path": str(transcript),
            }
            monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(event)))

            result = runir_stop_capture.main()
            assert result == 0
        finally:
            server.shutdown()
            CaptureHandler.response_body = {"skipped": False, "factsFound": 1, "outcomes": {"create": 1}}

        from watermark import load_watermark
        assert load_watermark("sess-7") == 2

    def test_no_api_key_skip_holds_watermark(self, tmp_path, monkeypatch):
        CaptureHandler.captured_body = None
        CaptureHandler.status_code = 200
        CaptureHandler.response_body = {"skipped": True, "reason": "no capture API key"}

        wm_dir = str(tmp_path / "wm")
        monkeypatch.setattr("watermark.WATERMARK_DIR", wm_dir)

        transcript = tmp_path / "transcript.jsonl"
        _write_transcript(str(transcript), [
            ("user", "hello"),
            ("assistant", "hi"),
        ])

        server, port = self._start_server()
        try:
            import runir_stop_capture
            monkeypatch.setattr(runir_stop_capture, "RUNIR_BASE", f"http://127.0.0.1:{port}")
            monkeypatch.setattr(runir_stop_capture, "RUNIR_USER_ID", "test-user")

            event = {
                "session_id": "sess-8",
                "cwd": "/tmp",
                "transcript_path": str(transcript),
            }
            monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(event)))

            result = runir_stop_capture.main()
            assert result == 0
        finally:
            server.shutdown()
            CaptureHandler.response_body = {"skipped": False, "factsFound": 1, "outcomes": {"create": 1}}

        from watermark import load_watermark
        assert load_watermark("sess-8") == 0


def test_redaction_drop_advances_codex_watermark():
    from runir_stop_capture import _is_successful_response

    body = {"skipped": False, "reason": "redaction_assertion_failed", "factsFound": 0,
            "outcomes": {"create": 0, "skip": 0, "merge-update": 0, "supersede": 0}, "units": []}
    assert "error" not in body
    assert _is_successful_response(200, body) is True


def test_only_t3_scheduled_user_envelope_marks_automation(tmp_path):
    from runir_stop_capture import read_messages

    notice = '[T3 Code: scheduled task "task-1" sent this prompt, not the user typing in this chat.]'
    prompt = notice + "\n\nCheck Lark."
    texts = [prompt, "See " + prompt, "> " + prompt, notice + "\nCheck Lark.", '"' + prompt + '"']
    path = str(tmp_path / "transcript.jsonl")
    _write_transcript(path, [("user", text) for text in texts] + [("assistant", prompt)])
    messages = read_messages(path)
    assert [m["content"] for m in messages] == texts + [prompt]
    assert [m.get("origin") for m in messages] == ["automation", None, None, None, None, None]


def test_parser_keeps_absolute_ordinals_before_watermark_slice(tmp_path):
    import runir_stop_capture
    transcript = tmp_path / "synthetic.jsonl"
    transcript.write_text("\n".join([
        '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"text":"synthetic one"}]}}',
        '{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"text":"synthetic two"}]}}',
    ]) + "\n")
    messages = runir_stop_capture.read_messages(str(transcript))
    assert [message["turnIndex"] for message in messages] == [0, 1]
    assert runir_stop_capture.select_new_messages(messages, 1)[0]["turnIndex"] == 1


def test_parser_omits_non_text_tool_blocks(tmp_path):
    import runir_stop_capture
    transcript = tmp_path / "synthetic-tool.jsonl"
    transcript.write_text(json.dumps({
        "type": "response_item",
        "payload": {"type": "message", "role": "assistant", "content": [
            {"type": "tool_result", "text": "synthetic tool output"},
            {"type": "output_text", "text": "synthetic answer"},
        ]},
    }) + "\n")
    assert runir_stop_capture.read_messages(str(transcript))[0]["content"] == "synthetic answer"


def test_hook_returns_before_a_slow_capture_and_workers_take_turns(tmp_path):
    import subprocess
    import time

    posts = []

    class SlowHandler(BaseHTTPRequestHandler):
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            time.sleep(1.5)
            posts.append([message["turnIndex"] for message in body["messages"]])
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b'{"skipped": false, "factsFound": 0}')

        def log_message(self, *args):
            pass

    from http.server import ThreadingHTTPServer
    server = ThreadingHTTPServer(("127.0.0.1", 0), SlowHandler)
    Thread(target=server.serve_forever, daemon=True).start()
    transcript = tmp_path / "transcript.jsonl"
    script = os.path.join(os.path.dirname(__file__), "..", "hooks", "runir_stop_capture.py")
    env = {key: value for key, value in os.environ.items() if not key.startswith("RUNIR_")}
    env.update(HOME=str(tmp_path), RUNIR_USER_ID="test-user",
               RUNIR_BASE=f"http://127.0.0.1:{server.server_address[1]}")
    event = json.dumps({"session_id": "slow", "cwd": "/tmp", "transcript_path": str(transcript)})
    marks = tmp_path / ".codex" / "runir" / "capture-watermarks.json"
    try:
        messages = []
        for turn in range(2):
            messages += [("user", f"question {turn}"), ("assistant", f"answer {turn}")]
            _write_transcript(str(transcript), messages)
            started = time.monotonic()
            subprocess.run([sys.executable, script], input=event, text=True, env=env, check=True)
            assert time.monotonic() - started < 1.0
            time.sleep(0.5)  # The first worker has read its transcript and is waiting on the server.
        # The next prompt arrives while the second worker waits its turn.
        _write_transcript(str(transcript), messages + [("user", "question 2")])
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            if marks.exists() and json.loads(marks.read_text())["slow"]["messageCount"] == 4:
                break
            time.sleep(0.05)
    finally:
        server.shutdown()
    assert posts == [[0, 1], [2, 3]]
    assert json.loads(marks.read_text())["slow"]["messageCount"] == 4


def test_worker_that_lost_its_turn_does_not_reset_the_watermark(tmp_path, monkeypatch):
    import runir_stop_capture
    import watermark

    monkeypatch.setattr(watermark, "WATERMARK_DIR", str(tmp_path / "wm"))
    monkeypatch.setattr(runir_stop_capture, "RUNIR_USER_ID", "test-user")
    monkeypatch.setattr(runir_stop_capture.OPENER, "open", lambda *a, **k: pytest.fail("posted again"))
    transcript = tmp_path / "transcript.jsonl"
    _write_transcript(str(transcript), [("user", "q0"), ("assistant", "a0")])
    size = transcript.stat().st_size
    _write_transcript(str(transcript), [("user", "q0"), ("assistant", "a0"), ("user", "q1"), ("assistant", "a1")])
    watermark.save_watermark("late", 4)
    epoch = watermark.load_epoch("late")
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(
        {"session_id": "late", "transcript_path": str(transcript), "runirTranscriptBytes": size})))
    assert runir_stop_capture.main() == 0
    assert (watermark.load_watermark("late"), watermark.load_epoch("late")) == (4, epoch)
