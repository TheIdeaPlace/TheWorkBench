"""Self-tests for results_view.py (the run folder viewer). No VM, no browser.

    python -I test_results_view.py

The speech samples are real lines from an acceptance run of The Chat Place (2026-11-29); the file
names around them are made up.
"""
from __future__ import annotations

import json
import sys
import tempfile
from html.parser import HTMLParser
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import results_view as rv  # noqa: E402

# --- real samples ------------------------------------------------------------------------------

NVDA_COMBO = ("LangChangeCommand ('en_US'), 'With Approve, carry on in', 'combo box', 'Accept edits: file "
              "edits allowed; Claude asks before commands that need approval', 'collapsed', 'Alt+', "
              "CharacterModeCommand(True), 'i', CharacterModeCommand(False), CancellableSpeech (still valid)")
NVDA_DIALOG = "LangChangeCommand ('en_US'), \"Claude's plan: Fable chat\", 'dialog', CancellableSpeech (still valid)"
NVDA_PLAN = "LangChangeCommand ('en_US'), 'Plan', 'edit', 'multi line', CancellableSpeech (still valid), '## Plan\\r'"
NVDA_NOTE = ("LangChangeCommand ('en_US'), \"Note (for Keep Planning or Don't Start)\", 'edit', 'multi line', "
             "'Alt+', CharacterModeCommand(True), 'n', CharacterModeCommand(False), CancellableSpeech (still valid), 'blank'")
NVDA_NATIVE = ("LangChangeCommand ('en_US'), 'Plan:', 'edit', 'read only', 'multi line', 'Alt+', "
               "CharacterModeCommand(True), 'p', CharacterModeCommand(False), CancellableSpeech (still valid), "
               "'selected ## Plan\\r\\n\\r\\n1. Open README.md.\\r\\n2. Add one line under **Getting started**.\\r\\n3. Run the tests.'")
NVDA_CR = "LangChangeCommand ('en_US'), 'carriage return', EndUtteranceCommand()"

DRIVE_LOG = f"""Exit code 0
[1] k {{ESC}}  | title: Fable chat - The Chat Place
      said: LangChangeCommand ('en_US'), 'Not answered yet. Claude is still waiting; Ctrl+Shift+A answers.'
      said: LangChangeCommand ('en_US'), 'Fable chat - The Chat Place', CancellableSpeech (still valid)
      said: LangChangeCommand ('en_US'), 'Your message', 'edit', 'multi line', CancellableSpeech (still valid), 'blank'
[3] k ^+a  | title: Claude's plan: Fable chat
      said: {NVDA_DIALOG}
      said: {NVDA_PLAN}
[5] k {{ENTER}}  | title: Claude's plan: Fable chat
"""
DRIVE_STEPS = "k {ESC}\nw 3\nk ^+a\nw 3\nk {ENTER}\nw 5\n"

JAWS_HISTORY = """Exit code 0
history lines 167 (new 12); in front after: Fable chat - The Chat Place
  > Speech History
  > Contains text
  > Claude's plan: Fable chat
  > Plan: edit Read Only
  > Contains text
  > Note (for Keep Planning or Don't Start) edit
  > Fable chat - The Chat Place
  > panel
  > Your message (Ctrl+Enter sends): edit
  > Plan approved. Claude won't start on it.
"""
JAWS_KEYS = """Exit code 0
[1] k {ENTER}  | title: Claude's plan: Fable chat
[3] k %n  | title: Claude's plan: Fable chat
[5] t File it as an issue  | title: Claude's plan: Fable chat
[7] k %d  | title: Fable chat - The Chat Place
"""
JAWS_STEPS = "k {ENTER}\nw 2\nk %n\nw 1\nt File it as an issue\nw 1\nk %d\nw 3\n"

PROPS = """Exit code 0
ControlType.Pane | UIA name=[Run as agent:] class=Static readonly= value=[] help=[] | MSAA role=text name=[Run as agent] value=[] state=0x40 desc=[]
ControlType.Pane | UIA name=[code-reviewer] class=ComboBox readonly= value=[] help=[] | MSAA role=combo box name=[Run as agent] value=[code-reviewer] state=0x100400 desc=[]
ControlType.Document | UIA name=[Instructions for this chat:] class=RICHEDIT50W readonly=False value=[
] help=[] | MSAA role=client name=[Instructions for this chat] value=[] state=0x100000 desc=[]
=== NS
ControlType.Window | UIA name=[Chat Options] class=#32770 readonly= value=[] help=[] | MSAA role=dialog name=[Chat Options] value=[] state=0x100000 desc=[]
ControlType.Pane | UIA name=[OK] class=Button readonly= value=[] help=[] | MSAA role=push button name=[OK] value=[] state=0x100100 desc=[]
"""


