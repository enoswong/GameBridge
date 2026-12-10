import json
import errno
import os
import uuid
from unittest.mock import patch
import select
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from fex_file_rollback import Rollback, FILES, LOCK_NAME, ConcurrentWriterError, digest
import fex_file_rollback as rollback_module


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


    def test_prepare_staging_and_existing_backup(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            expected = self.seed(root)
            before = self.snapshot(root)
            (root / "session.json").write_bytes(b"session")
            self.assertEqual(set(p.name for p in (root / ".rollback").iterdir()),
                             set(FILES) | {"journal.json"})
            self.assertEqual(list(root.glob(rollback_module.PREPARE_PREFIX + "*")), [])
            with self.assertRaises(FileExistsError):
                Rollback(root).prepare()
            self.assertEqual(self.snapshot(root), before)
            self.assertEqual((root / "session.json").read_bytes(), b"session")
            self.assertEqual(Rollback(root).verify(), expected)

    def test_failed_publication_can_retry(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / ".gamebridge-research-fixture").touch()
            for name in FILES:
                (root / name).write_bytes(name.encode())
            with patch.object(rollback_module, "_rename_exclusive",
                              side_effect=OSError(errno.EIO, "injected")):
                with self.assertRaises(OSError):
                    Rollback(root).prepare()
            self.assertFalse((root / ".rollback").exists())
            self.assertEqual(list(root.glob(rollback_module.PREPARE_PREFIX + "*")), [])
            self.assertEqual(Rollback(root).prepare(), Rollback(root).verify())

    def test_partial_copy_failure_can_retry(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / ".gamebridge-research-fixture").touch()
            for name in FILES:
                (root / name).write_bytes(name.encode())
            real_copy = rollback_module.atomic_copy

            def fail_second(source, target, **kwargs):
                if source.name == FILES[1]:
                    raise OSError(errno.EIO, "injected copy failure")
                real_copy(source, target, **kwargs)

            with patch.object(rollback_module, "atomic_copy", side_effect=fail_second):
                with self.assertRaises(OSError):
                    Rollback(root).prepare()
            self.assertFalse((root / ".rollback").exists())
            self.assertEqual(list(root.glob(rollback_module.PREPARE_PREFIX + "*")), [])
            self.assertEqual(Rollback(root).prepare(), Rollback(root).verify())

    def test_exclusive_rename_does_not_replace_existing_directory(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            parent = rollback_module._open_directory(root)
            try:
                (root / "stage").mkdir()
                (root / ".rollback").mkdir()
                with self.assertRaises(FileExistsError):
                    rollback_module._rename_exclusive(parent, "stage", ".rollback")
                self.assertTrue((root / "stage").is_dir())
                self.assertTrue((root / ".rollback").is_dir())
            finally:
                os.close(parent)

    def test_orphan_stage_cleanup_preserves_unsafe_entries(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / ".gamebridge-research-fixture").touch()
            for name in FILES:
                (root / name).write_bytes(name.encode())

            def stage():
                return root / (rollback_module.PREPARE_PREFIX + str(uuid.uuid4()))

            safe, unknown, linked, hardlinked, outer_link = [stage() for _ in range(5)]
            for directory in (safe, unknown, linked, hardlinked):
                directory.mkdir()
                (directory / FILES[0]).write_bytes(b"partial")
            (safe / (rollback_module.WRITE_PREFIX + str(uuid.uuid4()) + ".tmp")).touch()
            (unknown / "unexpected").touch()
            (linked / "journal.json").symlink_to(root / "missing")
            alias = root / "alias"
            alias.write_bytes(b"linked")
            os.link(alias, hardlinked / FILES[1])
            outer_link.symlink_to(unknown, target_is_directory=True)
            expected = Rollback(root).prepare()
            self.assertFalse(safe.exists())
            for directory in (unknown, linked, hardlinked):
                self.assertEqual((directory / FILES[0]).read_bytes(), b"partial")
            self.assertTrue((linked / "journal.json").is_symlink())
            self.assertTrue(outer_link.is_symlink())
            self.assertEqual((hardlinked / FILES[1]).stat().st_nlink, 2)
            for name in FILES:
                self.assertEqual((root / name).read_bytes(), name.encode())
            self.assertTrue((unknown / "unexpected").exists())
            self.assertEqual(Rollback(root).verify(), expected)

    def test_legacy_incomplete_backup_is_never_removed(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / ".gamebridge-research-fixture").touch()
            for name in FILES:
                (root / name).write_bytes(name.encode())
            backup = root / ".rollback"
            backup.mkdir()
            (backup / FILES[0]).write_bytes(b"partial")
            with self.assertRaises(FileExistsError):
                Rollback(root).prepare()
            self.assertEqual((backup / FILES[0]).read_bytes(), b"partial")
            self.assertFalse((backup / "journal.json").exists())

    def test_cleanup_candidate_limit(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / ".gamebridge-research-fixture").touch()
            for name in FILES:
                (root / name).write_bytes(name.encode())
            for _ in range(130):
                (root / (rollback_module.PREPARE_PREFIX + str(uuid.uuid4()))).mkdir()
            Rollback(root).prepare()
            self.assertEqual(len(list(root.glob(rollback_module.PREPARE_PREFIX + "*"))), 2)
            with self.assertRaises(FileExistsError):
                Rollback(root).prepare()
            self.assertEqual(list(root.glob(rollback_module.PREPARE_PREFIX + "*")), [])

    def test_unsupported_exclusive_rename_fails_closed(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / ".gamebridge-research-fixture").touch()
            for name in FILES:
                (root / name).write_bytes(name.encode())
            with patch.object(rollback_module.sys, "platform", "unsupported"):
                with self.assertRaises(OSError) as error:
                    Rollback(root).prepare()
            self.assertEqual(error.exception.errno, errno.ENOTSUP)
            self.assertFalse((root / ".rollback").exists())
            self.assertEqual(list(root.glob(rollback_module.PREPARE_PREFIX + "*")), [])


if __name__ == "__main__":
    unittest.main()
