"""Build a local, offline HTML reader from an unzipped Claude data export.

Usage: python build_reader.py <export folder> [output folder]
The export folder holds the unzipped files, in any arrangement. The output
folder is "reader" inside it unless you name another. Needs markdown-it-py. Export text is untrusted: raw HTML is escaped, images are
never loaded, and every page carries a policy that blocks outside requests.
"""
import collections
import datetime as dt
import html
import json
import pathlib
import re
import sys

from markdown_it import MarkdownIt

if len(sys.argv) not in (2, 3) or not pathlib.Path(sys.argv[1]).is_dir():
    sys.exit("Usage: python build_reader.py <export folder> [output folder]")
SRC = pathlib.Path(sys.argv[1]).resolve()
OUT = pathlib.Path(sys.argv[2]).resolve() if len(sys.argv) == 3 else SRC / "reader"
if OUT == SRC or OUT in SRC.parents:
    sys.exit("The output folder can't be the export folder or a folder that holds it.")
LIMIT = 3000          # longest tool input or output shown
STEPS_PER_PAGE = 200
esc = lambda s: html.escape(str(s if s is not None else ""))
counts = collections.Counter()
search = []           # [page title, url, who and when, text]

md = MarkdownIt("commonmark", {"html": False}).enable(["table", "strikethrough"])
md.add_render_rule("image", lambda self, t, i, o, e: "[Image: %s]" % esc(t[i].content or "no description"))


def render(text, shift=2):
    tokens = md.parse(text or "")
    for t in tokens:
        if t.type in ("heading_open", "heading_close"):
            t.tag = "h%d" % min(6, int(t.tag[1]) + shift)
        if t.children:            # links that only work inside the Claude app become plain text
            kept, dropping = [], False
            for c in t.children:
                if c.type == "link_open" and not re.match(r"https?:|mailto:", str(c.attrGet("href"))):
                    dropping = True
                elif c.type == "link_close" and dropping:
                    dropping = False
                else:
                    kept.append(c)
            t.children = kept
    return md.renderer.render(tokens, md.options, {})


def load(path):
    """Half an emoji, left by text cut short, can't be written, so it becomes "?"."""
    return clean(json.loads(path.read_text("utf-8")))


def clean(v):
    if isinstance(v, str):
        return v.encode("utf-8", "replace").decode("utf-8")
    if isinstance(v, list):
        return [clean(x) for x in v]
    return {clean(k): clean(x) for k, x in v.items()} if isinstance(v, dict) else v


def safe(name):
    """An id from the export, fit for a file name."""
    return re.sub(r"[^A-Za-z0-9_-]", "_", str(name))


def find(name, folder=None):
    """Every export file with this name, wherever its zip was extracted."""
    return sorted(p for p in SRC.rglob(name) if OUT not in p.parents and (folder is None or folder in p.relative_to(SRC).parts[:-1]))


def items(name, key=None):
    """The rows of a file, joined when the export has it in parts. Empty if missing."""
    out = []
    for p in find(name):
        data = load(p)
        out += data[key] if key else data
    return list({json.dumps(x, sort_keys=True): x for x in out}.values())  # the same zip extracted twice


def one(name, default):
    found = find(name)
    return load(found[0]) if found else default


def cloud(name):
    return items(name, "claude_code_cloud")


def when(s):
    return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone()


def stamp(s):
    d = when(s)
    return f"{d:%B} {d.day}, {d.year}, {d.hour % 12 or 12}:{d:%M %p}"


def day(d):
    return f"{d:%A}, {d:%B} {d.day}, {d.year}"


def clip(s):
    s = s if isinstance(s, str) else json.dumps(s, ensure_ascii=False, indent=1)
    if len(s) > LIMIT:
        counts["clipped"] += 1
        return s[:LIMIT] + f"\n[Shortened here. The export has {len(s):,} characters.]"
    return s


def plural(n, word):
    return f"{n:,} {word}" + ("" if n == 1 else "s")


