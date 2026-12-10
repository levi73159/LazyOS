#!/usr/bin/env python3
"""Convert a raw image, keeping the installed VDI's image UUID if present."""

import struct
import subprocess
import sys
from pathlib import Path

# VDI 1.1 layout: https://github.com/qemu/qemu/blob/master/block/vdi.c
UUID_OFFSET = 392


def image_uuid(path):
    with path.open("rb") as image:
        header = image.read(512)
    if len(header) != 512:
        raise ValueError(f"{path}: truncated VDI header")
    signature, version, header_size, image_type = struct.unpack_from("<4I", header, 64)
    if (signature, version) != (0xBEDA107F, 0x00010001) or header_size < 384:
        raise ValueError(f"{path}: unsupported VDI header")
    if image_type not in (1, 2) or any(header[424:456]):
        raise ValueError(f"{path}: UUID preservation requires a standalone VDI")
    value = header[UUID_OFFSET:UUID_OFFSET + 16]
    if not any(value):
        raise ValueError(f"{path}: invalid zero image UUID")
    return value


def main():
    source, output, install_dir = map(Path, sys.argv[1:])
    installed = install_dir / "lazyos.vdi"
    try:
        previous_uuid = image_uuid(installed)
    except FileNotFoundError:
        previous_uuid = None

    subprocess.run(["qemu-img", "convert", "-f", "raw", "-O", "vdi",
                    str(source), str(output)], check=True)
    image_uuid(output)  # Check the format before changing any header bytes.
    if previous_uuid is not None:
        with output.open("r+b") as image:
            image.seek(UUID_OFFSET)
            image.write(previous_uuid)
        print("Preserved installed VDI UUID")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"VDI build failed: {error}")
