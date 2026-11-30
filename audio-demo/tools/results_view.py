"""Turn a screen reader test run folder into one accessible HTML page.

    python -I results_view.py <run folder> [--out FILE] [--no-open]
    results-view <run folder>                  (results-view.cmd, beside this file)

Writes <run folder>\\results.html (one self-contained file, no scripts, nothing fetched) and opens it
in the default browser unless --no-open is given. Standard library only.

The page has the run's summary and counts, a table of contents, and one level-2 heading per check,
named with its verdict in words. Each check has what the guide says, then key by key tables (row
headers are the keys, column headers say whose speech), the native comparison, the properties with
a screen reader running and without, and links to the raw files.

What it reads:

- checks.json, when the tester wrote one (the format is in MANIFEST below, and in --help): the
  checks, their verdicts, and the files that belong to each.
- Without checks.json, it pairs files by name and marks every verdict "not recorded":
  <id>.steps (in steps\\ or the folder itself) with <id>.txt (in out\\ or the folder) and
  <id>.jaws.txt, and a JAWS run j-<id> joins the check <id>. An sr-test project's
  clips\\<id>.keys.txt and clips\\<id>.speech.txt are read too. props-nosr.txt and props-jaws.txt
  become a properties section.

The run formats:

- drive.ps1 logs: "[n] k <key>  | title: <window>" per step, then "said: ..." lines, each one of
  NVDA's speech sequences with its command objects (LangChangeCommand, CancellableSpeech,
  CharacterModeCommand ...) among the spoken strings. Only the strings are kept, and "Alt+" followed
  by a spelled "i" becomes "Alt+I".
- JAWS Speech History, as the capture scripts print it: "history lines N (new M); in front after: X"
  and then one "  > <line>" per new line. The lines are shown unchanged, in order, for the whole
  batch: the history is read once per batch, so it can't be split by key.
- sr-test clips (clip.ps1): <name>.keys.txt and <name>.speech.txt, timed, matched to the steps file by
  srcheck.py, with each expectation's result.
- props.ps1 dumps: one "ControlType.X | UIA ... | MSAA ..." line per control, with "=== name" or
  "--- name:" lines between windows.
"""
from __future__ import annotations

import argparse
import ast
import html
import json
import os
import re
import sys
import webbrowser
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path
from urllib.parse import quote

sys.path.insert(0, str(Path(__file__).resolve().parent))   # python -I leaves this folder off sys.path

MANIFEST = """checks.json, in the run folder (paths in it are relative to that folder):
{
  "title": "The Chat Place 0.6.4 bld12, acceptance test",
  "build": "0.6.4 bld12", "date": "2026-11-29", "vm": "ClaudeTesting-3",
  "screen_readers": ["NVDA 2026.2", "JAWS 2027"],
  "notes": "anything about the whole run",
  "status": "in progress",   in progress while the run goes on, complete at the end (missing: complete)
  "now": "what is being tested right now (only while in progress)",
  "checks": [
    {
      "id": "plan-enter",                        required, unique
      "title": "Section 2, step 2: plan dialog Enter",
      "guide": "what the guide says to do and expect",
      "did": "what the tester did",
      "expected": "what should have happened",
      "verdict": "failed",     passed | failed | couldn't follow | differs from native | not run
      "notes": "what happened, and how often",
      "runs": [                                   the app's runs, in order
        {"screen_reader": "NVDA", "label": "Enter in the Plan box",
         "steps": "steps/enter2.steps", "log": "out/enter2.txt"},
        {"screen_reader": "JAWS", "steps": "steps/j-s23.steps", "log": "out/j-s23.txt",
         "jaws": "out/j-s23.jaws.txt"},
        {"screen_reader": "NVDA", "steps": "steps/native.steps", "clip": "clips/native"}
      ],                                          (clip: an sr-test clip, without .keys.txt)
      "native": [ the same keys on the native reference control, same shape as runs ],
      "properties": [{"label": "Chat Options", "without": "out/props-nosr.txt",
                      "with_jaws": "out/props-jaws.txt"}],
      "files": ["any other raw file for this check"]
    }
  ]
}"""

VERDICTS = {   # normalised verdict -> words on the page
    "passed": "Passed",
    "failed": "Failed",
    "couldn't follow": "Couldn't follow",
    "differs from native": "Speech differs from native",
    "not run": "Not run",
    "not recorded": "Not recorded",
}
ALIASES = {
    "pass": "passed", "ok": "passed", "fail": "failed",
    "couldnt follow": "couldn't follow", "could not follow": "couldn't follow",
    "cannot follow": "couldn't follow", "can't follow": "couldn't follow",
    "differs": "differs from native", "speech differs from native": "differs from native",
    "speech differs": "differs from native", "differs from native control": "differs from native",
    "skipped": "not run", "notrun": "not run", "": "not recorded",
}


def normalise_verdict(v) -> str:
    """One of VERDICTS' keys, or the tester's own word (lower case) if it isn't one of them."""
    s = str(v or "").replace("_", " ").replace("-", " ").replace("’", "'").lower()
    s = " ".join(s.split())
    return ALIASES.get(s, s)


def verdict_words(v: str) -> str:
    return VERDICTS.get(v) or (v[:1].upper() + v[1:])


# ---------------------------------------------------------------------------------------------
# Speech cleaning

def _top_level_tokens(seq: str) -> list[tuple[str, str]]:
    """Split a speech sequence (Python's repr of a list, with or without its brackets) into items:
    ('str', text) for a string literal at the top level, ('cmd', source) for anything else, such as
    LangChangeCommand ('en_US') or CancellableSpeech (still valid). Quotes inside a command's
    parentheses are its arguments, not speech."""
    s = seq.strip()
    if s.startswith("[") and s.endswith("]"):
        s = s[1:-1]
    out: list[tuple[str, str]] = []
    i, n, depth, cmd_start = 0, len(s), 0, None
    while i < n:
        c = s[i]
        if c in "'\"":
            # Find the end of this literal, honouring backslash escapes, then let Python decode it.
            j = i + 1
            while j < n and s[j] != c:
                j += 2 if s[j] == "\\" else 1
            literal = s[i:j + 1]
            if depth == 0 and cmd_start is None:
                try:
                    text = ast.literal_eval(literal)
                except (ValueError, SyntaxError):
                    text = literal[1:-1]
                out.append(("str", str(text)))
            i = j + 1
            continue
        if c == "," and depth == 0:
            if cmd_start is not None:
                out.append(("cmd", s[cmd_start:i].strip()))
                cmd_start = None
            i += 1
            continue
        if cmd_start is None and depth == 0 and not c.isspace():
            cmd_start = i
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth = max(0, depth - 1)
        i += 1
    if cmd_start is not None and s[cmd_start:].strip():
        out.append(("cmd", s[cmd_start:].strip()))
    return out


MODIFIERS = re.compile(r"(?:(?:Ctrl|Control|Alt|Shift|Windows|Insert|NVDA|Caps Lock)\+)+")