CSS = """:root{color-scheme:light dark}body{font:1.05rem/1.55 system-ui,sans-serif;max-width:52rem;margin:auto;padding:1rem}
pre{white-space:pre-wrap;overflow-wrap:anywhere;border:1px solid;padding:.6rem}table{border-collapse:collapse}
th,td{border:1px solid;padding:.3rem .6rem;text-align:left;vertical-align:top}h2{border-top:1px solid;padding-top:.8rem;margin-top:2rem}
input,button{font:inherit;padding:.3rem}details{margin:.6rem 0}"""


def page(path, title, body, up=(("index.html", "Export home"),), script=""):
    p = OUT / path
    p.parent.mkdir(parents=True, exist_ok=True)
    root = "../" * path.count("/")
    nav = "".join(f'<li><a href="{root}{u}">{esc(n)}</a></li>' for u, n in (*up, ("search.html", "Search")))
    if path == "index.html":
        nav = '<li><a href="search.html">Search</a></li>'
    p.write_text(f"""<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'self'; base-uri 'none'; form-action 'none'">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>{esc(title)}</title><style>{CSS}</style></head>
<body><nav aria-label="Export"><ul>{nav}</ul></nav><main><h1>{esc(title)}</h1>
{body}</main>{script}</body></html>""", "utf-8")
    counts["pages"] += 1


def table(heads, rows):
    """rows hold ready HTML; the first cell is the row header."""
    out = ["<table><thead><tr>", *(f'<th scope="col">{esc(h)}</th>' for h in heads), "</tr></thead><tbody>"]
    for r in rows:
        out.append(f'<tr><th scope="row">{r[0]}</th>' + "".join(f"<td>{c}</td>" for c in r[1:]) + "</tr>")
    return "".join(out) + "</tbody></table>"


def result_text(content):
    if isinstance(content, str):
        return content
    parts = []
    for b in content or []:
        if isinstance(b, str):
            parts.append(b)
        elif b.get("type") == "text":
            parts.append(b.get("text") or "")
        elif b.get("type") == "knowledge":
            parts.append(" ".join(str(b.get(k) or "") for k in ("title", "url", "text")))
        else:
            parts.append(f"[{b.get('type')}, not included in the export]")
    return "\n".join(parts)


def steps_html(steps):
    n = len([s for s in steps if s[0] != "Result"])
    out = [f"<details><summary>{plural(n, 'step')}</summary><ol>"]
    for label, text in steps:
        out.append(f"<li>{esc(label)}" + (f"<pre>{esc(clip(text))}</pre>" if text else "") + "</li>")
    return "".join(out) + "</ol></details>"


if not find("conversations.json") and not find("messages.json"):
    sys.exit(f"No Claude export found in {SRC}. Unzip the files you downloaded into it first.")

# Chats -----------------------------------------------------------------------
chats = {}
for c in sorted(items("conversations.json"), key=lambda c: c["updated_at"]):
    chats[c["uuid"]] = c      # the newest copy, if two exports are in the folder
