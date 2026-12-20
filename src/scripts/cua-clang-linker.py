#!/usr/bin/python3
"""Project-only clang driver: one explicitly selected SDK and official Rust LLD."""
import os
from pathlib import Path
import re
import sys

def rebase_swift_search_paths(args, sdk):
    output = list(args)
    for i, arg in enumerate(args):
        if (i and args[i-1] == "-L") or arg.startswith("-L/"):
            prefix = "-L" if arg.startswith("-L/") else ""
            path = arg[len(prefix):]
            if re.fullmatch(r"/.*MacOSX[^/]*[.]sdk/usr/lib/swift", path):
                output[i] = prefix + str(sdk / "usr/lib/swift")
    return output

def main():
    sdk = Path(os.environ["SDKROOT"]).resolve(strict=True)
    if not (sdk / "usr/lib/swift").is_dir():
        raise SystemExit("Selected SDK has no Swift import libraries")
    linker = Path(os.environ["@@upper@@_CUA_LLD"])
    tools = (Path(__file__).resolve().parents[1] / ".build/cua/tools").resolve()
    if linker.parent.resolve() != tools or not linker.is_file():
        raise SystemExit("LLD must be the project-owned toolchain link")
    args = rebase_swift_search_paths(sys.argv[1:], sdk)
    os.execv("/usr/bin/clang", ["/usr/bin/clang", *args, "-fuse-ld=" + str(linker)])

if __name__ == "__main__":
    main()