def clean_nvda(seq: str) -> list[str]:
    """The words NVDA spoke in one speech sequence, as a list of items, with its command objects
    dropped. A key spelled after a modifier is joined to it: 'Alt+', CharacterModeCommand(True), 'i'
    is "Alt+I". Nothing else is joined, so 'C++', '1' stay two items."""
    items: list[str] = []
    char_mode = False
    for kind, text in _top_level_tokens(seq):
        if kind == "cmd":
            if text.startswith("CharacterModeCommand"):
                char_mode = "True" in text
            continue
        t = " ".join(text.split())
        if not t:
            continue
        if items and char_mode and MODIFIERS.fullmatch(items[-1]):
            items[-1] += t.upper() if len(t) == 1 else t
            continue
        items.append(t)
    return items


def clean_jaws(text: str) -> tuple[str, list[str]]:
    """(the capture's header line, the Speech History lines) from a JAWS capture: every line after
    '> ', unchanged."""
    header, lines = "", []
    for raw in text.splitlines():
        stripped = raw.lstrip()
        if stripped.startswith(">"):
            line = stripped[1:]
            lines.append(line[1:] if line.startswith(" ") else line)
        elif raw.startswith("history lines"):
            header = raw.strip()
    return header, lines


# ---------------------------------------------------------------------------------------------
# Keys in words

KEY_NAMES = {
    "TAB": "Tab", "ENTER": "Enter", "ESC": "Escape", "ESCAPE": "Escape", "BS": "Backspace",
    "BKSP": "Backspace", "BACKSPACE": "Backspace", "DEL": "Delete", "DELETE": "Delete",
    "INS": "Insert", "INSERT": "Insert", "UP": "Up Arrow", "DOWN": "Down Arrow", "LEFT": "Left Arrow",
    "RIGHT": "Right Arrow", "HOME": "Home", "END": "End", "PGUP": "Page Up", "PGDN": "Page Down",
    "SPACE": "Space", "BREAK": "Break", "CAPSLOCK": "Caps Lock", "NUMLOCK": "Num Lock",
    "SCROLLLOCK": "Scroll Lock", "PRTSC": "Print Screen", "HELP": "Help", "ADD": "Num Pad Plus",
    "SUBTRACT": "Num Pad Minus", "MULTIPLY": "Num Pad Star", "DIVIDE": "Num Pad Slash",
}
MODS = {"^": "Ctrl", "+": "Shift", "%": "Alt"}


def _chord(mods: list[str], k: str) -> str:
    """One key with its modifiers in words. SendKeys presses Shift for a capital letter, so 'A' is
    "Shift+A" and 'a' is "A"."""
    if k == " ":
        k = "Space"
    elif len(k) == 1 and k.isalpha():
        if k.isupper() and "Shift" not in mods:
            mods = mods + ["Shift"]
        k = k.upper()
    return "+".join(mods + [k])


def _parse_keys(sendkeys: str) -> tuple[list[str], str | None]:
    """SendKeys notation as a list of chords in words, plus the text it types when it's nothing but
    plain characters (else None)."""
    chords: list[str] = []
    plain: list[str] = []
    all_plain = True
    mods: list[str] = []
    i, n = 0, len(sendkeys)
    while i < n:
        c = sendkeys[i]
        if c in MODS and i + 1 < n:
            mods.append(MODS[c])
            all_plain = False
            i += 1
            continue
        if c == "(" and mods:   # +(ab): Shift held for both
            j = sendkeys.find(")", i)
            j = n if j < 0 else j
            chords += [_chord(mods, ch) for ch in sendkeys[i + 1:j]]
            mods = []
            i = j + 1
            continue
        if c == "{":
            j = sendkeys.find("}", i + 2)    # so '{}}' is a literal brace
            j = n - 1 if j < 0 else j
            body = sendkeys[i + 1:j]
            m = re.fullmatch(r"(\S+) (\d+)", body)
            name, count = (m.group(1), int(m.group(2))) if m else (body, 1)
            if len(name) == 1:
                word = _chord(mods, name)
                if mods or count > 1:
                    all_plain = False
                else:
                    plain.append(name)
            else:
                word = "+".join(mods + [KEY_NAMES.get(name.upper()) or (
                    name.upper() if re.fullmatch(r"[Ff]\d{1,2}", name) else name.title())])
                all_plain = False
            chords.append(word + (f" {count} times" if count > 1 else ""))
            mods = []
            i = j + 1
            continue
        if c == "~":
            chords.append("+".join(mods + ["Enter"]))
            all_plain = False
        else:
            chords.append(_chord(mods, c))
            if not mods:
                plain.append(c)
        mods = []
        i += 1
    return chords, ("".join(plain) if all_plain and len(plain) > 1 else None)


def _grouped(chords: list[str]) -> str:
    """Chords joined with commas, the same one several times running said once with a count:
    "Right Arrow 5 times"."""
    grouped: list[list] = []
    for ch in chords:
        if grouped and grouped[-1][0] == ch and not ch.endswith(" times"):
            grouped[-1][1] += 1
        else:
            grouped.append([ch, 1])
    return ", ".join(ch if n == 1 else f"{ch} {n} times" for ch, n in grouped)


def keys_in_words(sendkeys: str) -> str:
    """SendKeys notation in words: '^+a' is "Ctrl+Shift+A", '{TAB 3}' is "Tab 3 times", '%{F4}' is
    "Alt+F4". Plain text with no keys in it is shown as typed: 'abc' is 'Type "abc"'."""
    chords, typed = _parse_keys(sendkeys)
    if typed is not None:
        return f'Type "{typed}"'
    return _grouped(chords) or sendkeys


def step_in_words(op: str, arg: str) -> str:
    """A steps-file step (its op and argument) in words."""
    if op == "k":
        return keys_in_words(arg)
    if op == "n":   # Insert is held for every key, so 'tq' is "Insert+T, Insert+Q", never typing
        chords, _ = _parse_keys(arg)
        return _grouped(["Insert+" + ch for ch in chords]) or "Insert"
    if op in ("t", "u"):
        return f'Type "{arg}"'
    if op == "x":
        return f"Launch {arg}".strip()
    if op == "f":
        return f"Bring to front: {arg}"
    if op == "c":
        return "Read the caret line"
    return f"{op} {arg}".strip()


# ---------------------------------------------------------------------------------------------
# Runs

@dataclass
class Row:
    line: int | None          # its line in the steps file
    key: str                  # the key in words
    speech: list[str] = field(default_factory=list)   # one entry per utterance, cleaned
    saw: str = ""             # what the harness saw after it: the window title, the caret line
    expects: list[str] = field(default_factory=list)  # "Passed: says Plan", ...
    op: str = ""              # the step as the log recorded it, to line it up with the steps file
    arg: str = ""


@dataclass
class Run:
    label: str
    screen_reader: str
    files: list[tuple[str, Path]] = field(default_factory=list)   # (what, path), for the raw links
    rows: list[Row] = field(default_factory=list)
    jaws_header: str = ""
    jaws_lines: list[str] | None = None
    problems: list[str] = field(default_factory=list)
    other_output: list[str] = field(default_factory=list)
    has_speech_column: bool = True
    has_expectations: bool = False
    silent: str = "Nothing said"    # an empty speech cell; "Nothing logged" when the log is in doubt


STEP_LINE = re.compile(r"^\[(\d+)\] (\S) (.*?)\s+\| title: (.*)$")
FRONT_LINE = re.compile(r"^\[(\d+)\] front: (.*)$")
CARET_LINE = re.compile(r"^\[(\d+)\] caret line: \[(.*)\]$")
SAID_LINE = re.compile(r"^\s+said: (.*)$")
EXIT_LINE = re.compile(r"^Exit code (-?\d+)\s*$")


