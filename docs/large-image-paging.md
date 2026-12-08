# Large images and region decoding

**Region decoding** reads and decodes only the source regions needed for a view.
**Image paging** manages which decoded regions remain in memory.

On macOS and Linux, Yekk can open a large TIFF at 100% zoom with
`yekk --zoom 100 scan.tif`. Workers decode the strips or tiles that intersect the
visible part of the image. This applies to supported 8-bit and 16-bit RGB TIFFs
when the first view needs at most half of the blocks. The decoder maps the
visible region through the orientation stored in the file.

As you pan, Yekk decodes new blocks and keeps blocks it has already decoded.
Returning to an area uses those pixels while the image stays in the cache.
All blocks share one image allocation. It reserves address space for the full
image, and workers write pixels only for the blocks they decode.

Fit-to-window needs pixels across the source image and decodes any remaining
blocks. Rotating or mirroring the view can also fill the remaining blocks.
If you first open a single-resolution TIFF at fit-to-window, Yekk decodes the
full image and reuses those pixels for detail views. When the file layout and
color profile permit it, Yekk builds a smaller image for the fitted view.
Both sets of pixels share one allocation. On macOS, when the source exceeds
the renderer's input size, Yekk renders from smaller crops or samples the
original pixels into the viewport in nearest-neighbor mode.

## File layout determines decode work

A source block is a separately compressed unit, such as a TIFF strip or tile.
A small viewport can intersect only part of a block, but the decoder can still
need to decompress the whole block. Cropping an already decoded image does not
reduce that work.

| Source layout | Decode constraint |
| --- | --- |
| Tiled TIFF | Decode independent rectangular tiles that intersect the view. |
| Small TIFF strips | Decode full-width row strips, including pixels outside the view. |
| Large compressed strips | A small view can require a large sequential decode. |
| Image pyramid | Choose a resolution level, then its intersecting blocks. |
| Other formats | Random access and downsampling depend on the decoder. |

An **image pyramid** stores the same picture at several resolutions.
A smaller level can provide the fit-to-window overview. Full-resolution blocks
provide detail at 100%. Generating a pyramid adds initial work or temporary storage.
It must improve viewing latency over full loading without changing source files.

## TIFF benchmark

The probe compares a centered 2048×1536 region with a full decode using the
same TIFF decoder. It uses 16-bit RGB TIFFs with top-left orientation.
An RGB16 pixel stores 16 bits for each red, green and blue sample.

```sh
nix develop path:.
zig build build-tiff-probe -Doptimize=ReleaseFast
./zig-out/bin/yekk-tiff-probe full scan.tif 8
./zig-out/bin/yekk-tiff-probe region scan.tif 8
./zig-out/bin/yekk-tiff-probe region-verify scan.tif 8
./zig-out/bin/yekk-tiff-probe blocks-cached scan.tif
```

`region-verify` compares every output pixel with the matching part of a full
decode. `blocks-cached` follows a fixed sequence of pans and holds every
intersecting strip or tile in memory for that sequence.

These are the minimum times from 16 runs of each mode per scan, with eight
workers and warm file data. Timing includes opening the file and writing the
decoded pixels. Each region output matched the corresponding full decode.

| Test system | RGB16 film scan | Full decode | Region decode | Strips decoded for region |
| --- | --- | ---: | ---: | ---: |
| Apple Silicon macOS | 9153×6230 | 119 ms | 32 ms | 22 of 82 |
| Apple Silicon macOS | 17151×13958 | 465 ms | 52 ms | 39 of 349 |
| x86_64 Linux | 9153×6230 | 111 ms | 28 ms | 22 of 82 |

Return pans in the block cache probe required zero new strip decodes. Both
scans store one resolution. A fit-to-window view still needs data from across
the source image. These timings stop before rendering and display.

For synthetic checks, run `generate NEW_FILE tiles` followed by
`blocks-cached NEW_FILE --verify-synthetic`. Other layouts are `strips` and
`single-strip`. The generator refuses to overwrite existing files.
See [benchmarking](validation.md#benchmarking-and-profiling).
