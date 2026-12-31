"""Builds the reader from a small invented export and checks the pages."""
import json
import pathlib
import re
import subprocess
import sys

SCRIPT = pathlib.Path(__file__).with_name("build_reader.py")
T = "2026-01-02T03:04:05.000000Z"


def run(*args):
    return subprocess.run([sys.executable, str(SCRIPT), *map(str, args)], capture_output=True, text=True)


def put(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data), "utf-8")


def message(sender, *content):
    return {"sender": sender, "created_at": T, "text": "", "content": list(content), "files": [], "attachments": []}


def chat(uuid, name, *messages):
    return {"uuid": uuid, "name": name, "summary": "", "created_at": T, "updated_at": T, "chat_messages": list(messages)}


def text(s):
    return {"type": "text", "text": s}


def test_chats_only_export_in_two_parts(tmp_path):
    put(tmp_path / "a" / "conversations.json", [chat("one", "Soup <b>", message("human", text("Hi <script>alert(1)</script>")), message(
        "assistant", {"type": "tool_use", "name": "look", "input": {"q": "x"}}, {"type": "tool_result", "content": [text("found")]},
        {"type": "brand_new"}, text("# Leek\n\n![pic](https://example.com/x.png) [app](aibo://x) [web](https://example.com)")))])
    put(tmp_path / "b" / "conversations.json", [chat("two", "", message("human", text("Second part")))])
    done = run(tmp_path)
    assert done.returncode == 0, done.stderr
    out = tmp_path / "reader"
    one = (out / "chats" / "one.html").read_text("utf-8")
    assert "<script>alert" not in one and "<img" not in one and "aibo:" not in one
    assert 'href="https://example.com"' in one and "<h3>Leek</h3>" in one
    assert "2 steps" not in one and "1 step<" in one and "found" in one
    assert "Untitled chat" in (out / "chats.html").read_text("utf-8")
    assert "Second part" in (out / "search-data.js").read_text("utf-8")
    pages = {p.resolve() for p in out.rglob("*.html")}
    for p in pages:
        for href in re.findall(r'href="([^"#:]+)["#]', p.read_text("utf-8")):
            assert (p.parent / href).resolve() in pages, (p.name, href)
    assert run(tmp_path).returncode == 0  # its own output isn't read as an export


def test_cloud_project_and_sessions(tmp_path):
    base = {"thread_root_message_id": "m1", "author_routine_id": None, "notice": None, "attachments": [], "created_at": T}
    put(tmp_path / "messages.json", {"claude_code_cloud": [
        {**base, "message_id": "m1", "text": "Please start", "author_account_uuid": "u"},
        {**base, "message_id": "m2", "text": "Started", "author_account_uuid": None}]})
    step = {"session_id": "s1", "created_at": T}
    put(tmp_path / "channel_session_transcripts.json", {"claude_code_cloud": [
        {**step, "content": [{"type": "tool_use", "tool_use_id": "t", "name": "Bash", "input": "ls"}]},
        {**step, "content": [{"type": "tool_result", "tool_use_id": "t", "content": [text("x" * 4000)], "is_error": True}]}]})
    done = run(tmp_path, tmp_path / "pages")
    assert done.returncode == 0, done.stderr
    assert "Started" in next((tmp_path / "pages" / "project").glob("*.html")).read_text("utf-8")
    session = (tmp_path / "pages" / "sessions" / "s1.html").read_text("utf-8")
    assert ", failed" in session and "The export has 4,000 characters" in session


def test_folder_with_no_export_says_so(tmp_path):
    done = run(tmp_path)
    assert done.returncode == 1 and "No Claude export found" in done.stderr
    assert not (tmp_path / "reader").exists()