def read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8-sig", errors="replace")


def parse_drive_log(text: str) -> tuple[list[Row], list[str], int | None]:
    """A drive.ps1 log's rows, the lines that weren't steps or speech (errors, usually), and the exit
    code vmtest reported."""
    rows: list[Row] = []
    other: list[str] = []
    code = None
    for raw in text.splitlines():
        line = raw.rstrip()
        if not line.strip():
            continue
        if m := STEP_LINE.match(line):
            op, arg = m.group(2), m.group(3).strip()
            rows.append(Row(int(m.group(1)), step_in_words(op, arg), saw=f"Window: {m.group(4).strip()}",
                            op=op, arg=arg))
        elif m := FRONT_LINE.match(line):
            rows.append(Row(int(m.group(1)), "Bring the window to the front",
                            saw=f"Window: {m.group(2).strip()}"))
        elif m := CARET_LINE.match(line):
            rows.append(Row(int(m.group(1)), "Read the caret line", saw=f"Caret line: {m.group(2)}"))
        elif m := SAID_LINE.match(line):
            words = ", ".join(clean_nvda(m.group(1)))
            if not rows:
                rows.append(Row(None, "Before the first key"))
            if words:
                rows[-1].speech.append(words)
        elif m := EXIT_LINE.match(line):
            code = int(m.group(1))
        else:
            other.append(line)
    return rows, other, code


