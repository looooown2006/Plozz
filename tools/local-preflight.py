#!/usr/bin/env python3
"""local-preflight.py — fast Windows/non-macOS preflight checks for Plozz.

Encodes recurring failure classes documented in `docs/ci-lessons-learned.md`.
Run before every `git push` to catch architectural, hygiene, visibility, scope,
and Swift 6.2.4 pitfalls without waiting for macOS GitHub Actions runners.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# C3: Cross-module type -> owning module (must be imported when referenced).
KNOWN_MODULE_TYPES = {
    "ThemePalette": "CoreUI",
    "NativeActionButton": "CoreUI",
    "SettingsSectionSurface": "CoreUI",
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

# C5 / C8: Renamed, removed, or invalid symbols from historical CI/IPA failures.
FORBIDDEN_IDENTIFIERS = {
    "CloudDriveTokenExpiryWatcher": "Use CloudDriveTokenPreWarner instead (run 50431904513)",
    ".pansouAPI": "Use .panSouAPI instead (run 50431904513)",
    "NWEndpoint.Port.hostPort": "Use NWEndpoint.hostPort(host:port:) instead (run 49241368395)",
    ".deduplicatedCookieHeader": "Removed/nonexistent member on Self (run 49469111709)",
    "MediaTransportError.network": "Nonexistent case; use MediaTransportError.transport(code:) instead",
}

# C6: Non-Optional conditional binding for String.Index(utf16Offset:in:).
UTF16_BINDING_RE = re.compile(r"\b(?:if|guard)\s+.*\bString\.Index\s*\(\s*utf16Offset:")

# C8: ICU raw regex double-backslash mistakes inside #"..."# literals.
RAW_REGEX_DOUBLE_ESC_RE = re.compile(r'#"[^"]*(?:\\\\[dDsSwWbB])[^"]*"#')

# C8: SwiftUI .frame() mixing min/maxWidth with fixed height (or min/maxHeight with fixed width).
INVALID_FRAME_MIX_RE = re.compile(
    r"\.frame\([^)]*(?:\b(?:minWidth|maxWidth)\b[^)]*,\s*height\s*:|\b(?:minHeight|maxHeight)\b[^)]*,\s*width\s*:)"
)

# C7: Covariant Self used in stored property initializer inside a class.
STORED_SELF_RE = re.compile(
    r"^\s{4}(?:@Published(?:\([^)]*\))?\s+)+(?:public\s+|private\s+|internal\s+|fileprivate\s+|private\(set\)\s+)*var\s+\w+[^=]*=\s*Self\."
)

# C3: Strictly column-0 top-level type declarations for cross-module visibility checks.
TOP_LEVEL_DECL_RE = re.compile(
    r"^(?:(public|open|internal|private|fileprivate)[ \t]+)?(?:final[ \t]+|indirect[ \t]+)?(?:actor|class|struct|enum|protocol|typealias)[ \t]+([A-Z]\w*)\b",
    re.MULTILINE,
)

# C4: SwiftUI View struct header.
VIEW_STRUCT_RE = re.compile(
    r"^\s*(?:public\s+|private\s+|internal\s+|fileprivate\s+)?struct\s+([A-Z]\w*)\s*(?:<[^>]+>)?\s*:\s*[^{]*\bView\b[^{]*\{",
    re.MULTILINE,
)

IMPORT_RE = re.compile(r"^\s*(?:@testable\s+)?import\s+(\w+)", re.MULTILINE)


def strip_comments(line: str) -> str:
    stripped = line.strip()
    if stripped.startswith("//") or stripped.startswith("/*") or stripped.startswith("*"):
        return ""
    return line


def build_package_dump_json() -> dict:
    """Lightweight Package.swift target/dependency parser for arch-guard.py."""
    text = (ROOT / "Package.swift").read_text(encoding="utf-8")
    targets = []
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


def find_matching_brace(text: str, open_idx: int) -> int:
    """Find matching '}' for '{' at open_idx, ignoring strings and // comments."""
    depth = 0
    i = open_idx
    n = len(text)
    in_str = False
    while i < n:
        ch = text[i]
        if in_str:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_str = False
        else:
            if ch == "/" and i + 1 < n and text[i + 1] == "/":
                nl = text.find("\n", i)
                i = n if nl == -1 else nl + 1
                continue
            if ch == '"':
                in_str = True
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    return i
        i += 1
    return n - 1


