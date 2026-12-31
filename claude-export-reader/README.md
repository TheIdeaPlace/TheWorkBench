# Claude export reader

Turns a Claude data export into a set of local web pages you can read and search. The export itself is JSON, which is hard to read directly.

## Use it

1. Download every zip in the export. The links expire after 24 hours and may stop working once used.
2. Unzip them all into one folder. Give each zip its own subfolder if you like.
3. Run:

```
pip install -r requirements.txt
python build_reader.py "path/to/export folder"
```

4. Open `reader/index.html` in that folder. To put the pages somewhere else, name a second folder.

## What you get

- Chats, newest first, with a heading for each message and tool steps collapsed.
- The cloud project conversation by day, and the cloud session work logs.
- Memory, projects, artifacts, scheduled tasks, and account, finance and usage details.
- A search page covering chats, the cloud project conversation and memory. It doesn't search tool steps.

Sections missing from the export are empty.

## Limits

- The export has only the names of most uploaded files, and only links to artifacts, so the pages do too.
- Tool input and output longer than 3,000 characters is shortened. The JSON has all of it.
- The format was worked out from one export made in December 2026. Claude may change it.

## Privacy

Exports and the pages made from them hold private data. The pages load nothing from the web. Keep both outside this public repository. The `.gitignore` here is only a backstop: it covers this folder alone.

## Test

`python -m pytest claude-export-reader` from the top of the repository. It uses invented data.
