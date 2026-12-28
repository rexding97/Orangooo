import os
from pathlib import Path
import sqlite3
import tempfile
import time
import unittest
from unittest.mock import patch

from rotate_ledger_backups import rotate


class RotationTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.now = int(time.time())

    def snapshot(self, name, days=0):
        path = self.root / name
        (path / 'blobs').mkdir(parents=True)
        db = path / 'ledger.db'
        conn = sqlite3.connect(db)
        with conn:
            for table in ('users', 'ledgers', 'records'):
                conn.execute(f'CREATE TABLE {table}(id INTEGER)')
            conn.execute('CREATE TABLE schema_migrations(version INTEGER PRIMARY KEY)')
            conn.executemany('INSERT INTO schema_migrations VALUES (?)', [(i,) for i in range(1, 11)])
            conn.execute('CREATE TABLE pending_blob_deletions(sha256 TEXT PRIMARY KEY)')
            conn.execute('CREATE TABLE ledger_blobs(sha256 TEXT, size INTEGER)')
        conn.close()
        stamp = self.now - 86400 * days
        os.utime(db, (stamp, stamp))
        return path

    def test_cloud_age_not_count_and_preview(self):
        old = self.snapshot('daily/2020-01-01', 15)
        current = self.root / 'current'
        current.symlink_to(old)
        before = self.snapshot('before-a0bc123', 14)
        fresh = self.snapshot('before-b0bc123', 13)
        held = self.snapshot('before-0123456', 50)
        (held / 'keep').touch()
        other = self.snapshot('before-manual', 16)
        (self.root / 'before-0123fed').symlink_to(other)
        self.assertEqual(rotate(self.root), [before])
        self.assertTrue(before.exists())
        self.snapshot('.new')
        self.assertCountEqual(rotate(self.root, publish=True), [old, before])
        self.assertTrue((current / 'ledger.db').is_file())
        for path in (fresh, held, other):
            self.assertTrue(path.exists())

    def test_failed_backup_then_success_and_repeated_run(self):
        old = self.snapshot('daily/2020-01-01', 21)
        (self.root / 'current').symlink_to(old)
        for _ in range(2):
            with self.assertRaises(ValueError):
                rotate(self.root, publish=True)
            self.assertTrue(old.exists())
        stage = self.snapshot('.new')
        db = sqlite3.connect(stage / 'ledger.db')
        with db:
            db.execute('INSERT INTO ledger_blobs VALUES (?, 3)', ('a' * 64,))
        db.close()
        with self.assertRaisesRegex(ValueError, '缺少图片'):
            rotate(self.root, publish=True)
        self.assertTrue(old.exists())
        (stage / 'blobs/aa').mkdir()
        (stage / 'blobs/aa' / ('a' * 64)).write_bytes(b'abc')
        self.assertEqual(rotate(self.root, publish=True), [old])
        first = (self.root / 'current').resolve()
        self.snapshot('.new')
        rotate(self.root, publish=True)
        self.assertTrue(first.exists())
        self.assertNotEqual(first, (self.root / 'current').resolve())

    def test_incomplete_stage_never_replaces_or_expires_current(self):
        old = self.snapshot('daily/2020-01-01', 30)
        current = self.root / 'current'
        current.symlink_to(old)
        stage = self.snapshot('.new')
        (stage / 'ledger.db-wal').touch()
        with self.assertRaisesRegex(ValueError, '辅助文件'):
            rotate(self.root, publish=True)
        (stage / 'ledger.db-wal').unlink()
        conn = sqlite3.connect(stage / 'ledger.db')
        self.addCleanup(conn.close)
        sha = 'b' * 64
        with conn:
            conn.execute('INSERT INTO ledger_blobs VALUES (?, 3)', (sha,))
        parent = stage / 'blobs/bb'
        parent.mkdir()
        (parent / sha).touch()
        (parent / (sha + '.thumb')).write_bytes(b'abc')
        with self.assertRaisesRegex(ValueError, '图片为空'):
            rotate(self.root, publish=True)
        with conn:
            conn.execute('DELETE FROM schema_migrations WHERE version=9')
        with self.assertRaisesRegex(ValueError, '迁移记录'):
            rotate(self.root, publish=True)
        with conn:
            conn.execute('INSERT INTO schema_migrations VALUES (9)')
            conn.execute('DROP TABLE pending_blob_deletions')
        with self.assertRaisesRegex(sqlite3.DatabaseError, 'pending_blob_deletions'):
            rotate(self.root, publish=True)
        self.assertEqual(current.resolve(strict=True), old)

    def test_corrupt_or_interrupted_switch_keeps_previous(self):
        old = self.snapshot('daily/2020-01-01', 30)
        current = self.root / 'current'
        current.symlink_to(old)
        stage = self.snapshot('.new')
        (stage / 'ledger.db').write_bytes(b'corrupted snapshot')
        with self.assertRaises(sqlite3.DatabaseError):
            rotate(self.root, publish=True)
        stage.rename(self.root / 'damaged')
        self.snapshot('.new')
        with patch('rotate_ledger_backups.os.replace', side_effect=OSError('disk full')):
            with self.assertRaises(OSError):
                rotate(self.root, publish=True)
        self.assertEqual(current.resolve(strict=True), old)

    def test_mirror_uses_source_timestamp_and_does_not_prune_other_dirs(self):
        old = self.snapshot('2020-01-01', 21)
        other = self.snapshot('before-0123456', 21)
        self.snapshot('.work/snap')
        for invalid in (self.now - 86400 * 3, self.now + 86400):
            with self.assertRaises(ValueError):
                rotate(self.root, True, True, invalid)
            self.assertTrue(old.exists())
        made = self.now - 3600
        self.assertEqual(rotate(self.root, True, True, made), [old])
        self.assertTrue(other.exists())
        self.assertEqual((self.root / 'current/ledger.db').stat().st_mtime, made)
        self.snapshot('.work/snap')
        with self.assertRaises(ValueError):
            rotate(self.root, True, True, made - 300)

    def test_retry_interrupted_expiry_only_after_next_verified_backup(self):
        self.snapshot('before-abc0123', 21)
        self.snapshot('.new')
        with patch('rotate_ledger_backups.shutil.rmtree', side_effect=OSError('busy')):
            with self.assertRaises(OSError):
                rotate(self.root, publish=True)
        pending, = self.root.glob('.retiring-*')
        (pending / 'ledger.db').unlink()
        with self.assertRaises(ValueError):
            rotate(self.root, publish=True)
        self.assertTrue(pending.exists())
        self.snapshot('.new')
        self.assertEqual(rotate(self.root, publish=True), [pending])
        self.assertFalse(pending.exists())

    def test_do_not_follow_directory_links(self):
        other = self.snapshot('other/2020-01-01', 45)
        (self.root / 'daily').symlink_to(other.parent)
        self.snapshot('.new')
        with self.assertRaises(ValueError):
            rotate(self.root, publish=True)
        self.assertTrue(other.exists())


if __name__ == '__main__':
    unittest.main()
