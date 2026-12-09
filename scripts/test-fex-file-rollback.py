import json
import select
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from fex_file_rollback import Rollback, FILES, LOCK_NAME, ConcurrentWriterError, digest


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

    def snapshot(self, root):
        paths = list(FILES) + [".rollback/" + name for name in FILES] + [".rollback/journal.json"]
        return {name: digest(root / name) for name in paths}

    def invoke(self, root, operation):
        script = Path(__file__).with_name("fex_file_rollback.py")
        return subprocess.run([sys.executable, str(script), operation, str(root)],
                              capture_output=True, text=True, timeout=10, check=False)

    def seed(self, root):
        (root / ".gamebridge-research-fixture").touch()
        for name in FILES:
            (root / name).write_bytes(name.encode())
        return Rollback(root).prepare()

    def test_cross_process_lock_and_release(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            expected = self.seed(root)
            (root / FILES[0]).write_bytes(b"changed")
            before = self.snapshot(root)
            helper = (
                "import fcntl, sys\n"
                "with open(sys.argv[1], 'r+b') as lock:\n"
                "    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
                "    print('ready', flush=True)\n"
                "    sys.stdin.read(1)\n"
            )
            with subprocess.Popen([sys.executable, "-c", helper, str(root / LOCK_NAME)],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  text=True) as child:
                try:
                    self.assertTrue(select.select([child.stdout], [], [], 10)[0])
                    self.assertEqual(child.stdout.readline().strip(), "ready")
                    for operation in ("prepare", "restore", "verify"):
                        with self.subTest(operation=operation):
                            result = self.invoke(root, operation)
                            self.assertNotEqual(result.returncode, 0)
                            self.assertIn("concurrent writer", result.stderr)
                            self.assertEqual(self.snapshot(root), before)
                            with self.assertRaises(ConcurrentWriterError):
                                getattr(Rollback(root), operation)()
                            self.assertEqual(self.snapshot(root), before)
                finally:
                    child.stdin.close()
                    child.wait(timeout=10)
                self.assertEqual(child.returncode, 0)
            restored = self.invoke(root, "restore")
            self.assertEqual(restored.returncode, 0, restored.stderr)
            self.assertEqual(json.loads(restored.stdout), expected)
            self.assertEqual(Rollback(root).verify(), expected)
            self.assertEqual({name: digest(root / name) for name in FILES}, expected)
            self.assertTrue((root / LOCK_NAME).is_file())

    def test_linked_lock_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            self.seed(root)
            before = self.snapshot(root)
            lock = root / LOCK_NAME
            lock.unlink()
            lock.symlink_to(root / FILES[0])
            for operation in ("prepare", "restore", "verify"):
                with self.subTest(operation=operation):
                    result = self.invoke(root, operation)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("unsafe lock file", result.stderr)
                    self.assertEqual(self.snapshot(root), before)

    def test_same_process_lock_and_exception_release(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            expected = self.seed(root)
            before = self.snapshot(root)
            with self.assertRaisesRegex(ValueError, "injected"):
                with Rollback(root)._exclusive_lock():
                    for operation in ("prepare", "restore", "verify"):
                        with self.assertRaises(ConcurrentWriterError):
                            getattr(Rollback(root), operation)()
                    self.assertEqual(self.snapshot(root), before)
                    raise ValueError("injected")
            self.assertEqual(Rollback(root).restore(), expected)

    def test_nonresearch_directory_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            with self.assertRaises(ValueError):
                Rollback(folder)


if __name__ == "__main__":
    unittest.main()
