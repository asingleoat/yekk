# Viewer comparison

This test measures time spent waiting while reviewing three photos.
It compares Yekk, feh and imv on one Linux machine.
Yekk also runs the same workflow on an Apple M1 Max.
See the [benchmark results](benchmark-results.md).

## Task

1. Open photo 1 fitted to the window. Inspect it at 100%, then fit it again.
2. Do the same for photos 2 and 3.
3. Return to photo 2, inspect it at 100%, then fit it again.
4. Return to photo 1 and inspect it at 100%.

At 100%, one source pixel maps to one window pixel.
After opening or switching photos, wait two seconds at fit-to-window, including
return visits. Wait one second after each 100% view. Do not pause after a fit reset.
These pauses allow background loading and represent inspection time.

The main result is the sum of the 14 action times, excluding the fixed pauses.
Use the fastest complete run of six for each viewer and format.

## Conditions

- AMD Ryzen 9 7950X, 16 cores; 125 GiB usable RAM. Other jobs ran on the machine.
- Portable x86_64 Yekk 0.2.11, feh 3.13.1 and imv 5.0.1.
- Three 239 MP RGB TIFF scans, 16 bits per channel, with Deflate compression, 1.09–1.24 GB each.
- The JPEG copies use 8-bit RGB and quality 90. Two measure 5400 × 4395
  pixels and one measures 5400 × 4320 pixels. The files are 5–14 MB each.
- The PNG copies use the same decoded pixels and dimensions as the JPEGs.
  Use `vips pngsave --strip` to remove extra metadata.
- A 960×640-pixel window on a private Xvfb X11 display at scale 1.
- Yekk uses SDL software rendering; imv uses Mesa software OpenGL. feh uses Imlib2.
- Yekk uses its default prefetch and cache policy. imv uses its default policy.
  feh uses a 2,047 MiB cache. This is one MiB below its
  [documented limit](https://man.finalrewind.org/1/feh/) and fits Imlib2's signed
  integer cache-size interface.
- The macOS run uses the same files, actions and 960×640 viewport. A timing
  hook in a v0.2.11 benchmark build records each Core Animation layer commit
  and schedules the next action. It runs six times per format.

Read all three files before starting each viewer process. This populates the OS
file cache. Each process starts with no decoded images. The runner records
each process's cumulative physical reads as `physical_read_bytes`.

Run all six viewer-order permutations once, in a fixed shuffled order. Keep every
completed trial. Minimum times reduce the effect of unrelated work that can delay
execution. Small differences remain inconclusive.

## Individual TIFF opens

The open test uses the same hosts and window size. It starts a separate
viewer process for each fitted view and each 100% view. It uses one 239 MP RGB
TIFF with 16 bits per channel and three larger RGB TIFFs with 8 bits per channel.
The 604 MP TIFF uses LZW compression. The 1.63 GP and 3.20 GP TIFFs use Deflate.
Turn off Yekk prefetch. Read the test file into the OS cache before each
open. Use the fastest of four successful runs. Retry imv failures with a
120-second deadline to distinguish process exits from timeouts.

RAM figures give peak resident memory for the viewer process.

## Measurement limits

On Linux the test driver sends an X11 key event, then reads the complete client
window. Timing stops when its pixels match an untimed reference for that viewer
and task step. Earlier previews do not end the timer unless they match the
reference. On macOS the timing ends when the app commits the requested view to
its Core Animation layer. This endpoint precedes screen readback.
Startup timing begins before launching the process supervisor on both systems.

Reference captures must be stable and show the expected image and zoom.
Each viewer has its own references because filtering and color conversion differ.
The test checks when a view is ready, not equal image quality.

Readback, hashing and a two-millisecond polling pause add measurement overhead.
The Linux run uses an off-screen CPU renderer. The viewer tests do not measure
physical screen latency, storage-cold loads or long browsing sessions under
memory pressure. The scans are private and are not distributed.

## Repeat the task

Enter the Nix shell as described in the [README](../README.md#build-and-run).
Build with the recorded mode and CPU target:

```sh
zig build -Doptimize=ReleaseFast -Dcpu=baseline
```
Use a new output directory for each binary, configuration or image set.
On Linux, get the benchmark tools from the pinned Nix input:

```sh
mkdir -p dist
nix build --impure --expr '
  let f = builtins.getFlake ("git+file://" + toString ./.);
      p = import f.inputs.nixpkgs-unstable { system = builtins.currentSystem; };
  in p.buildEnv {
    name = "viewer-benchmark-tools";
    paths = [ p.feh p.imv p.openbox p.xorg-server p.procps
      (p.python3.withPackages (ps: [ ps.python-xlib ps.pillow ps.matplotlib ])) ];
  }' --out-link dist/viewer-tools
export PATH="$PWD/dist/viewer-tools/bin:$PATH"
```

```sh
python3 scripts/compare-viewers.py --calibrate --output dist/viewers \
  --yekk zig-out/bin/yekk --build-mode ReleaseFast photo1.tif photo2.tif photo3.tif
python3 scripts/compare-viewers.py --rounds 6 --output dist/viewers \
  --yekk zig-out/bin/yekk --build-mode ReleaseFast photo1.tif photo2.tif photo3.tif
```

Repeat with JPEG and PNG files, using a new output directory for each format.

Inspect the reference captures before accepting timings. Raw measurements, logs
and captures stay under `dist/`. GUI processes run under the supervisor and input
is restricted to the display created by the script.
