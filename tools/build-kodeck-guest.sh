#!/usr/bin/env bash
# Build the Studio virtual board using the upstream Arclet toolchain.
set -euo pipefail

if [[ $# != 1 ]]; then
    echo "Usage: bash tools/build-kodeck-guest.sh /path/to/Arclet" >&2
    exit 2
fi
cd -- "$1"
test -f os/port/esp32/emulator.ini || { echo "Arclet OS checkout required." >&2; exit 2; }
command -v pio >/dev/null || { echo "Install PlatformIO Core first." >&2; exit 2; }
echo "Arclet OS source: $(git rev-parse HEAD)"
./arclet bootstrap-toolchain
pio run -c os/port/esp32/emulator.ini -e studio-kodeck-v05
factory=.pio/studio-build/studio-kodeck-v05/firmware.factory.bin
test -s "$factory" || { echo "Build did not create $factory" >&2; exit 1; }
echo "Studio Kodeck factory: $PWD/$factory"
