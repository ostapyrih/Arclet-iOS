# Arclet iOS

Private side project, independent of Arclet OS and Arclet Studio. The target is a **standalone firmware emulator** for an iPhone 6s on iOS 15, using the Kodeck v0.5 layout. It does not need a Mac after installation. The first boot needs internet; later boots use the existing virtual flash and cached boot ROM offline.

**Status:** iOS control/display shell and protocol tests. The Espressif QEMU core is not linked yet. This isn't an installable emulator release and cannot boot Arclet OS yet.

Battery lives inside Arclet OS: the launcher shows the actual iPhone percentage, a charging bolt, or a full-battery check. Existing installs gain the new charge indicator via the normal signed Studio S3 update in Settings → Updates; existing saves stay in place.

## Build the shell

Open `ArcletPad.xcodeproj` on a Mac with Xcode that supports the iOS 15 deployment target. For a compile-only build:

```sh
xcodebuild -project ArcletPad.xcodeproj -target ArcletPad -sdk iphoneos \
  CODE_SIGNING_ALLOWED=NO build
```

For installation use Xcode's normal development signing with the appropriate team and a connected device. The compile-only build cannot be installed on a stock iPhone.

The production IPA does not include Arclet OS. When no guest disk exists, Start Arclet downloads the signed Studio S3 manifest and factory from the latest [official Arclet OS release](https://github.com/ostapyrih/Arclet/releases/latest). Arclet verifies the system signature and factory digest before creating the flash. Retry Setup retries failed downloads; an existing guest disk is kept, not updated or overwritten. The boot ROM is separately downloaded and verified on first use.

Run the portable input/frame conversion tests:

```sh
mkdir -p /tmp/arclet-ios-tests
swiftc ArcletPad/Kodeck.swift ArcletPad/RGB565.swift Tests/main.swift -o /tmp/arclet-ios-tests/adapter
/tmp/arclet-ios-tests/adapter
```

## Smoke-test the signed guest on desktop

The guest workflow downloads the same signed Studio S3 factory as the iOS build. It verifies the manifest, size and digest once and boots the same image as Kodeck and Mono; it does not rebuild Arclet OS. To run the native-QEMU check locally with Espressif QEMU and OpenSSL 3:

```sh
WORK=$(mktemp -d)
mkdir -p "$WORK/studio-s3"
python3 tools/stage-studio-factory.py --output "$WORK/studio-s3/firmware.factory.bin"
curl -fsSL https://raw.githubusercontent.com/ostapyrih/Arclet/ffcca61e7d8c54621af2dae122ed5581474f861c/os/tools/check-studio-s3-boot.py \
  -o "$WORK/check-studio-s3-boot.py"
for profile in kodeck mono; do
  python3 "$WORK/check-studio-s3-boot.py" --qemu /path/to/qemu-system-xtensa \
    --factory "$WORK/studio-s3/firmware.factory.bin" --profile "$profile" || exit 1
done
```

The boot check is offline and proves guest UART readiness and profile selection, not playable FPS or iOS compatibility. Record the verified firmware and QEMU versions alongside results.

## Next gate: boot Kodeck locally

- Use an in-process Espressif QEMU Xtensa core. The interpreter is the portable baseline; benchmark native TCG separately if the installed device runtime already permits it. The app does not change the device's security configuration. Use the signed shared Studio S3 factory, not a physical-device factory image.
- Keep the Kodeck profile: ESP32-S3, 16 MiB persistent virtual flash in the private app container, 8 MiB octal PSRAM, 320×240 RGB565 scanout, UART0 for control and logs. Connect these to `KodeckEngine` without SDL or desktop FIFO snapshots.
- The display uses Metal only: the worker uploads complete RGB565 frames directly, and the shader unpacks pixels with nearest-neighbor scaling. If Metal cannot start or present, Arclet reports it instead of switching renderers.
- The panel uses the Kodeck layout: left stick, right A/B/X/Y diamond, L/R shoulders, and Home. The existing firmware adapter maps the stick to directional deflections, not proportional analog travel. Treat touchscreen-as-guest-peripheral, SD and audio as separate tests.
- On the physical iPhone 6s with networking off: boot to Arclet Home; check simultaneous controls, start an unchanged signed package accepted by the guest and verify persistent flash over restart. Measure startup, FPS and input latency on the phone before calling it playable.
- Respect the existing Arclet package verification and ordinary iOS signing. Keep private builds and keys out of Git; check third-party license obligations before any distribution.

References: [Arclet Studio](https://github.com/ostapyrih/Arclet-Studio), [Espressif's ESP32-S3 QEMU documentation](https://docs.espressif.com/projects/esp-idf/en/stable/esp32s3/api-guides/tools/qemu.html), [Kodeck](https://kodeck.tech/index.html).

## Licensing

The original Arclet-iOS host source owned by Ostap Pyrih is available under the [MIT License](LICENSE). This does not relicense third-party code or grant an MIT license for the combined binary. QEMU, bundled libraries, guest firmware, and any third-party material retain their applicable terms. Distribution of a binary must satisfy all applicable licenses and include required notices and corresponding source.
