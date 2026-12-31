# Lulo

I built this image viewer because I looked around and I couldn't find any image viewer that does what I want: a simple, no-nonsense image viewer where I can easily inspect, sort, filter, and delete images, all while having a great looking UI.

Built with native macOS controls, Lulo keeps your images front and center. No editing, catalogs, accounts, or cloud services.

- **Open JPEG/JPG, PNG, HEIF/HEIC, BMP, JPEG XL, and WebP images**.
- **Play MOV and MP4 movies** with native macOS controls. Movies open paused. Press Space to play or pause.
- **Preview movies in Gallery.** Visible thumbnails cycle through five frames without sound. Turn this off in **View > Animate Video Thumbnails**.
- **Browse with the arrow keys** after granting access to the containing folder.
- **See the folder at a glance** with Gallery (Command-G). Double-click or press Return to open an image, movie or folder. Click the parent folder in the breadcrumb to open it in Gallery. Press Command–Up Arrow to go up one level.
- **Fit, zoom, and pan** with fit-to-window and 100% views, scroll zoom, and drag panning.
- **Stay up to date** as images and movies change or files are added or deleted. Refresh either view manually with Command-R.
- **See embedded star ratings** in both Gallery and the image view.
- **Inspect embedded metadata**, including camera settings, capture dates, and location when available.
- **Sort** by name, capture time, star rating, or file type, and **filter** by rating and file type.
- **Copy or move a shortlist** in Gallery. In Sort & Filter, check 3 Stars, 4 Stars and 5 Stars for three stars or higher. Once Gallery finishes reading details, press Command-A to select all matching files, drag a box, or use Shift-click or Shift-arrow to select a range. Choose **Copy to…** or **Move to…** and pick a destination folder.
- **Keep companions together.** Copy, Move and Trash include matching camera RAW files and [recognized sidecars](docs/PRODUCT.md#selecting-and-transferring-gallery-files) such as XMP by default. Clear **Include sidecar and companion files** to act on the selection alone. The count and filenames update before you confirm.
- **Move files to Trash.** In Gallery, click **Delete selected** beside **Move to…** and review the filenames before confirming. In the viewer, Command-Delete lists the image and its companions for confirmation. With access to just the image, Lulo lists only that file.
- **Keep your sorting preferences** between launches. Viewing starts in Fit to Window; navigation preserves the selected fit/100% mode and relative viewing position.

Requires **macOS 14 or later**. Supports Apple Silicon and Intel Macs. Lulo can transfer RAW companions but cannot display RAW images.

## Take a look

### Gallery with preview

![Lulo gallery with a large selected-image preview and thumbnail grid](docs/screenshots/01-lulo-gallery-preview-s.jpg)

### Gallery rows

![Lulo gallery displaying images in rows with embedded star ratings](docs/screenshots/02-lulo-galery-rows-s.jpg)

### Image metadata

![Lulo image viewer with the metadata sidebar open](docs/screenshots/03-lulo-image-metadata-s.jpg)

### Sort and filter

![Lulo image viewer with sorting and rating and file type filters](docs/screenshots/04-lulo-image-sort-s.jpg)

## Try Lulo

Development previews are available through the **Lulo test build** download comment on pull requests. See the [download and first-launch instructions](QUICKSTART.md#download-a-pr-test-build); no Xcode is needed.

Open an image, MOV or MP4 file from Finder or **File > Open**. Allow access to its folder to browse neighboring images and movies, or cancel to view just that file.

For building, testing, and contributing, see the [development guide](QUICKSTART.md).

For a fresh MacBook setup through Mac App Store publication, follow the [App Store checklist](APP_STORE_CHECKLIST.md).

The D9 interface adds a folder breadcrumb, capsule controls, Rows and Preview gallery layouts with saved sizes, a floating metadata panel, numbered ratings and an optional image-derived blurred background.
