# Yekk

I paid for the whole machine and I'm going to use the whole machine.

Yekk is an image viewer for macOS and Linux, written in Zig. It aggressively caches decoded image data to make interactive use as snappy as possible. It will use all of your RAM if it can, and politely return it when the OS requests.

Runs on macOS 14+ or Linux with X11 or Wayland.
Both platforms support JPEG XL and camera RAW, including
Sony ARW, Canon CR2 and CR3, Nikon NEF, Fujifilm RAF and DNG.
RAW support depends on the camera model.

Download macOS and Linux binaries from [Releases](https://github.com/asingleoat/yekk/releases).

## Performance

Yekk 0.2.10 prepares fit and 100% views faster on macOS. See the
[viewport benchmark](docs/performance.md#macos).

### Large TIFFs

Yekk 0.2.9 supports fit and paged detail views for large 8-bit RGB TIFFs.

Yekk 0.2.8 fits supported 16-bit RGB TIFFs faster. It keeps the
full-resolution pixels for 100% zoom and panning. The test uses
57- and 239-megapixel film scans.

| System | Scan | v0.2.7 | v0.2.8 |
| --- | ---: | ---: | ---: |
| Apple Silicon macOS | 57 MP | 204 ms | 148 ms |
| Apple Silicon macOS | 239 MP | 804 ms | 546 ms |
| x86_64 Linux | 57 MP | 185 ms | 136 ms |
| x86_64 Linux | 239 MP | 635 ms | 462 ms |

See the [test conditions](docs/performance.md#tiff-fit-to-window).

### Viewer comparison

An earlier Linux test reviewed three photos at fit-to-window and 100%.
It then revisited the first two photos.
With 239 megapixel TIFFs, minimum total waiting time was 2.04 s for Yekk,
20.13 s for feh and 32.38 s for imv.

Yekk used more RAM. Its first 100% TIFF view took up to 0.58 s.
feh opened the first JPEG faster than Yekk.

![Waiting time and peak RAM for Yekk, feh and imv during TIFF, JPEG and PNG review](docs/assets/viewer-comparison.svg)

This ReleaseFast Linux CPU test read all image files before each run to warm the
OS file cache.
See the [method, all timings and limits](docs/viewer-comparison.md).

### Camera RAW

On Linux with Yekk 0.2.4, the fastest times from launch to the first fitted photo across three
RAW files were 0.79–0.95 s for Yekk, 1.60–1.78 s for Geeqie, and 3.40–3.43 s
for darktable. Geeqie showed the camera's embedded JPEG. Yekk and darktable
developed the sensor data.

![Time to the first fitted RAW photo in Yekk, Geeqie, and darktable](docs/assets/raw-comparison.svg)

On Apple Silicon, v0.2.5 loaded three landscape RAW files in
4–8% less time than v0.2.4. A rotated Sony ARW took
25% less time. This test measured full-image loading before display.

See the [RAW test method and all timings](docs/raw-comparison.md).

## Build and run

[Nix](https://nixos.org/) supplies Zig master and dependencies at the versions recorded in `flake.lock`.

```sh
nix develop path:.
zig build -Doptimize=ReleaseFast
./zig-out/bin/yekk /path/to/photos
```

With no arguments, Yekk opens the current directory. A file argument opens only
that image. Use `--browse FILE` to include other images from the same directory.
Use `-r` to include subdirectories. Use `--help` to list options.
Use `--aggressive` to preload the rest of the image list while RAM is available.

## Controls

| Control | Action |
| --- | --- |
| Left / Right | Previous / next image |
| Up / Down | Zoom in / out |
| * | Actual size |
| / | Fit to window |
| Left drag | Pan |
| ? | Show key bindings |
| q | Quit |

See the [feh compatibility reference](docs/feh-compatibility.md) for options,
controls, configuration and hook examples.

## Documentation

- [Linux support](docs/linux.md)
- [Architecture](docs/architecture.md)
- [Performance techniques](docs/performance.md)
- [Testing and benchmarks](docs/validation.md)
- [Release packaging](docs/release.md)

Licensed under [GPL-3.0-or-later](LICENSE).
