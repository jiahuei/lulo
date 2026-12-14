# Media regression fixtures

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

For supported formats, tests cover format recognition, full-resolution decoding, thumbnail bounds and aspect ratio, color-space availability, HEIC alpha, and folder discovery. Lulo [rejects GIF and AVIF by extension](../../../docs/PRODUCT.md#opening-and-navigation). Tests verify the same unsupported-format error for the supplied files and missing files with uppercase extensions. Folder discovery must skip both supplied files.

Tests verify that source bytes remain unchanged and do not print personal metadata. Rendering fidelity and Finder integration still require the interactive macOS checklist.

## Supplied 4K movies

The repository owner supplied these three clips for regression testing on December 13, 2026. Each unmodified file contains five 3840 × 2160 video frames with 4:2:0 chroma and 48 kHz stereo audio.

| File                             | Video                | Audio      |
| -------------------------------- | -------------------- | ---------- |
| `H264-420-8bit-LongGOP-AAC.mp4`  | H.264 High, 8-bit    | AAC-LC     |
| `H264-420-8bit-LongGOP-PCM.MOV`  | H.264 High, 8-bit    | 24-bit PCM |
| `H265-420-10bit-LongGOP-PCM.MOV` | HEVC Main 10, 10-bit | 24-bit PCM |

Package tests verify playable video and audio tracks, extraction of five bounded preview frames and unchanged source bytes. The native viewer checks use temporary copies for filtering and muted playback. The clips are too short for checking audio quality or seeking.

## Synthetic QuickTime movie

`pattern.mov` contains a half-second FFmpeg test pattern with H.264 video and silent 24-bit stereo PCM audio. Its 90-degree track transform turns the 640 × 360 frame into a portrait preview. The package and native viewer checks use it for thumbnail orientation, caching and playback. No camera footage or personal metadata is included.

To regenerate the fixture in a temporary directory, run these commands and copy the resulting `pattern.mov` here.

```sh
ffmpeg -f lavfi -i testsrc2=size=640x360:rate=12 -f lavfi -i anullsrc=r=48000:cl=stereo -t 0.5 -c:v libx264 -pix_fmt yuv420p -c:a pcm_s24le landscape.mov
ffmpeg -i landscape.mov -c copy -metadata:s:v:0 rotate=90 pattern.mov
```

## Synthetic Long-GOP movie

`long-gop.mp4` contains 36 H.264 frames at 12 fps in a single group of pictures. It starts with one keyframe. Every frame is a brighter shade of gray than the previous one. The thumbnail test checks that all five samples are distinct and in order, including when the decoder can choose nearby frames.

To regenerate the fixture, run this command in a temporary directory and copy the resulting file here.

```sh
ffmpeg -f lavfi -i 'nullsrc=s=160x90:r=12:d=3,geq=lum=16+6*N:cb=128:cr=128' -c:v libx264 -pix_fmt yuv420p -g 36 -sc_threshold 0 -crf 12 long-gop.mp4
```