def steps_rows(path: Path) -> list[Row]:
    """Rows from a steps file alone, for a run with no log."""
    rows = []
    for n, raw in enumerate(read_text(path).splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#") or line[0] in "weqQ":
            continue
        rows.append(Row(n, step_in_words(line[0], line[1:].strip())))
    return rows


def expectation_words(e) -> str:
    what = {"said": "says", "not": "doesn't say", "regex": "matches", "silent": "says nothing"}[e.kind]
    result = {"PASS": "Passed", "FAIL": "Failed", "FLAG": "Flagged"}.get(e.result, e.result)
    text = f"{result}: {what} {e.text}" if e.text else f"{result}: {what}"
    return text + (f" ({e.why})" if e.why and e.result != "PASS" else "")


NO_SPEECH = "NVDA logged nothing during this run; check it's running with --log-level=12"


def apply_expectations(run: Run, steps_file: Path) -> None:
    """Check a steps file's e lines (sr-test's format) against a drive.ps1 log's speech.

    The log's steps are lined up with the steps file's in order, checking each one's op and keys, as
    srcheck.align does for clips: matching by order lets expectations and comments be added after
    the run, and a changed key is reported rather than guessed at."""
    import srcheck
    try:
        steps = srcheck.parse_steps(steps_file)
    except SystemExit as e:
        run.problems.append(f"The steps file's expectations couldn't be read: {e}")
        return
    if not any(s.expects for s in steps):
        return
    logged = [r for r in run.rows if r.op in srcheck.LOGGED]
    if len(logged) > len(steps) - 1:
        run.problems.append(f"The log has {len(logged)} steps but the steps file now has {len(steps) - 1}: "
                            "it changed after the run, so its expectations weren't checked.")
        return
    pairs: dict[int, Row] = {}
    for i, row in enumerate(logged):
        st = steps[i + 1]
        if (st.op, st.arg) != (row.op, row.arg):
            run.problems.append(f"Step {i + 1} (line {st.line}, '{st.label}') was run as '{row.op} {row.arg}': "
                                "the steps file changed after the run, so its expectations weren't checked.")
            return
        pairs[i + 1] = row
    before = next((r for r in run.rows if r.line is None), None)
    if before is not None:
        pairs[0] = before
    steps[0].start = 0.0
    for i, st in enumerate(steps):
        if i in pairs:
            st.start = 0.0
            st.speech = [(0.0, s) for s in pairs[i].speech]
    untrusted = ""
    if run.screen_reader.upper() != "NVDA":
        untrusted = (f"this was a {run.screen_reader} run, and the log holds only NVDA's speech, so its "
                     "expectations can't be checked here")
    elif not any(r.speech for r in run.rows):
        untrusted = NO_SPEECH
    srcheck.check(steps, exact=True, untrusted=untrusted)
    if untrusted:
        run.problems.append(f"The expectations are flagged, not checked: {untrusted}.")
    for i, st in enumerate(steps):
        for e in st.expects:
            if i in pairs:
                pairs[i].expects.append(expectation_words(e))
            elif i:
                run.problems.append(f"Line {e.line}'s expectation isn't in the log: {expectation_words(e)}.")
            else:
                run.problems.append(f"Line {e.line}'s expectation is for speech before the first key: "
                                    f"{expectation_words(e)}.")
    run.has_expectations = True


def read_clip(run: Run, steps_file: Path | None, keys_file: Path, speech_file: Path) -> None:
    """An sr-test clip, matched to its steps file the way srcheck.py does it."""
    import srcheck
    from speechlog import read_speech
    if steps_file is None or not steps_file.is_file():
        run.problems.append("The clip has no steps file, so its keys can't be matched to speech.")
        return
    try:
        steps = srcheck.parse_steps(steps_file)
        logged, start, end = srcheck.read_log(keys_file)
        srcheck.align(steps, logged, start, keys_file)
    except SystemExit as e:
        run.problems.append(str(e))
        return
    exact = speech_file.is_file()
    if not exact:
        run.problems.append("This clip has no NVDA speech file. A Narrator clip's speech is in "
                            "srcheck.py's report, from a Whisper transcript.")
    speech = read_speech(speech_file) if exact else []
    srcheck.assign(steps, end, speech)
    # As srcheck.main does: an NVDA clip with no speech at all means NVDA wasn't logging, not that
    # the app was silent, so don't let "says nothing" and "doesn't say" pass on it.
    untrusted = NO_SPEECH if exact and not speech and any(s.expects for s in steps) else ""
    if exact and not speech:
        run.silent = "Nothing logged"
        run.problems.append(f"{NO_SPEECH}. The empty cells below are unknown, not silence."
                            + (" Every expectation is flagged." if untrusted else ""))
    srcheck.check(steps, exact=exact, untrusted=untrusted)
    for st in steps:
        if st.line == 0 and not st.speech and not st.expects:
            continue
        key = "Before the first key" if st.line == 0 else step_in_words(st.op, st.arg)
        row = Row(st.line or None, key, [t for _, t in st.speech],
                  saw="" if st.start is not None else "Not run: it isn't in the recording's key log")
        row.expects = [expectation_words(e) for e in st.expects]
        run.has_expectations = run.has_expectations or bool(row.expects)
        run.rows.append(row)


def load_run(folder: Path, spec: dict) -> Run:
    """A run from its files: steps, log, jaws, or clip (an sr-test clip's path without .keys.txt)."""
    bad: list[str] = []

    def path(key):
        v = spec.get(key)
        if v in (None, ""):
            return None
        if not isinstance(v, str):
            bad.append(f'"{key}" should be a path in quotes, not {json.dumps(v)}, so it was left out.')
            return None
        return resolve(folder, v)
    steps, log, jaws, clip = path("steps"), path("log"), path("jaws"), path("clip")
    name = next((p.name for p in (steps, log, jaws, clip) if p), "run")
    name = re.sub(r"(\.jaws)?\.(txt|steps)$", "", name)
    # drive.ps1 logs only NVDA's speech, so a run is JAWS's when it has a Speech History or is named j-<id>.
    reader = str(spec.get("screen_reader") or ("JAWS" if jaws or name.startswith("j-") else "NVDA"))
    run = Run(str(spec.get("label") or name), reader)
    run.problems += bad
    if steps:
        run.files.append(("steps file", steps))
    if clip:
        keys_file = clip.with_name(clip.name + ".keys.txt")
        speech_file = clip.with_name(clip.name + ".speech.txt")
        run.files += [("key log", keys_file), ("NVDA speech", speech_file)]
        if keys_file.is_file():
            read_clip(run, steps, keys_file, speech_file)
        else:
            run.problems.append(f"The clip's key log, {keys_file.name}, is missing.")
    if log:
        nvda = reader.upper() == "NVDA" and not jaws
        run.files.append(("NVDA log" if nvda else "key log", log))
        if log.is_file():
            run.rows, run.other_output, code = parse_drive_log(read_text(log))
            if code not in (None, 0):
                run.problems.append(f"The run ended with exit code {code}.")
            if nvda and any(r.op for r in run.rows) and not any(r.speech for r in run.rows):
                # As srcheck does for clips: no speech at all usually means NVDA wasn't logging.
                run.silent = "Nothing logged"
                run.problems.append(f"{NO_SPEECH}. Either none of these keys made NVDA speak, or NVDA "
                                    "wasn't logging, so the empty cells below are unknown, not silence. "
                                    "The window column still shows what happened.")
            if steps and steps.is_file():
                apply_expectations(run, steps)
        else:
            run.problems.append(f"The log, {log.name}, is missing.")
    elif steps and not clip:
        if steps.is_file():
            run.rows = steps_rows(steps)
            run.problems.append("There's no log for this run: the keys below come from the steps file, "
                                "and nothing was captured.")
        else:
            run.problems.append(f"The steps file, {steps.name}, is missing.")
    if jaws:
        run.files.append(("JAWS Speech History", jaws))
        if jaws.is_file():
            text = read_text(jaws)
            run.jaws_header, run.jaws_lines = clean_jaws(text)
            run.other_output += [ln for ln in text.splitlines()
                                 if ln.strip() and not ln.lstrip().startswith(">")
                                 and not ln.startswith("history lines") and not EXIT_LINE.match(ln)]
            failed = next((int(m.group(1)) for ln in text.splitlines()
                           if (m := EXIT_LINE.match(ln)) and int(m.group(1))), 0)
            if failed or not run.jaws_header:
                # The capture failed (Speech History didn't open, say): no lines doesn't mean silence.
                run.problems.append("JAWS's Speech History wasn't captured for this batch"
                                    + (f" (exit code {failed})" if failed else "")
                                    + ", so what JAWS said is unknown."
                                    + (" The capture's output is below." if run.other_output else ""))
                if not run.jaws_lines:
                    run.jaws_lines = None
        else:
            run.problems.append(f"The JAWS Speech History, {jaws.name}, is missing.")
    run.has_speech_column = any(r.speech for r in run.rows) or (reader.upper() == "NVDA" and not jaws)
    return run


# ---------------------------------------------------------------------------------------------
# Properties

PROP_LINE = re.compile(
    r"^ControlType\.(\w+) \| UIA name=\[(.*?)\] class=(\S*) readonly=(\S*) value=\[(.*?)\] "
    r"help=\[(.*?)\] \| (.*)$", re.S)
MSAA = re.compile(r"^MSAA role=(.*?) name=\[(.*?)\] value=\[(.*?)\] state=(\S*) desc=\[(.*?)\]$", re.S)
COMPLETE = re.compile(r"(desc=\[.*\]|\(no hwnd\)|no MSAA)$", re.S)
SEPARATOR = re.compile(r"^(?:===|---)\s*(.*?):?\s*$")
STATE_BITS = [
    (0x1, "unavailable"), (0x2, "selected"), (0x4, "focused"), (0x8, "pressed"), (0x10, "checked"),
    (0x20, "mixed"), (0x40, "read only"), (0x80, "hot tracked"), (0x100, "default"),
    (0x200, "expanded"), (0x400, "collapsed"), (0x800, "busy"), (0x1000, "floating"),
    (0x2000, "marqueed"), (0x4000, "animated"), (0x8000, "invisible"), (0x10000, "offscreen"),
    (0x20000, "sizeable"), (0x40000, "moveable"), (0x80000, "self voicing"), (0x100000, "focusable"),
    (0x200000, "selectable"), (0x400000, "linked"), (0x800000, "traversed"),
    (0x1000000, "multiple selectable"), (0x2000000, "extended selectable"),
    (0x4000000, "alert low"), (0x8000000, "alert medium"), (0x10000000, "alert high"),
    (0x20000000, "protected"), (0x40000000, "has popup"),
]
PROP_COLUMNS = ["UIA control type", "UIA name", "Class", "UIA read-only", "UIA value", "UIA help",
                "MSAA role", "MSAA name", "MSAA value", "MSAA states", "MSAA description"]


def msaa_states(hexstate: str) -> str:
    """MSAA state bits in words, with the number: '0x100400' is "collapsed, focusable (0x100400)"."""
    try:
        v = int(hexstate, 16)
    except ValueError:
        return hexstate
    words = [w for bit, w in STATE_BITS if v & bit]
    return f"{', '.join(words) or 'none'} ({hexstate})"


# States that change with where focus and the mouse happen to be, not with what the app exposes:
# two captures taken a moment apart differ in them as a matter of course.
VOLATILE = 0x4 | 0x80 | 0x10000   # focused, hot tracked, offscreen


@dataclass
class Control:
    values: dict[str, str]     # a property that wasn't captured at all is absent, not ""
    state: int | None = None   # the MSAA state bits

    @property
    def key(self) -> tuple:
        """What identifies the control in both captures, wherever it comes in the list."""
        v = self.values
        return (v.get("Class"), v.get("UIA control type"), v.get("UIA name"), v.get("MSAA name"))

    @property
    def label(self) -> str:
        v = self.values
        name = v.get("MSAA name") or v.get("UIA name") or v.get("Class") or "unnamed"
        role = v.get("MSAA role") or v.get("UIA control type", "")
        return f"{name}, {role}" if role else name


@dataclass
class PropSection:
    title: str
    controls: list[Control] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)


def parse_control(rec: str) -> Control:
    m = PROP_LINE.match(rec)
    if not m:
        return Control({"UIA name": rec})
    v = {"UIA control type": m.group(1), "UIA name": m.group(2), "Class": m.group(3),
         "UIA read-only": m.group(4), "UIA value": m.group(5).strip(), "UIA help": m.group(6)}
    msaa = m.group(7).strip()
    state = None
    if mm := MSAA.match(msaa):
        v.update({"MSAA role": mm.group(1), "MSAA name": mm.group(2), "MSAA value": mm.group(3).strip(),
                  "MSAA states": msaa_states(mm.group(4)), "MSAA description": mm.group(5)})
        try:
            state = int(mm.group(4), 16)
        except ValueError:
            pass
    else:
        v["MSAA role"] = msaa    # "no MSAA" or "(no hwnd)": the other MSAA properties weren't read
    return Control(v, state)


