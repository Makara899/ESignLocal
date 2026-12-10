#!/usr/bin/env python3
from pathlib import Path
import stat
import sys


DECLARATION_PREFIXES = (
    "typedef enum __swift_bridge__$ResultVoidAndErrors$Tag ",
    "union __swift_bridge__$ResultVoidAndErrors$Fields ",
    "typedef struct __swift_bridge__$ResultVoidAndErrors{",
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
        lines = header.read_text(encoding="utf-8").splitlines(keepends=True)
        seen = set()
        deduplicated = []
        for line in lines:
            if line.startswith(DECLARATION_PREFIXES):
                if line in seen:
                    continue
                seen.add(line)
            deduplicated.append(line)
        original_mode = stat.S_IMODE(header.stat().st_mode)
        try:
            header.chmod(original_mode | stat.S_IWUSR)
            header.write_text("".join(deduplicated), encoding="utf-8")
        finally:
            header.chmod(original_mode)
        print(f"Checked {header}")


if __name__ == "__main__":
    main()
