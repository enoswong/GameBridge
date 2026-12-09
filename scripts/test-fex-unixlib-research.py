import unittest
from fex_cache_research import FIELDS, PERSISTENT_CACHE_ENABLED
from fex_unixlib_research import ABI_CALLS, STRUCTS, validate_abi, parse_source, metadata_roundtrip


class UnixLibResearchTests(unittest.TestCase):
    def test_fixed_contract(self):
        calls = [
            ("SetHardwareTSOControl", 1),
            ("SetKernelUnalignedAtomicControl", 8),
            ("Madvise", 24),
            ("SetVMAName", 24),
            ("GetSHMStatsVMA", 16),
            ("DeleteSHMStatsFile", None),
        ]
        self.assertTrue(validate_abi(calls, calls))
        for wrong in (calls[::-1], calls[:5], [("MapFile", 1)] + calls[1:],
                      [("SetHardwareTSOControl", 8)] + calls[1:],
                      calls[:5] + [("DeleteSHMStatsFile", 0)],
                      [("SetHardwareTSOControl", True)] + calls[1:]):
            with self.subTest(wrong=wrong):
                with self.assertRaises(ValueError):
                    validate_abi(wrong, wrong)
                with self.assertRaises(ValueError):
                    validate_abi(calls, wrong)
        self.assertFalse(PERSISTENT_CACHE_ENABLED)

    def test_source_parser(self):
        # Parser regression input, not a substitute for the pinned checkout CI check.
        names = [name for name, _ in ABI_CALLS]
        header = "enum class FEXUnixLibFunctions : uint32_t {\n" + ",\n".join(names + ["MAX"]) + ",\n};\n"
        header += "\n".join(f"static_assert(sizeof({s}) == {n});"
                            for s, (_, n) in zip(STRUCTS, ABI_CALLS))
        implementation = 'extern "C" const unixlib_entry_t __wine_unix_call_funcs[] = {\n'
        implementation += ",\n".join("FEXUnixLib_" + name + "Handler" for name in names) + ",\n};\n"
        implementation += "static_assert(sizeof(__wine_unix_call_funcs) / sizeof(__wine_unix_call_funcs[0]) == ToUnderlying(FEXUnixLibFunctions::MAX));"
        self.assertEqual(parse_source(header, implementation), list(ABI_CALLS))
        for bad_header, bad_cpp in (
            (header.replace("Madvise,", "Unknown,"), implementation),
            (header.replace("== 24", "== 16"), implementation),
            (header.replace("Madvise,", "Madvise = 8,"), implementation),
            (header, implementation.replace("FEXUnixLib_MadviseHandler,", "")),
            (header, implementation.replace("FEXUnixLib_MadviseHandler", "FEXUnixLib_SetVMANameHandler")),
            (header, implementation.split("static_assert")[0]),
        ):
            with self.assertRaises(ValueError):
                parse_source(bad_header, bad_cpp)

    def test_database_miss_on_identity_change(self):
        record = dict.fromkeys(FIELDS, "fixture")
        self.assertTrue(metadata_roundtrip(record, record))
        for key in FIELDS:
            self.assertFalse(metadata_roundtrip(record, dict(record, **{key: "changed"})))


if __name__ == "__main__":
    unittest.main()
