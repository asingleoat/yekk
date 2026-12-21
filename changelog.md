# Changelog

## 0.2.12 — 2026-12-20

- Open static SVG and SVGZ files on macOS and Linux. Text uses installed fonts.
- Zoom and pan SVGs at the current display resolution. Yekk caches the parsed
  file and the fitted view.

## 0.2.11 — 2026-12-08

- Keyboard and menu zoom now include exact stops at 50%, 100%, 200%, and
  other powers of two, at any window size. The regular zoom steps still apply.
- Keep pixels sharp above 100% zoom with nearest-neighbor scaling.

## 0.2.10 — 2026-12-08

- Fit and pan large images faster on macOS. At 100% zoom, integer-aligned
  views keep the original pixel samples.
- On Apple Silicon, preparing a fit view of a decoded 3.2-gigapixel TIFF took
  8.3 ms, down from 102.9 ms in v0.2.9. Preparing a new 100% view from pixels
  already in memory took 0.30 ms, down from 5.10 ms.

## 0.2.9 — 2026-12-08

- Open large 8-bit RGB TIFFs at fit and 100% zoom. Decode only the strips or
  tiles needed for a detail view and reuse decoded pixels when you pan.
- Fix black views at wide zoom levels on macOS, including nearest-neighbor fit.
- Decode supported still WebP images directly with libwebp.

## 0.2.8 — 2026-12-07

- Fit supported large 16-bit RGB TIFFs faster and reuse the full-resolution
  pixels at 100% zoom and during pans. On a 239 MP scan, fit took
  32% less time on Apple Silicon and 27% less time on x86_64 Linux.

## 0.2.7 — 2026-12-01

- `--reload` rescans open directories and updates the image order. The viewer
  keeps the selected image while it is still on the list.
- Decode supported RGB PNGs faster with less temporary memory.
- Open large RGB16 TIFFs at 100% zoom or higher by decoding the strips or tiles
  needed for the view. Reuse decoded pixels when you pan or return to the image.
  On a 239-megapixel scan at 100% zoom, time to the first frame fell about 90%
  compared with full-image decoding. It fell from 500 ms to 50 ms on Apple
  Silicon and from 417 ms to 39 ms on x86_64 Linux with software rendering.
  These are the fastest of four runs per build with a warm file cache.

## 0.2.6 — 2026-11-24

- Add feh-compatible list output, image decode checks, sort options, and
  filters for image width and height. Load feh themes and mouse bindings.
- Press **Shift+L** to save the current image list. Open the saved list with
  `-f FILE`.
- Set window titles and fonts. View and edit captions in separate text files.
  Show EXIF data or command output over an image.
- Open images in separate windows. Create and export contact sheets, and show
  thumbnails as they load. Click a thumbnail to open the image or run the
  configured action.
- Save a rotated or mirrored copy at full resolution. Use `--edit` to rotate
  or mirror JPEGs in place when the operation can keep every pixel.
- Navigate with terminal keys or signals. Set the desktop wallpaper on macOS
  or through the Wallpaper portal on Linux.

HTTP and HTTPS image URLs remain unsupported.

## 0.2.5 — 2026-11-21

- Load camera RAW files faster on Apple Silicon. Write directly to the final
  16-bit pixel buffer and process rotated images in blocks.
- Use less demosaicing scratch memory on Apple Silicon. Score Bayer RAW
  pixels with SIMD on Apple Silicon and x86_64 Linux.

## 0.2.4 — 2026-11-21

- Open JPEG XL and camera RAW files on macOS and Linux. RAW support includes
  Sony ARW, Canon CR2 and CR3, Nikon NEF, and DNG.
- Develop RAW images in parallel on Apple Silicon using LibRaw. The decoder
  preserves the full-resolution 16-bit output.
- Release temporary RAW pixels earlier to reduce peak memory use on macOS
  and Linux.

## 0.2.3 — 2026-11-15

- Holding a navigation key displays each image for at least one frame. A new
  key press can skip an image that is still loading. Releasing the key stops
  pending repeats.
- `--aggressive` preloads beyond the next and previous images while RAM is
  available. User requests take priority. Memory pressure stops further prefetch
  for the current selection.
- JPEG loading is faster for supported files. Zig performs part of the decoding,
  with the same pixels as libjpeg-turbo and its error recovery. Other variants
  retain their existing decoder. macOS keeps ImageIO where it is faster.
