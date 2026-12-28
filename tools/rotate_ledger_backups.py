"""Publish verified ledgerd snapshots and expire managed backups on Linux/macOS."""
import argparse
from contextlib import closing
from datetime import datetime
import fcntl
import os
from pathlib import Path
import re
import shutil
import sqlite3
import time
from uuid import uuid4

RETENTION = 14 * 86400
DAY = re.compile(r"\d{4}-\d{2}-\d{2}(?:-[a-f0-9]{12})?")
UPGRADE = re.compile(r"before-[a-f0-9]{7,40}")
RETIRING = re.compile(r"\.retiring-[a-f0-9]{32}")


def snapshot_time(folder):
    db, blobs = folder / "ledger.db", folder / "blobs"
    if (folder.is_symlink() or db.is_symlink() or blobs.is_symlink()
            or not db.is_file() or not blobs.is_dir() or not db.stat().st_size):
        raise ValueError(f"快照不完整或含目录链接 {folder}")
    return db.stat().st_mtime


def verify(stage):
    snapshot_time(stage)
    db = stage / "ledger.db"
    # Only accept a self-contained, closed SQLite snapshot.
    if {entry.name for entry in stage.iterdir()} != {"ledger.db", "blobs"}:
        raise ValueError("快照含 SQLite 辅助文件或其他额外文件")
    with closing(sqlite3.connect(db.as_uri() + "?mode=ro&immutable=1", uri=True)) as conn:
        if conn.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
            raise ValueError("快照数据库损坏")
        versions = [v for v, in conn.execute("SELECT version FROM schema_migrations ORDER BY version")]
        if not versions or len(versions) > 10 or versions != list(range(1, len(versions) + 1)):
            raise ValueError("快照数据库迁移记录不完整或来自更新版本")
        if len(versions) >= 10:
            conn.execute("SELECT sha256 FROM pending_blob_deletions LIMIT 0")
        for table in ("ledgers", "records", "users"):
            conn.execute(f"SELECT 1 FROM {table} LIMIT 1")
        if conn.execute("PRAGMA foreign_key_check").fetchone():
            raise ValueError("快照数据库存在无效关联")
        for sha, size in conn.execute("SELECT sha256, min(size) FROM ledger_blobs GROUP BY sha256"):
            if not re.fullmatch("[a-f0-9]{64}", sha):
                raise ValueError("图片编号异常")
            parent = stage / "blobs" / sha[:2]
            total = 0
            for name in (sha, sha + ".thumb"):
                path = parent / name
                if parent.is_symlink() or path.is_symlink():
                    raise ValueError("图片目录含链接")
                if path.exists():
                    if not path.is_file() or not path.stat().st_size:
                        raise ValueError("快照图片为空或不是普通文件")
                    total += path.stat().st_size
            if total == 0 or total < size:
                raise ValueError("快照缺少图片或文件截断")


def expired(root, mirror, now):
    daily = root if mirror else root / "daily"
    if daily.is_symlink():
        raise ValueError("拒绝通过目录链接轮换")
    for parent, pattern in [(daily, DAY)] + ([] if mirror else [(root, UPGRADE)]):
        if not parent.exists():
            continue
        for entry in parent.iterdir():
            # A failure during rmtree can leave a partial tree with no database.
            if RETIRING.fullmatch(entry.name) and not entry.is_symlink() and entry.is_dir():
                yield entry
                continue
            if not pattern.fullmatch(entry.name) or entry.is_symlink() or not entry.is_dir():
                continue
            # Leave manual archives and incomplete snapshots for operator review.
            if {p.name for p in entry.iterdir()} != {"ledger.db", "blobs"}:
                continue
            if now - snapshot_time(entry) >= RETENTION:
                yield entry


def rotate(root, mirror=False, publish=False, source_time=None):
    root = Path(root).resolve(strict=True)
    if root == root.parent or (root / "ledger.db").exists():
        raise ValueError("请选择专用备份根目录")
    now = time.time()
    current = root / "current"
    if not publish:
        return [p for p in expired(root, mirror, now) if p != current.resolve()]

    if mirror != (source_time is not None):
        raise ValueError("异地副本须提供源快照时间")
    daily = root if mirror else root / "daily"
    stage = root / ".work/snap" if mirror else root / ".new"
    if daily.is_symlink() or (mirror and stage.parent.is_symlink()):
        raise ValueError("暂存或日常目录不能是链接")
    if current.exists() and not current.is_symlink():
        raise ValueError("请先将旧版 current 实体目录归档")
    verify(stage)
    made = source_time if mirror else snapshot_time(stage)
    if not 0 <= now - made < 2 * 86400:
        raise ValueError("快照时间异常或超过两天未更新")
    if current.exists() and int(snapshot_time(current.resolve())) > int(made):
        raise ValueError("新快照早于当前版本")
    if mirror:
        os.utime(stage / "ledger.db", (made, made))

    daily.mkdir(exist_ok=True)
    # A repeat run on the same day must not remove the previous working copy.
    name = datetime.fromtimestamp(made).strftime("%Y-%m-%d") + "-" + uuid4().hex[:12]
    dest = daily / name
    stage.rename(dest)
    link = root / (".current-" + uuid4().hex)
    try:
        link.symlink_to(dest.relative_to(root))
        os.replace(link, current)
    finally:
        link.unlink(missing_ok=True)

    removed = []
    for folder in list(expired(root, mirror, now)):
        if folder == dest or current.resolve(strict=True) != dest:
            raise RuntimeError("当前备份已变化，停止清理")
        retirement = folder
        if not RETIRING.fullmatch(folder.name):
            retirement = folder.rename(folder.with_name(".retiring-" + uuid4().hex))
        shutil.rmtree(retirement)
        removed.append(folder)
    return removed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--mirror", action="store_true")
    parser.add_argument("--source-time", type=int, help="异地副本在源服务器的生成时间（Unix 秒）")
    parser.add_argument("--publish", action="store_true", help="发布已完成的暂存并清理到期快照，默认只预览")
    args = parser.parse_args()
    if args.publish:
        with (args.root / ".rotation.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            paths = rotate(args.root, args.mirror, True, args.source_time)
    else:
        paths = rotate(args.root, args.mirror)
    for path in paths:
        print("已清理" if args.publish else "预计清理", path)


if __name__ == "__main__":
    main()
