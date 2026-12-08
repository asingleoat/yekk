# Benchmark results

See the [benchmark charts](../README.md#performance).

Yekk results use version 0.2.11. Times are the fastest measured with the
files already in the operating system cache. Peak RAM is the highest
sampled resident memory for the viewer process.

Fit to window shows the whole image. At 100% zoom, one image pixel maps
to one window pixel. MP means megapixels and GP means gigapixels.
The review test sums the waits for new views while opening, zooming and
revisiting three photos. Each launch test starts a fresh process.

For review and launch tests, Linux reads back the window pixels. On
macOS, the timer stops when Yekk submits the frame to Core Animation.
The decode-and-fit test ends when the fitted frame is ready. The
selection-to-submission test includes handing the fitted frame to the
window system. Tests that prepare a view from decoded pixels start
with the source image in memory. Both machines use the same input
files and viewport sizes for these tests, with eight decode workers.

| Workload | Linux · AMD Ryzen 9 7950X | macOS · Apple M1 Max | Other Linux viewers |
| --- | ---: | ---: | --- |
| Review three 239 MP TIFFs, total time waiting for views / peak RAM | 481 ms / 5.73 GiB | 753 ms / 5.67 GiB | feh 13.65 s / 4.62 GiB<br>imv 20.22 s / 5.50 GiB |
| Review three JPEGs averaging 23.6 MP, total time waiting for views / peak RAM | 305 ms / 480 MiB | 401 ms / 780 MiB | feh 801 ms / 285 MiB<br>imv 963 ms / 579 MiB |
| Review three PNGs averaging 23.6 MP, total time waiting for views / peak RAM | 386 ms / 487 MiB | 415 ms / 545 MiB | feh 1.27 s / 325 MiB<br>imv 1.89 s / 570 MiB |
| Launch to first view of a 24 MP JPEG, fit to window | 225 ms | 333 ms | feh 215 ms<br>imv 277 ms |
| Launch to first view of 239 MP TIFF, fit to window / 100% zoom | 403 ms / 114 ms | 722 ms / 244 ms | feh 3.80 s / 3.48 s<br>imv 4.14 s / 4.10 s |
| Launch to first view of 604 MP TIFF, 1.13 GB, fit to window / 100% zoom | 550 ms / 114 ms | 1.01 s / 234 ms | feh 6.56 s / 5.70 s<br>imv segmentation fault |
| Launch to first view of 1.63 GP TIFF, 2.84 GB, fit to window / 100% zoom | 1.50 s / 169 ms | 1.95 s / 268 ms | feh loader error<br>imv segmentation fault |
| Launch to first view of 3.20 GP TIFF, 5.02 GB, fit to window / 100% zoom | 2.28 s / 147 ms | 3.83 s / 263 ms | feh loader error<br>imv segmentation fault |
| Peak RAM opening a 3.20 GP TIFF, fit to window / 100% zoom | 12.70 GiB / 442 MiB | 12.66 GiB / 443 MiB | — |
| Launch to first fitted view of a 24 MP Sony RAW | 659 ms | 513 ms | Geeqie 1.60 s<br>darktable 3.45 s |
| Launch to first fitted view of a Canon 5D Mark III RAW (CR2) | 800 ms | 939 ms | Geeqie 1.78 s<br>darktable 3.46 s |
| Launch to first fitted view of a Nikon D750 RAW (NEF) | 815 ms | 723 ms | Geeqie 1.82 s<br>darktable 3.49 s |
| Read, decode and prepare a fitted frame, 57 / 239 MP TIFFs | 135 ms / 456 ms | 145 ms / 542 ms | — |
| From selection to sending the fitted frame to the window system, 57 / 239 MP TIFFs | 137 ms / 464 ms | 146 ms / 528 ms | — |
| Convert a 24 MP Sony RAW to 16-bit RGB | 541 ms | 299 ms | — |
| Convert a rotated 24 MP Sony RAW to 16-bit RGB | 582 ms | 316 ms | — |
| Convert Canon 5D Mark III RAW to 16-bit RGB | 691 ms | 529 ms | — |
| Convert Nikon D750 RAW to 16-bit RGB | 702 ms | 488 ms | — |
| Prepare a view from decoded pixels, 8-bit RGB TIFF, fit to window / pan at 100% zoom | 19 ms / 0.23 ms | 3.1 ms / 0.14 ms | — |
| Prepare a view from decoded pixels, 16-bit RGB TIFF, fit to window / pan at 100% zoom | 18 ms / 0.23 ms | 3.1 ms / 0.24 ms | — |
| Prepare a view from decoded pixels, JPEG, fit to window / pan at 100% zoom | 23 ms / 0.20 ms | 3.0 ms / 0.14 ms | — |
| Prepare a view from decoded pixels, 18 MP Sony RAW, fit to window / pan at 100% zoom | 22 ms / 0.22 ms | 6.0 ms / 0.27 ms | — |
| Prepare a view from decoded pixels, 3.20 GP TIFF, fit to window / pan at 100% zoom | 56 ms / 0.21 ms | 7.1 ms / 0.17 ms | — |

Geeqie displays the JPEG embedded in the RAW file. Yekk and darktable develop
the sensor data. See the test methods for [viewer comparisons](viewer-comparison.md),
[RAW loading](raw-comparison.md), and [TIFF and viewport rendering](performance.md).
