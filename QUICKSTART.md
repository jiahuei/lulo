# Development setup

For first-time MacBook setup, signing, and Mac App Store publication, follow [APP_STORE_CHECKLIST.md](APP_STORE_CHECKLIST.md).

Run commands from the repository root. Lulo targets macOS 14+. The [macOS workflow](.github/workflows/macos.yml) uses **Xcode 27.2 (27B52), Apple Swift 6.4.2** on the `xcode-27` runner. Xcode 27.2 requires macOS 26.6 or later. AppKit, Image I/O, and interactive verification require macOS.

Open `Lulo.xcodeproj` in your selected Xcode and run the shared **Lulo** scheme. See [Build and test](#build-and-test) for command-line checks and local signing. The initial implementation needs the interactive macOS verification below before release.

- [Product behavior and decisions](docs/PRODUCT.md)
- [Interactive macOS verification](docs/MACOS-VERIFICATION.md)
- [App icon artwork and exports](docs/APP-ICON.md)
- [Agent guidelines](AGENTS.md)
- [Swift and macOS conventions](docs/CONVENTIONS.md)

## Download a PR test build

Every pull request, including drafts, runs the macOS workflow and uploads `Lulo-macOS-universal` after tests, analysis, and packaging succeed. Its **Lulo test build** comment links directly to the downloadable artifact and identifies the source commit. The workflow run summary also contains the download link. Builds support Apple Silicon and Intel Macs running macOS 14 or later.

1. Sign in to GitHub and follow the PR's download link. Artifacts are retained for 30 days; rerun the PR's macOS workflow if the download has expired.
2. Unzip the downloaded artifact, then unzip `Lulo-macOS-universal.zip` inside it. The inner ZIP preserves the app bundle's executable permissions and signature.
3. Move `Lulo.app` to Applications and open it.
4. The app is ad-hoc signed with the user-selected read/write sandbox entitlements, but is not Apple-notarized. After the first blocked launch, use **System Settings > Privacy & Security > Open Anyway** for this app. See [Apple's instructions](https://support.apple.com/102445).

No Xcode or signing credentials are needed to try these builds. They are development previews; follow [the interactive verification checklist](docs/MACOS-VERIFICATION.md) when testing them. CI validates the signature and entitlements and performs a short launch, but does not verify Gatekeeper's downloaded-app flow or interactive sandbox grants on your laptop.

The comment workflow uses `workflow_run` and becomes active once `.github/workflows/pr-build-comment.yml` is on the default branch. The initial implementation PR receives a manually posted download link. Subsequent builds update one bot comment; failed builds replace the link with their status, and obsolete commits do not overwrite newer commit links. While a new build is running, the previous comment still identifies the previous build's commit. Fork PRs may need the repository owner's normal Actions approval before building.

## Build and test

For the Mac App Store installation, follow [the Xcode setup instructions](APP_STORE_CHECKLIST.md#2-set-up-the-macbook). If you installed Xcode 27.2 to match CI, select it in the current shell with the following command.

```sh
export DEVELOPER_DIR=/Applications/Xcode_27.2.app/Contents/Developer
```

Run the checks in the same shell with your selected Xcode.

```sh
xcodebuild -version
swift --version
swift format lint --strict --recursive Package.swift Sources Tests App tools
swift test
xcodebuild -project Lulo.xcodeproj -scheme Lulo -configuration Debug -destination 'platform=macOS' -derivedDataPath build CODE_SIGNING_ALLOWED=NO build analyze
```

The shared Lulo scheme builds `build/Build/Products/Debug/Lulo.app`. The unsigned build validates compilation and static analysis; it does not validate sandbox enforcement. For interactive testing, open `Lulo.xcodeproj`, select the Lulo scheme, select a local signing identity/team in Xcode without committing those settings, and run with `App/Lulo.entitlements`. The entitlements enable App Sandbox and user-selected read/write file access for confirmed Gallery transfers and Move to Trash. Follow [the macOS verification checklist](docs/MACOS-VERIFICATION.md).

The Swift package contains `LuloCore` for preferences, ordering, selection, and zoom, and `LuloImaging` for Image I/O, AVFoundation and file access. Tests generate small synthetic images in temporary directories, including HEIF through macOS Image I/O. The [fixture README](Tests/LuloImagingTests/Fixtures/README.md) lists the supplied files used to test supported formats and the rejection of GIF and AVIF. There are no external package dependencies. Linux cannot run the Image I/O tests or build the application.

Format changed Swift files with the pinned toolchain:

```sh
swift format format --in-place --recursive Package.swift Sources Tests App tools
```

## Package the test app locally

With the pinned Xcode toolchain selected, run:

```sh
bash tools/package-app.sh
```

This builds a universal Release app, signs it ad-hoc with `App/Lulo.entitlements`, and writes `build/distribution/Lulo-macOS-universal.zip`. It extracts that ZIP into a temporary directory, checks both architectures, executable permissions, app icon metadata and ICNS decoding, signature integrity, and exact sandbox entitlements, then performs a three-second launch and prints the ZIP's SHA-256 checksum. It does not require a Developer ID certificate or publish a release.

## Native UI previews

After the unsigned Debug build, capture the actual AppKit viewer in light/dark appearance and at regular/compact sizes:

```sh
bash tools/render-previews.sh
```

The command compiles the current view/controller with a small preview entry point, reusing the build's package objects. It generates a synthetic image, declines the folder permission sheet, captures native view hierarchies under `build/previews/`, checks that the image area remains usable with the inspector open, and exercises multiple rating/type checkbox selections, group intersection, deselection recovery, status summaries, and the real Clear Filters button. It also navigates temporary copies of the approved real-photo fixture through actual canvas arrow events, checking wrapping, reversals, rapid selections, superseded opens, and matching image/metadata state. Loading checks require retained pixels and zoom before completion, the latest filename overlay, overlay dismissal on completion/failure, and recovery through corrupt files. Compact light/dark loading captures include a long filename. A deterministic barrier also holds a scan after its first metadata read while the actual controller opens another session; the check requires the new image to load before releasing the scan, then verifies prompt cancellation, unchanged new-session selection, and release of the old grant. Early-tile checks hold a scan after it lists the files and verify tiles and thumbnails before the metadata, the final order and selection, a scrolled-away position in Preview and Rows, an image opened during the scan, a directly opened symbolic link and hidden file that keep their rating when the scan starts before they decode, filters checked while a directly opened image decodes, which must clear the previous image at once, and a refresh that fails before a retry succeeds. Trash checks use synthetic files and a controlled operation to cover confirmation, cancellation, failure, next-image selection, last-image removal, and completion after another file opens. The native check exercises the actual File and View menus alongside the Gallery toolbar button. After the last image with single-file access goes to Trash, it verifies the disabled navigation commands, supported-format footer and Open File action. Package tests exercise the actual macOS Trash API and verify that bytes survive the move. CI uploads these PNGs as the `native-previews` artifact for seven days. `bash tools/render-previews.sh <output-directory> <app-source-directory>` can render another revision's view/controller for comparison.

The minimum-zoom check sizes its fixture for the display’s backing scale so the image spans one point at 1% zoom. It checks for visible pixels in both 1× and 2× bitmaps. Sort & Filter checks bring the viewer to the front, click once and wait up to five seconds for a visible popover containing the rating controls. Failures identify the calling line and distinguish a missing toolbar button, a missing popover and missing controls.

Cached-navigation checks prewarm the real image store and verify both Next and Previous replace the image without presenting a loading overlay, including when the preceding request left an overlay visible. Package tests verify that loading feedback is requested for cache misses, eviction, changed files, and new sessions, but not for hits, canceled queued work, or reused completed prefetches.

Toolbar checks exercise both viewing-mode segments after manual zoom, verify double-click synchronization, and require new or reopened viewers to start in Fit to Window. Native arrow checks also verify off-center cursor anchoring, mode/region preservation during navigation and error recovery, and Fit resets on explicit opens. Portable zoom tests cover relative positions across image sizes, backing scales, letterboxing, and pan limits. Filter checks verify checked-box counts through the icon button's accessibility label and tooltip. Gallery checks verify the Preview default, Preview / Rows button order and actions, accessible selection, and synchronization with menu actions. Queued mouse-down/up events go through NSApplication at each layout button's center and four edges at regular/compact widths; checks cover cancellation when releasing outside each of the four edges and a toolbar-state update while AppKit is tracking a held click. Ordinary gestures queue mouse-down, drag, and mouse-up in order without a timer; the held-click check schedules its update during native tracking and appends the release after any pending drag. Icon buttons keep their names in accessibility labels and tooltips and leave the native cell title empty so an invisible title cannot extend the hit area beyond their visible bounds. These checks guard against dead zones inside the custom-drawn layout buttons and exercise native hit testing and tracking beyond `performClick`; hardware mouse/trackpad verification remains in the interactive checklist. They also verify that entering the grid resets to Fit, the toggle is replaced by layout/size controls in the grid, and it returns in Fit when opening a gallery image.

The Gallery transfer check filters synthetic images to three stars or higher. It tests boxes from tiles and gaps, additive boxes, Shift-click, Shift-arrows and Command-click in both layouts. It sends Command-A through the Edit menu and checks the footer, folder focus and destination cancellation. It creates a filename conflict in a temporary folder, verifies the alert and both files' bytes, resolves the conflict and retries the failed move. It checks focus wraparound and confirms lower-rated files stay in place. Other native checks cover stationary drag scrolling, unfinished metadata and a completed scan awaiting display when another refresh begins. Native checks toggle the companion checkbox in Copy, Move, Delete selected and viewer Trash, compare the counts and filenames, and exercise a 1,200-file prompt. They use a temporary directory for Trash and verify that single-file access leaves companions untouched. Package tests cover included and excluded companions, shared files, late additions, replaced links, destination conflicts, retries and invalid sources.

At window widths of 720 and 1000 points, the scrolling check sends wheel events to the scroll view in Preview and Rows. It checks that a thumbnail loads while its row is still 32 points below the viewport and that each visible tile draws within its bounds. Movie checks cover scrolling into and out of view and a delayed portrait thumbnail that moves a movie across the edge of the viewport in either direction without further scrolling.

Gallery checks verify that all 80 synthetic images have cached thumbnails before scrolling, even with a corrupt file in the folder. A 60-file test supplies a reversed listing and pauses a background decode. At window widths of 720 and 820 points, the first new decode after a jump must be for a tile in the viewport. This covers both single-column and multi-column grids. The test then reverses the sort direction, applies a rating filter and scrolls again. It verifies that the remaining offscreen files follow the updated direction with hidden files last. A separate 40-file test counts thumbnail decodes and waits for each background pass. It checks that returning from the viewer skips a completed listing and that repairing an offscreen file triggers one new decode. Preview checks verify that the previous picture stays visible during navigation, including rapid reversals, then clears on failure and recovers on the next selection. A same-file refresh keeps visible tile images, the full-size poster and its exposure line until replacement. The poster can fall back to a thumbnail. If both sizes fail, the check requires the old pixels to clear and the error to expose the filename. The harness exercises permission refusal, keyboard selection/opening, returning to the selected image, cell reuse during scrolling, accessibility labels for embedded numbered one-to-five/zero/missing ratings, portrait/landscape image geometry used to position overlays, multiple rating/type filter selections and recovery, disabled Trash in gallery mode, and clearing the gallery on a new explicit open. The harness also opens folders directly, enters nested folders with file filters active, clicks the parent breadcrumb in both views, and checks that cancelling a parent access request preserves the view and selection. At 720 × 480 and 1000 × 680, it checks that files start a new row below folders, that Up and Down move between the rows in both layouts, and that Preview centers the 128-point folder icon horizontally. It exercises all four arrow keys on the thumbnail size slider. It saves regular light and compact dark gallery captures for [manual visual verification](docs/MACOS-VERIFICATION.md).

Movie checks use a synthetic MOV to verify paused startup, playback progression, the Unrated filter with single-file access, position across folder changes and navigation, replacement and manual refresh, portrait sizing in Rows across size, layout, sort, filter and refresh changes, automatic thumbnail and poster cycling, the animation toggle, cleanup, and corrupt-file recovery. A focused test control receives Shift–Right Arrow while plain Right Arrow leaves a lone movie paused at the same position. A three-second synthetic MP4 checks that five samples from a single group of pictures appear in order. The harness also sends Space and arrow keys through AppKit to check native play and pause, file navigation, adjacent photo prefetch and metadata controls. Right Arrow still opens the next file when a focused movie control disappears and the window takes focus. On images and movies, Shift, Option, Control and Command with Right Arrow leave the file selected. Navigation checks confirm that a photo or paused video frame stays visible during loading, including rapid reversals between movies. The [interactive checks](docs/MACOS-VERIFICATION.md) cover visible flashes, the actual timeline, volume slider and macOS shortcuts. Three supplied 4K clips exercise MP4 and MOV filtering and native playback with H.264/AAC, H.264/PCM and 10-bit HEVC/PCM. Playback checks mute these clips and do not save frames in preview artifacts.

Refresh checks exercise the real toolbar in both views, cache bypass without file-attribute changes, thumbnail orientation changes, folder additions/deletions, removal of the directly opened file, and empty/error recovery, including deleting the last gallery image in Rows and Preview, Open File dispatch, and adding images back. Viewer-rating checks cover one through five, zero/missing ratings, accessibility labels, breadcrumb placement beside the filename, and compact light/dark captures. Metadata checks require YYYY/MM/DD HH:MM:SS header/field values and the original abbreviated Gallery Preview format to preserve the same embedded time in America/Los_Angeles; Rows caption checks sample the rendered gradient for hovered and selected tiles. Automatic-refresh checks modify temporary files without clicking Refresh, covering single-file and symlink-target replacement/deletion/recreation, symlink retargeting, folder events, unchanged thumbnail reuse, visible tile replacement at the same path, and opening another session. These checks still require the sandbox and visual verification below.

This unsandboxed development helper is not bundled with Lulo. View captures establish layout evidence; they do not establish Finder integration, sandbox enforcement, mouse/trackpad behavior, display color fidelity, or VoiceOver behavior. The interactive checklist remains required.

## Navigation performance and photo regression

`Tests/LuloImagingTests/Fixtures/DSCF2143-LR-light.jpg` is the owner's explicitly approved public fixture: an 837 KB, 4085 × 6128 JPEG with its shooting and GPS metadata intact. The fixture README records permission. Package tests assert exposure, ISO, focal lengths, camera/lens, capture timezone, GPS coordinates, altitude, original dimensions, and unchanged bytes. Cache tests cover independent 3 GiB defaults, the full-resolution 500-image cap, the thumbnail 50,000-image default, scaled thumbnail count eviction, byte limits/eviction, file changes/deletion, new viewer sessions, shared photo and movie decode limits, visible poster and animation priority over background work, folder prefetch cancellation, reordering without retrying corrupt files, timing tolerance for all five samples, in-flight request coalescing, queued file revalidation, cancelled queued requests, refresh generation isolation, and completed decodes reused after cancellation. Small synthetic fixtures and injected byte/count budgets exercise LRU promotion, multiple evictions, and repeated scans of folders larger than the cache. Background loading must stop before displacing any current-folder thumbnail, even if one insertion needs several entries to make room. The tests also cover reclaiming another folder’s space, an in-flight decode that gains a visible caller and a visible request beyond the limit.

After `bash tools/package-app.sh`, run:

```sh
bash tools/benchmark-navigation.sh
# Optional before/after comparison, using the same fixture and compiler on this machine:
bash tools/benchmark-navigation.sh origin/main
```

The comparison compiles the base revision's actual package sources in a temporary directory. For revisions before movie support, the benchmark maps its media entry and discovery calls to the earlier image APIs. The candidate uses the optimized Release modules built for the app. Both run the same 2,000-entry navigation/status workload starting in the middle of the folder, full-resolution JPEG decoder, and metadata reader. Output includes every sample, median, and maximum in milliseconds; the candidate also measures warm image-store reuse and retained pixel bytes. CI runs the comparison against each PR's base commit. Setup/sorting is excluded from navigation samples; the first decode is reported alongside subsequent reads without flushing the OS filesystem cache. These component measurements do not include display/paint latency and are not a comparison against JPEGView. The benchmark also measures complete metadata discovery of 1,000 temporary links to a copy of the real photo, the time until each of those scans lists the files, and a scan cancelled after 20 milliseconds (three samples each). Directory listing time is included; fixture/link setup is excluded. No machine-dependent timing threshold gates CI.

For interactive checks, use the PR app with a folder of large photos. Try paced next/previous navigation, rapid repeats/reversals, metadata-visible navigation, sorting/filter changes, external file replacement/deletion, and opening another file during a load. Confirm the final selection, full-resolution zoom, and sandbox behavior on your laptop.

## Documentation checks

Use Node.js 24, matching `.github/workflows/lint.yml`. The pinned Prettier command needs npm registry access unless cached.

```sh
npx --yes prettier@3.8.3 --check '**/*.md' '.github/**/*.yml' '.github/scripts/*.cjs' .prettierrc
node --test .github/scripts/comment-pr-build.test.cjs
bash -n tools/package-app.sh
git diff --check
```

Format only changed documentation/configuration paths with `npx --yes prettier@3.8.3 --write <paths>`.

Documentation checks run on pushes to every branch. macOS checks and app packaging run on pull requests and pushes to `main`, with read-only repository permissions. The separate PR-comment workflow uses trusted default-branch code with permission to read run metadata and write PR comments; it never downloads or executes PR artifacts. Local task records under `tasks/` are ignored by Git and Prettier. Signing credentials and generated build/distribution artifacts must stay out of Git. Dependency lockfiles remain trackable if dependencies are added later.

## Repository background

The repository foundation is adapted from [Talking Clock PR #1](https://github.com/jiahuei/ios-talking-clock/pull/1), using the reference repository's [main-branch files at `71a1f23`](https://github.com/jiahuei/ios-talking-clock/tree/71a1f23c251bbd288e1184a27950563daad53fbd). No image-viewer reference application code is included.

The D9 presentation checks cover oriented justified Rows, a square Preview grid and selected-image poster, per-layout sizes, breadcrumb authorization, checkbox badges, numbered ratings, blurred backgrounds and compact layouts. Captures are visual evidence; the D9 section of the interactive checklist remains required for VoiceOver, motion preferences and visual fidelity.

## Canvas drawing performance

After packaging, `bash tools/benchmark-canvas.sh origin/main` compares the actual baseline and current canvas sources, using the authorized full-resolution photo and the same Release modules on one Mac. Omit the revision to measure only the current canvas. It measures fit and zoom/pan painting into 1200-by-800-point bitmap contexts at 1x and 2x, discards one warm-up, and prints all 20 samples, median and maximum. Decoding, fixture setup, window-server composition and input latency are excluded. CI compares against the PR's base revision; there is no machine-dependent timing gate. Interactive navigation remains a separate check.