def parse_props(text: str) -> list[PropSection]:
    """props.ps1's output as sections of controls. A value can run onto the next lines."""
    sections = [PropSection("")]
    current: list[str] | None = None

    def flush():
        nonlocal current
        if current:
            sections[-1].controls.append(parse_control("\n".join(current)))
        current = None

    for raw in text.splitlines():
        line = raw.rstrip("\r")
        if current is not None and len(current) < 64 and not COMPLETE.search("\n".join(current)):
            # The rest of a value that ran over a line, even one that looks like a separator
            # ("---" in a markdown plan) or a new record. props.ps1 cuts values at 60 characters,
            # so a record that's still open after that many lines is broken, not long.
            current.append(line)
        elif EXIT_LINE.match(line):
            continue
        elif line.startswith("ControlType."):
            flush()
            current = [line]
        elif m := SEPARATOR.match(line):
            flush()
            s = sections[-1]
            if s.controls or s.notes or s.title:
                sections.append(PropSection(m.group(1)))
            else:
                s.title = m.group(1)
        elif line.strip():
            flush()
            sections[-1].notes.append(line.strip())
    flush()
    return [s for s in sections if s.controls or s.notes]


def compare_props(without: list[PropSection], with_sr: list[PropSection]) -> list[tuple[str, str, str, str]]:
    """Every difference between two captures, as (control, property, without, with).

    Controls are matched by class, type and names, not by position, so one extra control doesn't
    shift every later one. The volatile state bits (VOLATILE) are left out."""
    diffs = []
    for i in range(max(len(without), len(with_sr))):
        a = without[i] if i < len(without) else None
        b = with_sr[i] if i < len(with_sr) else None
        where = (a or b).title or f"window {i + 1}"
        if a is None or b is None:
            diffs.append((where, "the whole window", "captured" if a else "not captured",
                          "captured" if b else "not captured"))
            continue
        waiting: dict[tuple, list[Control]] = {}
        for cb in b.controls:
            waiting.setdefault(cb.key, []).append(cb)
        for ca in a.controls:
            match = waiting.get(ca.key)
            if not match:
                diffs.append((f"{where}: {ca.label}", "the whole control", "present", "absent"))
                continue
            cb = match.pop(0)
            for col in PROP_COLUMNS:
                va, vb = ca.values.get(col), cb.values.get(col)
                if col == "MSAA states" and ca.state is not None and cb.state is not None:
                    if ca.state & ~VOLATILE == cb.state & ~VOLATILE:
                        continue
                if va != vb:
                    diffs.append((f"{where}: {ca.label}", col, va if va is not None else "not captured",
                                  vb if vb is not None else "not captured"))
        for left in waiting.values():
            diffs += [(f"{where}: {cb.label}", "the whole control", "absent", "present") for cb in left]
    return diffs


@dataclass
class Props:
    label: str
    without: Path | None
    with_jaws: Path | None


# ---------------------------------------------------------------------------------------------
# Checks

@dataclass
class Check:
    id: str
    title: str
    verdict: str = "not recorded"
    guide: str = ""
    guide_step: str = ""
    did: str = ""
    expected: str = ""
    notes: str = ""
    runs: list[Run] = field(default_factory=list)
    native: list[Run] = field(default_factory=list)
    props: list[Props] = field(default_factory=list)
    files: list[Path] = field(default_factory=list)


@dataclass
class RunInfo:
    title: str
    build: str = ""
    date: str = ""
    vm: str = ""
    screen_readers: list[str] = field(default_factory=list)
    notes: str = ""
    status: str = ""               # "in progress" or "complete"; "" when there's no checks.json
    now: str = ""                  # what the tester is on, while the run is in progress
    manifest: bool = False
    checks: list[Check] = field(default_factory=list)
    loose_props: list[Props] = field(default_factory=list)
    other_files: list[Path] = field(default_factory=list)
    problems: list[str] = field(default_factory=list)
    folder: Path | None = None     # the run folder, which needn't be where the page goes


def resolve(folder: Path, rel: str) -> Path:
    p = Path(str(rel))
    return p if p.is_absolute() else folder / p


def _text(v) -> str:
    """A checks.json text field: a string, or a number written without quotes."""
    if v is None:
        return ""
    return v if isinstance(v, str) else json.dumps(v)


def _items(obj: dict, key: str, kind, where: str, problems: list[str]) -> list:
    """obj[key] as a list of `kind`, with a problem for anything else instead of guessing."""
    v = obj.get(key)
    if v in (None, "", []):
        return []
    if not isinstance(v, list):
        problems.append(f'{where}: "{key}" should be a list in square brackets, not {json.dumps(v)}, '
                        "so it was left out.")
        return []
    good = [x for x in v if isinstance(x, kind)]
    if len(good) < len(v):
        what = "an object in braces" if kind is dict else "a string in quotes"
        problems.append(f'{where}: {len(v) - len(good)} of the entries in "{key}" aren\'t {what}, '
                        "so they were left out.")
    return good


IN_PROGRESS = {"in progress", "running", "started", "ongoing", "partial"}


def normalise_status(v) -> str:
    """'in progress' for a run still going, 'complete' otherwise (a missing status is an older,
    finished run)."""
    s = " ".join(str(v or "").replace("_", " ").replace("-", " ").lower().split())
    return "in progress" if s in IN_PROGRESS else "complete"


def from_manifest(folder: Path, data) -> RunInfo:
    if not isinstance(data, dict) or not isinstance(data.get("checks"), list):
        raise SystemExit('checks.json needs an object with a "checks" list.\n\n' + MANIFEST)
    info = RunInfo(_text(data.get("title")) or folder.name, _text(data.get("build")), _text(data.get("date")),
                   _text(data.get("vm")), notes=_text(data.get("notes")), manifest=True)
    info.status = normalise_status(data.get("status"))
    if info.status == "in progress":
        info.now = _text(data.get("now"))
    srs = data.get("screen_readers")
    if isinstance(srs, str):
        info.screen_readers = [srs]
    else:
        info.screen_readers = _items(data, "screen_readers", str, "checks.json", info.problems)
    seen: set[str] = set()
    for n, c in enumerate(data["checks"], start=1):
        if not isinstance(c, dict):
            info.problems.append(f"Check {n} in checks.json isn't an object, so it was left out.")
            continue
        cid = _text(c.get("id")) or f"check-{n}"
        if cid in seen:
            info.problems.append(f"Two checks have the id {cid}; the second is shown as {cid}-{n}.")
            cid = f"{cid}-{n}"
        seen.add(cid)
        where = f"Check {cid} in checks.json"
        check = Check(cid, _text(c.get("title")) or cid, normalise_verdict(c.get("verdict")),
                      _text(c.get("guide")), _text(c.get("guide_step")), _text(c.get("did")),
                      _text(c.get("expected")), _text(c.get("notes")))
        check.runs = [load_run(folder, r) for r in _items(c, "runs", dict, where, info.problems)]
        check.native = [load_run(folder, r) for r in _items(c, "native", dict, where, info.problems)]
        for pr in _items(c, "properties", dict, where, info.problems):
            paths = []
            for key in ("without", "with_jaws" if pr.get("with_jaws") is not None else "with"):
                v = pr.get(key)
                if v not in (None, "") and not isinstance(v, str):
                    info.problems.append(f'{where}: "{key}" should be a path in quotes, not {json.dumps(v)}.')
                    v = None
                paths.append(resolve(folder, v) if v else None)
            check.props.append(Props(_text(pr.get("label")), *paths))
        check.files = [resolve(folder, f) for f in _items(c, "files", str, where, info.problems)]
        info.checks.append(check)
    return info


