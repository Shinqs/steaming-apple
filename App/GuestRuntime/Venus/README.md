# Pinned Venus runtime

The accelerated build uses the arm64 `libkrun.1.dylib` at
`Local/GPU/runtime-1.19.8-venus-vsock-fixed/libkrun.1.dylib`. The source file and the
packaged copy must both match `patched-runtime.sha256`. The input already has
the ad hoc code signature that passed the native M5 workload tests. In four
isolated guest runs the display-only socket buffer reduced the median
sender-to-acknowledgment time from roughly 3.6 ms to 1.5 ms at 60 Hz. The
fixed-frame patch adds an optional private DAX buffer for the Sharp mode.

To stage the exact tested binary from the retained build result, run these
commands from the project root. The signatures and digest are checked again by
`App/GuestRuntime/build.sh` when it assembles the worker package.

```sh
transport="$PWD/Local/GuestRuntime/Results/SharedFrameProbe0333.nicJ8HaY/Game/FixedExportReview/PrivateRuntime"
gpu="$PWD/Local/GPU"
mkdir -p "$gpu/runtime-1.19.8-venus-vsock-fixed"
cp -cnP "$transport/libkrun.1.dylib" \
  "$gpu/runtime-1.19.8-venus-vsock-fixed/libkrun.1.dylib"
(cd "$gpu" && shasum -a 256 -c ../../App/GuestRuntime/Venus/patched-runtime.sha256)
codesign --verify --strict "$gpu/runtime-1.19.8-venus-vsock-fixed/libkrun.1.dylib"
```

## Source and build provenance

The input archive, local patches and embedded init digests are in `Origins.txt`.
Use the `v1.19.8` libkrun source archive and the `0.10.4e-krunkit` virglrenderer
archive at commit `bfec2d27c3953ee0530c459c2f5d042c2b619fa1`.
[libkrun source archive](https://github.com/containers/libkrun/archive/refs/tags/v1.19.8.tar.gz) · [virglrenderer source archive](https://gitlab.freedesktop.org/slp/virglrenderer/-/archive/0.10.4e-krunkit/virglrenderer-0.10.4e-krunkit.tar.gz) · [Homebrew formula](https://github.com/Homebrew/homebrew-core/blob/8519adc80658d00293981c663c729a43f77f4ef6/Formula/lib/libkrun.rb)

The embedded init is the exact AArch64 ELF returned by `krun_get_default_init`
in the original signed Homebrew dylib whose digest is preserved in
`local-runtime.sha256`. Its offset is `4331116` and its length is `1824736`
bytes. The ELF section table ends at the same byte as the API's reported
extent. The original extraction receipt is `pinned-init.provenance.json` in
the retained build result.

Apply `venus-fence-lifetime.patch` with `patch -p1` from the clean renderer
source root. Build it with Apple clang 21.0.0 and Meson 1.5.2 in release mode
with `-Dvenus=true -Drender-server=false -Ddefault_library=static`. Use the
Venus protocol 1.1.3 headers, MoltenVK 1.4.2 headers and libepoxy 1.5.10.
The retained `renderer-build` records the Meson options, compiler include
paths and generated pkg-config inputs. The archive used for linking is
`mac-prefix/usr/lib/libvirglrenderer.a`, including the renderer's Mesa
objects. Keep the original libkrun firmware, MoltenVK and libepoxy pins.

Apply `display-vsock-send-buffer.patch` with `patch -p1` from the clean libkrun
source root. The patch raises send capacity for the private display socket on
macOS. The input and audio sockets keep their existing configuration.
Then apply `fixed-frame-dax.patch` with `patch -p1`. Its worker interface
exposes a single fixed-size anonymous frame buffer through virtiofs DAX.

The successful link used Rust 1.100.1 in isolated toolchain and Cargo
directories. From the patched libkrun source root, with `proof` set to
`$PWD/Local/GuestRuntime/Results/venus-teardown-fix` before changing directories
and `PKG_CONFIG` set to the local pkg-config executable, run the
following command against the reconstructed static renderer and symlinks to
the pinned MoltenVK and libepoxy dylibs in `mac-prefix/usr/lib`.

```sh
CARGO_INCREMENTAL=0 \
  RUSTFLAGS='-C link-arg=-Wl,-headerpad_max_install_names' \
  KRUN_INIT_BINARY_PATH="$proof/pinned-init.elf" \
  PKG_CONFIG_SYSROOT_DIR="$proof/mac-prefix" PKG_CONFIG_ALL_STATIC=1 \
  cargo rustc --locked --release -p libkrun --lib --features blk,net,gpu -j 1 \
    -- -L "native=$proof/mac-prefix/usr/lib" \
    -C link-arg=-lMoltenVK -C link-arg=-lepoxy
```

Set the library ID to `@rpath/libkrun.1.dylib` with `install_name_tool`. Change
the two `@rpath` dependencies on `libMoltenVK.dylib` and `libepoxy.0.dylib` to
`@loader_path` paths and sign locally with `codesign --force --sign - --timestamp=none`.
The retained `display-vsock-buffer` result includes the complete build recipe,
signed binary, provenance and the four guest test receipts. Build paths and
toolchain versions can affect the resulting binary. Validate independently
rebuilt binaries with the guest workload and a clean shutdown before pinning them.

The retained `venus-teardown-fix` result contains the original renderer build,
its logs and the AArch64 init used as input.