_TEMP: list[tempfile.TemporaryDirectory] = []   # removed when the tests finish


def _folder(files: dict[str, str]) -> Path:
    t = tempfile.TemporaryDirectory()
    _TEMP.append(t)
    d = Path(t.name)
    for rel, text in files.items():
        p = d / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")
    return d


class Page(HTMLParser):
    """Just enough of the page's structure to check it: headings, ids, links, and every table's
    caption, column headers and row headers."""

    def __init__(self, text: str):
        super().__init__()
        self.headings: list[tuple[str, str, str]] = []   # (tag, id, text)
        self.ids: set[str] = set()
        self.links: list[str] = []
        self.tables: list[dict] = []
        self.scripts = 0
        self.lang = None
        self._h = None
        self._cell = None
        self._in_thead = False
        self._caption = False
        self.feed(text)

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if "id" in a:
            self.ids.add(a["id"])
        if tag == "html":
            self.lang = a.get("lang")
        if tag == "script":
            self.scripts += 1
        if tag in ("h1", "h2", "h3", "h4", "h5", "h6"):
            self._h = [tag, a.get("id", ""), ""]
        if tag == "a" and "href" in a:
            self.links.append(a["href"])
        if tag == "table":
            self.tables.append({"caption": "", "cols": [], "rows": []})
        if tag == "caption":
            self._caption = True
        if tag == "thead":
            self._in_thead = True
        if tag == "tr" and self.tables and not self._in_thead:
            self.tables[-1]["rows"].append([])
        if tag in ("th", "td") and self.tables:
            self._cell = [tag, a.get("scope"), ""]

    def handle_endtag(self, tag):
        if tag in ("h1", "h2", "h3", "h4", "h5", "h6") and self._h:
            self.headings.append(tuple(self._h))
            self._h = None
        if tag == "caption":
            self._caption = False
        if tag == "thead":
            self._in_thead = False
        if tag in ("th", "td") and self._cell:
            if self._in_thead:
                self.tables[-1]["cols"].append(tuple(self._cell))
            else:
                self.tables[-1]["rows"][-1].append(tuple(self._cell))
            self._cell = None

    def handle_data(self, data):
        if self._h:
            self._h[2] += data
        if self._caption:
            self.tables[-1]["caption"] += data
        if self._cell:
            self._cell[2] += data


def _check_tables(page: Page):
    assert page.tables, "no tables"
    for t in page.tables:
        assert t["caption"].strip(), t
        assert t["cols"] and all(tag == "th" and scope == "col" for tag, scope, _ in t["cols"]), t["caption"]
        for row in t["rows"]:
            assert row[0][0] == "th" and row[0][1] == "row", (t["caption"], row)
            assert len(row) == len(t["cols"]), (t["caption"], row)


# --- the speech cleaner --------------------------------------------------------------------------

def test_nvda_drops_commands_and_joins_access_key():
    assert rv.clean_nvda(NVDA_COMBO) == [
        "With Approve, carry on in", "combo box",
        "Accept edits: file edits allowed; Claude asks before commands that need approval", "collapsed",
        "Alt+I"], rv.clean_nvda(NVDA_COMBO)


def test_nvda_double_quoted_and_trailing_text():
    assert rv.clean_nvda(NVDA_DIALOG) == ["Claude's plan: Fable chat", "dialog"]
    assert rv.clean_nvda(NVDA_PLAN) == ["Plan", "edit", "multi line", "## Plan"]
    assert rv.clean_nvda(NVDA_NOTE) == ["Note (for Keep Planning or Don't Start)", "edit", "multi line", "Alt+N", "blank"]


def test_nvda_multiline_text_and_empty_command():
    got = rv.clean_nvda(NVDA_NATIVE)
    assert got[:5] == ["Plan:", "edit", "read only", "multi line", "Alt+P"], got
    assert got[5] == ("selected ## Plan 1. Open README.md. 2. Add one line under **Getting started**. "
                      "3. Run the tests."), got
    assert rv.clean_nvda(NVDA_CR) == ["carriage return"]


