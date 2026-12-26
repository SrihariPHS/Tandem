import tempfile
from pathlib import Path
from unittest import TestCase, mock

import fleet
import install


class Updates(TestCase):
    def test_version(self):
        self.assertLess(install.version('2.1.9'), install.version('2.1.10'))
        for value in ['2.1.1-preview', '2.0', '2.0.1/../../bin']:
            with self.assertRaises(ValueError):
                install.version(value)

    def test_busy(self):
        clear = {'sessions': [], 'requests': []}
        for key in ['sessions', 'requests', 'code']:
            self.assertFalse(install.idle(dict(clear, **{key: [1]}), ''))
        self.assertTrue(install.idle(clear, '127.0.0.1:111->127.0.0.1:48800 (ESTABLISHED)'))
        self.assertTrue(install.idle(clear, ' 127.0.0.1:48800 users:'))
        self.assertFalse(install.idle(clear, '100.70.2.1:60423->100.70.2.2:48800 (ESTABLISHED)'))
        self.assertFalse(install.idle(clear, ' 100.70.2.2:48800 users:'))

    def test_reject_unpublished_or_modified(self):
        with tempfile.TemporaryDirectory() as d:
            folder = Path(d)
            (folder / 'assets').mkdir()
            asset = folder / 'assets/test'
            asset.write_bytes(b'one')
            hashes = {'test': 'sha256:' + install.sha(asset)}
            self.assertEqual(fleet.verified_file(folder, hashes, 'test'), asset)
            asset.write_bytes(b'two')
            with self.assertRaises(ValueError):
                fleet.verified_file(folder, hashes, 'test')

    def test_swap_and_rollback(self):
        for broken in [True, False]:
            with tempfile.TemporaryDirectory() as d:
                old, new, backup = (Path(d) / name for name in ('app', 'new', 'backup'))
                old.write_bytes(b'old')
                new.write_bytes(b'new')
                with mock.patch.object(install, 'APP', old), mock.patch.object(install, 'stop'), \
                     mock.patch.object(install, 'pid', return_value=1), mock.patch.object(install, 'start') as start:
                    if broken:
                        start.side_effect = [TimeoutError(), None]
                        with self.assertRaises(TimeoutError):
                            install.replace(new, backup, 1)
                        self.assertEqual(start.call_count, 2)
                        self.assertEqual(old.read_bytes(), b'old')
                    else:
                        install.replace(new, backup, 1)
                        self.assertEqual(backup.read_bytes(), b'old')
                        self.assertEqual(old.read_bytes(), b'new')

    def test_already_current(self):
        with mock.patch.object(fleet, 'mac_version', return_value='2.0.3'):
            self.assertEqual(fleet.desktop('local', None, None, {}, '2.0.2', False), 'current')
