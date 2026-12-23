#!/usr/bin/env python3
"""Pull and restore the phone's progressive chunk backup (`backup/`).

The app keeps `backup/<table>/<chunk>.sqlite3.gz` plus `manifest.json`; each chunk
holds one 65,536-row rowid range and a version bumped by triggers on every
change. `pull` copies only chunks whose version changed since the last pull, so
a routine pull is the new data, never the whole multi-gigabyte history, and it
works over Wi-Fi. The local copy is always gzip, including chunks an older app
build wrote uncompressed. `restore` rebuilds a SQLite database from the local copy and
checks per-table row counts against the manifest.
"""

from __future__ import annotations

import argparse
import gzip
import json
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

from whoop_config import data_root, setting

DEVICE = setting("WHOOP_DEVICE_ID", "")
BUNDLE = setting("WHOOP_BUNDLE_ID", "com.clintonst.sideload.sleep")
REMOTE = "Library/Application Support/Sleep/backup"
DEFAULT_LOCAL = data_root() / "chunk-backup"


def _devicectl(device: str, *args: str, timeout: int = 300) -> subprocess.CompletedProcess[str]:
    command = [
        "xcrun",
        "devicectl",
        "device",
        *args,
        "--device",
        device,
        "--domain-type",
        "appDataContainer",
    ]
    command += ["--domain-identifier", BUNDLE]
    return subprocess.run(command, capture_output=True, text=True, timeout=timeout, check=False)


def _copy(device: str, remote: str, destination: Path) -> bool:
    destination.parent.mkdir(parents=True, exist_ok=True)
    partial = destination.with_name("." + destination.name + ".partial")
    result = _devicectl(
        device, "copy", "from", "--source", f"{REMOTE}/{remote}", "--destination", str(partial)
    )
    if result.returncode != 0:
        return False
    partial.chmod(0o600)
    partial.replace(destination)
    return True


def _plain(root: Path, key: str) -> Path:
    return root / f"{key}.sqlite3"


def _compressed(root: Path, key: str) -> Path:
    return root / f"{key}.sqlite3.gz"


def compact(root: Path, key: str) -> None:
    """Replaces an uncompressed local chunk once its gzip reads back identical."""
    plain, target = _plain(root, key), _compressed(root, key)
    data = plain.read_bytes()
    partial = target.with_name("." + target.name + ".partial")
    partial.write_bytes(gzip.compress(data, 6, mtime=0))
    if gzip.decompress(partial.read_bytes()) != data:
        partial.unlink()
        raise OSError(f"{key}: compressed copy does not match")
    partial.chmod(0o600)
    partial.replace(target)
    plain.unlink()


def _pull_chunk(device: str, root: Path, key: str, entry: dict[str, Any]) -> bool:
    if entry.get("encoding") != "gzip":
        if not _copy(device, f"{key}.sqlite3", _plain(root, key)):
            return False
        compact(root, key)
        return True
    incoming = root / f"{key}.incoming.gz"
    if not _copy(device, f"{key}.sqlite3.gz", incoming):
        return False
    try:
        with gzip.open(incoming) as stream:
            while stream.read(1 << 20):
                pass
    except (OSError, EOFError):
        incoming.unlink()
        return False
    # First: a leftover older plain copy must never replace the newer gzip.
    _plain(root, key).unlink(missing_ok=True)
    incoming.replace(_compressed(root, key))
    return True


def stored_state(root: Path, key: str) -> dict[str, int]:
    """Version and row count of the chunk actually on disk.

    The app can rewrite a chunk after its manifest was copied, so the pulled file
    may be newer than that manifest. Restore counts must describe the file.
    """
    with tempfile.NamedTemporaryFile(suffix=".sqlite3") as unpacked:
        with gzip.open(_compressed(root, key)) as packed:
            shutil.copyfileobj(packed, unpacked)
        unpacked.flush()
        database = sqlite3.connect(unpacked.name)
        try:
            version = database.execute("SELECT version FROM chunk_meta").fetchone()[0]
            rows = database.execute("SELECT COUNT(*) FROM rows").fetchone()[0]
        finally:
            database.close()
    return {"version": version, "rows": rows}