def test_nvda_raw_log_brackets_and_argument_strings():
    # NVDA's own log keeps the brackets; strings inside a command's parentheses aren't speech.
    seq = "[LangChangeCommand ('en_US'), 'Inbox', PhonemeCommand('x', text='not spoken'), 'tree view']"
    assert rv.clean_nvda(seq) == ["Inbox", "tree view"]


def test_jaws_lines_unchanged():
    header, lines = rv.clean_jaws(JAWS_HISTORY)
    assert header == "history lines 167 (new 12); in front after: Fable chat - The Chat Place"
    assert lines[0] == "Speech History" and lines[3] == "Plan: edit Read Only"
    assert lines[-1] == "Plan approved. Claude won't start on it." and len(lines) == 10


# --- keys in words ------------------------------------------------------------------------------

def test_keys_in_words():
    cases = {"^+a": "Ctrl+Shift+A", "+{TAB}": "Shift+Tab", "%{F4}": "Alt+F4", "{TAB 3}": "Tab 3 times",
             "^{ENTER}": "Ctrl+Enter", "{ESC}": "Escape", "%p": "Alt+P", "a": "A", "~": "Enter",
             "{DOWN}": "Down Arrow", "abc": 'Type "abc"', "+(ab)": "Shift+A, Shift+B", "{+}": "+",
             "{SPACE}": "Space", "^{END}": "Ctrl+End", "{PGDN}": "Page Down",
             "{RIGHT}{RIGHT}{RIGHT}{RIGHT}{RIGHT}": "Right Arrow 5 times",
             "{DOWN}{DOWN}{TAB}": "Down Arrow 2 times, Tab", "aa": 'Type "aa"'}
    for keys, words in cases.items():
        assert rv.keys_in_words(keys) == words, (keys, rv.keys_in_words(keys))
    assert rv.step_in_words("n", "t") == "Insert+T"
    assert rv.step_in_words("t", "File it as an issue") == 'Type "File it as an issue"'


# --- the run formats ----------------------------------------------------------------------------

def test_drive_log_rows():
    rows, other, code = rv.parse_drive_log(DRIVE_LOG)
    assert code == 0 and not other
    assert [r.key for r in rows] == ["Escape", "Ctrl+Shift+A", "Enter"]
    assert [r.line for r in rows] == [1, 3, 5]
    assert rows[1].speech == ["Claude's plan: Fable chat, dialog", "Plan, edit, multi line, ## Plan"]
    assert rows[2].speech == [] and rows[2].saw == "Window: Claude's plan: Fable chat"


def test_drive_log_keeps_errors():
    rows, other, code = rv.parse_drive_log(
        "Exit code 1\nC:\\vmtest\\files\\drive.ps1 : Exception calling \"SendWait\" with \"1\" argument(s): "
        "\"Keyword \"SPACE\" is not valid.\"\n")
    assert code == 1 and not rows and "SendWait" in other[0]


def test_expectations_from_steps_file():
    d = _folder({"steps/x.steps": "k {ESC}\nw 3\nk ^+a\ne Fable chat\ne! Approve\nk {ENTER}\ne0\n",
                 "out/x.txt": DRIVE_LOG.replace("[5] k", "[6] k")})
    run = rv.load_run(d, {"steps": "steps/x.steps", "log": "out/x.txt"})
    assert run.has_expectations
    by_key = {r.key: r for r in run.rows}
    assert by_key["Ctrl+Shift+A"].expects == ["Passed: says Fable chat", "Passed: doesn't say Approve"]
    assert by_key["Enter"].expects == ["Passed: says nothing"]


def test_clip_run():
    d = _folder({
        "steps/c.steps": "w 2\nk {DOWN}\ne Inbox\nk {TAB}\ne Subject\n",
        "clips/c.keys.txt": "0\tclock\t16:43:29.200\t2026-11-24\n786\tstart\trecording\n"
                            "2000\tk\t{DOWN}\t2\n4000\tk\t{TAB}\t4\n7000\tend\trecording\n",
        "clips/c.speech.txt": "2500\tInbox tree view 4 unread\n4500\tTo edit T blank\n",
    })
    run = rv.load_run(d, {"steps": "steps/c.steps", "clip": "clips/c"})
    assert not run.problems, run.problems
    assert [r.key for r in run.rows] == ["Down Arrow", "Tab"]
    assert run.rows[0].speech == ["Inbox tree view 4 unread"]
    assert run.rows[0].expects == ["Passed: says Inbox"]
    assert run.rows[1].expects[0].startswith("Failed: says Subject")


