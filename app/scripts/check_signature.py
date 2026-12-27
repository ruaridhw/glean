"""Gate a built APK on who signed it: every signing certificate must be the release key's.

An APK signed with any other key will not install over the app a phone already has. Reads
`apksigner verify --print-certs`, whose wording depends on the build-tools version: "Signer #1 certificate ..." up to
36, "V2 Signer: certificate ..." from 37. Stdlib only; fingerprints are public, and nothing secret is printed.

    check_signature.py app-release.apk --apksigner <path> --expected <SHA-256, colons optional>
"""

import argparse
import re
import subprocess
import sys

# A source stamp has its own certificate, which says nothing about whether the APK installs.
_CERTIFICATE = re.compile(r"^(?!Source Stamp).*Signer.* certificate SHA-256 digest: ([0-9A-Fa-f:]+)\s*$", re.MULTILINE)


def normalise(fingerprint: str) -> str:
    return re.sub(r"[:\s]", "", fingerprint).upper()


def signers(output: str) -> set[str]:
    return {normalise(found) for found in _CERTIFICATE.findall(output)}


def problem(output: str, *, expected: str) -> str | None:
    found = signers(output)
    if not normalise(expected):
        return "no expected fingerprint was given"
    if not found:
        return "apksigner printed no signing certificate this script can read"
    if found != {normalise(expected)}:
        return f"release certificate fingerprint mismatch: signed by {', '.join(sorted(found))}"
    return None


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("apk")
    parser.add_argument("--apksigner", required=True)
    parser.add_argument("--expected", required=True)
    args = parser.parse_args(argv)
    try:
        output = subprocess.run(
            [args.apksigner, "verify", "--verbose", "--print-certs", args.apk], capture_output=True, text=True, check=True
        ).stdout
    except (OSError, subprocess.CalledProcessError) as error:
        print(f"check_signature: could not verify {args.apk}: {error}", file=sys.stderr)
        return 1
    found = problem(output, expected=args.expected)
    print(f"check_signature: {found or 'ok, signed with the release key'}", file=sys.stderr if found else sys.stdout)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
