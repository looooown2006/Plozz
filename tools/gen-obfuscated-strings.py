#!/usr/bin/env python3
"""Generate App/Shared/AuthGate/PlozzObfuscatedEndpoint.swift (optional CI override)."""

from __future__ import annotations

import argparse
import hashlib
import os
import secrets
from pathlib import Path


def format_bytes(data: list[int]) -> str:
    lines = []
    for i in range(0, len(data), 8):
        chunk = ", ".join(f"0x{b:02X}" for b in data[i : i + 8])
        lines.append(f"        {chunk}")
    return ",\n".join(lines)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", required=True)
    parser.add_argument("--app-id", default="plozz")
    parser.add_argument("--target", default="App/Shared/AuthGate/PlozzAuthGate.swift")
    parser.add_argument("--seed", default=os.environ.get("OBF_SEED", ""))
    args = parser.parse_args()

    url = args.url.strip().rstrip("/")
    if not url.startswith("https://"):
        raise SystemExit("ERROR: --url must start with https://")

    key = list(hashlib.sha256(args.seed.encode("utf-8")).digest()[:12]) if args.seed else list(secrets.token_bytes(12))
    encoded = [b ^ key[i % len(key)] for i, b in enumerate(url.encode("utf-8"))]

    path = Path(args.target)
    text = path.read_text(encoding="utf-8")
    import re
    text, n1 = re.subn(
        r"private static let key: \[UInt8\] = \[.*?\]",
        f"private static let key: [UInt8] = [\n{format_bytes(key)}\n    ]",
        text,
        count=1,
        flags=re.S,
    )
    text, n2 = re.subn(
        r"private static let authBaseBytes: \[UInt8\] = \[.*?\]",
        f"private static let authBaseBytes: [UInt8] = [\n{format_bytes(encoded)}\n    ]",
        text,
        count=1,
        flags=re.S,
    )
    if n1 != 1 or n2 != 1:
        raise SystemExit("ERROR: failed to patch PlozzObfuscatedStrings constants")
    path.write_text(text, encoding="utf-8")
    print(f"Patched {path} ({len(encoded)} encoded bytes)")


if __name__ == "__main__":
    main()