def test_properties_sections_and_multiline_value():
    sections = rv.parse_props(PROPS)
    assert [s.title for s in sections] == ["", "NS"]
    assert len(sections[0].controls) == 3 and len(sections[1].controls) == 2
    rich = sections[0].controls[2].values
    assert rich["MSAA role"] == "client" and rich["UIA read-only"] == "False"
    assert sections[0].controls[1].values["MSAA states"] == "collapsed, focusable (0x100400)"
    assert sections[0].controls[1].label == "Run as agent, combo box"
    assert rv.compare_props(sections, rv.parse_props(PROPS)) == []
    changed = rv.parse_props(PROPS.replace("value=[code-reviewer] state=0x100400",
                                           "value=[code-reviewer, Reviews code] state=0x100400"))
    diffs = rv.compare_props(sections, changed)
    assert diffs == [("window 1: Run as agent, combo box", "MSAA value", "code-reviewer",
                      "code-reviewer, Reviews code")], diffs


# --- pairing ------------------------------------------------------------------------------------

def test_pairing_by_name():
    d = _folder({
        "steps/s22.steps": DRIVE_STEPS, "out/s22.txt": DRIVE_LOG,
        "steps/j-s22.steps": JAWS_STEPS, "out/j-s22.txt": JAWS_KEYS, "out/j-s22.jaws.txt": JAWS_HISTORY,
        "steps/about.steps": "k %h\n", "out/about.txt": "Exit code 0\n[1] k %h  | title: The Chat Place\n",
        "out/props-nosr.txt": PROPS, "out/props-jaws.txt": PROPS, "out/rig-nvda.txt": "setup output\n",
    })
    info = rv.load(d)
    assert not info.manifest
    assert [c.id for c in info.checks] == ["about", "s22"]
    s22 = info.checks[1]
    assert s22.verdict == "not recorded"
    assert [(r.label, r.screen_reader) for r in s22.runs] == [("s22", "NVDA"), ("j-s22", "JAWS")]
    assert s22.runs[1].jaws_lines[2] == "Claude's plan: Fable chat"
    assert not s22.runs[1].has_speech_column and s22.runs[0].has_speech_column
    assert [p.name for p in info.other_files] == ["rig-nvda.txt"]
    assert len(info.loose_props) == 1 and info.loose_props[0].with_jaws.name == "props-jaws.txt"
    assert info.screen_readers == ["JAWS", "NVDA"]
    page = rv.render(info, d)
    assert "s22. Not recorded." in page
    assert "The same with JAWS running and without it" in page


def test_pairing_from_manifest():
    manifest = {
        "title": "Test app bld01, acceptance test", "build": "bld01", "date": "2026-11-29",
        "vm": "TestVM", "screen_readers": ["NVDA 2026.2", "JAWS 2027"],
        "checks": [
            {"id": "plan-enter", "title": "Section 2, step 2: plan dialog Enter", "verdict": "Failed",
             "guide": "Keep Planning is the default button.", "did": "Opened the plan and pressed Enter.",
             "expected": "Enter presses Keep Planning.", "notes": "NVDA 1 of 1.\n\nJAWS 1 of 1.",
             "runs": [{"screen_reader": "NVDA", "label": "Enter in the Plan box",
                       "steps": "steps/s22.steps", "log": "out/s22.txt"},
                      {"screen_reader": "JAWS", "steps": "steps/j-s22.steps", "log": "out/j-s22.txt",
                       "jaws": "out/j-s22.jaws.txt"}],
             "native": [{"screen_reader": "NVDA", "log": "out/nat.txt"}],
             "properties": [{"label": "Chat Options", "without": "out/props-nosr.txt",
                             "with_jaws": "out/props-jaws.txt"}],
             "files": ["out/missing.txt"]},
            {"id": "about", "title": "Help, About", "verdict": "pass"},
            {"id": "mac", "title": "Section 4: the Mac", "verdict": "not run"},
            {"id": "guide", "title": "Section 2.1: where to type", "verdict": "couldnt_follow"},
            {"id": "repeat", "title": "JAWS repeats the window name", "verdict": "differs from native"},
        ],
    }
    d = _folder({
        "checks.json": json.dumps(manifest), "steps/s22.steps": DRIVE_STEPS, "out/s22.txt": DRIVE_LOG,
        "steps/j-s22.steps": JAWS_STEPS, "out/j-s22.txt": JAWS_KEYS, "out/j-s22.jaws.txt": JAWS_HISTORY,
        "out/nat.txt": "Exit code 0\n[15] k {ENTER}  | title: Native reference - KEEP pressed\n",
        "out/props-nosr.txt": PROPS,
        "out/props-jaws.txt": PROPS.replace("state=0x100100", "state=0x100000"),
    })
    info = rv.load(d)
    assert info.manifest and [c.verdict for c in info.checks] == [
        "failed", "passed", "not run", "couldn't follow", "differs from native"]
    page_text = rv.render(info, d)
    page = Page(page_text)
    h2 = [text for tag, _, text in page.headings if tag == "h2"]
    assert "Section 2, step 2: plan dialog Enter. Failed." in h2
    assert "Help, About. Passed." in h2 and "Section 4: the Mac. Not run." in h2
    assert "Section 2.1: where to type. Couldn't follow." in h2
    assert "JAWS repeats the window name. Speech differs from native." in h2
    assert "Different with JAWS running" in page_text and "default, focusable (0x100100)" in page_text
    assert "out/missing.txt (other file, missing)" in page_text
    assert "Native reference - KEEP pressed" in page_text
    assert "NVDA 1 of 1." in page_text and "<p>JAWS 1 of 1.</p>" in page_text


