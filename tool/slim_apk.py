"""Copies an APK keeping only the native libraries for the given ABIs.

The published APK carries arm64-v8a alone, which every supported tablet and
phone runs; the universal APK stays available for other devices. Signatures
are dropped, so sign the result after zipalign.
"""
import sys
import zipfile

source, target, *keep = sys.argv[1:]
if not keep:
    raise SystemExit("usage: slim_apk.py SOURCE TARGET ABI...")
kept = removed = 0
with zipfile.ZipFile(source) as apk, zipfile.ZipFile(target, "w") as out:
    abis = {name.split("/")[1] for name in apk.namelist() if name.startswith("lib/") and name.count("/") >= 2}
    if not set(keep) <= abis:
        raise SystemExit(f"{source} lacks {sorted(set(keep) - abis)}")
    for info in apk.infolist():
        name = info.filename
        if name.startswith("lib/") and name.split("/")[1] not in keep:
            removed += info.file_size
            continue
        if name.startswith("META-INF/") and name.rsplit(".", 1)[-1] in ("SF", "RSA", "DSA", "EC", "MF"):
            continue
        out.writestr(info, apk.read(name))  # keeps each entry's compression
        kept += 1
print(f"kept {kept} entries, removed {removed / 1048576:.1f} MB of other ABIs")
