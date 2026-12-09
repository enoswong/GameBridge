import pathlib
import tempfile
import unittest
from fex_cache_research import FIELDS, identity, read_fixture, PERSISTENT_CACHE_ENABLED


class CacheResearchTests(unittest.TestCase):
    def test_all_identity_fields_invalidate(self):
        record = dict.fromkeys(FIELDS, "original")
        original = identity(record)
        for key in FIELDS:
            self.assertNotEqual(identity(dict(record, **{key: "changed"})), original)
        self.assertEqual(identity(dict(reversed(list(record.items())))), original)
        with self.assertRaises(ValueError):
            identity({})
        self.assertFalse(PERSISTENT_CACHE_ENABLED)

    def test_read_only_unaligned_and_bounds(self):
        with tempfile.TemporaryDirectory() as directory:
            p = pathlib.Path(directory) / "data"
            payload = bytes(range(256)) * 40
            p.write_bytes(payload)
            self.assertEqual(read_fixture(p, 4095, 5), payload[4095:4100])
            for offset, length in ((-1, 1), (0, 0), (len(payload), 1), (1, 1048577)):
                with self.assertRaises(ValueError):
                    read_fixture(p, offset, length)
            link = p.with_name("link")
            link.symlink_to(p)
            with self.assertRaises(OSError):
                read_fixture(link, 0, 1)
            self.assertEqual(p.read_bytes(), payload)


if __name__ == "__main__":
    unittest.main()