def natural_key(s: str):
    return [int(t) if t.isdigit() else t.lower() for t in re.split(r"(\d+)", s)]


def by_names(folder: Path) -> RunInfo:
    """Pair files by name, for a run folder with no checks.json."""
    steps_dir = folder / "steps" if (folder / "steps").is_dir() else folder
    out_dir = folder / "out" if (folder / "out").is_dir() else folder
    clips_dir = folder / "clips"
    steps = {p.name[:-len(".steps")]: p for p in steps_dir.glob("*.steps")}
    clips = {p.name[:-len(".keys.txt")] for p in clips_dir.glob("*.keys.txt")} if clips_dir.is_dir() else set()
    logs = {p.name[:-len(".txt")]: p for p in out_dir.glob("*.txt")
            if not p.name.endswith(".jaws.txt") and not p.name.startswith("props-")}
    jaws = {p.name[:-len(".jaws.txt")]: p for p in out_dir.glob("*.jaws.txt")}
    groups: dict[str, list[str]] = {}
    for rid in set(steps) | clips | set(jaws):
        base = rid[2:] if rid.startswith("j-") and len(rid) > 2 else rid
        groups.setdefault(base, []).append(rid)
    info = RunInfo(folder.name)
    used: set[Path] = set()
    readers: set[str] = set()
    for base in sorted(groups, key=natural_key):
        check = Check(base, base)
        # The plain id (NVDA) first, then its JAWS run, j-<id>.
        for rid in sorted(groups[base], key=lambda r: (r.startswith("j-"), natural_key(r))):
            spec = {"label": rid}
            if rid in steps:
                spec["steps"] = str(steps[rid])
            if rid in clips:
                spec["clip"] = str(clips_dir / rid)
            elif rid in logs:
                spec["log"] = str(logs[rid])
            if rid in jaws:
                spec["jaws"] = str(jaws[rid])
            run = load_run(folder, spec)
            if any(r.speech for r in run.rows):
                readers.add("NVDA")
            if run.jaws_lines is not None:
                readers.add("JAWS")
            check.runs.append(run)
            used |= {p.resolve() for _, p in run.files}
        report = out_dir / f"{base}-check.md"
        if report.is_file():
            check.files.append(report)
            used.add(report.resolve())
        info.checks.append(check)
    # props-nosr.txt with props-jaws.txt (or props-<x>-nosr.txt with props-<x>-jaws.txt); others alone.
    props = sorted(out_dir.glob("props-*.txt"), key=lambda p: natural_key(p.name))
    taken: set[Path] = set()
    for p in props:
        if m := re.fullmatch(r"props-(?:(.*)-)?nosr\.txt", p.name):
            partner = out_dir / (f"props-{m.group(1)}-jaws.txt" if m.group(1) else "props-jaws.txt")
            info.loose_props.append(Props(m.group(1) or "", p, partner if partner.is_file() else None))
            taken |= {p, partner}
    for p in props:
        if p not in taken:
            label = p.stem[len("props-"):]
            info.loose_props.append(Props(label, None, p) if "jaws" in label else Props(label, p, None))
    used |= {p.resolve() for p in props}
    if out_dir.is_dir():
        info.other_files = [p for p in sorted(out_dir.iterdir(), key=lambda p: natural_key(p.name))
                            if p.is_file() and p.resolve() not in used and p.name != "results.html"]
    info.screen_readers = sorted(readers)
    newest = max((p.stat().st_mtime for p in out_dir.glob("*") if p.is_file()), default=None)
    if newest:
        info.date = datetime.fromtimestamp(newest).strftime("%Y-%m-%d")
    return info


def load(folder: Path) -> RunInfo:
    manifest = folder / "checks.json"
    if manifest.is_file():
        try:
            data = json.loads(read_text(manifest))
        except json.JSONDecodeError as e:
            raise SystemExit(f"{manifest} isn't valid JSON: {e}")
        info = from_manifest(folder, data)
    else:
        info = by_names(folder)
    info.folder = folder
    return info


# ---------------------------------------------------------------------------------------------
# The page

def esc(s) -> str:
    return html.escape(str(s), quote=True)


def slug(s: str, used: set[str]) -> str:
    base = "check-" + (re.sub(r"[^a-z0-9]+", "-", s.lower()).strip("-") or "x")
    out, n = base, 2
    while out in used:
        out, n = f"{base}-{n}", n + 1
    used.add(out)
    return out


def href(page_dir: Path, target: Path) -> str:
    """A link from the page to a file: relative when it's under the page's folder, else file:///."""
    try:
        return quote(target.resolve().relative_to(page_dir.resolve()).as_posix())
    except ValueError:
        return target.resolve().as_uri()


def sentence(title: str, verdict: str) -> str:
    """'Plan dialog Enter' and 'failed' as "Plan dialog Enter. Failed."."""
    t = title.rstrip()
    return f"{t}{'' if t and t[-1] in '.!?' else '.'} {verdict_words(verdict)}."


def paragraphs(text: str) -> str:
    return "".join(f"<p>{esc(p.strip())}</p>" for p in re.split(r"\n\s*\n", text) if p.strip())


def labelled(label: str, text: str) -> str:
    """'Label: text' as a paragraph, or several when the text has blank lines in it."""
    parts = [p.strip() for p in re.split(r"\n\s*\n", text) if p.strip()]
    if not parts:
        return ""
    return (f"<p><strong>{esc(label)}:</strong> {esc(parts[0])}</p>"
            + "".join(f"<p>{esc(p)}</p>" for p in parts[1:]))


def problem(text: str) -> str:
    return f'<p class="callout"><strong>Problem:</strong> {esc(text)}</p>'


CSS = """
:root { color-scheme: light dark; }
body { font-family: "Segoe UI", system-ui, sans-serif; line-height: 1.5; margin: 1rem auto;
       max-width: 80rem; padding: 0 1rem; }
h1, h2, h3, h4, h5 { line-height: 1.25; }
h2 { margin-top: 2.5rem; padding-left: .5rem; border-left: .5rem solid currentColor; }
h2.v-passed { border-left-color: #1a7f37; }
h2.v-failed, h2.v-couldnt-follow { border-left-color: #c62828; }
h2.v-differs-from-native { border-left-color: #9a6700; }
table { border-collapse: collapse; margin: .5rem 0 1rem; }
caption { text-align: left; font-weight: bold; padding: .25rem 0; }
th, td { border: 1px solid #888; padding: .25rem .5rem; text-align: left; vertical-align: top; }
thead th { background: #eee; }
@media (prefers-color-scheme: dark) { thead th { background: #333; } }
.callout { border: 2px solid currentColor; padding: .5rem 1rem; }
pre { white-space: pre-wrap; }
"""


