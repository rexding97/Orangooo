import sqlite3
import tempfile
import unittest
from contextlib import closing
from pathlib import Path

from check_ledger import inspect_ledger


class LedgerCheckTest(unittest.TestCase):
    def test_soft_deletes_and_files(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            path = root / 'sample.sqlite'
            with closing(sqlite3.connect(path)) as db:
                db.executescript("""
                    PRAGMA user_version=14;
                    CREATE TABLE bills(id INTEGER PRIMARY KEY, deleted_at INTEGER);
                    CREATE TABLE refunds(bill_id INTEGER REFERENCES bills(id), deleted_at INTEGER);
                    CREATE TABLE savings_goals(id INTEGER PRIMARY KEY, deleted_at INTEGER);
                    CREATE TABLE savings_entries(goal_id INTEGER, deleted_at INTEGER);
                    CREATE TABLE bill_tags(bill_id INTEGER, tag_id INTEGER, deleted_at INTEGER);
                    CREATE TABLE tags(id INTEGER PRIMARY KEY, deleted_at INTEGER);
                    CREATE TABLE attachments(sha256 TEXT, deleted_at INTEGER);
                    INSERT INTO bills VALUES(1, 100);
                    INSERT INTO refunds VALUES(1, NULL), (1, 100);
                    INSERT INTO savings_entries VALUES(1, NULL);
                """)
                db.execute('INSERT INTO attachments VALUES(?, 100)', ('a' * 64,))
                db.commit()
            before = path.read_bytes()
            originals = root / 'originals'
            for char in 'ab':
                shard = originals / (char * 2)
                shard.mkdir(parents=True)
                (shard / (char * 64 + '.jpg')).write_bytes(b'fake')
            report = inspect_ledger(path, originals)
            self.assertTrue(report['integrity_ok'])
            self.assertEqual(report['foreign_key_errors'], 0)
            self.assertEqual(report['refunds_missing_bill_id'], 1)
            self.assertEqual(report['savings_entries_missing_goal_id'], 1)
            self.assertEqual(report['unreferenced_originals'], 1)
            self.assertEqual(report['unreferenced_bytes'], 4)
            self.assertEqual(path.read_bytes(), before)
            self.assertEqual(len(list(originals.glob('*/*.jpg'))), 2)
            Path(str(path) + '-wal').touch()
            with self.assertRaises(ValueError):
                inspect_ledger(path)


if __name__ == '__main__':
    unittest.main()
