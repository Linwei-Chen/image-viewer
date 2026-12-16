# Image Viewer

A fast, native macOS image & video browser built with SwiftUI. Point it at a
folder, browse everything in one grid (subfolders included), press Space to
view, `⌘⌫` to trash. No Xcode required — SwiftPM only.

![Gallery](assets/gallery.png)

> Fork of [macos-image-viewer-application](https://github.com/Blake-C/macos-image-viewer-application)
> with video support and browsing upgrades — full list in [CHANGES.md](CHANGES.md).

## Highlights

- **Images + videos together** — mp4 / mov / m4v / avi / mkv / webm / mpg …
  listed alongside images with poster thumbnails and an inline player. Files
  macOS cannot decode are handed to your default video player automatically.
- **Recursive galleries, grouped by folder** — every media file under the
  folder in one sorted list, files of the same folder kept together.
- **Folder hopper** — a toolbar menu lists every folder in the gallery with
  item counts; `[` / `]` jump folder by folder. Built for galleries that span
  hundreds of subfolders.
- **Small-image filter** — hides cached thumbnails and other tiny images
  (under 320 px by default, 240–640 px adjustable). Videos are never hidden.
- **Fast browsing** — 5× accelerated wheel scrolling, `PageUp/PageDown`,
  `Home/End`, favorites, search, sort, masonry layout, per-folder settings.
- **Safe by default** — deletion always goes to the Trash (recoverable).
- **Extras** — zoom & pan, slideshow with shuffle, EXIF / ComfyUI metadata,
  drag folders in / images out.

## Video

Inline player with standard controls; click to play/pause, double-click to
close. Poster frames are generated locally (optional ffmpeg fallback for
containers AVFoundation refuses to open).

![Video](assets/video.jpg)

## Jumping between folders

The toolbar menu shows each folder and how many items it holds; the check mark
is where you are now.

![Folder hopper](assets/hopper.png)

## Filters

Media type (All / Images / Videos), small-image threshold, favorites, file
type and date range. Settings are remembered per folder.

![Filters](assets/filter.png)

## Full-image view

Click a thumbnail to open; wheel / pinch to zoom, drag to pan.

![Full image](assets/full.png)

## Keyboard

| Key | Action |
| --- | --- |
| `Space` / `Enter` | Open the selected item in full view |
| Click (image) | Close full view |
| Click (video) | Play / pause · double-click closes |
| `←` `→` `↑` `↓` | Previous / next / row up / row down |
| `[` `]` | Jump to previous / next folder |
| `PageUp` `PageDown` `Home` `End` | ~5 rows / first / last |
| `⌘⌫` | Move to Trash |
| `⌘O` | Open another folder |
| `⌘=` `⌘-` `⌘0` | Bigger / smaller / reset thumbnails |
| `⌘S` | Focus search |

## Build & run

Requires macOS 14+ and the Swift toolchain (Xcode Command Line Tools).

```sh
git clone <this repo> && cd image-viewer
./build-app.sh        # → ImageViewer.app
open ImageViewer.app
```

The app is ad-hoc signed; first launch may need right-click → Open.

## Privacy

No network access and no telemetry. The only external process the app may run
is ffmpeg / ffprobe from a fixed allowlist (`/usr/local/bin`,
`/opt/homebrew/bin`) to decode a thumbnail of a local file — and only if you
have them installed.

## License

[MIT](LICENSE). Based on the upstream project, which is MIT per its README.
