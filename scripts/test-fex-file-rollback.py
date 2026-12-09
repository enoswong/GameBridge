import json
import subprocess
import sys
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

    def test_host_bridge_restart_and_rejection(self):
        script = Path(__file__).with_name("fex_file_rollback.py")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)

            def invoke(operation):
                return subprocess.run(
                    [sys.executable, str(script), operation, str(root)],
                    capture_output=True, text=True, check=False)

            self.assertNotEqual(invoke("restore").returncode, 0)
            marker = root / ".gamebridge-research-fixture"
            marker.touch()
            for name in FILES:
                (root / name).write_bytes(name.encode())
            prepared = invoke("prepare")
            self.assertEqual(prepared.returncode, 0, prepared.stderr)
            expected = json.loads(prepared.stdout)
            (root / FILES[0]).write_bytes(b"changed")
            self.assertNotEqual(invoke("verify").returncode, 0)
            restored = invoke("restore")
            self.assertEqual(restored.returncode, 0, restored.stderr)
            self.assertEqual(json.loads(restored.stdout), expected)
            self.assertEqual(invoke("verify").returncode, 0)
            (root / FILES[0]).write_bytes(b"changed again")
            (root / ".rollback" / FILES[1]).write_bytes(b"corrupt")
            self.assertNotEqual(invoke("restore").returncode, 0)
            self.assertEqual((root / FILES[0]).read_bytes(), b"changed again")
            marker.unlink()
            marker.symlink_to(root / FILES[0])
            self.assertNotEqual(invoke("restore").returncode, 0)

    def test_nonresearch_directory_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            with self.assertRaises(ValueError):
                Rollback(folder)


if __name__ == "__main__":
    unittest.main()