def lines_cell(items: list[str], empty: str) -> str:
    """A table cell with one line per item, or `empty` in words when there are none. The lines are
    split by real line breaks, so find, copy and reading the cell keep them apart."""
    if not items:
        return f"<td>{esc(empty)}</td>"
    return "<td>" + "<br>".join(esc(u) for u in items) + "</td>"


def render_run(run: Run, level: int, where: str) -> str:
    h, hh = f"h{level}", f"h{min(level + 1, 6)}"
    out = [f"<{h}>{esc(run.screen_reader)}: {esc(run.label)}</{h}>"]
    keys = sum(1 for r in run.rows if r.line is not None)
    facts = [f"{keys} step{'s' if keys != 1 else ''}"]
    if run.jaws_lines is not None:
        facts.append(f"{len(run.jaws_lines)} new line{'s' if len(run.jaws_lines) != 1 else ''} "
                     "of JAWS Speech History")
    out.append(f"<p>{esc(', '.join(facts))}.</p>")
    out += [problem(p) for p in run.problems]
    if run.rows:
        cols = ["Key"]
        if run.has_speech_column:
            cols.append("NVDA said")   # drive.ps1 and clip.ps1 speech is always NVDA's log
        if run.has_expectations:
            cols.append("Expected")
        has_saw = any(r.saw for r in run.rows)
        if has_saw:
            cols.append("What the harness saw after it")
        cols.append("Steps line")
        out.append(f"<table><caption>{esc(where)}, {esc(run.screen_reader)} run {esc(run.label)}, "
                   "one row per key</caption><thead><tr>"
                   + "".join(f'<th scope="col">{esc(c)}</th>' for c in cols) + "</tr></thead><tbody>")
        for r in run.rows:
            cells = [f'<th scope="row">{esc(r.key)}</th>']
            if run.has_speech_column:
                cells.append(lines_cell(r.speech, run.silent))
            if run.has_expectations:
                cells.append(lines_cell(r.expects, "None"))
            if has_saw:
                cells.append(f"<td>{esc(r.saw or 'Nothing recorded')}</td>")
            cells.append(f"<td>{r.line if r.line is not None else 'none'}</td>")
            out.append("<tr>" + "".join(cells) + "</tr>")
        out.append("</tbody></table>")
    if run.jaws_lines is not None:
        out.append(f"<{hh}>JAWS Speech History, {esc(run.label)}</{hh}>")
        intro = ("JAWS's history was read once, after the whole batch of keys, so these are the lines "
                 "it added during the batch, in the order spoken, unchanged.")
        if run.jaws_header:
            intro += f" The capture said: {run.jaws_header}."
        out.append(f"<p>{esc(intro)}</p>")
        out.append("<ol>" + "".join(f"<li>{esc(ln)}</li>" for ln in run.jaws_lines) + "</ol>"
                   if run.jaws_lines else "<p>No new lines.</p>")
    if run.other_output:
        out.append(f"<{hh}>Other output, {esc(run.label)}</{hh}>")
        out.append(f"<pre>{esc(chr(10).join(run.other_output))}</pre>")
    return "\n".join(out)


def shown_value(v: str | None) -> str:
    """A property in words: "not captured" when it was never read, "empty" when it was read and empty."""
    return "not captured" if v is None else (v or "empty")


def props_table(section: PropSection, caption: str) -> str:
    out = [f"<p>{esc(note)}</p>" for note in section.notes]
    if section.controls:
        out.append(f'<table><caption>{esc(caption)}</caption><thead><tr><th scope="col">Control</th>'
                   + "".join(f'<th scope="col">{esc(c)}</th>' for c in PROP_COLUMNS) + "</tr></thead><tbody>")
        for c in section.controls:
            out.append(f'<tr><th scope="row">{esc(c.label)}</th>'
                       + "".join(f"<td>{esc(shown_value(c.values.get(col)))}</td>" for col in PROP_COLUMNS)
                       + "</tr>")
        out.append("</tbody></table>")
    return "\n".join(out)


def render_props(pr: Props, level: int, where: str) -> str:
    """Properties without a screen reader and with JAWS, with any difference first."""
    # With a label, it's the heading at `level` and each window goes under it; without one, the
    # windows' headings take `level` themselves, so no level is skipped.
    h, hh = f"h{level}", f"h{min(level + 1, 6) if pr.label else level}"
    out = [f"<{h}>{esc(pr.label)}</{h}>"] if pr.label else []
    without = parse_props(read_text(pr.without)) if pr.without and pr.without.is_file() else None
    with_sr = parse_props(read_text(pr.with_jaws)) if pr.with_jaws and pr.with_jaws.is_file() else None
    for p, what in ((pr.without, "without a screen reader"), (pr.with_jaws, "with JAWS running")):
        if p and not p.is_file():
            out.append(problem(f"The properties {what}, {p.name}, are missing."))
    diffs = compare_props(without, with_sr) if without is not None and with_sr is not None else None
    if diffs:
        out.append(f'<p class="callout"><strong>Different with JAWS running:</strong> {len(diffs)} '
                   f"difference{'s' if len(diffs) != 1 else ''}. Check whether the app is detecting a screen "
                   "reader. Focused, hot tracked and offscreen are left out, since they change from one "
                   "moment to the next.</p>")
        out.append(f"<table><caption>{esc(where)}: what changed with JAWS running</caption><thead><tr>"
                   '<th scope="col">Control</th><th scope="col">Property</th>'
                   '<th scope="col">Without a screen reader</th><th scope="col">With JAWS running</th>'
                   "</tr></thead><tbody>")
        for ctl, prop, a, b in diffs:
            out.append(f'<tr><th scope="row">{esc(ctl)}</th><td>{esc(prop)}</td>'
                       f"<td>{esc(shown_value(a))}</td><td>{esc(shown_value(b))}</td></tr>")
        out.append("</tbody></table>")
    elif diffs is not None:
        n = sum(len(s.controls) for s in without)
        out.append(f'<p class="callout"><strong>The same with JAWS running and without it</strong> '
                   f"({n} control{'s' if n != 1 else ''}), leaving out focused, hot tracked and offscreen. "
                   "The tables show the capture without a screen reader.</p>")
    elif without is not None or with_sr is not None:
        out.append("<p>Captured only " + ("without a screen reader" if without is not None else "with JAWS running")
                   + ", so there's nothing to compare.</p>")
    tables = [(without, "without a screen reader")]
    if with_sr is not None and (without is None or diffs):
        tables.append((with_sr, "with JAWS running"))
    for sections, what in tables:
        for i, s in enumerate(sections or [], start=1):
            title = s.title or (f"Window {i}" if len(sections) > 1 else "The window")
            out.append(f"<{hh}>{esc(title)}, {esc(what)}</{hh}>")
            out.append(props_table(s, f"{where}: {title}, UI Automation and MSAA, {what}"))
    return "\n".join(out)


def file_list(items: list[tuple[str, Path]], page_dir: Path) -> str:
    seen, lis = set(), []
    for what, p in items:
        key = str(p.resolve()).lower()
        if key in seen:
            continue
        seen.add(key)
        try:
            shown = p.resolve().relative_to(page_dir.resolve()).as_posix()
        except ValueError:
            shown = str(p)
        if p.is_file():   # the description inside the link, so a links list says what each one is
            lis.append(f'<li><a href="{esc(href(page_dir, p))}">{esc(shown)} ({esc(what)})</a></li>')
        else:
            lis.append(f"<li>{esc(shown)} ({esc(what)}, missing)</li>")
    return "<ul>" + "".join(lis) + "</ul>" if lis else "<p>None.</p>"


