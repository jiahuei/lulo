# Real-photo regression fixtures

`DSCF2143-LR-light.jpg` is the unmodified smaller JPEG variant supplied by the repository owner for navigation-performance and metadata regression testing. The owner explicitly authorized publishing the image and all its embedded metadata, including GPS coordinates and altitude, on November 5, 2026. This is a specific exception to the repository's general rule against committing personal photos or metadata.

The smaller variant is 837,172 bytes and retains the same shooting and GPS metadata as the initially supplied image. The image is a 4085 × 6128 JPEG from a Fujifilm X-S20. Tests cover its shooting details, capture-time offset, GPS coordinates, altitude, full-resolution decoding, and unchanged source bytes. The performance tool uses this same fixture; it does not generate or substitute a smaller photo.

## Additional image formats

The repository owner supplied the Windows BMP, JPEG XL, WebP, and HEIC files for public regression tests on November 12, 2026, including their embedded metadata. On December 13, 2026, the owner requested the OS/2 BMP, GIF, and AVIF fixtures. The files are unmodified copies and specific exceptions to the restriction on personal-photo fixtures. The AVIF contains the same GPS data as the WebP.

| File                     | Encoding           | Display dimensions |
| ------------------------ | ------------------ | ------------------ |
| `DSCF2180-LR-16.bmp`     | 16-bit Windows BMP | 156 × 104          |
| `DSCF2180-LR-24.bmp`     | 24-bit Windows BMP | 156 × 104          |
| `DSCF2180-LR-24-OS2.bmp` | 24-bit OS/2 BMP    | 156 × 104          |
| `DSCF2180-LR-32.bmp`     | 32-bit Windows BMP | 156 × 104          |
| `DSCF2180-LR.jxl`        | JPEG XL            | 624 × 416          |
| `DSCF2180-LR.webp`       | WebP               | 624 × 416          |
| `IMG_0308.heic`          | HEIC with alpha    | 1576 × 2100        |
| `DSCF2180-LR.gif`        | GIF                | 312 × 208          |
| `DSCF2180-LR.avif`       | AVIF               | 624 × 416          |

For supported formats, tests cover format recognition, full-resolution decoding, thumbnail bounds and aspect ratio, color-space availability, HEIC alpha, and folder discovery. For GIF and AVIF, tests check that Image I/O can read the images at the expected dimensions, while Lulo reports an unsupported format and skips them during folder discovery.

Tests verify that source bytes remain unchanged and do not print personal metadata. Rendering fidelity and Finder integration still require the interactive macOS checklist.
