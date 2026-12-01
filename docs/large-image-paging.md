# Large images and region decoding

Yekk currently loads the full decoded image. Zooming to 100% and panning reuse
those pixels. Workers render only the viewport, the image-display area inside
the window. Available memory, checked sizes and native API constraints limit loading.

**Region decoding** reads and decodes only the source regions needed for a view.
**Image paging** manages which decoded regions remain in memory.
The shared TIFF decoder can read a rectangle for the benchmark below.
The viewer still uses full-image decoding.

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

## Paged-backend requirements

- Keep an overview visible while detail loads.
- Identify blocks by image version, resolution, coordinates and decode settings.
- Use request revisions to control display replacement, not block identity.
- Reuse completed blocks across pans and zooms. Do not schedule duplicate loads.
- Keep storage alive while a view or render job reads it.
- Fit resident blocks, their records and temporary buffers into the image allocation.
- Remove unused blocks under memory pressure.

An image version identifies the image data being decoded. A request revision
identifies the user's latest view. Panning creates a new request, but cached
blocks from the same source can remain useful. See [cache identifiers](cache-and-pressure.md#valid-data-and-current-requests).

Compare against full loading on real file layouts. Measure time to first detail,
repeated pans, decoded bytes, rendering and upload. Returning to a block still in
memory must need no new decoding. Check pixels, block edges, orientation, color
profiles, alpha, invalid offsets and cancellation.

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
