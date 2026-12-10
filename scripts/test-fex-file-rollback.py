import json
import errno
import os
import stat
import socket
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


    def test_restore_named_temporaries_and_directory_sync(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            expected = self.seed(root)
            for name in FILES:
                (root / ".rollback" / name).chmod(0o755)
                (root / name).write_bytes(b"changed")
                (root / name).chmod(0o600)
            real_replace = os.replace
            real_fsync = os.fsync
            events = []
            temporary_names = []

            def observe_replace(source, target):
                source, target = Path(source), Path(target)
                self.assertEqual(source.parent, root)
                self.assertTrue(rollback_module._matches_uuid(
                    source.name, rollback_module.WRITE_PREFIX, ".tmp"))
                self.assertTrue(source.is_file())
                self.assertEqual(source.stat().st_nlink, 1)
                temporary_names.append(source)
                real_replace(source, target)
                events.append(("replace", target.name))

            def observe_sync(descriptor):
                if stat.S_ISDIR(os.fstat(descriptor).st_mode):
                    info = os.fstat(descriptor)
                    root_info = root.stat()
                    self.assertEqual((info.st_dev, info.st_ino),
                                     (root_info.st_dev, root_info.st_ino))
                    events.append(("directory_sync", None))
                real_fsync(descriptor)

            with patch.object(rollback_module.os, "replace", side_effect=observe_replace), \
                    patch.object(rollback_module.os, "fsync", side_effect=observe_sync):
                self.assertEqual(Rollback(root).restore(), expected)
            self.assertEqual(events, [
                ("replace", FILES[0]), ("directory_sync", None),
                ("replace", FILES[1]), ("directory_sync", None)])
            self.assertEqual(len(set(temporary_names)), 2)
            self.assertFalse(any(path.exists() for path in temporary_names))
            for name in FILES:
                self.assertEqual(stat.S_IMODE((root / name).stat().st_mode), 0o755)
            self.assertEqual(Rollback(root).verify(), expected)

    def test_restore_cleans_only_eligible_write_temporaries(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            expected = self.seed(root)
            before = self.snapshot(root)
            session = root / "session.json"
            session.write_bytes(b"session")
            lock_info = (root / LOCK_NAME).stat()
            removed = []
            preserved = []
            links = []
            directories = []
            for parent in (root, root / ".rollback"):
                def temporary():
                    return parent / (rollback_module.WRITE_PREFIX + str(uuid.uuid4()) + ".tmp")

                orphan = temporary()
                orphan.write_bytes(b"interrupted copy")
                removed.append(orphan)
                malformed = parent / (rollback_module.WRITE_PREFIX + "not-a-uuid.tmp")
                other_session = parent / (".gamebridge-session-" + str(uuid.uuid4()) + ".tmp")
                alias = parent / "unrelated"
                for path in (malformed, other_session, alias):
                    path.write_bytes(b"keep")
                    preserved.append(path)
                hardlink = temporary()
                os.link(alias, hardlink)
                preserved.append(hardlink)
                for destination in (alias, parent / "missing"):
                    link = temporary()
                    link.symlink_to(destination)
                    links.append((link, destination))
                directory = temporary()
                directory.mkdir()
                (directory / "nested").write_bytes(b"keep")
                directories.append(directory)
            for name in FILES:
                (root / name).write_bytes(b"changed")
            self.assertEqual(Rollback(root).restore(), expected)
            self.assertEqual(self.snapshot(root), before)
            self.assertEqual(session.read_bytes(), b"session")
            self.assertEqual((root / LOCK_NAME).stat().st_ino, lock_info.st_ino)
            self.assertTrue((root / ".rollback").is_dir())
            self.assertFalse(any(path.exists() for path in removed))
            for path in preserved:
                self.assertEqual(path.read_bytes(), b"keep")
            for link, destination in links:
                self.assertTrue(link.is_symlink())
                self.assertEqual(os.readlink(link), str(destination))
            for directory in directories:
                self.assertEqual((directory / "nested").read_bytes(), b"keep")
            self.assertEqual(Rollback(root).verify(), expected)

    def test_restore_cleanup_has_independent_directory_limits(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            expected = self.seed(root)
            groups = []
            for parent in (root, root / ".rollback"):
                group = [parent / (rollback_module.WRITE_PREFIX + str(uuid.uuid4()) + ".tmp")
                         for _ in range(130)]
                for path in group:
                    path.touch()
                groups.append(group)
            self.assertEqual(Rollback(root).restore(), expected)
            for group in groups:
                self.assertEqual(sum(path.exists() for path in group), 2)
            self.assertEqual(Rollback(root).restore(), expected)
            self.assertFalse(any(path.exists() for group in groups for path in group))

    def test_restore_directory_sync_failure_retains_published_dll(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            expected = self.seed(root)
            before = self.snapshot(root)
            for name in FILES:
                (root / name).write_bytes(b"changed")
            real_fsync = os.fsync

            def fail_directory_sync(descriptor):
                if stat.S_ISDIR(os.fstat(descriptor).st_mode):
                    raise OSError(errno.EIO, "injected directory sync failure")
                real_fsync(descriptor)

            with patch.object(rollback_module.os, "fsync", side_effect=fail_directory_sync):
                with self.assertRaisesRegex(OSError, "injected directory sync failure"):
                    Rollback(root).restore()
            self.assertEqual(digest(root / FILES[0]), expected[FILES[0]])
            self.assertEqual((root / FILES[1]).read_bytes(), b"changed")
            for path, checksum in before.items():
                if path.startswith(".rollback/"):
                    self.assertEqual(digest(root / path), checksum)
            self.assertEqual(list(root.glob(rollback_module.WRITE_PREFIX + "*")), [])
            self.assertEqual(Rollback(root).restore(), expected)
            self.assertEqual(Rollback(root).verify(), expected)

    def test_restore_validates_backup_before_cleanup(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            self.seed(root)
            orphan = root / (rollback_module.WRITE_PREFIX + str(uuid.uuid4()) + ".tmp")
            orphan.write_bytes(b"keep until validated")
            (root / ".rollback" / FILES[1]).write_bytes(b"corrupt")
            (root / FILES[0]).write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "corrupt backup"):
                Rollback(root).restore()
            self.assertEqual(orphan.read_bytes(), b"keep until validated")
            self.assertEqual((root / FILES[0]).read_bytes(), b"changed")


    def test_prepare_rejects_unsafe_dll_sources_before_staging(self):
        for kind in ("hardlink", "symlink", "directory"):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                (root / ".gamebridge-research-fixture").touch()
                (root / FILES[0]).write_bytes(b"first")
                alias = root / "alias"
                alias.write_bytes(b"second")
                source = root / FILES[1]
                if kind == "hardlink":
                    os.link(alias, source)
                elif kind == "symlink":
                    source.symlink_to(alias)
                else:
                    source.mkdir()
                with patch.object(rollback_module.os, "mkdir", wraps=os.mkdir) as mkdir:
                    with self.assertRaisesRegex(ValueError, "expected regular file with a single hard link"):
                        Rollback(root).prepare()
                    mkdir.assert_not_called()
                self.assertFalse((root / ".rollback").exists())
                self.assertEqual(list(root.glob(rollback_module.PREPARE_PREFIX + "*")), [])
                self.assertEqual((root / FILES[0]).read_bytes(), b"first")
                self.assertEqual(alias.read_bytes(), b"second")
                if kind == "hardlink":
                    self.assertEqual(source.read_bytes(), b"second")
                    self.assertEqual(source.stat().st_ino, alias.stat().st_ino)
                    self.assertEqual(source.stat().st_nlink, 2)
                elif kind == "symlink":
                    self.assertTrue(source.is_symlink())
                else:
                    self.assertTrue(source.is_dir())

    def test_linked_backup_rejects_restore_and_verify_before_cleanup(self):
        for kind in ("hardlink", "symlink", "directory"):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                expected = self.seed(root)
                backup = root / ".rollback"
                source = backup / FILES[1]
                alias = root / "backup-alias"
                if kind == "hardlink":
                    os.link(source, alias)
                else:
                    source.rename(alias)
                    if kind == "symlink":
                        source.symlink_to(alias)
                    else:
                        source.mkdir()
                orphans = []
                for parent in (root, backup):
                    orphan = parent / (rollback_module.WRITE_PREFIX + str(uuid.uuid4()) + ".tmp")
                    orphan.write_bytes(b"keep")
                    orphans.append(orphan)
                # Verify must reject even when the live DLL bytes match the journal.
                with self.assertRaisesRegex(ValueError, "expected regular file with a single hard link"):
                    Rollback(root).verify()
                for name in FILES:
                    (root / name).write_bytes(b"changed-" + name.encode())
                before = {name: (root / name).read_bytes() for name in FILES}
                journal = (backup / "journal.json").read_bytes()
                with self.assertRaisesRegex(ValueError, "expected regular file with a single hard link"):
                    Rollback(root).restore()
                self.assertEqual({name: (root / name).read_bytes() for name in FILES}, before)
                self.assertEqual((backup / "journal.json").read_bytes(), journal)
                self.assertEqual(digest(backup / FILES[0]), expected[FILES[0]])
                self.assertEqual(digest(alias), expected[FILES[1]])
                for orphan in orphans:
                    self.assertEqual(orphan.read_bytes(), b"keep")
                if kind == "hardlink":
                    self.assertEqual(source.stat().st_nlink, 2)
                    self.assertEqual(source.stat().st_ino, alias.stat().st_ino)
                elif kind == "symlink":
                    self.assertTrue(source.is_symlink())
                else:
                    self.assertTrue(source.is_dir())

    def test_restore_replaces_hardlinked_destination_without_mutating_alias(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            expected = self.seed(root)
            target = root / FILES[1]
            target.write_bytes(b"changed")
            alias = root / "live-alias"
            os.link(target, alias)
            self.assertEqual(target.stat().st_nlink, 2)
            self.assertEqual(Rollback(root).restore(), expected)
            self.assertEqual(Rollback(root).verify(), expected)
            self.assertEqual(alias.read_bytes(), b"changed")
            self.assertNotEqual(target.stat().st_ino, alias.stat().st_ino)
            self.assertEqual(target.stat().st_nlink, 1)
            self.assertEqual(alias.stat().st_nlink, 1)

    def test_single_link_dll_sources_remain_supported(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            expected = self.seed(root)
            for parent in (root, root / ".rollback"):
                for name in FILES:
                    self.assertEqual((parent / name).stat().st_nlink, 1)
            self.assertEqual(Rollback(root).verify(), expected)
            for name in FILES:
                (root / name).write_bytes(b"changed")
            self.assertEqual(Rollback(root).restore(), expected)
            self.assertEqual(Rollback(root).verify(), expected)


    def test_prepare_cleans_root_write_orphan_before_publication(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            orphan = root / (rollback_module.WRITE_PREFIX + str(uuid.uuid4()) + ".tmp")
            orphan.write_bytes(b"interrupted")
            expected = self.seed(root)
            self.assertFalse(orphan.exists())
            self.assertEqual(Rollback(root).verify(), expected)
            self.assertEqual(list(root.glob(rollback_module.PREPARE_PREFIX + "*")), [])

    def test_prepare_existing_backup_cleans_both_directories_without_overwrite(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            expected = self.seed(root)
            before = self.snapshot(root)
            backup = root / ".rollback"
            backup_inode = backup.stat().st_ino
            orphans = []
            for parent in (root, backup):
                orphan = parent / (rollback_module.WRITE_PREFIX + str(uuid.uuid4()) + ".tmp")
                orphan.write_bytes(b"interrupted")
                orphans.append(orphan)
            with self.assertRaisesRegex(FileExistsError, "backup already exists"):
                Rollback(root).prepare()
            self.assertFalse(any(path.exists() for path in orphans))
            self.assertEqual(self.snapshot(root), before)
            self.assertEqual(backup.stat().st_ino, backup_inode)
            self.assertEqual(Rollback(root).verify(), expected)

    def test_prepare_does_not_follow_linked_or_open_nondirectory_backup(self):
        for kind in ("symlink", "file"):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as folder:
                base = Path(folder)
                root, outside = base / "fixture", base / "outside"
                root.mkdir()
                outside.mkdir()
                (root / ".gamebridge-research-fixture").touch()
                for name in FILES:
                    (root / name).write_bytes(name.encode())
                name = rollback_module.WRITE_PREFIX + str(uuid.uuid4()) + ".tmp"
                orphan = outside / name
                orphan.write_bytes(b"outside")
                (root / name).write_bytes(b"interrupted")
                backup = root / ".rollback"
                if kind == "symlink":
                    backup.symlink_to(outside, target_is_directory=True)
                else:
                    backup.write_bytes(b"not a directory")
                with patch.object(rollback_module, "_open_directory",
                                  wraps=rollback_module._open_directory) as opened:
                    with self.assertRaisesRegex(FileExistsError, "backup already exists"):
                        Rollback(root).prepare()
                    self.assertFalse(any(call.args[0] == ".rollback" for call in opened.call_args_list))
                self.assertFalse((root / name).exists())
                self.assertEqual(orphan.read_bytes(), b"outside")
                if kind == "symlink":
                    self.assertTrue(backup.is_symlink())
                    self.assertEqual(os.readlink(backup), str(outside))
                else:
                    self.assertEqual(backup.read_bytes(), b"not a directory")
                for name in FILES:
                    self.assertEqual((root / name).read_bytes(), name.encode())

    def test_prepare_cleanup_preserves_ineligible_entries_and_has_independent_limits(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            self.seed(root)
            before = self.snapshot(root)
            lock_inode = (root / LOCK_NAME).stat().st_ino
            session = root / "session.json"
            session.write_bytes(b"session")
            groups, kept, links = [], [], []
            for parent in (root, root / ".rollback"):
                def temporary():
                    return parent / (rollback_module.WRITE_PREFIX + str(uuid.uuid4()) + ".tmp")

                group = [temporary() for _ in range(130)]
                for path in group:
                    path.touch()
                groups.append(group)
                alias = parent / "alias"
                malformed = parent / (rollback_module.WRITE_PREFIX + "not-a-uuid.tmp")
                session_temp = parent / (".gamebridge-session-" + str(uuid.uuid4()) + ".tmp")
                legacy = parent / "tmpABCDEF"
                for path in (alias, malformed, session_temp, legacy):
                    path.write_bytes(b"keep")
                    kept.append(path)
                hardlink = temporary()
                os.link(alias, hardlink)
                kept.append(hardlink)
                link = temporary()
                link.symlink_to(alias)
                links.append((link, alias))
                directory = temporary()
                directory.mkdir()
                nested = directory / "nested"
                nested.write_bytes(b"keep")
                kept.append(nested)
            for remaining in (2, 0):
                with self.assertRaisesRegex(FileExistsError, "backup already exists"):
                    Rollback(root).prepare()
                for group in groups:
                    self.assertEqual(sum(path.exists() for path in group), remaining)
            for path in kept:
                self.assertEqual(path.read_bytes(), b"keep")
            for link, alias in links:
                self.assertTrue(link.is_symlink())
                self.assertEqual(os.readlink(link), str(alias))
            self.assertEqual(self.snapshot(root), before)
            self.assertEqual(session.read_bytes(), b"session")
            self.assertEqual((root / LOCK_NAME).stat().st_ino, lock_inode)

    def test_prepare_cleanup_syncs_before_existing_backup_rejection(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            self.seed(root)
            parents = (root, root / ".rollback")
            for parent in parents:
                (parent / (rollback_module.WRITE_PREFIX + str(uuid.uuid4()) + ".tmp")).touch()
            real_fsync = os.fsync
            synced = []

            def observe_sync(descriptor):
                info = os.fstat(descriptor)
                synced.append((info.st_dev, info.st_ino))
                real_fsync(descriptor)

            with patch.object(rollback_module.os, "fsync", side_effect=observe_sync):
                with self.assertRaisesRegex(FileExistsError, "backup already exists"):
                    Rollback(root).prepare()
            self.assertEqual(synced, [(parent.stat().st_dev, parent.stat().st_ino)
                                      for parent in parents])


    def test_restore_rejects_nonregular_destinations_before_any_change(self):
        for index, kind in ((0, "directory"), (1, "directory"),
                            (1, "fifo"), (1, "socket"), (1, "symlink"),
                            (1, "dangling symlink")):
            with self.subTest(index=index, kind=kind), tempfile.TemporaryDirectory(dir="/tmp") as folder:
                root = Path(folder)
                self.seed(root)
                backup = root / ".rollback"
                backup_before = {name: (backup / name).read_bytes()
                                 for name in (*FILES, "journal.json")}
                for name in FILES:
                    (root / name).write_bytes(b"changed-" + name.encode())
                target = root / FILES[index]
                other = root / FILES[1 - index]
                other_before = other.read_bytes()
                other_inode = other.stat().st_ino
                target.unlink()
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as endpoint:
                    if kind == "directory":
                        target.mkdir()
                        (target / "sentinel").write_bytes(b"keep directory")
                    elif kind == "fifo":
                        os.mkfifo(target)
                    elif kind == "socket":
                        # The short /tmp fixture avoids Darwin sockaddr_un path limits.
                        endpoint.bind(str(target))
                    elif kind == "symlink":
                        target.symlink_to(other)
                    else:
                        target.symlink_to(root / "missing")
                    target_before = target.lstat()
                    orphans = []
                    for parent in (root, backup):
                        orphan = parent / (rollback_module.WRITE_PREFIX + str(uuid.uuid4()) + ".tmp")
                        orphan.write_bytes(b"keep orphan")
                        orphans.append(orphan)
                    message = "linked destination" if "symlink" in kind else "expected regular destination"
                    with patch.object(rollback_module, "atomic_copy",
                                      wraps=rollback_module.atomic_copy) as copy:
                        with self.assertRaisesRegex(ValueError, message):
                            Rollback(root).restore()
                        copy.assert_not_called()
                    self.assertEqual(other.read_bytes(), other_before)
                    self.assertEqual(other.stat().st_ino, other_inode)
                    target_after = target.lstat()
                    self.assertEqual((target_after.st_dev, target_after.st_ino, target_after.st_mode),
                                     (target_before.st_dev, target_before.st_ino, target_before.st_mode))
                    if kind == "directory":
                        self.assertEqual((target / "sentinel").read_bytes(), b"keep directory")
                    if kind == "fifo":
                        self.assertTrue(stat.S_ISFIFO(target_after.st_mode))
                    if kind == "socket":
                        self.assertTrue(stat.S_ISSOCK(target_after.st_mode))
                    self.assertEqual({name: (backup / name).read_bytes()
                                      for name in (*FILES, "journal.json")}, backup_before)
                    for orphan in orphans:
                        self.assertEqual(orphan.read_bytes(), b"keep orphan")

    def test_restore_recreates_missing_destinations(self):
        for index in range(len(FILES)):
            with self.subTest(index=index), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                expected = self.seed(root)
                (root / FILES[index]).unlink()
                (root / FILES[1 - index]).write_bytes(b"changed")
                self.assertEqual(Rollback(root).restore(), expected)
                self.assertEqual(Rollback(root).verify(), expected)
                for name in FILES:
                    self.assertEqual((root / name).read_bytes(), name.encode())


    def test_restore_and_verify_reject_nonregular_journal_without_opening(self):
        for kind in ("directory", "fifo", "socket", "symlink", "dangling symlink", "missing"):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory(dir="/tmp") as folder:
                root = Path(folder)
                self.seed(root)
                backup = root / ".rollback"
                journal = backup / "journal.json"
                journal_bytes = journal.read_bytes()
                journal.unlink()
                alias = root / "journal-alias"
                alias.write_bytes(journal_bytes)
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as endpoint:
                    if kind == "directory":
                        journal.mkdir()
                        (journal / "sentinel").write_bytes(b"keep")
                    elif kind == "fifo":
                        os.mkfifo(journal)
                    elif kind == "socket":
                        endpoint.bind(str(journal))
                    elif kind == "symlink":
                        journal.symlink_to(alias)
                    elif kind == "dangling symlink":
                        journal.symlink_to(root / "missing")
                    before = None if kind == "missing" else journal.lstat()
                    for name in FILES:
                        (root / name).write_bytes(b"changed-" + name.encode())
                    paths = [root / name for name in FILES] + [backup / name for name in FILES]
                    snapshot = {path: (path.read_bytes(), path.stat().st_ino) for path in paths}
                    orphans = []
                    for parent in (root, backup):
                        orphan = parent / (rollback_module.WRITE_PREFIX + str(uuid.uuid4()) + ".tmp")
                        orphan.write_bytes(b"keep orphan")
                        orphans.append(orphan)
                    message = ("linked journal" if "symlink" in kind
                               else "expected regular journal")
                    # The existing subprocess helper has a 10-second timeout.
                    # A blocked FIFO fails the test rather than hanging the suite.
                    for operation in ("restore", "verify"):
                        with self.subTest(operation=operation):
                            result = self.invoke(root, operation)
                            self.assertNotEqual(result.returncode, 0)
                            if kind == "missing":
                                self.assertIn("FileNotFoundError", result.stderr)
                            else:
                                self.assertIn("ValueError: " + message, result.stderr)
                            self.assertEqual({path: (path.read_bytes(), path.stat().st_ino)
                                              for path in paths}, snapshot)
                            for orphan in orphans:
                                self.assertEqual(orphan.read_bytes(), b"keep orphan")
                            if before is None:
                                self.assertFalse(journal.exists())
                            else:
                                after = journal.lstat()
                                self.assertEqual((after.st_dev, after.st_ino, after.st_mode),
                                                 (before.st_dev, before.st_ino, before.st_mode))
                    if kind == "directory":
                        self.assertEqual((journal / "sentinel").read_bytes(), b"keep")
                    self.assertEqual(alias.read_bytes(), journal_bytes)

    def test_restore_and_verify_accept_hardlinked_regular_journal(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            expected = self.seed(root)
            journal = root / ".rollback" / "journal.json"
            alias = root / "journal-alias"
            os.link(journal, alias)
            before = journal.read_bytes()
            self.assertEqual(journal.stat().st_nlink, 2)
            self.assertEqual(Rollback(root).verify(), expected)
            for name in FILES:
                (root / name).write_bytes(b"changed")
            self.assertEqual(Rollback(root).restore(), expected)
            self.assertEqual(Rollback(root).verify(), expected)
            self.assertEqual(journal.read_bytes(), before)
            self.assertEqual(alias.read_bytes(), before)
            self.assertEqual(journal.stat().st_ino, alias.stat().st_ino)
            self.assertEqual(journal.stat().st_nlink, 2)


if __name__ == "__main__":
    unittest.main()
