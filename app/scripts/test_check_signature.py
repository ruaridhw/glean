"""Behaviour of the signature gate: only the release key passes, however apksigner words it."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))

from check_signature import problem  # noqa: E402

RELEASE = "ab" * 32
OTHER = "cd" * 32
COLONS = ":".join(["AB"] * 32)


def printed(prefix: str, certificate: str) -> str:
    """The lines apksigner prints for one signer; the public key's digest is never the certificate's."""
    return (
        "Verifies\nVerified using v2 scheme (APK Signature Scheme v2): true\n"
        f"{prefix} certificate DN: CN=Glean\n"
        f"{prefix} certificate SHA-256 digest: {certificate}\n"
        f"{prefix} certificate SHA-1 digest: {'ef' * 20}\n"
        f"{prefix} public key SHA-256 digest: {'12' * 32}\n"
    )


class ProblemTest(unittest.TestCase):
    def test_the_release_key_passes_in_every_wording(self) -> None:
        for prefix in ("Signer #1", "V2 Signer:", "V3.1 Signer:", "Signer (minSdkVersion=33, maxSdkVersion=36)"):
            with self.subTest(prefix):
                self.assertIsNone(problem(printed(prefix, RELEASE), expected=COLONS))

    def test_another_key_fails_in_every_wording(self) -> None:
        for prefix in ("Signer #1", "V2 Signer:"):
            with self.subTest(prefix):
                self.assertIn("mismatch", problem(printed(prefix, OTHER), expected=COLONS) or "")

    def test_a_second_signer_with_another_key_fails(self) -> None:
        both = printed("V2 Signer:", RELEASE) + printed("V3 Signer:", OTHER)
        self.assertIn("mismatch", problem(both, expected=COLONS) or "")

    def test_a_source_stamp_is_not_a_signer(self) -> None:
        stamped = printed("V2 Signer:", RELEASE) + printed("Source Stamp Signer", OTHER)
        self.assertIsNone(problem(stamped, expected=COLONS))
        self.assertIn("no signing certificate", problem(printed("Source Stamp Signer", RELEASE), expected=COLONS) or "")

    def test_no_certificate_or_no_expectation_fails(self) -> None:
        self.assertIn("no signing certificate", problem("Verifies\n", expected=COLONS) or "")
        self.assertIn("no expected", problem(printed("V2 Signer:", RELEASE), expected=" ") or "")


if __name__ == "__main__":
    unittest.main()
