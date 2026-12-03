"""Compare a local Framebar bundle with this checkout and Apple's signing information."""

from hashlib import sha256
from pathlib import Path
import plistlib
import re
from subprocess import run
import sys


def require(condition, message):
    if not condition:
        sys.exit("FAIL " + message)


def digest(path):
    return sha256(path.read_bytes()).hexdigest()


if len(sys.argv) != 2:
    sys.exit("Usage: python3 scripts/verify-build.py PATH/TO/Framebar.app")

app = Path(sys.argv[1]).resolve()
root = Path(__file__).resolve().parent.parent
bundle = app / "Contents"

run(["/usr/bin/codesign", "--verify", "--strict", str(app)], check=True)
signature = run(
    ["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(app)],
    check=True, capture_output=True,
)
entitlements = root / "Resources/Framebar.entitlements"
info = root / "Resources/Info.plist"
require(plistlib.loads(signature.stdout) == plistlib.loads(entitlements.read_bytes()), "Sandbox permissions differ")
require((bundle / "Info.plist").read_bytes() == info.read_bytes(), "Bundled settings differ")

inputs = sorted((root / "Sources").glob("*.swift")) + [info, entitlements]
expected = {str(path.relative_to(root)): digest(path) for path in inputs}
records = {}
for line in (bundle / "Resources/source-manifest.txt").read_text().splitlines():
    value, location = line.split("  ", 1)
    require(location not in records, "Duplicate input in source manifest")
    records[location] = value
require(records == expected, "Source or bundle settings changed after this build")

binary = bundle / "MacOS/Framebar"
linked = run(["/usr/bin/otool", "-L", str(binary)], check=True, capture_output=True, text=True)
system = ("/System/Library/", "/usr/lib/", "/System/iOSSupport/")
for line in linked.stdout.splitlines()[1:]:
    library = line.strip().split(" (", 1)[0]
    require(library.startswith(system) or re.fullmatch(r"@rpath/libswift[\w.]+\.dylib", library),
            "Unexpected linked library " + library)
commands = run(["/usr/bin/otool", "-l", str(binary)], check=True, capture_output=True, text=True)
for directory in re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.*?) \(offset \d+\)", commands.stdout):
    require(directory == "/usr/lib/swift", "Unexpected runtime library search directory " + directory)

print("PASS signature, sandbox entitlements, bundle settings, source hashes and system library links")
print("Framebar binary SHA-256 " + digest(binary))
