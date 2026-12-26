"""Compare published reader assets against the canonical source tree."""
from pathlib import Path
import sys
import zipfile

root = Path(__file__).resolve().parents[1] / "shared" / "book-reader"
target = Path(sys.argv[1])
files = [p for p in root.rglob("*") if p.is_file() and not p.name.startswith(".")]
if not (root / "glass-reader.html").is_file():
    raise SystemExit("Missing shared reader")
archive = zipfile.ZipFile(target) if target.is_file() else None
try:
    for source in files:
        rel = source.relative_to(root).as_posix()
        data = archive.read("assets/book-reader/" + rel) if archive else (target / rel).read_bytes()
        if data != source.read_bytes():
            raise SystemExit(f"Packaged reader mismatch: {rel}")
finally:
    if archive:
        archive.close()
print(f"Verified {len(files)} shared reader assets in {target}")
