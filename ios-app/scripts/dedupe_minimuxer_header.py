#!/usr/bin/env python3
from pathlib import Path
import re
import stat
import sys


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


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("Usage: dedupe_minimuxer_header.py <MinimuxerPackage checkout>")

    package_root = Path(sys.argv[1])
    headers = sorted(
        package_root.glob("RustXcframework.xcframework/*/Headers/minimuxer.h")
    )
    if not headers:
        raise FileNotFoundError(f"No Minimuxer headers found under {package_root}")

    for header in headers:
        content = header.read_text(encoding="utf-8")
        for pattern in DECLARATION_PATTERNS:
            seen = set()

            def keep_first(match: re.Match[str]) -> str:
                declaration = match.group(0)
                if declaration in seen:
                    return ""
                seen.add(declaration)
                return declaration

            content = pattern.sub(keep_first, content)

        original_mode = stat.S_IMODE(header.stat().st_mode)
        try:
            header.chmod(original_mode | stat.S_IWUSR)
            header.write_text(content, encoding="utf-8")
        finally:
            header.chmod(original_mode)
        print(f"Checked {header}")


if __name__ == "__main__":
    main()