def test_bad_manifest():
    d = _folder({"checks.json": json.dumps({"checks": "no"})})
    try:
        rv.load(d)
    except SystemExit as e:
        assert '"checks" list' in str(e)
    else:
        raise AssertionError("no error")
    d = _folder({"checks.json": "{not json"})
    try:
        rv.load(d)
    except SystemExit as e:
        assert "isn't valid JSON" in str(e)
    else:
        raise AssertionError("no error")


# --- the page -----------------------------------------------------------------------------------

def _manifest_page() -> tuple[Path, str]:
    d = _folder({
        "checks.json": json.dumps({"title": "Run", "checks": [
            {"id": "a", "title": "Plan dialog Enter", "verdict": "failed",
             "runs": [{"steps": "steps/s22.steps", "log": "out/s22.txt"},
                      {"steps": "steps/j-s22.steps", "log": "out/j-s22.txt", "jaws": "out/j-s22.jaws.txt"}],
             "properties": [{"without": "out/props-nosr.txt", "with_jaws": "out/props-jaws.txt"}]},
            {"id": "a", "title": "Same id <twice> & escaped", "verdict": "passed"}]}),
        "steps/s22.steps": DRIVE_STEPS, "out/s22.txt": DRIVE_LOG,
        "steps/j-s22.steps": JAWS_STEPS, "out/j-s22.txt": JAWS_KEYS, "out/j-s22.jaws.txt": JAWS_HISTORY,
        "out/props-nosr.txt": PROPS, "out/props-jaws.txt": PROPS,
    })
    assert rv.main([str(d), "--no-open"]) == 0
    return d, (d / "results.html").read_text(encoding="utf-8")


