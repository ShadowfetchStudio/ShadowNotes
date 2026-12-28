#!/usr/bin/env python3
"""Create a disposable historical library and compare its records independently of Store."""

import argparse
import hashlib
import json
from pathlib import Path
import sqlite3
import struct
import zlib

HERE = Path(__file__).resolve().parent
STAMP = 1672531200
VERSION = 4
# Frozen historical SQL. v2 came from 46ce7fe and v3 from 578ca94.
STEPS = (
    "ALTER TABLE agent_clients ADD COLUMN allows_binary INTEGER NOT NULL DEFAULT 0",
    "ALTER TABLE agent_clients ADD COLUMN query_verified INTEGER NOT NULL DEFAULT 0",
)


def key(n):
    return "DA120000-CAFE-4123-BEEF-%012d" % n


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def digest(data):
    return hashlib.sha256(data).hexdigest()


def image():
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    header = struct.pack(">2I5B", 4, 3, 8, 2, 0, 0, 0)
    pixels = b"\0\x33\x69\xab\xff\xee\x33\x22\x22\x33\xff\xaa\x00" * 3
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b"")


def records(case):
    """The manifest is made here before SQLite is opened. No reads from the application."""
    tables = {}

    def row(table, **fields):
        tables.setdefault(table, []).append(fields)

    for n, name, parent in [(1, "Field notes", None), (2, "Private", None), (3, "Observations", 1),
                            (4, "Observations", 2), (5, "Spring", 3), (6, "Winter", 3)]:
        row("notebooks", id=key(n), name=name, parent_id=key(parent) if parent else None,
            created_at=STAMP, modified_at=STAMP, sort_index=n, is_sample=0)
    bodies = {
        11: "Café cafe\u0301 👩🏽‍💻 🍐 原稿の検索 中文笔记",
        12: "تجربة الكتابة من اليمين إلى اليسار • שלום סודי",
        13: "Meadowlark lighthouse reference",
        14: "q" * 99_991 + " terminus",
        15: "Never expose discarded matter",
        16: "Inbox and external files",
    }
    for n, folder, title in [(11, 1, "Morning"), (12, 2, "Morning"), (13, 5, "Spring birds"),
                             (14, 6, "Longhand"), (15, 4, "Discarded"), (16, None, "Inbox"),
                             (17, 3, "Field map")]:
        row("items", id=key(n), kind="board" if n == 17 else "note", notebook_id=key(folder) if folder else None,
            title=title, excerpt=bodies.get(n, "2 cards")[:44], favorite=int(n == 12), pinned=int(n == 11),
            created_at=STAMP+n, modified_at=STAMP+n, revision=n, trashed_at=STAMP+20 if n == 15 else None,
            has_media=int(n in (11, 16)), thumb_attachment_id=key(41) if n == 11 else None)
        if n in bodies:
            block = {"id": key(n+10), "kind": "paragraph", "runs": [{"t": bodies[n], "b": n == 11}]}
            row("blocks", id=block["id"], item_id=key(n), position=0, payload=canonical(block))
    row("tags", id=key(31), name="field")
    row("item_tags", item_id=key(11), tag_id=key(31))
    row("item_tags", item_id=key(13), tag_id=key(31))

    data = image()
    linked = b"A linked original\n"
    files = {"workspace/Objects/%s/%s" % (digest(data)[:2], digest(data)): data, "linked.txt": linked}
    for n, owner, mode, payload, filename, uti, kind in [
        (41, 11, "copied", data, "sample.png", "public.png", "image"),
        (42, 16, "linked", linked, "linked.txt", "public.plain-text", "text")
    ]:
        row("attachments", id=key(n), sha256=digest(payload) if mode == "copied" else None, filename=filename,
            content_type=uti, category=kind, storage=mode, created_at=STAMP, byte_size=len(payload),
            original_path=str(case/"linked.txt") if mode == "linked" else None)
        block = {"id": key(n+2), "kind": "image" if kind == "image" else "file", "attachmentID": key(n)}
        row("blocks", id=block["id"], item_id=key(owner), position=1, payload=canonical(block))
        row("attachment_refs", attachment_id=key(n), item_id=key(owner), owner_id=block["id"])

    for n, x, kind in [(51, -40, "sticky"), (52, 304, "noteRef")]:
        node = dict(id=key(n), kind=kind, x=x, y=100, width=200, height=96, z=n-51)
        if n == 51:
            node["text"] = "Migration map"
        else:
            node["targetItemID"] = key(13)
        row("nodes", id=key(n), item_id=key(17), x=x, y=100, w=200, h=96, z=n-51, payload=canonical(node))
    row("edges", id=key(53), item_id=key(17), from_id=key(51), to_id=key(52), directed=1, label="documents")
    row("links", source_item_id=key(17), owner_id=key(52), target_item_id=key(13))
    # Invalid, inert verifier values. No real client, credential, Keychain or server.
    for n, permission in [(61, "readOnly"), (62, "writeWithApproval")]:
        row("agent_clients", id=key(n), name="Fixture %d" % n, preset="test", permission=permission,
            token_hash="inert", token_salt="inert", created_at=STAMP, off_device=0,
            allows_binary=0, query_verified=0)
    row("agent_grants", client_id=key(61), notebook_id=key(1), item_id=None)
    row("agent_grants", client_id=key(62), notebook_id=key(5), item_id=None)
    row("agent_grants", client_id=key(62), notebook_id=None, item_id=key(16))
    return tables, files, bodies


