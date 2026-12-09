import tempfile
import unittest
from pathlib import Path
from fex_file_rollback import Rollback, FILES, digest


class RollbackTests(unittest.TestCase):
    def test_restart_and_partial_mutation(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / ".gamebridge-research-fixture").touch()
            for name in FILES:
                (root / name).write_bytes(name.encode())
            expected = Rollback(root).prepare()
            (root / FILES[0]).write_bytes(b"changed")
            (root / FILES[1]).unlink()
            self.assertEqual(Rollback(root).restore(), expected)
            self.assertEqual(Rollback(root).restore(), expected)
            self.assertEqual({name: digest(root / name) for name in FILES}, expected)

    def test_corrupt_backup_refuses_before_restore(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / ".gamebridge-research-fixture").touch()
            for name in FILES:
                (root / name).write_bytes(b"baseline")
            Rollback(root).prepare()
            (root / FILES[0]).write_bytes(b"changed")
            (root / ".rollback" / FILES[1]).write_bytes(b"corrupt")
            with self.assertRaises(ValueError):
                Rollback(root).restore()
            self.assertEqual((root / FILES[0]).read_bytes(), b"changed")

    def test_nonresearch_directory_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            with self.assertRaises(ValueError):
                Rollback(folder)


if __name__ == "__main__":
    unittest.main()