def check_swift_patterns() -> tuple[list[str], list[str]]:
    """Static checks for Swift mistakes seen in historical CI/IPA failures.

    Returns (errors, warnings). Single-pass file read + O(tokens) R1b lookup.
    """
    errors: list[str] = []
    warnings: list[str] = []
    ident_re = re.compile(r"\b[A-Z][A-Za-z0-9_]{5,}\b")

    # Pass 1: Read every Sources/ and Tests/ file once and index declarations.
    file_cache: list[tuple[str, str, str, list[str], str, set[str], set[str]]] = []
    public_types_by_module: dict[tuple[str, str], bool] = {}
    internal_types: dict[str, list[tuple[str, str, str]]] = {}

    for base in (ROOT / "Sources", ROOT / "Tests"):
        if not base.exists():
            continue
        for swift_file in base.rglob("*.swift"):
            rel = swift_file.relative_to(ROOT).as_posix()
            parts = swift_file.relative_to(base).parts
            owner_module = parts[0] if parts else ""
            content = swift_file.read_text(encoding="utf-8", errors="replace")
            lines = content.splitlines()
            imports = set(IMPORT_RE.findall(content))
            imports.add(owner_module)
            testable_imports = set(re.findall(r"^\s*@testable\s+import\s+(\w+)", content, re.MULTILINE))
            if rel.startswith("Sources/"):
                for m in TOP_LEVEL_DECL_RE.finditer(content):
                    access = m.group(1) or "internal"
                    tname = m.group(2)
                    if access in ("public", "open"):
                        public_types_by_module[(owner_module, tname)] = True
                    elif access == "internal" and len(tname) >= 6:
                        internal_types.setdefault(tname, []).append((owner_module, access, rel))
            file_cache.append((rel, owner_module, content, lines, "\n".join(strip_comments(l) for l in lines), imports, testable_imports))

    internal_type_names = set(internal_types.keys())

    # Pass 2: Evaluate rules R0-R7 in memory.
    for rel, owner_module, content, lines, code_only, imports, testable_imports in file_cache:
        is_test = rel.startswith("Tests/")

        for lineno, line in enumerate(lines, start=1):
            code = strip_comments(line)
            if not code:
                continue
            # R0 / C7: Covariant Self in stored property initializer of class
            if STORED_SELF_RE.search(line) and "lazy " not in line and "static " not in line:
                if "class " in content:
                    errors.append(
                        f"[R0/C7] {rel}:{lineno}: stored property uses `Self.` initializer (may fail with covariant Self in classes)"
                    )
            # R7 / C5+C8: Forbidden / renamed identifiers
            for bad, hint in FORBIDDEN_IDENTIFIERS.items():
                if bad in code:
                    errors.append(f"[R7/C5] {rel}:{lineno}: found `{bad}` — {hint}")
            # R5 / C6: Non-Optional String.Index(utf16Offset:in:) conditional binding
            if UTF16_BINDING_RE.search(code):
                errors.append(
                    f"[R5/C6] {rel}:{lineno}: `String.Index(utf16Offset:in:)` is non-Optional; use `Range(nsRange, in:)` instead"
                )
            # R6 / C8: Suspicious double-escaped regex class inside raw string literal #"..."#
            if RAW_REGEX_DOUBLE_ESC_RE.search(code):
                warnings.append(
                    f"[R6/C8] {rel}:{lineno}: double-escaped regex token inside raw string literal `#\"...\"#` (use single backslash)"
                )
            # R8 / C8: Invalid SwiftUI .frame() mixing flexible and fixed axis parameters
            if INVALID_FRAME_MIX_RE.search(code):
                errors.append(
                    f"[R8/C8] {rel}:{lineno}: invalid `.frame(...)` mixes `min/maxWidth` with `height` (or `min/maxHeight` with `width`); split `.frame(...)` or use `minHeight`/`maxHeight`"
                )

        # R1 / C3: Cross-module KNOWN_MODULE_TYPES missing import check (strip string literals to avoid doc/prose hits)
        if rel.startswith("Sources/") or "PersonalMediaExtensionsTests" in rel:
            stripped_for_r1 = re.sub(r'"(?:\\.|[^"\\])*"', '""', code_only)
            for type_name, module_name in KNOWN_MODULE_TYPES.items():
                if module_name in imports:
                    continue
                if re.search(rf"\b{re.escape(type_name)}\b", stripped_for_r1):
                    if not re.search(rf"\b(?:struct|class|actor|enum|protocol|typealias)\s+{re.escape(type_name)}\b", stripped_for_r1):
                        errors.append(
                            f"[R1/C3] {rel}: references `{type_name}` without `import {module_name}`"
                        )

        # R1b / C3: O(tokens) cross-module internal type access (non-@testable import)
        if not is_test:
            # Strip string literals cheaply before token extraction to avoid prose false positives
            stripped_code = re.sub(r'"(?:\\.|[^"\\])*"', '""', code_only)
            candidate_types = internal_type_names.intersection(ident_re.findall(stripped_code))
            for type_name in sorted(candidate_types):
                defs = internal_types[type_name]
                if any(mod == owner_module for mod, _, _ in defs):
                    continue
                if (owner_module, type_name) in public_types_by_module:
                    continue
                if re.search(rf"\b(?:struct|class|actor|enum|protocol|typealias)\s+{re.escape(type_name)}\b", stripped_code):
                    continue
                for mod, access, def_rel in defs:
                    if mod in imports and mod not in testable_imports and not public_types_by_module.get((mod, type_name)):
                        errors.append(
                            f"[R1b/C3] {rel}: references `internal` type `{type_name}` from `{mod}` ({def_rel}); make it `public` or avoid cross-module use"
                        )
                        break

        # R2 / C4: SwiftUI View struct referencing `palette.` without `@Environment(\.themePalette)`
        if "palette." in code_only and rel.startswith("Sources/"):
            for vm in VIEW_STRUCT_RE.finditer(content):
                vname = vm.group(1)
                open_brace = content.find("{", vm.start())
                if open_brace == -1:
                    continue
                close_brace = find_matching_brace(content, open_brace)
                body = content[open_brace:close_brace + 1]
                code_body = "\n".join(strip_comments(l) for l in body.splitlines())
                if re.search(r"(?<![.\w])palette\.", code_body) and not re.search(
                    r"(?:@Environment\(\\.themePalette\)|\b(?:let|var)\s+palette\b|\bpalette\s*:)",
                    code_body,
                ):
                    line_no = content[:vm.start()].count("\n") + 1
                    errors.append(
                        f"[R2/C4] {rel}:{line_no}: View `{vname}` uses `palette.` without declaring `@Environment(\\.themePalette)`"
                    )

        # R3 / C8: NWListener.start() before stateUpdateHandler assignment
        if "NWListener" in code_only and ".start(" in code_only and "stateUpdateHandler" in code_only:
            start_match = re.search(r"\b(\w+)\.start\s*\(", code_only)
            if start_match:
                var_name = re.escape(start_match.group(1))
                handler_match = re.search(rf"\b{var_name}\.stateUpdateHandler\s*=", code_only)
                if handler_match and handler_match.start() > start_match.start():
                    line_no = code_only[:start_match.start()].count("\n") + 1
                    errors.append(
                        f"[R3/C8] {rel}:{line_no}: `{start_match.group(1)}.start(...)` appears before `stateUpdateHandler =` (causes missed .ready/.failed race)"
                    )

        # R4 / C6: VTFrameRateConversionParameters without !targetEnvironment(simulator) guard
        if "VTFrameRateConversionParameters" in code_only and not is_test:
            if "targetEnvironment(simulator)" not in code_only:
                errors.append(
                    f"[R4/C6] {rel}: uses `VTFrameRateConversionParameters` without `#if !targetEnvironment(simulator)` guard (run 48946078040)"
                )

    return errors, warnings


