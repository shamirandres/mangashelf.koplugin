"""Run mangashelf's Lua tests under lupa's LuaJIT using self-contained synthetic fixtures.

Two fixtures, each in a fresh runtime (module paths are fixed at load time):
  base       synthetic rakuyomi library DB with read state and no chapter lists
  synthetic  adds chapter lists, preferred scanlator, language filters, and a cover

Usage: python tests/run_tests.py   (exit code = number of failed checks)
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import sqlite3
import sys
import tempfile
from pathlib import Path

import lupa.luajit21 as lupa_jit

ROOT = Path(__file__).resolve().parent.parent

# Minimal valid 1x1 JPEG bytes for self-contained cover cache tests.
MINIMAL_JPEG = bytes.fromhex(
    "ffd8ffe000104a46494600010101004800480000"
    "ffdb004300080606070605080707070909080a0c140d0c0b0b0c1912130f"
    "141d1a1f1e1d1a1c1c20242e2720222c231c1c2837292c30313434341f27"
    "393d38323c2e333432"
    "ffc0000b080001000101011100"
    "ffc40014000100000000000000000000000000000009"
    "ffc40014100100000000000000000000000000000000"
    "ffda0008010100003f00d2cf20ffd9"
)


def key(source_id: str, manga_id: str) -> str:
    return hashlib.md5(f"{source_id}/{manga_id}".encode("utf-8")).hexdigest()


def lua_literal(value) -> str:
    if isinstance(value, dict):
        return "{" + ", ".join(f"[{lua_literal(k)}] = {lua_literal(v)}" for k, v in value.items()) + "}"
    if isinstance(value, (list, tuple)):
        return "{" + ", ".join(lua_literal(v) for v in value) + "}"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return repr(value)
    if value is None:
        return "nil"
    return json.dumps(str(value))


def create_base_db(db_path: Path) -> None:
    """Create a synthetic Rakuyomi SQLite database matching its library/chapter schema."""
    con = sqlite3.connect(db_path)
    con.executescript(
        """
        CREATE TABLE manga_library (
            source_id TEXT NOT NULL,
            manga_id  TEXT NOT NULL,
            PRIMARY KEY (source_id, manga_id)
        );
        CREATE TABLE manga_informations (
            source_id TEXT NOT NULL,
            manga_id  TEXT NOT NULL,
            title     TEXT,
            author    TEXT,
            artist    TEXT,
            cover_url TEXT,
            PRIMARY KEY (source_id, manga_id)
        );
        CREATE TABLE manga_details (
            source_id   TEXT NOT NULL,
            id          TEXT NOT NULL,
            title       TEXT,
            author      TEXT,
            artist      TEXT,
            description TEXT,
            tags        TEXT,
            cover_url   TEXT,
            status      INTEGER NOT NULL DEFAULT 0,
            viewer      INTEGER,
            PRIMARY KEY (source_id, id)
        );
        CREATE TABLE manga_state (
            source_id           TEXT NOT NULL,
            manga_id            TEXT NOT NULL,
            viewer              INTEGER,
            preferred_scanlator TEXT,
            PRIMARY KEY (source_id, manga_id)
        );
        CREATE TABLE chapter_informations (
            source_id      TEXT NOT NULL,
            manga_id       TEXT NOT NULL,
            chapter_id     TEXT NOT NULL,
            manga_order    INTEGER NOT NULL,
            chapter_number REAL,
            lang           TEXT,
            scanlator      TEXT,
            PRIMARY KEY (source_id, manga_id, chapter_id)
        );
        CREATE TABLE chapter_state (
            source_id TEXT NOT NULL,
            manga_id  TEXT NOT NULL,
            chapter_id TEXT NOT NULL,
            read      INTEGER NOT NULL DEFAULT 0,
            last_read INTEGER,
            PRIMARY KEY (source_id, manga_id, chapter_id)
        );
        """
    )

    series = [
        ("en.weebcentral", "m-01", "Chronicle of Salt", "Author One", "Artist One", "https://example.invalid/m01.jpg"),
        ("en.weebcentral", "m-02", "Paper Lanterns", "Author Two", None, "https://example.invalid/m02.jpg"),
        ("en.weebcentral", "m-03", "Copper Gears", "Author Three", None, "https://example.invalid/m03.jpg"),
        ("multi.mangadex", "m-04", "Skyline Courier", "Author Four", None, "https://example.invalid/m04.jpg"),
        ("multi.mangadex", "m-05", "Rain Observatory", "Author Five", None, "https://example.invalid/m05.jpg"),
        ("multi.mangafire", "m-06", "Clockwork Orchard", "Author Six", None, "https://example.invalid/m06.jpg"),
        ("en.mangak", "m-07", "Harbor Almanac", "Author Seven", None, "https://example.invalid/m07.jpg"),
        ("en.mangak", "m-08", "Tidal Glass", "Author Eight", None, "https://example.invalid/m08.jpg"),
    ]
    for sid, mid, title, author, artist, cover_url in series:
        con.execute("INSERT INTO manga_library (source_id, manga_id) VALUES (?, ?)", (sid, mid))
        con.execute(
            "INSERT INTO manga_informations (source_id, manga_id, title, author, artist, cover_url) VALUES (?,?,?,?,?,?)",
            (sid, mid, title, author, artist, cover_url),
        )

    # Pre-existing imported read history on m-03 with no chapter_informations rows.
    con.execute(
        "INSERT INTO chapter_state (source_id, manga_id, chapter_id, read, last_read) VALUES (?,?,?,?,?)",
        ("en.weebcentral", "m-03", "imp-1", 1, 1700000000),
    )
    con.execute(
        "INSERT INTO chapter_state (source_id, manga_id, chapter_id, read, last_read) VALUES (?,?,?,?,?)",
        ("en.weebcentral", "m-03", "imp-2", 1, 1700000500),
    )
    con.commit()
    con.close()


def insert_chapters(con: sqlite3.Connection, sid: str, mid: str, specs: list) -> None:
    """specs: list of (chapter_id, number, lang, scanlator, read)"""
    for order, (cid, num, lang, scan, read) in enumerate(specs):
        con.execute(
            "INSERT INTO chapter_informations (source_id, manga_id, chapter_id, manga_order, "
            "chapter_number, lang, scanlator) VALUES (?,?,?,?,?,?,?)",
            (sid, mid, cid, order, num, lang, scan),
        )
        if read:
            con.execute(
                "INSERT OR REPLACE INTO chapter_state (source_id, manga_id, chapter_id, read, last_read) "
                "VALUES (?,?,?,1,NULL)",
                (sid, mid, cid),
            )


def insert_details(con: sqlite3.Connection, sid: str, mid: str, status: int) -> None:
    title = con.execute(
        "SELECT title FROM manga_informations WHERE source_id=? AND manga_id=?", (sid, mid)
    ).fetchone()[0]
    con.execute(
        "INSERT INTO manga_details (source_id, id, title, status) VALUES (?,?,?,?)",
        (sid, mid, title, status),
    )


def build_synthetic(db_path: Path, settings_dir: Path, data_dir: Path) -> dict:
    con = sqlite3.connect(db_path)
    a = ("en.weebcentral", "m-01")
    b = ("multi.mangadex", "m-04")
    c = ("en.weebcentral", "m-02")
    d = ("multi.mangafire", "m-06")
    e = ("en.mangak", "m-07")
    untouched = ("en.mangak", "m-08")

    insert_chapters(con, *a, [(f"synA-{n}", n, "en", None, n <= 7) for n in range(1, 11)])
    insert_chapters(
        con,
        *b,
        [(f"synB-en-{n}", n, "en", None, n <= 2) for n in range(1, 6)]
        + [(f"synB-es-{n}", n, "es", None, True) for n in range(1, 6)],
    )
    insert_chapters(
        con,
        *c,
        [(f"synC-A-{n}", n, "en", "GroupA", True) for n in range(1, 5)]
        + [(f"synC-B-{n}", n, "en", "GroupB", n == 1) for n in range(1, 5)]
        + [("synC-none", 5, "en", None, False)],
    )
    con.execute(
        "INSERT OR REPLACE INTO manga_state (source_id, manga_id, preferred_scanlator) VALUES (?,?,?)",
        (*c, "GroupA"),
    )
    insert_chapters(con, *d, [(f"synD-{n}", n, "en", None, True) for n in range(1, 4)])
    insert_chapters(con, *e, [(f"synE-{n}", n, "en", None, True) for n in range(1, 4)])
    insert_details(con, *d, 2)  # Completed
    insert_details(con, *e, 1)  # Ongoing
    con.commit()
    count = con.execute("SELECT COUNT(*) FROM manga_library").fetchone()[0]
    con.close()

    (settings_dir / "rakuyomi_lang.lua").write_text(
        f'return {{ ["{key(*b)}_lang"] = {{ "en" }} }}\n', encoding="utf-8"
    )
    covers = data_dir / "mangashelf" / "covers"
    covers.mkdir(parents=True, exist_ok=True)
    (covers / f"{key(*a)}.jpg").write_bytes(MINIMAL_JPEG)

    def x(pair, total, read):
        return {"source_id": pair[0], "key": key(*pair), "total": total, "read": read, "unread": total - read}

    return {
        "count": count,
        "A": x(a, 10, 7),
        "B": x(b, 5, 2),
        "C": x(c, 5, 4),
        "D": x(d, 3, 3),
        "E": x(e, 3, 3),
        "untouched_key": key(*untouched),
    }


def build_base_expect(db_path: Path) -> dict:
    con = sqlite3.connect(db_path)
    count = con.execute("SELECT COUNT(*) FROM manga_library").fetchone()[0]
    read_sum = con.execute(
        "SELECT COALESCE(SUM(cs.read),0) FROM chapter_state cs JOIN manga_library ml "
        "ON ml.source_id = cs.source_id AND ml.manga_id = cs.manga_id"
    ).fetchone()[0]
    con.close()
    return {"count": count, "read_sum": read_sum}


def run_fixture(name: str) -> int:
    tmp = Path(tempfile.mkdtemp(prefix=f"mangashelf_{name}_"))
    data_dir, settings_dir = tmp / "koreader", tmp / "koreader" / "settings"
    (data_dir / "rakuyomi").mkdir(parents=True)
    settings_dir.mkdir(parents=True)
    db_path = data_dir / "rakuyomi" / "database.db"
    create_base_db(db_path)
    expect = build_synthetic(db_path, settings_dir, data_dir) if name == "synthetic" else build_base_expect(db_path)

    lua = lupa_jit.LuaRuntime(unpack_returned_tuples=True)
    g = lua.globals()

    def py_stat(path):
        try:
            st = os.stat(path)
        except OSError:
            return None
        return ("directory" if os.path.isdir(path) else "file"), st.st_size, int(st.st_mtime)

    def py_listdir(path):
        try:
            return lua.table_from(sorted(os.listdir(path)))
        except OSError:
            return lua.table_from([])

    def to_lua(v):
        if isinstance(v, list):
            return lua.table_from([to_lua(i) for i in v])
        if isinstance(v, dict):
            return lua.table_from({k: to_lua(i) for k, i in v.items()})
        return v

    def py_mkdir(path):
        if len(path) > 2 and path[0] == "/" and path[2] == ":":
            path = path[1:]
        os.makedirs(path, exist_ok=True)
        return True

    def py_sqlite_open(path, mode="ro"):
        target = Path(path).resolve()
        if mode == "ro":
            con = sqlite3.connect(f"{target.as_uri()}?mode=ro", uri=True)
        else:
            con = sqlite3.connect(str(target))

        class Stmt:
            def __init__(self, cur):
                self.cur = cur

            def step(self):
                row = self.cur.fetchone()
                if row is None:
                    return None
                return lua.table_from({i + 1: v for i, v in enumerate(row) if v is not None})

            def close(self):
                self.cur.close()

        class Conn:
            def set_busy_timeout(self, ms):
                con.execute(f"PRAGMA busy_timeout = {int(ms)}")

            def prepare(self, sql):
                return Stmt(con.execute(sql))

            def close(self):
                con.close()

        return Conn()

    g.PY_STAT = py_stat
    g.PY_LISTDIR = py_listdir
    g.PY_MKDIR = py_mkdir
    g.PY_MD5 = lambda s: hashlib.md5(s.encode("utf-8") if isinstance(s, str) else bytes(s)).hexdigest()
    g.PY_JSON = lambda s: to_lua(json.loads(s))
    g.PY_SQLITE_OPEN = py_sqlite_open
    g.DATA_DIR = data_dir.as_posix()
    g.SETTINGS_DIR = settings_dir.as_posix()
    g.PLUGIN_DIR = ROOT.as_posix()
    g.FIXTURE = name
    lua.execute(f"EXPECT = {lua_literal(expect)}")
    lua.execute(f'package.path = "{ROOT.as_posix()}/?.lua;" .. package.path')
    lua.execute(f'dofile("{(ROOT / "tests" / "koreader_stubs.lua").as_posix()}")')
    failures = lua.execute(f'return dofile("{(ROOT / "tests" / "test_mangashelf.lua").as_posix()}")')
    log = data_dir / "mangashelf.log"
    if log.exists():
        print(f"--- {name} proof log ---")
        print(log.read_text(encoding="utf-8").strip())
    shutil.rmtree(tmp, ignore_errors=True)
    return int(failures)


def main() -> int:
    total = sum(run_fixture(name) for name in ("base", "synthetic"))
    print("ALL PASSED" if total == 0 else f"{total} FAILED")
    return total


if __name__ == "__main__":
    sys.exit(main())