chats = sorted(chats.values(), key=lambda c: c["updated_at"], reverse=True)
rows = []
for c in chats:
    url, title = f"chats/{safe(c['uuid'])}.html", c["name"] or "Untitled chat"
    body = [f"<p>Started {stamp(c['created_at'])}. Last active {stamp(c['updated_at'])}. {plural(len(c['chat_messages']), 'message')}.</p>"]
    if c["summary"]:
        body.append("<details><summary>Claude's summary of this chat</summary>" + render(c["summary"], 1) + "</details>")
    for i, m in enumerate(c["chat_messages"], 1):
        who = "You" if m["sender"] == "human" else "Claude"
        body.append(f'<h2 id="m{i}">{who}, {stamp(m["created_at"])}</h2>')
        names = [f.get("file_name") or "unnamed file" for f in m["files"]]
        if names:
            body.append("<p>Files (names only, the export leaves out their contents): " + esc(", ".join(names)) + "</p>")
        for a in m["attachments"]:
            body.append(f"<details><summary>Attachment: {esc(a.get('file_name') or 'pasted text')}</summary><pre>{esc(a.get('extracted_content'))}</pre></details>")
        steps, said = [], []

        def flush():
            if steps:
                body.append(steps_html(steps))
                steps.clear()
        for b in m["content"]:
            kind = b["type"]
            if kind == "text":
                if not (b.get("text") or "").strip():
                    continue
                flush()
                said.append(b["text"])
                body.append(render(b["text"]))
                links = {}
                for cite in b.get("citations") or []:
                    u = cite.get("url") or (cite.get("details") or {}).get("url")
                    if u and re.match(r"https?://", u):
                        links[u] = cite.get("title") or u
                if links:
                    body.append("<p>Sources:</p><ul>" + "".join(f'<li><a href="{esc(u)}">{esc(t)}</a></li>' for u, t in links.items()) + "</ul>")
            elif kind == "thinking":
                steps.append(("Thinking", b.get("thinking") or ""))
            elif kind == "tool_use":
                steps.append((f"Tool: {b.get('name')}", b.get("input") or ""))
            elif kind == "tool_result":
                steps.append(("Result", result_text(b.get("content"))))
            else:
                counts["skipped " + kind] += 1
                if kind not in ("injected_prompt_block", "token_budget"):  # Claude's own bookkeeping
                    steps.append((f"{kind}, not shown", ""))
        flush()
        if not said and (m["text"] or "").strip():
            said.append(m["text"])
            body.append(render(m["text"]))
        search.append([title, f"{url}#m{i}", f"{who}, {stamp(m['created_at'])}", "\n".join(said)])
        counts["chat messages"] += 1
    page(url, title, "\n".join(body), (("index.html", "Export home"), ("chats.html", "All chats")))
    rows.append((f'<a href="{url}">{esc(title)}</a>', stamp(c["updated_at"]), str(len(c["chat_messages"]))))
page("chats.html", "Chats", f"<p>{plural(len(chats), 'chat')}, newest first.</p>" + table(("Chat", "Last active", "Messages"), rows))

# Cloud project conversation, one page per day ----------------------------------
def files(m):
    return "Files (names only): " + esc(", ".join(a["name"] or "unnamed" for a in m["attachments"])) if m["attachments"] else ""


msgs = sorted(cloud("messages.json"), key=lambda m: m["created_at"])
threads = collections.OrderedDict()
for m in msgs:
    threads.setdefault(m["thread_root_message_id"] or m["message_id"], []).append(m)
days = collections.OrderedDict()
for t in threads.values():
    days.setdefault(when(t[0]["created_at"]).date(), []).append(t)
rows, order = [], list(days)
for n, d in enumerate(order):
    url, title, body, notices, k = f"project/{d}.html", f"Cloud project, {day(d)}", [], [], 0
    for t in days[d]:
        if not any(m["text"] for m in t):
            notices += t
            continue
        k += 1
        first = next(m for m in t if m["text"])
        head = " ".join(first["text"].split())
        body.append(f"<h2>Thread {k}: {esc(head[:90] + ('…' if len(head) > 90 else ''))}</h2>")
        for m in t:
            who = "You" if m["author_account_uuid"] else "Scheduled task" if m["author_routine_id"] else "Claude"
            mid = m["message_id"]
            if m["text"]:
                body.append(f'<h3 id="{esc(mid)}">{who}, {stamp(m["created_at"])}</h3>' + render(m["text"], 3))
                search.append([title, f"{url}#{mid}", f"{who}, {stamp(m['created_at'])}", m["text"]])
            if m["notice"]:
                body.append(f'<p>Notice, {stamp(m["created_at"])}: {esc(m["notice"]["text"])}</p>')
            if m["attachments"]:
                body.append(f"<p>{files(m)}</p>")
            counts["project messages"] += 1
    if notices:
        body.append(f"<h2>Notices outside a thread</h2><details><summary>{plural(len(notices), 'notice')}</summary><ul>" + "".join(
            f"<li>{stamp(m['created_at'])}: {'. '.join(x for x in (esc((m['notice'] or {}).get('text')), files(m)) if x) or 'Empty message'}</li>" for m in notices) + "</ul></details>")
        counts["project messages"] += len(notices)
    links = [f'<a href="{order[j]}.html">{w}: {day(order[j])}</a>' for j, w in ((n - 1, "Previous day"), (n + 1, "Next day")) if 0 <= j < len(order)]
    if links:
        body.append("<h2>More days</h2><ul>" + "".join(f"<li>{x}</li>" for x in links) + "</ul>")
    page(url, title, f"<p>{plural(k, 'thread')}.</p>" + "\n".join(body), (("index.html", "Export home"), ("project.html", "All days")))
    rows.append((f'<a href="{url}">{day(d)}</a>', str(k), str(sum(map(len, days[d])))))