def count_verdicts(info: RunInfo) -> dict[str, int]:
    counts: dict[str, int] = {}
    for c in info.checks:
        counts[c.verdict] = counts.get(c.verdict, 0) + 1
    return counts


def render(info: RunInfo, page_dir: Path) -> str:
    used: set[str] = set()
    ids = [slug(c.id, used) for c in info.checks]
    counts = count_verdicts(info)
    live = info.status == "in progress"
    title = f"Results{' (in progress)' if live else ''}: {info.title}"
    out = ["<!DOCTYPE html>", '<html lang="en">', "<head>", '<meta charset="utf-8">',
           '<meta name="viewport" content="width=device-width, initial-scale=1">',
           f"<title>{esc(title)}</title>", f"<style>{CSS}</style>", "</head>", "<body>", "<main>",
           f"<h1>{esc(title)}</h1>"]
    if live:
        now = f" Now testing: {esc(info.now)}." if info.now else ""
        out.append(f"<p><strong>This run is still going.</strong> {len(info.checks)} checks so far, "
                   f"page updated {esc(datetime.now().strftime('%Y-%m-%d %H:%M'))}.{now} "
                   "Refresh the page (F5) for the latest.</p>")

    out.append('<h2 id="summary">Summary</h2>')
    facts = [("Build", info.build), ("Date", info.date), ("VM", info.vm),
             ("Screen readers", ", ".join(info.screen_readers)), ("Run folder", str(info.folder or page_dir))]
    out.append("<ul>" + "".join(f"<li><strong>{esc(k)}:</strong> {esc(v or 'not recorded')}</li>"
                                for k, v in facts) + "</ul>")
    if not info.manifest:
        out.append("<p>This run has no checks.json, so its files were paired by name and no verdicts "
                   "were recorded. Each check below is one steps file, with its JAWS run (j-) beside it.</p>")
    out.append(paragraphs(info.notes))
    out += [problem(p) for p in info.problems]
    order = ["passed", "failed", "couldn't follow", "differs from native", "not run"]
    rows = [(v, counts.get(v, 0)) for v in order] + [(v, n) for v, n in counts.items() if v not in order]
    out.append('<table><caption>Checks by verdict</caption><thead><tr><th scope="col">Verdict</th>'
               '<th scope="col">Checks</th></tr></thead><tbody>')
    out += [f'<tr><th scope="row">{esc(verdict_words(v))}</th><td>{n}</td></tr>' for v, n in rows]
    out.append(f'<tr><th scope="row">Total</th><td>{len(info.checks)}</td></tr></tbody></table>')

    out.append('<nav aria-labelledby="contents"><h2 id="contents">Contents</h2><ol>')
    out += [f'<li><a href="#{cid}">{esc(sentence(c.title, c.verdict))}</a></li>'
            for c, cid in zip(info.checks, ids)]
    if info.loose_props:
        out.append('<li><a href="#properties">Properties captured in this run</a></li>')
    if info.other_files:
        out.append('<li><a href="#other-files">Other files in the run folder</a></li>')
    out.append("</ol></nav>")

    for c, cid in zip(info.checks, ids):
        cls = "v-" + re.sub(r"[^a-z]+", "-", c.verdict.replace("'", "")).strip("-")
        out.append(f'<section><h2 id="{cid}" class="{esc(cls)}">{esc(sentence(c.title, c.verdict))}</h2>')
        out.append("<h3>What the guide says</h3>")
        out.append("".join([labelled("Guide step", c.guide_step), labelled("The guide says", c.guide),
                            labelled("What was done", c.did), labelled("Expected", c.expected),
                            f"<p><strong>Verdict:</strong> {esc(verdict_words(c.verdict))}.</p>",
                            labelled("Notes", c.notes)]))
        if c.runs:
            out.append("<h3>Key by key</h3>")
            out += [render_run(r, 4, c.title) for r in c.runs]
        if c.native:
            out.append("<h3>Native comparison</h3>")
            out.append("<p>The same kind of keys on a native Windows control, to compare with the app's.</p>")
            out += [render_run(r, 4, f"{c.title}, native") for r in c.native]
        if c.props:
            out.append("<h3>Properties</h3>")
            out += [render_props(pr, 4, c.title) for pr in c.props]
        files: list[tuple[str, Path]] = []
        for r in c.runs + c.native:
            files += [(f"{r.label}, {what}", p) for what, p in r.files]
        for pr in c.props:
            files += [(f"properties {w}", p) for w, p in (("without a screen reader", pr.without),
                                                           ("with JAWS running", pr.with_jaws)) if p]
        files += [("other file", p) for p in c.files]
        out.append("<h3>Raw files</h3>")
        out.append(file_list(files, page_dir))
        out.append('<p><a href="#contents">Back to contents</a></p></section>')

    if info.loose_props:
        out.append('<section><h2 id="properties">Properties captured in this run</h2>')
        for pr in info.loose_props:
            label = pr.label or "Properties"
            out.append(render_props(Props(label, pr.without, pr.with_jaws), 3, label))
            out.append(file_list([(w, p) for w, p in (("without a screen reader", pr.without),
                                                      ("with JAWS running", pr.with_jaws)) if p], page_dir))
        out.append('<p><a href="#contents">Back to contents</a></p></section>')
    if info.other_files:
        out.append('<section><h2 id="other-files">Other files in the run folder</h2>')
        out.append("<p>Files in the run's output folder that aren't part of any check above.</p>")
        out.append(file_list([("file", p) for p in info.other_files], page_dir))
        out.append('<p><a href="#contents">Back to contents</a></p></section>')
    out.append("</main>")
    out.append(f"<footer><p>Made by results-view on {esc(datetime.now().strftime('%Y-%m-%d %H:%M'))}.</p></footer>")
    out.append("</body></html>")
    return "\n".join(out) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0], epilog=MANIFEST,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("folder", type=Path, help="the run folder")
    ap.add_argument("--out", type=Path, default=None, help="the page to write (default: <run folder>\\results.html)")
    ap.add_argument("--no-open", action="store_true", help="don't open the page in the browser")
    args = ap.parse_args(argv)
    folder = args.folder.resolve()
    if not folder.is_dir():
        print(f"No such folder: {folder}", file=sys.stderr)
        return 2
    info = load(folder)
    out = (args.out or folder / "results.html").resolve()
    if not out.parent.is_dir():
        print(f"No such folder for the page: {out.parent}", file=sys.stderr)
        return 2
    # Write beside the page and swap it in, so a refresh in the middle of a rebuild never shows half a page.
    tmp = out.with_name(out.name + ".tmp")
    tmp.write_text(render(info, out.parent), encoding="utf-8")
    os.replace(tmp, out)
    counts = count_verdicts(info)
    summary = ", ".join(f"{n} {verdict_words(v).lower()}" for v, n in counts.items())
    print(f"{len(info.checks)} checks ({summary or 'none'})")
    print(out)
    if not args.no_open:
        webbrowser.open(out.as_uri())
    return 0


if __name__ == "__main__":
    sys.exit(main())
