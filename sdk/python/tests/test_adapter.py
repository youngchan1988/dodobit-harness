"""Discovery shim: unittest's default discover pattern (`test*.py`) cannot
match the canonical `unit_test.py` filename, so re-export its suite here.
The actual tests live in unit_test.py (mirroring sdk/typescript/test/
unit.test.ts)."""

import unittest

from unit_test import AdapterUnitTests  # noqa: F401

if __name__ == "__main__":
    unittest.main()
