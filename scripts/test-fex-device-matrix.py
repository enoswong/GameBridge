import importlib.util
import pathlib
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("matrix", pathlib.Path(__file__).with_name("audit-fex-device-matrix.py"))
matrix = importlib.util.module_from_spec(spec)
spec.loader.exec_module(matrix)


class MatrixTests(unittest.TestCase):
    def test_no_device_is_blocked(self):
        with tempfile.TemporaryDirectory() as folder:
            result = matrix.audit({}, pathlib.Path(folder))
        self.assertEqual(result["status"], "BLOCKED_PHYSICAL_DEVICE")
        self.assertFalse(result["performance_verified"])
        self.assertFalse(result["promotion_authorized"])

    def test_claim_without_logs_is_incomplete(self):
        context = {k: "fixture" for k in matrix.CONTEXT}
        identity = {k: "a" * 64 for k in ("ipa", "xtajit64", "xtajit")}
        data = {"context": context, "source_sha": "a" * 40, "game_exe": "game.exe",
                "identities": {v: identity for v in matrix.VARIANTS},
                "runs": [dict(variant="baseline", phase="cold", context=context,
                              identity=identity, crash=False, hang=False, log="absent.log",
                              **{k: True for k in matrix.CHECKS})]}
        with tempfile.TemporaryDirectory() as folder:
            result = matrix.audit(data, pathlib.Path(folder))
        self.assertEqual(result["status"], "INCOMPLETE_EVIDENCE")
        self.assertEqual(result["counts"]["baseline"]["cold"], 0)
        self.assertFalse(result["promotion_authorized"])

    def test_mixed_context_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            result = matrix.audit({"runs": [{"variant": "both", "phase": "warm",
                                             "context": {"device_model": "different"}}]},
                                  pathlib.Path(folder))
        self.assertIn("run 1: context/identity mismatch", result["errors"])


if __name__ == "__main__":
    unittest.main()
