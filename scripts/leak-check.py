"""Fail if the repo or config bundle contains a public address that isn't allowlisted, or if
the bundle gives a WireGuard peer an Endpoint."""

import argparse
import ipaddress
import json
import re
import sys
from pathlib import Path

V4 = re.compile(r"(?<![\w.])(\d{1,3}(?:\.\d{1,3}){3})(?![\w.])")
V6 = re.compile(r"(?<![\w:])((?:[0-9A-Fa-f]{1,4})?(?::[0-9A-Fa-f]{0,4}){2,7})(?![\w:])")
ENDPOINT = re.compile(r"^\s*endpoint\s*=", re.IGNORECASE | re.MULTILINE)


def public(text: str) -> set[str]:
    found = set()
    for pattern in (V4, V6):
        for match in pattern.finditer(text):
            try:
                address = ipaddress.ip_address(match.group(1))
            except ValueError:
                continue
            # Multicast ranges (in firewall rules) can't identify a host.
            if address.is_global and not address.is_multicast:
                found.add(str(address))
    return found


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--allow", default="[]")
    parser.add_argument("--repo", type=Path, required=True)
    parser.add_argument("--bundle", type=Path, required=True)
    args = parser.parse_args()

    allowed = {str(ipaddress.ip_address(a)) for a in json.loads(args.allow)}
    problems = []

    for root in (args.repo, args.bundle):
        for path in sorted(p for p in root.rglob("*") if p.is_file()):
            text = path.read_bytes().decode("utf-8", errors="ignore")
            for address in sorted(public(text) - allowed):
                problems.append(f"{path.relative_to(root)}: public address {address}")
            if root == args.bundle and ENDPOINT.search(text):
                problems.append(f"bundle/{path.relative_to(root)}: WireGuard Endpoint")

    for problem in problems:
        print(problem, file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
