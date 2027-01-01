# Unicode case-mapping inputs

Pinned Unicode Character Database release: **15.1.0**.

Upstream: <https://www.unicode.org/Public/15.1.0/ucd/>

Inputs: UnicodeData.txt.gz, SpecialCasing.txt.gz, DerivedCoreProperties.txt.gz.
These gzip archives preserve the upstream bytes without text-hook rewriting.
`SHA256SUMS` records hashes of the **decompressed** inputs; the generator verifies
those hashes before parsing. Run `python3 -m unittest discover -s tools -p
test_generate_case_mapping.py` to verify integrity and parser regressions.
License: <https://www.unicode.org/license.txt> (retain the upstream notices).

The generator at `tools/generate_case_mapping.py` emits default full mappings
and the Cased/Case_Ignorable ranges. Contextual Final_Sigma is a runtime rule;
language-specific casing is not part of the default mapping.

Regenerate the checked-in table from the repository root with Zig 0.16.0.

```sh
python3 tools/generate_case_mapping.py tools/ucd-15.1.0 15.1.0 --output src/unicode/generated/case_mapping.zig
zig fmt src/unicode/generated/case_mapping.zig
zig build test-sonny6539-unicode-casing
```