def changed_chunks(remote: dict[str, Any], local: dict[str, Any] | None, root: Path) -> list[str]:
    """Chunks whose version differs from the last pulled manifest, newest first."""
    old = (local or {}).get("chunks", {})
    keys = [
        key
        for key, entry in remote.get("chunks", {}).items()
        if old.get(key, {}).get("version") != entry["version"]
        or not (_compressed(root, key).exists() or _plain(root, key).exists())
    ]
    return sorted(keys, key=lambda k: (-int(k.rsplit("/", 1)[1]), k))


def pull(device: str, root: Path) -> dict[str, Any]:
    root.mkdir(parents=True, exist_ok=True)
    fresh = root / ".manifest.remote.json"
    if not _copy(device, "manifest.json", fresh):
        sys.exit("phone unreachable or backup not started yet")
    remote = json.loads(fresh.read_text())
    local_path = root / "manifest.json"
    local = json.loads(local_path.read_text()) if local_path.exists() else None
    pulled, failed = [], []
    merged = dict(remote)
    merged["chunks"] = dict((local or {}).get("chunks", {}))
    for key in changed_chunks(remote, local, root):
        if _pull_chunk(device, root, key, remote["chunks"][key]):
            merged["chunks"][key] = {**remote["chunks"][key], **stored_state(root, key)}
            pulled.append(key)
        else:
            failed.append(key)
    for name in remote.get("superseded") or {}:
        target = root / "superseded" / name
        if not target.exists() and not _copy(device, f"superseded/{name}", target):
            failed.append(f"superseded/{name}")
    local_path.write_text(json.dumps(merged, indent=1, sort_keys=True))
    fresh.unlink()
    for key in merged["chunks"]:
        if _plain(root, key).exists():
            compact(root, key)
    return {"pulled": len(pulled), "failed": failed, "phone_pending": remote.get("pending", 0)}


def restore(root: Path, output: Path) -> dict[str, int]:
    """Builds `output` from the chunk copy; returns rows per table."""
    manifest = json.loads((root / "manifest.json").read_text())
    if output.exists():
        sys.exit(f"{output} exists")
    database = sqlite3.connect(output)
    scratch = tempfile.mkdtemp(prefix="whoop-restore-")
    try:
        for sql in manifest["tables"].values():
            database.execute(sql)
        counts: dict[str, int] = {}
        for key in sorted(manifest["chunks"]):
            table = key.rsplit("/", 1)[0]
            source = _plain(root, key)
            if not source.exists():
                source = Path(scratch) / "chunk.sqlite3"
                with gzip.open(_compressed(root, key)) as packed, source.open("wb") as unpacked:
                    shutil.copyfileobj(packed, unpacked)
            database.execute("ATTACH DATABASE ? AS chunk", (str(source),))
            columns = [row[1] for row in database.execute(f'PRAGMA table_info("{table}")')]
            names = ", ".join(f'"{c}"' for c in columns)
            database.execute(
                f'INSERT INTO "{table}"(rowid, {names}) SELECT _rowid, {names} FROM chunk.rows'
            )
            database.commit()
            database.execute("DETACH DATABASE chunk")
            counts[table] = counts.get(table, 0) + manifest["chunks"][key]["rows"]
        for table, expected in counts.items():
            actual = database.execute(f'SELECT COUNT(*) FROM "{table}"').fetchone()[0]
            if actual != expected:
                sys.exit(f"{table}: restored {actual} rows, manifest says {expected}")
        return counts
    finally:
        database.close()
        shutil.rmtree(scratch, ignore_errors=True)


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("pull")
    p.add_argument("--device", default=DEVICE, required=not DEVICE)
    p.add_argument("--root", type=Path, default=DEFAULT_LOCAL)
    r = sub.add_parser("restore")
    r.add_argument("--root", type=Path, default=DEFAULT_LOCAL)
    r.add_argument("output", type=Path)
    args = parser.parse_args()
    if args.command == "pull":
        print(json.dumps(pull(args.device, args.root)))
    else:
        print(json.dumps(restore(args.root, args.output)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