page("project.html", "Cloud project conversation", "<p>Each thread is on the day it started. Newest day first.</p>" + table(("Day", "Threads", "Messages, notices included"), rows[::-1]))

# Cloud session work logs -------------------------------------------------------
sessions = collections.defaultdict(list)
for e in cloud("channel_session_transcripts.json"):
    sessions[safe(e["session_id"])].append(e)
rows = []
for sid, events in sorted(sessions.items(), key=lambda kv: min(e["created_at"] for e in kv[1]), reverse=True):
    events.sort(key=lambda e: e["created_at"])
    steps, at = [], {}
    for e in events:
        for b in e["content"]:
            if b["type"] == "tool_use":
                at[b["tool_use_id"]] = len(steps)
                steps.append([b["name"], e["created_at"], b["input"] or "", None, False])
            elif b["type"] == "tool_result":
                if b["tool_use_id"] in at:
                    s = steps[at[b["tool_use_id"]]]
                    s[3], s[4] = result_text(b["content"]), bool(b["is_error"])
                else:
                    steps.append(["Result with no matching step", e["created_at"], "", result_text(b["content"]), bool(b["is_error"])])
            else:
                steps.append(["Text given to Claude" if b["type"] == "text" else f"{b['type']}, not shown", e["created_at"], b.get("text") or "", None, False])
    pages = max(1, -(-len(steps) // STEPS_PER_PAGE))
    title = f"Cloud session, {stamp(events[0]['created_at'])}"
    for n in range(pages):
        name = lambda k: f"{sid}{'' if k == 0 else f'-{k + 1}'}.html"
        body = [f"<p>{plural(len(steps), 'step')}. Page {n + 1} of {pages}. The export has the tool steps, not Claude's replies; those are in the cloud project conversation.</p><ol start=\"{n * STEPS_PER_PAGE + 1}\">"]
        for tool, t, inp, res, bad in steps[n * STEPS_PER_PAGE:(n + 1) * STEPS_PER_PAGE]:
            body.append(f"<li><details><summary>{esc(tool)}, {stamp(t)}{', failed' if bad else ''}</summary>" + (f"<p>Input</p><pre>{esc(clip(inp))}</pre>" if inp else "")
                        + (f"<p>Result</p><pre>{esc(clip(res))}</pre>" if res else "") + "</details></li>")
        links = "".join(f'<li><a href="{name(j)}">{w}</a></li>' for j, w in ((n - 1, "Previous page"), (n + 1, "Next page")) if 0 <= j < pages)
        body.append("</ol>" + (f"<ul>{links}</ul>" if links else ""))
        page("sessions/" + name(n), title + (f", page {n + 1}" if pages > 1 else ""), "".join(body), (("index.html", "Export home"), ("sessions.html", "All cloud sessions")))
    counts["sessions"] += 1
    top = ", ".join(k for k, _ in collections.Counter(s[0] for s in steps).most_common(3))
    rows.append((f'<a href="sessions/{sid}.html">{stamp(events[0]["created_at"])}</a>', stamp(events[-1]["created_at"]), f"{len(steps):,}", esc(top)))
page("sessions.html", "Cloud session work logs", "<p>What Claude ran in each cloud session, newest first. The export gives these no titles.</p>" + table(("Started", "Ended", "Steps", "Most used tools"), rows))

# Memory ------------------------------------------------------------------------
mem = {"conversations_memory": "", "project_memories": {}, "memory_files": []}
for p in find("*.json", "memories"):
    m = load(p)
    mem["conversations_memory"] += m.get("conversations_memory") or ""
    mem["project_memories"].update(m.get("project_memories") or {})
    mem["memory_files"] += m.get("memory_files") or []
projects = [load(p) for p in find("*.json", "projects")]
names = {p["uuid"]: p["name"] or "Unnamed project" for p in projects}
body = ["<h2>Summary of your chats</h2>", render(mem["conversations_memory"])]
search.append(["Memory", "memory.html", "Summary of your chats", mem["conversations_memory"]])
for k, v in mem["project_memories"].items():
    body.append(f"<h2>Project: {esc(names.get(k, k))}</h2>" + render(v))
    search.append(["Memory", "memory.html", "Project memory", v])
cloudmem = cloud("channel_memory_files.json")
for i, f in enumerate(sorted(mem["memory_files"], key=lambda f: f["path"]) + sorted(cloudmem, key=lambda f: f["path"])):
    kind = "Cloud project file" if "channel" in f else "Chat memory file"
    body.append(f'<h2 id="f{i}">{kind}: {esc(f["path"])}</h2><p>Updated {stamp(f["updated_at"])}</p>' + render(f["content"]))
    search.append(["Memory", f"memory.html#f{i}", f["path"], f["content"]])
page("memory.html", "What Claude remembers about you", "".join(body))

# Everything else -----------------------------------------------------------------
link = lambda u: f'<a href="{esc(u)}">Open</a>' if re.match(r"https://", u or "") else esc(u)
arts = items("artifacts.json", "artifacts")
page("artifacts.html", "Artifacts", "<p>The export lists these but leaves out their contents. The links open them on claude.ai.</p>" + table(
    ("Title", "Description", "Updated", "Visibility", "Link"), [(esc(a["title"]), esc(a.get("description")), stamp(a["updated_at"]), esc(a["visibility"]), link(a["link"])) for a in arts]))

body = []
for p in projects:
    body.append(f"<h2>{esc(p['name'] or 'Unnamed project')}</h2><p>{esc(p['description'])}</p>")
    for d in p["docs"]:
        body.append(f"<details><summary>{esc(d['filename'])}</summary>{render(d['content'])}</details>")
page("projects.html", "Projects", "".join(body))

routines, runs = cloud("routines.json"), collections.Counter(r["routine_id"] for r in cloud("routine_runs.json"))
page("scheduled.html", "Scheduled tasks", "".join(
    f"<h2>{esc(r['name'])}</h2><p>{'On' if r['enabled'] else 'Off'}. Schedule: {esc(r['schedule']['cron'] or 'once, at ' + str(r['schedule']['run_once_at']))}. {plural(runs[r['routine_id']], 'run')}.</p>{render(r['prompt'])}" for r in routines))

fin, banks = items("dashboard.json", "personal_finance"), items("linked_banks.json", "personal_finance")
time = items("time_spent.json", "reflections")
pays, logins = items("payments.json"), items("login_history.json", "login_events")
plan = one("billing.json", {}).get("subscription") or {}
body = ["<h2>Finance dashboard</h2><p>Linked banks: " + esc(", ".join(b["bank_name"] for b in banks) or "none")
        + ". The export has no balances or transactions here.</p><ul>" + "".join(f"<li>{esc(c['kind'])}</li>" for f in fin for c in f["cards"]) + "</ul>",
        f"<h2>Subscription</h2><p>{esc(', '.join(str(plan[k]) for k in ('plan', 'billing_interval', 'status') if plan.get(k)) or 'Not in the export')}.</p>",
        "<h2>Payments</h2><p>Amounts are as the export gives them, in the smallest unit of the currency.</p>", table(("Date", "Status", "Amount paid", "Currency", "Invoice"), [(stamp(p["created"]), esc(p["status"]), esc(p["amount_paid"]), esc(p["currency"]), link(p["hosted_invoice_url"])) for p in pays]),
        "<h2>Sign-ins</h2>", table(("When", "Method", "Browser", "System", "IP address", "Country"), [(stamp(e["timestamp"]), esc(e["method"]), esc(e["user_agent"]["browser_family"]), esc(e["user_agent"]["os_family"]), esc(e["ip_address"]), esc((e["location_info"] or {}).get("country"))) for e in logins]),
        "<h2>Time spent, by day</h2>", table(("Date", "Minutes"), [(esc(t["date"]), str(round(t["seconds"] / 60))) for t in time])]
page("account.html", "Account, finance and usage", "".join(body))

# Search and home -------------------------------------------------------------------
(OUT / "search-data.js").write_text("window.DATA=" + json.dumps(search, ensure_ascii=True).replace("</", "<\\/") + ";", "utf-8")
(OUT / "search.js").write_text("""const q=document.getElementById('q'),out=document.getElementById('out'),st=document.getElementById('st');
const MAX=200;
document.getElementById('f').addEventListener('submit',e=>{e.preventDefault();out.replaceChildren();
const words=q.value.toLowerCase().split(/\\s+/).filter(Boolean);if(!words.length){st.textContent='Type something to search for.';return}
history.replaceState(null,'','#'+new URLSearchParams({q:q.value}));
let n=0;for(const [title,url,who,text] of DATA){const all=(title+' '+text).toLowerCase();if(!words.every(w=>all.includes(w)))continue;
if(++n>MAX)continue;const li=document.createElement('li'),a=document.createElement('a'),p=document.createElement('p');
a.href=url;a.textContent=title+': '+who;const i=Math.max(0,text.toLowerCase().indexOf(words[0])-80);
p.textContent=text.slice(i,i+240).replace(/\\s+/g,' ');li.append(a,p);out.append(li)}
st.textContent=n===0?'No matches.':n+(n===1?' match.':' matches.')+(n>MAX?' Showing the first '+MAX+'.':'')});
const start=new URLSearchParams(location.hash.slice(1)).get('q');if(start){q.value=start;document.getElementById('f').requestSubmit()}""", "utf-8")
page("search.html", "Search", """<form id="f"><label for="q">Search for</label> <input id="q" type="search"> <button>Search</button></form>
<p>Finds messages that have every word you type, in chats, the cloud project conversation and memory. It doesn't search tool steps.</p>
<p id="st" role="status"></p><h2>Results</h2><ol id="out"></ol>""", script='<script src="search-data.js"></script><script src="search.js"></script>')
home = [("chats.html", "Chats", plural(len(chats), "chat") + " from claude.ai"), ("project.html", "Cloud project conversation", f"{plural(len(msgs), 'message')}, by day"),
        ("sessions.html", "Cloud session work logs", f"{plural(len(sessions), 'session')}, tool steps only"), ("memory.html", "What Claude remembers about you", plural(len(mem["memory_files"]) + len(cloudmem), "file")),
        ("projects.html", "Projects", str(len(projects))), ("artifacts.html", "Artifacts", f"{len(arts)}, titles and links"), ("scheduled.html", "Scheduled tasks", str(len(routines))),
        ("account.html", "Account, finance and usage", "payments, sign-ins, time spent")]
page("index.html", "Claude data export", "<ul>" + "".join(f'<li><a href="{u}">{t}</a>: {esc(x)}</li>' for u, t, x in home) + "</ul><p>These pages hold private data.</p>")

assert counts["project messages"] == len(msgs), "project messages lost"
assert counts["chat messages"] == sum(len(c["chat_messages"]) for c in chats), "chat messages lost"
for k, n in counts.items():
    if k.startswith("skipped "):
        print(f"Not shown: {plural(n, k[8:] + ' block')}")
print(f"{plural(counts['pages'], 'page')} written. Open {OUT / 'index.html'}")
