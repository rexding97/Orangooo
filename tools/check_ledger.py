"""Inspect a standalone app database copy and optionally its media/originals directory."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import sqlite3
import sys
from contextlib import closing


def inspect_ledger(database: Path, originals: Path | None = None) -> dict:
    """Only inspect a closed, checkpointed snapshot, never a live SQLite database."""
    path = database.resolve(strict=True)
    if any(Path(str(path) + suffix).exists() for suffix in ('-wal', '-journal')):
        raise ValueError("请先制作完整、已合并日志的独立数据库副本")
    with closing(sqlite3.connect(path.as_uri() + '?mode=ro&immutable=1', uri=True)) as db:
        db.execute('PRAGMA query_only = ON')
        db.execute('PRAGMA trusted_schema = OFF')
        if db.execute('PRAGMA user_version').fetchone()[0] != 14:
            raise ValueError("只支持客户端 v14 数据库副本")
        result = {
            'integrity_ok': db.execute('PRAGMA integrity_check').fetchall() == [('ok',)],
            'foreign_key_errors': sum(1 for _ in db.execute('PRAGMA foreign_key_check')),
        }
        for child, column, parent in (
            ('refunds', 'bill_id', 'bills'),
            ('savings_entries', 'goal_id', 'savings_goals'),
            ('bill_tags', 'bill_id', 'bills'),
            ('bill_tags', 'tag_id', 'tags'),
        ):
            # SQL identifiers come exclusively from the fixed list above.
            result[f'{child}_missing_{column}'] = db.execute(f"""
                SELECT count(*) FROM {child} c LEFT JOIN {parent} p ON c.{column}=p.id
                WHERE c.deleted_at IS NULL AND (p.id IS NULL OR p.deleted_at IS NOT NULL)
            """).fetchone()[0]
        if originals is not None:
            if not originals.is_dir() or originals.is_symlink():
                raise ValueError("请指定副本的 media/originals 目录")
            # Include deleted rows too. A file may still be needed for undo or sync.
            referenced = {row[0] for row in db.execute('SELECT DISTINCT sha256 FROM attachments')}
            count = size = 0
            for shard in originals.iterdir():
                if shard.is_symlink() or not shard.is_dir():
                    continue
                for file in shard.iterdir():
                    digest = file.stem
                    if (len(digest) != 64 or shard.name != digest[:2] or
                            any(c not in '0123456789abcdef' for c in digest) or
                            digest in referenced or file.is_symlink() or not file.is_file()):
                        continue
                    count += 1
                    size += file.stat().st_size
            result.update(unreferenced_originals=count, unreferenced_bytes=size)
        return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('database', type=Path)
    parser.add_argument('--originals', type=Path)
    args = parser.parse_args()
    try:
        report = inspect_ledger(args.database, args.originals)
    except (OSError, sqlite3.Error, ValueError) as error:
        print(f'无法完成检查 ({type(error).__name__})，请核对副本版本、目录与日志状态', file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2))
    return int(not report['integrity_ok'] or report['foreign_key_errors'] > 0
               or any(v for k, v in report.items() if '_missing_' in k))


if __name__ == '__main__':
    sys.exit(main())
