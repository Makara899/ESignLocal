#!/usr/bin/env python3
from pathlib import Path
import re
import stat
import sys
from typing import Callable


DECLARATION_PATTERNS = (
    re.compile(
        r"typedef enum __swift_bridge__\$ResultVoidAndErrors\$Tag "
        r"\{[^}]*\} __swift_bridge__\$ResultVoidAndErrors\$Tag;"
    ),
    re.compile(
        r"union __swift_bridge__\$ResultVoidAndErrors\$Fields "
        r"\{[^}]*\};"
    ),
    re.compile(
        r"typedef struct __swift_bridge__\$ResultVoidAndErrors"
        r"\{[^}]*\} __swift_bridge__\$ResultVoidAndErrors;"
    ),
)


def update_file(path: Path, transform: Callable[[str], str]) -> bool:
    content = path.read_text(encoding="utf-8")
    updated = transform(content)
    if updated == content:
        return False

    original_mode = stat.S_IMODE(path.stat().st_mode)
    try:
        path.chmod(original_mode | stat.S_IWUSR)
        path.write_text(updated, encoding="utf-8")
    finally:
        path.chmod(original_mode)
    return True


def add_error_conformance(source: str) -> str:
    declaration = "public enum MinimuxerError {"
    conforming_declaration = "public enum MinimuxerError: Error {"
    if conforming_declaration in source:
        return source
    if declaration not in source:
        raise ValueError("Could not find MinimuxerError declaration to patch.")
    return source.replace(declaration, conforming_declaration, 1)


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("Usage: dedupe_minimuxer_header.py <MinimuxerPackage checkout>")

    package_root = Path(sys.argv[1])
    headers = sorted(
        package_root.glob("RustXcframework.xcframework/*/Headers/minimuxer.h")
    )
    if not headers:
        raise FileNotFoundError(f"No Minimuxer headers found under {package_root}")

    minimuxer_source = package_root / "Sources" / "Minimuxer" / "minimuxer.swift"
    if not minimuxer_source.is_file():
        raise FileNotFoundError(f"Minimuxer source not found: {minimuxer_source}")

    for header in headers:
        def deduplicate(content: str) -> str:
            for pattern in DECLARATION_PATTERNS:
                seen = set()

                def keep_first(match: re.Match[str]) -> str:
                    declaration = match.group(0)
                    if declaration in seen:
                        return ""
                    seen.add(declaration)
                    return declaration

                content = pattern.sub(keep_first, content)
            return content

        if update_file(header, deduplicate):
            print(f"Removed duplicate declarations from {header}")
        else:
            print(f"No duplicate declarations found in {header}")

    if update_file(minimuxer_source, add_error_conformance):
        print(f"Added Error conformance in {minimuxer_source}")
    else:
        print(f"Error conformance already present in {minimuxer_source}")


if __name__ == "__main__":
    main()
