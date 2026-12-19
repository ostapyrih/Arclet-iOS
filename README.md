# Arclet iOS

Private side project, independent of Arclet OS and Arclet Studio. The target is a **standalone firmware emulator** for an iPhone 6s on iOS 15, using the Kodeck v0.5 layout. It must not depend on a Mac or network after installation.

**Status:** iOS control/display shell and protocol tests. The Espressif QEMU core is not linked yet. This isn't an installable emulator release and cannot boot Arclet OS yet.

## Build the shell

Open `ArcletPad.xcodeproj` on a Mac with Xcode that supports the iOS 15 deployment target. For a compile-only build:

```sh
xcodebuild -project ArcletPad.xcodeproj -target ArcletPad -sdk iphoneos \
  CODE_SIGNING_ALLOWED=NO build
```

For installation use Xcode's normal development signing with the appropriate team and a connected device. The compile-only build cannot be installed on a stock iPhone.

Run the portable input/frame conversion tests:

```sh
mkdir -p /tmp/arclet-ios-tests
swiftc ArcletPad/Kodeck.swift ArcletPad/RGB565.swift Tests/main.swift -o /tmp/arclet-ios-tests/adapter
/tmp/arclet-ios-tests/adapter
```

## Build and smoke-test the guest on desktop

```sh
bash tools/build-kodeck-guest.sh /path/to/Arclet
python3 tools/check-kodeck-boot.py --qemu /path/to/qemu-system-xtensa \
  --factory /path/to/Arclet/.pio/studio-build/studio-kodeck-v05/firmware.factory.bin
```

This test is offline and reports only guest UART readiness, not playable FPS or iOS compatibility. Record the Arclet OS source and QEMU versions alongside results.

## Next gate: boot Kodeck locally

- Use an in-process Espressif QEMU Xtensa core. The interpreter is the portable baseline; benchmark native TCG separately if the installed device runtime already permits it. The app does not change the device's security configuration. Use the Kodeck developer emulator factory, not a physical-device factory image.
- Keep the Kodeck profile: ESP32-S3, 16 MiB persistent virtual flash in the private app container, 8 MiB octal PSRAM, 320×240 RGB565 scanout, UART0 for control and logs. Connect these to `KodeckEngine` without SDL or desktop FIFO snapshots.
- The panel uses the Kodeck layout: left stick, right A/B/X/Y diamond, L/R shoulders, and Home. The existing firmware adapter maps the stick to directional deflections, not proportional analog travel. Treat touchscreen-as-guest-peripheral, SD and audio as separate tests.
- On the physical iPhone 6s with networking off: boot to Arclet Home; check simultaneous controls, start an unchanged signed package accepted by the guest and verify persistent flash over restart. Measure startup, FPS and input latency on the phone before calling it playable.
- Respect the existing Arclet package verification and ordinary iOS signing. Keep private builds and keys out of Git; check third-party license obligations before any distribution.

References: [Arclet Studio](https://github.com/ostapyrih/Arclet-Studio), [Espressif's ESP32-S3 QEMU documentation](https://docs.espressif.com/projects/esp-idf/en/stable/esp32s3/api-guides/tools/qemu.html), [Kodeck](https://kodeck.tech/index.html).
