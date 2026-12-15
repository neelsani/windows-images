"""Verify files in a finished, standalone Windows qcow2.

The manifest maps a guest path on the C: drive, without the drive and with
backslashes (for example ProgramData/app/tool.exe written with backslashes),
to the host file it must equal, byte for byte.
"""

import hashlib
import json
import sys
from pathlib import Path

from dissect.hypervisor.disk.qcow2 import QCow2
from dissect.ntfs import NTFS
from dissect.volume.disk.disk import Disk


def digest(stream):
    result = hashlib.sha256()
    size = 0
    while chunk := stream.read(1024 * 1024):
        result.update(chunk)
        size += len(chunk)
    return size, result.hexdigest()


def main(image_path, manifest_path, report_path):
    expected = json.loads(Path(manifest_path).read_text())
    qcow = QCow2(Path(image_path))
    if qcow.auto_backing_file:
        raise RuntimeError("finished image still has a backing file")

    disk = Disk(qcow.open())
    windows_volumes = []
    for partition in disk.partitions:
        try:
            ntfs = NTFS(partition.open())
            ntfs.mft.get(r"Windows\System32")
            windows_volumes.append(ntfs)
        except Exception:
            # Other partitions may be FAT/WinRE. The Windows volume is
            # identified by its filesystem and System32 directory.
            continue

    if len(windows_volumes) != 1:
        raise RuntimeError(f"expected one Windows NTFS volume, found {len(windows_volumes)}")
    ntfs = windows_volumes[0]

    report = {}
    for name, source in sorted(expected.items()):
        parts = name.split("\\")
        if not name or "/" in name or any(p in ("", ".", "..") for p in parts):
            raise ValueError(f"invalid guest path: {name!r}")
        guest_path = name
        try:
            record = ntfs.mft.get(guest_path)
            with record.open() as stream:
                actual = digest(stream)
        except Exception as exc:
            raise RuntimeError(f"missing or unreadable C:\\{guest_path}: {exc}") from exc
        with Path(source).open("rb") as stream:
            wanted = digest(stream)
        if actual != wanted or actual[0] == 0:
            raise RuntimeError(
                f"C:\\{guest_path}: size/hash {actual} differs from source {wanted}"
            )
        print(f"verified C:\\{guest_path}: {actual[0]} bytes, SHA256 {actual[1]}")
        report[name] = {"bytes": actual[0], "sha256": actual[1]}

    Path(report_path).write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    if len(sys.argv) != 4:
        raise SystemExit("usage: verify-image.py IMAGE.qcow2 manifest.json report.json")
    main(*sys.argv[1:])