def test_page_structure():
    d, text = _manifest_page()
    page = Page(text)
    assert page.lang == "en" and page.scripts == 0
    assert [t for t, _, _ in page.headings].count("h1") == 1
    # no heading level is skipped on the way down (the properties entry here has no label)
    levels = [int(t[1]) for t, _, _ in page.headings]
    assert levels[0] == 1 and all(b <= a + 1 for a, b in zip(levels, levels[1:])), levels
    checks =[(i, t) for tag, i, t in page.headings if tag == "h2" and i.startswith("check-")]
    assert len(checks) == 2 and checks[0][1] == "Plan dialog Enter. Failed."
    assert checks[1][1] == "Same id <twice> & escaped. Passed."
    assert checks[0][0] != checks[1][0]
    # the table of contents: one link per check, each to a heading that exists
    toc = [h[1:] for h in page.links if h.startswith("#check-")]
    assert sorted(set(toc)) == sorted(i for i, _ in checks)
    assert all(i in page.ids for i in toc)
    h3 = [t for tag, _, t in page.headings if tag == "h3"]
    assert {"What the guide says", "Key by key", "Properties", "Raw files"} <= set(h3)
    # row and column headers in every table
    _check_tables(page)
    captions = [t["caption"] for t in page.tables]
    assert "Checks by verdict" in captions
    key_table = next(t for t in page.tables if "NVDA run s22" in t["caption"])
    assert [c[2] for c in key_table["cols"]] == ["Key", "NVDA said", "What the harness saw after it", "Steps line"]
    assert [r[0][2] for r in key_table["rows"]] == ["Escape", "Ctrl+Shift+A", "Enter"]
    assert key_table["rows"][2][1][2] == "Nothing said"
    jaws_table = next(t for t in page.tables if "JAWS run j-s22" in t["caption"])
    assert [c[2] for c in jaws_table["cols"]] == ["Key", "What the harness saw after it", "Steps line"]
    # verdicts in words, in the summary table too
    verdicts = next(t for t in page.tables if t["caption"] == "Checks by verdict")
    assert [(r[0][2], r[1][2]) for r in verdicts["rows"]] == [
        ("Passed", "1"), ("Failed", "1"), ("Couldn't follow", "0"), ("Speech differs from native", "0"),
        ("Not run", "0"), ("Total", "2")]
    # raw files are relative links that exist
    raw = [h for h in page.links if not h.startswith("#")]
    assert "out/j-s22.jaws.txt" in raw and all((d / h).exists() for h in raw), raw


def test_failed_jaws_capture_is_a_problem_not_silence():
    d = _folder({"out/j-x.txt": JAWS_KEYS, "out/j-x.jaws.txt": (
        "Exit code 1\nSpeech History didn't open; 'JAWS' is in front.\n"
        "At C:\\vmtest\\files\\jh3.ps1:30 char:16\n")})
    run = rv.load_run(d, {"log": "out/j-x.txt", "jaws": "out/j-x.jaws.txt"})
    assert run.jaws_lines is None
    assert any("wasn't captured for this batch (exit code 1)" in p for p in run.problems), run.problems
    assert "Speech History didn't open; 'JAWS' is in front." in run.other_output
    text = rv.render_run(run, 4, "x")
    assert "No new lines" not in text and "JAWS Speech History, j-x" not in text


def test_missing_files_are_said_not_linked():
    d = _folder({"checks.json": json.dumps({"checks": [
        {"id": "x", "runs": [{"steps": "steps/gone.steps", "log": "out/gone.txt", "jaws": "out/gone.jaws.txt"}]}]})})
    text = rv.render(rv.load(d), d)
    assert "The log, gone.txt, is missing." in text and "The JAWS Speech History, gone.jaws.txt, is missing." in text
    assert 'href="out/gone.txt"' not in text and "out/gone.txt (gone, key log, missing)" in text


# --- review fixes (#254) ------------------------------------------------------------------------

SILENT_LOG = "Exit code 0\n[1] k {ESC}  | title: App\n[3] k {TAB}  | title: App\n"


def test_no_speech_at_all_flags_expectations_and_cells():
    d = _folder({"steps/x.steps": "k {ESC}\ne0\nk {TAB}\ne! Approve\n", "out/x.txt": SILENT_LOG})
    run = rv.load_run(d, {"steps": "steps/x.steps", "log": "out/x.txt"})
    assert run.silent == "Nothing logged"
    assert any("NVDA logged nothing" in p for p in run.problems), run.problems
    assert all(e.startswith("Flagged") for r in run.rows for e in r.expects), [r.expects for r in run.rows]
    text = rv.render_run(run, 4, "x")
    assert "Nothing said" not in text and "Nothing logged" in text


def test_jaws_run_expectations_are_flagged():
    d = _folder({"steps/j-x.steps": JAWS_STEPS.replace("k %d\n", "k %d\ne0\n"), "out/j-x.txt": JAWS_KEYS,
                 "out/j-x.jaws.txt": JAWS_HISTORY})
    run = rv.load_run(d, {"steps": "steps/j-x.steps", "log": "out/j-x.txt", "jaws": "out/j-x.jaws.txt"})
    assert run.screen_reader == "JAWS"
    assert run.rows[-1].expects and run.rows[-1].expects[0].startswith("Flagged"), run.rows[-1].expects
    assert any("log holds only NVDA's speech" in p for p in run.problems), run.problems