def run_step(label: str, cmd: list[str], env: dict[str, str] | None = None) -> bool:
    print(f"==> {label}")
    res = subprocess.run(cmd, cwd=ROOT, env=env, encoding="utf-8")
    if res.returncode != 0:
        print(f"[FAIL] {label} (exit {res.returncode})")
        return False
    print(f"[PASS] {label}")
    return True


def main() -> int:
    parser = argparse.ArgumentParser(description="Plozz local preflight checks")
    parser.add_argument(
        "--include-settings-guard",
        action="store_true",
        help="Also run tools/tests/test_settings_search_guard.py (currently has known C9 backlog)",
    )
    args = parser.parse_args()

    ok = True
    env = os.environ.copy()
    env["PYTHONUTF8"] = "1"
    env["PYTHONIOENCODING"] = "utf-8"

    # 1. Real arch-guard.py using parsed Package.swift graph (C1)
    dump = build_package_dump_json()
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False, encoding="utf-8") as fh:
        json.dump(dump, fh)
        dump_path = fh.name
    try:
        env["PLOZZ_DUMP_JSON"] = dump_path
        ok &= run_step("arch-guard (Package.swift graph) [C1]", [sys.executable, "tools/arch-guard.py"], env=env)
    finally:
        Path(dump_path).unlink(missing_ok=True)

    # 2. Test hygiene & Python guard tests
    ok &= run_step("test-hygiene", [sys.executable, "tools/test-hygiene.py"], env=env)
    ok &= run_step(
        "ui-state-guard unittest",
        [sys.executable, "-m", "unittest", "discover", "-s", "tools/tests", "-p", "test_ui_state_guard.py"],
        env=env,
    )
    ok &= run_step("git diff --check", ["git", "diff", "--check"], env=env)

    # 3. Static Swift checks encoding docs/ci-lessons-learned.md (R0–R7)
    print("==> static Swift checks [R0-R7]")
    swift_errors, swift_warnings = check_swift_patterns()
    for warn in swift_warnings:
        print(f"  ! {warn}")
    if swift_errors:
        ok = False
        for err in swift_errors:
            print(f"  x {err}")
        print(f"[FAIL] static Swift checks ({len(swift_errors)} error(s), {len(swift_warnings)} warning(s))")
    else:
        print(f"[PASS] static Swift checks (0 errors, {len(swift_warnings)} warning(s))")

    # 4. Optional CI settings-search guard (C9)
    if args.include_settings_guard:
        ok &= run_step(
            "settings-search-guard unittest [C9]",
            [sys.executable, "-m", "unittest", "discover", "-s", "tools/tests", "-p", "test_settings_search_guard.py"],
            env=env,
        )
    else:
        print("==> settings-search-guard [C9] skipped (known backlog; pass --include-settings-guard to run)")

    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
