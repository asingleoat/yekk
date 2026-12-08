# Benchmark results

See the [benchmark charts](../README.md#performance).

Times are the fastest measured with a warm OS file cache. Review times
exclude the fixed inspection pauses. Peak RAM is the highest sampled resident
memory for the viewer. Fit and 100% opens start separate processes.

| Platform | Workload | Yekk 0.2.11 | Comparison |
| --- | --- | ---: | --- |
| Linux | Review three 239 MP TIFFs, wait / peak RAM | 481 ms / 5.73 GiB | feh 13.65 s / 4.62 GiB<br>imv 20.22 s / 5.50 GiB |
| Linux | Review three 23–24 MP JPEGs, wait / peak RAM | 305 ms / 480 MiB | feh 801 ms / 285 MiB<br>imv 963 ms / 579 MiB |
| Linux | Review three 23–24 MP PNGs, wait / peak RAM | 386 ms / 487 MiB | feh 1.27 s / 325 MiB<br>imv 1.89 s / 570 MiB |
| Linux | Open first JPEG fitted | 225 ms | feh 215 ms<br>imv 277 ms |
| Linux | Open 239 MP TIFF, fit / 100% | 403 ms / 114 ms | feh 3.80 s / 3.48 s<br>imv 4.14 s / 4.10 s |
| Linux | Open 604 MP TIFF, 1.13 GB, fit / 100% | 550 ms / 114 ms | feh 6.56 s / 5.70 s<br>imv segmentation fault |
| Linux | Open 1.63 GP TIFF, 2.84 GB, fit / 100% | 1.50 s / 169 ms | feh loader error<br>imv segmentation fault |
| Linux | Open 3.20 GP TIFF, 5.02 GB, fit / 100% | 2.28 s / 147 ms | feh loader error<br>imv segmentation fault |
| Linux | 3.20 GP TIFF, peak RAM at fit / 100% | 12.70 GiB / 442 MiB | — |
| Linux | 3.20 GP TIFF, switch from fit to 100% | 8.9 ms | — |
| Linux | Open Sony A7 III ARW fitted | 659 ms | Geeqie 1.60 s<br>darktable 3.45 s |
| Linux | Open Canon 5D Mark III CR2 fitted | 800 ms | Geeqie 1.78 s<br>darktable 3.46 s |
| Linux | Open Nikon D750 NEF fitted | 815 ms | Geeqie 1.82 s<br>darktable 3.49 s |
| Linux | Decode and fit TIFFs, 57 / 239 MP | 136 ms / 460 ms | Yekk 0.2.7 183 ms / 658 ms |
| macOS | Commit fitted TIFF views, 57 / 239 MP | 146 ms / 528 ms | Yekk 0.2.7 196 ms / 724 ms |
| macOS | Develop Sony A7 III ARW | 297 ms | Yekk 0.2.4 321 ms |
| macOS | Develop Sony A7 III ARW, rotated | 316 ms | Yekk 0.2.4 422 ms |
| macOS | Develop Canon 5D Mark III CR2 | 531 ms | Yekk 0.2.4 550 ms |
| macOS | Develop Nikon D750 NEF | 499 ms | Yekk 0.2.4 515 ms |
| macOS | Prepare RGB8 TIFF viewport, fit / 100% pan | 3.0 ms / 0.20 ms | Core Image 32 ms / 1.9 ms |
| macOS | Prepare RGB16 TIFF viewport, fit / 100% pan | 3.1 ms / 0.48 ms | Core Image 33 ms / 1.2 ms |
| macOS | Prepare JPEG viewport, fit / 100% pan | 3.0 ms / 0.25 ms | Core Image 37 ms / 0.97 ms |
| macOS | Prepare Sony ARW viewport, fit / 100% pan | 4.1 ms / 0.48 ms | Core Image 47 ms / 2.7 ms |
| macOS | Prepare 3.20 GP TIFF viewport, fit / 100% pan | 8.7 ms / 0.22 ms | Core Image 96 ms / 5.0 ms |

Geeqie displays the JPEG embedded in the RAW file. Yekk and darktable develop
the sensor data. See the test methods for [viewer comparisons](viewer-comparison.md),
[RAW loading](raw-comparison.md), and [TIFF and viewport rendering](performance.md).