def test_expectations_line_up_by_order_not_line_number():
    log = ("Exit code 0\n[1] k a  | title: App\n      said: 'Alpha'\n"
           "[2] k b  | title: App\n      said: 'Bravo'\n")
    # A comment and an expectation added after the run move every line down.
    d = _folder({"steps/x.steps": "# added after the run\nk a\ne Bravo\nk b\ne Bravo\n", "out/x.txt": log})
    run = rv.load_run(d, {"steps": "steps/x.steps", "log": "out/x.txt"})
    assert run.rows[0].expects == ["Failed: says Bravo (not said)"], run.rows[0].expects
    assert run.rows[1].expects == ["Passed: says Bravo"], run.rows[1].expects
    # A changed key is reported, not guessed at.
    d = _folder({"steps/x.steps": "k a\ne Alpha\nk c\n", "out/x.txt": log})
    run = rv.load_run(d, {"steps": "steps/x.steps", "log": "out/x.txt"})
    assert not any(r.expects for r in run.rows)
    assert any("changed after the run" in p for p in run.problems), run.problems


def test_j_run_without_history_is_jaws():
    d = _folder({"out/j-x.txt": JAWS_KEYS})
    run = rv.load_run(d, {"log": "out/j-x.txt"})
    assert run.screen_reader == "JAWS" and not run.has_speech_column


def test_property_comparison_matches_controls_and_ignores_volatile_states():
    sections = rv.parse_props(PROPS)
    inserted = rv.parse_props(PROPS.replace(
        "ControlType.Pane | UIA name=[code-reviewer]",
        "ControlType.Pane | UIA name=[Extra] class=Static readonly= value=[] help=[] | MSAA role=text "
        "name=[Extra] value=[] state=0x40 desc=[]\nControlType.Pane | UIA name=[code-reviewer]"))
    assert rv.compare_props(sections, inserted) == [
        ("window 1: Extra, text", "the whole control", "absent", "present")]
    focus_only = rv.parse_props(PROPS.replace("state=0x100400", "state=0x100404"))
    assert rv.compare_props(sections, focus_only) == []
    page = rv.render_props(rv.Props("", None, None), 4, "x")
    assert page == ""


def test_property_values_not_captured_and_dashes_in_a_value():
    text = ("ControlType.Pane | UIA name=[Plan] class=RICHEDIT50W readonly=True value=[## Plan\n---\n"
            "ControlType.Button more] help=[] | MSAA role=client name=[Plan] value=[] state=0x100000 desc=[]\n"
            "ControlType.Pane | UIA name=[Grip] class=ScrollBar readonly= value=[] help=[] | no MSAA\n")
    sections = rv.parse_props(text)
    assert len(sections) == 1 and len(sections[0].controls) == 2 and not sections[0].notes, sections
    plan, grip = sections[0].controls
    assert plan.values["UIA value"] == "## Plan\n---\nControlType.Button more"
    assert plan.values["MSAA role"] == "client"
    table = rv.props_table(sections[0], "c")
    assert "not captured" in table and grip.values.get("MSAA name") is None


def test_props_callout_doesnt_conclude():
    d = _folder({"a.txt": PROPS, "b.txt": PROPS.replace("value=[code-reviewer]", "value=[other]")})
    text = rv.render_props(rv.Props("", d / "a.txt", d / "b.txt"), 4, "x")
    assert "Check whether the app is detecting a screen reader" in text
    assert "so it is detecting one" not in text
    page = Page("<h3>Properties</h3>" + text)
    assert [t for t, _, _ in page.headings][:2] == ["h3", "h4"]


def test_cleaner_and_keys_edge_cases():
    assert rv.clean_nvda("'C++', '1'") == ["C++", "1"]
    assert rv.clean_nvda("'Alt+', 'i'") == ["Alt+", "i"]     # joined only when spelled
    assert rv.step_in_words("n", "tq") == "Insert+T, Insert+Q"
    assert rv.step_in_words("n", "{TAB}") == "Insert+Tab"
    assert rv.keys_in_words("A") == "Shift+A" and rv.keys_in_words("^A") == "Ctrl+Shift+A"
    assert rv.keys_in_words("{") == "{"


def test_out_elsewhere_names_the_run_folder():
    d = _folder({"steps/s.steps": DRIVE_STEPS, "out/s.txt": DRIVE_LOG})
    elsewhere = _folder({})
    assert rv.main([str(d), "--out", str(elsewhere / "page.html"), "--no-open"]) == 0
    text = (elsewhere / "page.html").read_text(encoding="utf-8")
    assert f"<strong>Run folder:</strong> {rv.esc(str(d.resolve()))}" in text
    assert rv.main([str(d), "--out", str(elsewhere / "no" / "page.html"), "--no-open"]) == 2


