# mangashelf.koplugin

A KOReader plugin that bridges a local [Rakuyomi](https://github.com/hanatsumi/rakuyomi) manga library into [Bookshelf](https://github.com/AndyHazz/bookshelf.koplugin) shelves with cover art, unread count badges, template tokens, download-ahead automation, and reading-history cleanup.

## Features

- **Server-free shelf listing**: Reads Rakuyomi's SQLite database (`database.db`, including WAL) directly in read-only mode, cached against file size/mtime and per-manga language selections so shelf redraws stay fast.
- **Covers & unread badges**: Displays cached local covers under `mangashelf/covers/` or downloads missing covers in the background while compositing unread-count badges on top-right corners (`%manga_unread`, `%manga_chapters`, `%manga_source` custom label tokens).
- **One-tap reading bridge**: Resumes the active in-progress chapter or advances to the next unread chapter in Rakuyomi (`Bridge.pickChapter`), showing progress, scanlator/language filtering, and download-ahead controls when long-pressed or opened from Tools.
- **Auto-download ahead & history hygiene**: Optionally pre-downloads the next unread chapters for recently read series on Wi-Fi, and keeps individual Rakuyomi chapter `.cbz` files out of KOReader's main Recent history while preserving regular books.

## Installation

1. Download `mangashelf.koplugin.zip` from the latest [GitHub Release](https://github.com/shamirandres/mangashelf.koplugin/releases/latest).
2. Extract the `mangashelf.koplugin` folder into KOReader's `plugins/` directory on your device (for example `/mnt/us/koreader/plugins/mangashelf.koplugin/`).
3. Restart KOReader with both **Rakuyomi** and **Bookshelf** plugins installed. A **Manga** tab is seeded automatically after **Series**, and plugin controls appear under **Tools → Manga shelf**.

## Running Tests

Tests run self-contained synthetic SQLite + LuaJIT suites via Python and `lupa`:

```bash
pip install lupa
python tests/run_tests.py
```

Bytecode compilation check across all Lua modules:

```bash
find . -maxdepth 1 -name '*.lua' -print0 | xargs -0 -n1 sh -c 'luajit -b "$1" /dev/null' _
```

## License

[MIT](LICENSE)
