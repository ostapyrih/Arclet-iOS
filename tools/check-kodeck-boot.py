#!/usr/bin/env python3
"""Boot a local Kodeck Studio factory on desktop without network or a game upload."""
import argparse
import os
from pathlib import Path
import selectors
import subprocess
import tempfile
import time

FLASH_BYTES = 16 * 1024 * 1024
READY = b"[studio] ready studio-kodeck-v05"


def check(qemu, factory, timeout):
    if factory.name != "firmware.factory.bin" or factory.parent.name != "studio-kodeck-v05":
        raise ValueError("use the factory image under the studio-kodeck-v05 build directory")
    size = factory.stat().st_size
    if not 0 < size <= FLASH_BYTES:
        raise ValueError("invalid factory image length")
    with tempfile.TemporaryDirectory(prefix="kodeck-boot-") as work:
        root = Path(work)
        flash = root / "flash.bin"
        flash.write_bytes(factory.read_bytes() + b"\xff" * (FLASH_BYTES - size))
        efuse = root / "efuse.bin"
        fuse = bytearray(1024)
        fuse[64] = 1  # Studio's S3 factory ADC calibration setting.
        efuse.write_bytes(fuse)
        cmd = [qemu, "-M", "esp32s3", "-m", "8M", "-global", "ssi_psram.is_octal=true",
               "-nic", "none", "-display", "none", "-monitor", "none", "-serial", "stdio",
               "-drive", f"file={flash},if=mtd,format=raw",
               "-drive", f"file={efuse},if=none,format=raw,id=efuse",
               "-global", "driver=nvram.esp32s3.efuse,property=drive,value=efuse",
               "-global", "driver=timer.esp32s3.timg,property=wdt_disable,value=true",
               "-device", "loader,addr=0x20030000,data=0x41430050,data-len=4", "-no-reboot"]
        deadline = time.monotonic() + timeout
        with subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT) as proc, selectors.DefaultSelector() as selector:
            selector.register(proc.stdout, selectors.EVENT_READ)
            data = bytearray()
            try:
                while (remaining := deadline - time.monotonic()) > 0:
                    if not selector.select(remaining):
                        break
                    chunk = os.read(proc.stdout.fileno(), 8192)
                    if not chunk:
                        break
                    data.extend(chunk)
                    if READY in data:
                        print("Verified: studio-kodeck-v05 kernel reported ready over UART.")
                        return
                    del data[:-65536]
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(3)
                    except subprocess.TimeoutExpired:
                        proc.kill()
            raise RuntimeError(data[-8192:].decode("utf-8", "replace") or "No Kodeck UART output")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--qemu", required=True, help="Espressif qemu-system-xtensa executable")
    parser.add_argument("--factory", required=True, type=Path)
    parser.add_argument("--timeout", type=int, default=60, choices=range(5, 301), metavar="5–300")
    args = parser.parse_args()
    check(args.qemu, args.factory, args.timeout)
