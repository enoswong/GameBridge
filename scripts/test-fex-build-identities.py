import importlib.util
import json
import pathlib
import unittest

spec = importlib.util.spec_from_file_location("identity", pathlib.Path(__file__).with_name("audit-fex-build-identities.py"))
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


def fixture():
    return [dict(variant=v, source_sha="a"*40,
                 fex_revision="1dc6ed4932bd231df1c53dd7b8043ffdee0ac34a",
                 toolchain="Xcode 27.1 / iPhoneOS 27.1 / arm64",
                 ipa=f"{i+1:064x}", xtajit64=f"{i+10:064x}", xtajit=f"{i+20:064x}",
                 protect_header=str(p)*64, guard_header=str(g)*64)
            for i, (v, (p, g)) in enumerate(audit.VARIANTS.items())]


class IdentityTests(unittest.TestCase):
    def test_recorded_native_build(self):
        path = pathlib.Path(__file__).resolve().parents[1] / "mobile/fex-experiments/build-identities-48264379782.json"
        rows = json.loads(path.read_text())
        self.assertEqual(audit.verify(rows)["status"], "DISTINCT_IDENTITIES")
        self.assertEqual({r["run_id"] for r in rows}, {48264379782})

    def test_distinct(self):
        self.assertEqual(audit.verify(fixture())["status"], "DISTINCT_IDENTITIES")

    def test_reject_wrong_variant(self):
        rows = fixture()
        rows[1]["guard_header"] = "1"*64
        with self.assertRaises(ValueError):
            audit.verify(rows)

    def test_reject_reused_module(self):
        rows = fixture()
        rows[2]["xtajit"] = rows[0]["xtajit"]
        with self.assertRaises(ValueError):
            audit.verify(rows)

    def test_reject_mixed_source(self):
        rows = fixture()
        rows[0]["source_sha"] = "b"*40
        with self.assertRaises(ValueError):
            audit.verify(rows)


if __name__ == "__main__":
    unittest.main()
