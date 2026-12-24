#!/usr/bin/env python3
"""local-preflight.py — fast Windows/non-macOS preflight checks for Plozz.

Runs before `git push` to catch architectural, hygiene, and common Swift
compile errors without waiting for macOS GitHub Actions runners.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

KNOWN_MODULE_TYPES = {
    "CloudDriveHTTPPool": "MediaTransportCloudDrive",
    "CloudDriveRefreshCoordinator": "MediaTransportCloudDrive",
    "CloudDriveTokenPreWarner": "MediaTransportCloudDrive",
    "CloudDriveAccountStore": "MediaTransportCloudDrive",
    "BaiduPanClient": "MediaTransportCloudDrive",
    "QuarkPanClient": "MediaTransportCloudDrive",
    "PanResourceSearchService": "MediaTransportCloudDrive",
    "PanSearchSourceKind": "MediaTransportCloudDrive",
    "PanSearchSourceConfig": "MediaTransportCloudDrive",
}

FORBIDDEN_IDENTIFIERS = {
    "CloudDriveTokenExpiryWatcher": "Use CloudDriveTokenPreWarner instead",
    ".pansouAPI": "Use .panSouAPI instead",
}

UTF16_BINDING_RE = re.compile(r"\b(?:if|guard)\s+.*\bString\.Index\s*\(\s*utf16Offset:")


def build_package_dump_json() -> dict:
    """Lightweight Package.swift target/dependency parser for arch-guard.py."""
    text = (ROOT / "Package.swift").read_text(encoding="utf-8")
    targets = []
    # Match .target( / .testTarget( / .executableTarget( blocks conservatively
    block_re = re.compile(
        r"\.(target|testTarget|executableTarget)\s*\((.*?)\n\s*\)",
        re.DOTALL,
    )
    name_re = re.compile(r'\bname:\s*"([^"]+)"')
    path_re = re.compile(r'\bpath:\s*"([^"]+)"')
    deps_re = re.compile(r'\bdependencies:\s*\[([^\]]*)\]', re.DOTALL)
    str_dep_re = re.compile(r'"([^"]+)"')
    prod_dep_re = re.compile(
        r'\.product\s*\(\s*name:\s*"([^"]+)"\s*,\s*package:\s*"([^"]+)"'
    )

    for m in block_re.finditer(text):
        kind_raw, body = m.group(1), m.group(2)
        nm = name_re.search(body)
        if not nm:
            continue
        name = nm.group(1)
        pm = path_re.search(body)
        dm = deps_re.search(body)
        deps = []
        if dm:
            dep_body = dm.group(1)
            for prod in prod_dep_re.finditer(dep_body):
                deps.append({"product": [prod.group(1), prod.group(2)]})
            stripped = prod_dep_re.sub("", dep_body)
            for s in str_dep_re.findall(stripped):
                deps.append({"byName": [s, None]})
        kind = "regular" if kind_raw == "target" else ("test" if kind_raw == "testTarget" else "executable")
        entry = {"name": name, "type": kind, "dependencies": deps}
        if pm:
            entry["path"] = pm.group(1)
        targets.append(entry)
    return {"targets": targets}


def check_swift_patterns() -> list[str]:
    """Static checks for Swift mistakes seen in CI failures."""
    errors: list[str] = []
    scan_dirs = [ROOT / "Sources", ROOT / "Tests"]
    stored_self_re = re.compile(
        r"^\s{4}(?:@Published(?:\([^)]*\))?\s+)+(?:public\s+|private\s+|internal\s+|fileprivate\s+|private\(set\)\s+)*var\s+\w+[^=]*=\s*Self\."
    )
    import_re = re.compile(r"^\s*(?:@testable\s+)?import\s+(\w+)", re.MULTILINE)

    for base in scan_dirs:
        if not base.exists():
            continue
        for swift_file in base.rglob("*.swift"):
            rel = swift_file.relative_to(ROOT).as_posix()
            # Infer owning module from Sources/<Module>/ or Tests/<Module>/
            parts = swift_file.relative_to(base).parts
            owner_module = parts[0] if parts else ""
            content = swift_file.read_text(encoding="utf-8", errors="replace")
            imports = set(import_re.findall(content))
            imports.add(owner_module)

            # Skip comments when checking code lines
            for lineno, line in enumerate(content.splitlines(), start=1):
                stripped = line.strip()
                if stripped.startswith("//") or stripped.startswith("/*") or stripped.startswith("*"):
                    continue
                if stored_self_re.search(line) and "lazy " not in line and "static " not in line:
                    # Covariant Self in stored property initializer of non-final or class types
                    if "class " in content:
                        errors.append(
                            f"{rel}:{lineno}: stored property uses `Self.` initializer (may fail with covariant Self in classes)"
                        )
                for bad, hint in FORBIDDEN_IDENTIFIERS.items():
                    if bad in line:
                        errors.append(f"{rel}:{lineno}: found `{bad}` — {hint}")
                if UTF16_BINDING_RE.search(line):
                    errors.append(
                        f"{rel}:{lineno}: `String.Index(utf16Offset:in:)` is non-Optional; use `Range(nsRange, in:)` instead"
                    )

            # Cross-module known type import check (only for Sources/ and PersonalMediaExtensionsTests)
            if rel.startswith("Sources/") or "PersonalMediaExtensionsTests" in rel:
                for type_name, module_name in KNOWN_MODULE_TYPES.items():
                    if module_name in imports:
                        continue
                    if re.search(rf"\b{re.escape(type_name)}\b", content):
                        # Only flag if not declared in the same file
                        if not re.search(rf"\b(?:struct|class|actor|enum|protocol|typealias)\s+{re.escape(type_name)}\b", content):
                            errors.append(
                                f"{rel}: references `{type_name}` without `import {module_name}`"
                            )
    return errors


def run_step(label: str, cmd: list[str], env: dict[str, str] | None = None) -> bool:
    print(f"==> {label}")
    res = subprocess.run(cmd, cwd=ROOT, env=env, encoding="utf-8")
    if res.returncode != 0:
        print(f"[FAIL] {label} (exit {res.returncode})")
        return False
    print(f"[PASS] {label}")
    return True


def main() -> int:
    ok = True
    env = os.environ.copy()
    env["PYTHONUTF8"] = "1"
    env["PYTHONIOENCODING"] = "utf-8"

    # 1. Real arch-guard.py using parsed Package.swift graph
    dump = build_package_dump_json()
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False, encoding="utf-8") as fh:
        json.dump(dump, fh)
        dump_path = fh.name
    try:
        env["PLOZZ_DUMP_JSON"] = dump_path
        ok &= run_step("arch-guard (Package.swift graph)", [sys.executable, "tools/arch-guard.py"], env=env)
    finally:
        Path(dump_path).unlink(missing_ok=True)

    # 2. Test hygiene & Python guard tests
    ok &= run_step("test-hygiene", [sys.executable, "tools/test-hygiene.py"], env=env)
    ok &= run_step("ui-state-guard unittest", [sys.executable, "-m", "unittest", "discover", "-s", "tools/tests", "-p", "test_ui_state_guard.py"], env=env)
    ok &= run_step("git diff --check", ["git", "diff", "--check"], env=env)

    # 3. Static Swift checks
    print("==> static Swift checks")
    swift_errors = check_swift_patterns()
    if swift_errors:
        ok = False
        for err in swift_errors:
            print(f"  ✗ {err}")
        print(f"[FAIL] static Swift checks ({len(swift_errors)} issue(s))")
    else:
        print("[PASS] static Swift checks")

    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
