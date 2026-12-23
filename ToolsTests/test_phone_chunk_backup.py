from __future__ import annotations

import gzip
import json
import sqlite3
from pathlib import Path

import phone_chunk_backup
import pytest
from phone_chunk_backup import changed_chunks, compact, pull, restore

SCHEMA = "CREATE TABLE t (id TEXT PRIMARY KEY, value INTEGER)"


def _chunk(path: Path, rows: list[tuple[int, str, int]], version: int = 1) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    database = sqlite3.connect(path)
    database.execute("CREATE TABLE rows (_rowid INTEGER, id TEXT, value INTEGER)")
    database.execute("CREATE TABLE chunk_meta (version INTEGER)")
    database.execute("INSERT INTO chunk_meta VALUES (?)", (version,))
    database.executemany("INSERT INTO rows VALUES (?, ?, ?)", rows)
    database.commit()
    database.close()


def test_only_changed_or_missing_chunks_are_pulled_newest_first(tmp_path: Path) -> None:
    _chunk(tmp_path / "t/0.sqlite3", [])
    remote = {"chunks": {"t/0": {"version": 1}, "t/1": {"version": 3}, "t/2": {"version": 1}}}
    local = {"chunks": {"t/0": {"version": 1}, "t/1": {"version": 2}}}
    assert changed_chunks(remote, local, tmp_path) == ["t/2", "t/1"]


def test_restore_rebuilds_rows_and_checks_counts(tmp_path: Path) -> None:
    _chunk(tmp_path / "t/0.sqlite3", [(1, "a", 1), (2, "b", 2)])
    _chunk(tmp_path / "t/1.sqlite3", [(65537, "c", 3)])
    manifest = {
        "tables": {"t": SCHEMA},
        "chunks": {"t/0": {"version": 1, "rows": 2}, "t/1": {"version": 1, "rows": 1}},
    }
    (tmp_path / "manifest.json").write_text(json.dumps(manifest))
    output = tmp_path / "restored.sqlite3"
    assert restore(tmp_path, output) == {"t": 3}
    database = sqlite3.connect(output)
    assert database.execute("SELECT rowid, id FROM t ORDER BY rowid").fetchall() == [
        (1, "a"),
        (2, "b"),
        (65537, "c"),
    ]
    database.close()


def test_pull_accepts_both_encodings_and_keeps_only_gzip(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    phone, root = tmp_path / "phone", tmp_path / "mac"
    _chunk(phone / "t/0.sqlite3", [(1, "a", 1)])
    _chunk(phone / "t/1.sqlite3", [(65537, "b", 2)])
    compact(phone, "t/1")
    (phone / "superseded").mkdir()
    (phone / "superseded/old.sqlite3.gz").write_bytes(gzip.compress(b"rows"))
    manifest = {
        "tables": {"t": SCHEMA},
        "superseded": {"old.sqlite3.gz": 1},
        "chunks": {
            "t/0": {"version": 1, "rows": 1},
            "t/1": {"version": 1, "rows": 1, "encoding": "gzip"},
        },
    }
    (phone / "manifest.json").write_text(json.dumps(manifest))
    # An untouched chunk from an earlier pull is still uncompressed here.
    _chunk(root / "t/1.sqlite3", [(65537, "stale", 0)])

    def copy(_device: str, remote: str, destination: Path) -> bool:
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes((phone / remote).read_bytes())
        return True

    monkeypatch.setattr(phone_chunk_backup, "_copy", copy)
    assert pull("device", root) == {"pulled": 2, "failed": [], "phone_pending": 0}
    assert sorted(p.name for p in (root / "t").iterdir()) == ["0.sqlite3.gz", "1.sqlite3.gz"]
    assert (root / "superseded/old.sqlite3.gz").exists()
    assert pull("device", root)["pulled"] == 0
    output = tmp_path / "restored.sqlite3"
    assert restore(root, output) == {"t": 2}
    database = sqlite3.connect(output)
    assert database.execute("SELECT id FROM t ORDER BY rowid").fetchall() == [("a",), ("b",)]
    database.close()


def test_chunk_rewritten_during_a_pull_still_restores(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    phone, root = tmp_path / "phone", tmp_path / "mac"
    _chunk(phone / "t/0.sqlite3", [(1, "a", 1), (2, "b", 2)], version=2)
    compact(phone, "t/0")
    # The manifest was copied just before the app added the second row.
    manifest = {
        "tables": {"t": SCHEMA},
        "chunks": {"t/0": {"version": 1, "rows": 1, "encoding": "gzip"}},
    }
    (phone / "manifest.json").write_text(json.dumps(manifest))

    def copy(_device: str, remote: str, destination: Path) -> bool:
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes((phone / remote).read_bytes())
        return True

    monkeypatch.setattr(phone_chunk_backup, "_copy", copy)
    assert pull("device", root)["pulled"] == 1
    assert restore(root, tmp_path / "restored.sqlite3") == {"t": 2}


def test_damaged_gzip_is_not_accepted(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    def copy(_device: str, remote: str, destination: Path) -> bool:
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(
            json.dumps(
                {"tables": {}, "chunks": {"t/0": {"version": 1, "encoding": "gzip"}}}
            ).encode()
            if remote == "manifest.json"
            else gzip.compress(b"rows" * 100)[:-9]
        )
        return True

    monkeypatch.setattr(phone_chunk_backup, "_copy", copy)
    assert pull("device", tmp_path)["failed"] == ["t/0"]
    assert not (tmp_path / "t/0.sqlite3.gz").exists()