def seed(case, version, index):
    case.mkdir(mode=0o700, parents=True, exist_ok=False)
    tables, files, bodies = records(case)
    expected = {"tables": tables, "schema": version, "index": index,
                "files": {name: digest(data) for name, data in files.items()}}
    (case/"expected.json").write_text(canonical(expected) + "\n", encoding="utf-8")
    for name, data in files.items():
        (case/name).parent.mkdir(parents=True, exist_ok=True)
        (case/name).write_bytes(data)
    db = sqlite3.connect(case/"workspace"/"ShadowNotes.sqlite")
    try:
        db.executescript((HERE/"Fixtures/v1.sql").read_text())
        for step in STEPS[:version-1]:
            db.execute(step)
        db.execute("PRAGMA user_version=%d" % version)
        db.execute("INSERT INTO meta VALUES ('schema', ?)", (str(version),))
        db.execute("INSERT INTO meta VALUES ('bootstrapped', '1')")
        for name, rows in tables.items():
            for record in rows:
                cols = list(record)
                if name == "agent_clients":
                    if version < 3:
                        cols.remove("query_verified")
                    if version < 2:
                        cols.remove("allows_binary")
                db.execute("INSERT INTO %s (%s) VALUES (%s)" % (name, ",".join(cols), ",".join("?" for _ in cols)),
                           [record[c] for c in cols])
        if index != "empty":
            for i, item in enumerate(tables["items"], 1):
                if item["trashed_at"]:
                    continue
                n = 10 + i
                entry = (8-i if index == "reversed" else i, item["id"], item["title"],
                         bodies.get(n, "Migration map\ndocuments"), "field" if n in (11, 13) else "",
                         {11: "sample.png", 16: "linked.txt"}.get(n, ""))
                db.execute("INSERT INTO search(rowid,item_id,title,body,tags,attachments) VALUES(?,?,?,?,?,?)", entry)
        db.commit()
    finally:
        db.close()
    print("Seeded v%d, %s index, manifest SHA-256 %s" % (version, index, digest((case/"expected.json").read_bytes())))


def check(case, upgraded=True):
    tables, files, _ = records(case)
    expected = json.loads((case/"expected.json").read_text(encoding="utf-8"))
    if expected["tables"] != tables or expected["files"] != {name: digest(data) for name, data in files.items()}:
        raise ValueError("Fixture expectations changed")
    version = VERSION if upgraded else expected["schema"]
    db = sqlite3.connect((case/"workspace"/"ShadowNotes.sqlite").as_uri() + "?mode=ro", uri=True)
    db.row_factory = sqlite3.Row
    try:
        if db.execute("PRAGMA user_version").fetchone()[0] != version or db.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
            raise ValueError("Schema version or integrity mismatch")
        for table, rows in tables.items():
            cols = list(rows[0])
            if table == "agent_clients":
                if version < 3:
                    cols.remove("query_verified")
                if version < 2:
                    cols.remove("allows_binary")
            got = [dict(r) for r in db.execute("SELECT %s FROM %s" % (",".join(cols), table))]
            wanted = [{c: r[c] for c in cols} for r in rows]
            if sorted(got, key=canonical) != sorted(wanted, key=canonical):
                raise ValueError("Changed rows in " + table)
            print("PASS", table, len(rows), digest(canonical(wanted).encode()))
        if upgraded:
            actual = list(db.execute("SELECT rowid,item_id FROM search ORDER BY rowid"))
            wanted = [(i, r["id"]) for i, r in enumerate(tables["items"], 1) if not r["trashed_at"]]
            if [tuple(r) for r in actual] != wanted:
                raise ValueError("FTS has missing, extra or misaligned rows")
            if db.execute("SELECT COUNT(*) FROM meta WHERE key='needs_search_rowid_rebuild'").fetchone()[0] != 0:
                raise ValueError("Migration not complete")
            print("PASS search identity and count", len(actual))
        for path, value in expected["files"].items():
            if value != digest((case/path).read_bytes()):
                raise ValueError("Changed bytes in " + path)
            print("PASS", path, value)
    finally:
        db.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["seed", "check", "check-original"])
    parser.add_argument("case", type=Path)
    parser.add_argument("--version", type=int, choices=[1, 2, 3, 4], default=VERSION)
    parser.add_argument("--index", choices=["empty", "aligned", "reversed"], default="aligned")
    args = parser.parse_args()
    if args.action == "seed":
        seed(args.case.resolve(), args.version, args.index)
    else:
        check(args.case.resolve(), args.action == "check")
