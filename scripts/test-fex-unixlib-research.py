import unittest
from fex_cache_research import FIELDS
from fex_unixlib_research import validate_abi, metadata_roundtrip


class UnixLibResearchTests(unittest.TestCase):
    def test_order_and_signature(self):
        # Synthetic descriptors, not claims about upstream slot numbers or C ABI.
        calls = [("MapFile", "fixture-map"), ("GetPID", "fixture-pid")]
        self.assertTrue(validate_abi(calls, calls))
        for wrong in (calls[::-1], calls[:1], [("MapFile", "different"), calls[1]]):
            with self.assertRaises(ValueError):
                validate_abi(calls, wrong)

    def test_database_miss_on_identity_change(self):
        record = dict.fromkeys(FIELDS, "fixture")
        self.assertTrue(metadata_roundtrip(record, record))
        for key in FIELDS:
            self.assertFalse(metadata_roundtrip(record, dict(record, **{key: "changed"})))


if __name__ == "__main__":
    unittest.main()