def test_malformed_manifest_entries_are_problems():
    d = _folder({"checks.json": json.dumps({"screen_readers": 5, "checks": [
        {"id": "a", "runs": "steps/s.steps", "files": "out/x.txt"},
        {"id": "b", "runs": [{"steps": "steps", "log": 7}, "not a run"], "properties": [{"without": 3}]},
    ]}), "steps/keep.txt": ""})
    info = rv.load(d)
    assert info.screen_readers == []
    joined = " ".join(info.problems)
    assert '"screen_readers" should be a list' in joined
    assert '"runs" should be a list' in joined and '"files" should be a list' in joined
    assert "1 of the entries in \"runs\" aren't an object" in joined
    assert '"without" should be a path' in joined
    b = info.checks[1]
    assert any('"log" should be a path' in p for p in b.runs[0].problems)
    assert any("steps file, steps, is missing" in p for p in b.runs[0].problems), b.runs[0].problems
    rv.render(info, d)   # and the page still renders


def test_cells_and_links():
    d = _folder({"steps/s.steps": DRIVE_STEPS, "out/s.txt": DRIVE_LOG})
    info = rv.load(d)
    text = rv.render(info, d)
    assert "Claude&#x27;s plan: Fable chat, dialog<br>Plan, edit, multi line, ## Plan" in text
    assert '<a href="steps/s.steps">steps/s.steps (s, steps file)</a>' in text


def test_markup_is_escaped_everywhere():
    log = ("Exit code 0\n[1] k a  | title: <b>Win</b>\n"
           "      said: '<script>alert(1)</script>', 'a & b'\n")
    d = _folder({
        "checks.json": json.dumps({"title": "<i>t</i>", "notes": "x < y & z", "checks": [
            {"id": "a", "title": "T <em>", "notes": "<img src=x>",
             "runs": [{"steps": "steps/s&b #1.steps", "log": "out/s.txt", "jaws": "out/j.jaws.txt"}]}]}),
        "steps/s&b #1.steps": "k a\n", "out/s.txt": log,
        "out/j.jaws.txt": "Exit code 0\nhistory lines 2 (new 1); in front after: X\n  > <u>under</u>\n"})
    text = rv.render(rv.load(d), d)
    for raw in ("<script>", "<b>Win", "<i>t</i>", "<em>", "<img", "<u>under"):
        assert raw not in text, raw
    for escaped in ("&lt;script&gt;alert(1)&lt;/script&gt;, a &amp; b", "&lt;b&gt;Win&lt;/b&gt;",
                    "x &lt; y &amp; z", "&lt;img src=x&gt;", "<li>&lt;u&gt;under&lt;/u&gt;</li>"):
        assert escaped in text, escaped
    assert 'href="steps/s%26b%20%231.steps"' in text


def test_in_progress_run_says_so_and_complete_doesnt():
    checks = [{"id": "a", "title": "Step 1", "verdict": "passed"}]
    live = _folder({"checks.json": json.dumps({"title": "t", "status": "in progress",
                                               "now": "Step 2", "checks": checks})})
    assert rv.main([str(live), "--no-open"]) == 0
    text = (live / "results.html").read_text(encoding="utf-8")
    assert "<title>Results (in progress): t</title>" in text
    assert "This run is still going." in text and "1 checks so far" in text and "Now testing: Step 2." in text
    assert not (live / "results.html.tmp").exists()
    for status in ("complete", None):
        data = {"title": "t", "now": "Step 2", "checks": checks}
        if status:
            data["status"] = status
        done = _folder({"checks.json": json.dumps(data)})
        text = rv.render(rv.load(done), done)
        assert "still going" not in text and "(in progress)" not in text and "Now testing" not in text


if __name__ == "__main__":
    tests = [(n, f) for n, f in sorted(globals().items()) if n.startswith("test_")]
    failed = 0
    for n, f in tests:
        try:
            f(); print(f"ok    {n}")
        except Exception as e:  # noqa: BLE001
            failed += 1; print(f"FAIL  {n}: {e!r}")
    print(f"{len(tests) - failed}/{len(tests)} passed")
    sys.exit(1 if failed else 0)
