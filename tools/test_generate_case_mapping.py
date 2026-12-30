"""Parser regressions using minimal UCD records, not database simulations."""

import gzip
import hashlib
import unittest
from pathlib import Path
from unittest.mock import patch

import generate_case_mapping as generator


class CaseTablesTest(unittest.TestCase):
    def test_pinned_ucd_integrity(self):
        root = Path(__file__).resolve().parent.parent
        manifest = root / "tools/ucd-15.1.0/SHA256SUMS"
        entries = manifest.read_text(encoding="utf-8").splitlines()
        self.assertEqual(len(entries), 3)
        for entry in entries:
            expected, relative = entry.split()
            with self.subTest(source=relative):
                compressed = Path(str(root / relative) + ".gz")
                raw = gzip.decompress(compressed.read_bytes())
                self.assertEqual(hashlib.sha256(raw).hexdigest(), expected)
                self.assertEqual(generator.source_text(root / relative), raw.decode("utf-8"))

    def test_compressed_checksum_mismatch(self):
        root = Path(__file__).resolve().parent / "ucd-15.1.0"
        original = gzip.decompress
        with (
            patch.object(gzip, "decompress", lambda data: original(data) + b"\n"),
            self.assertRaisesRegex(ValueError, "UCD checksum mismatch"),
        ):
            generator.source_text(root / "UnicodeData.txt")

    def test_mapping_and_property_ranges(self):
        row = [
            "01C5",
            "LATIN CAPITAL LETTER D WITH SMALL LETTER Z WITH CARON",
            "Lt",
            "0",
            "L",
            "",
            "",
            "",
            "",
            "N",
            "",
            "",
            "01C4",
            "01C6",
            "01C5",
        ]
        sources = {
            "UnicodeData.txt": ";".join(row),
            "SpecialCasing.txt": "00DF; 00DF; 0053 0073; 0053 0053; # expansion\n0049; 0131; 0049; 0049; tr; # excluded\n03A3; 03C2; 03A3; 03A3; Final_Sigma;",
            "DerivedCoreProperties.txt": "0041..005A ; Cased # letters\n0027 ; Case_Ignorable # apostrophe\n1234 ; Other_Property # Cased is only a comment",
        }
        with patch.object(Path, "read_text", lambda path, **kw: sources[path.name]):
            upper, lower, props = generator.load(Path("ucd"))
            self.assertEqual(upper[0x1C5], (0x1C4,))
            self.assertEqual(lower[0x1C5], (0x1C6,))
            self.assertEqual(upper[0xDF], (0x53, 0x53))
            self.assertNotIn(0x49, lower)
            self.assertNotIn(0x3A3, lower)
            self.assertEqual(props["Cased"], [(0x41, 0x5A)])
            self.assertEqual(props["Case_Ignorable"], [(0x27, 0x27)])
            output = generator.render(Path("ucd"), "15.1.0")
            self.assertIn(".mapped = &.{ 0x53, 0x53 }", output)
            self.assertIn('unicode_version = "15.1.0"', output)

    def test_invalid_version(self):
        with self.assertRaises(ValueError):
            generator.render(Path("missing"), 'invalid"')


if __name__ == "__main__":
    unittest.main()
