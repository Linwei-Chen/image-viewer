# Local changes on top of upstream

Feature additions made in this fork (2026-12):

## Navigation & browsing
- Subfolder scanning is **on by default**, and the folder-picker screen now
  exposes the "Include Subfolders" toggle, so recursion can be changed without
  reaching the gallery gear.
- The gallery opens whenever the final (recursive) media list is non-empty —
  a folder with no top-level files but nested images no longer gets stuck on
  the "No images found" screen.
- `←` / `→` always page to the previous/next item in the full view
  (`Option+←/→` pans while zoomed; zoom/pan reset on navigation).
- New "Open Folder" toolbar button in the gallery (`⌘O`).
- `⌘=` / `⌘-` / `⌘0` grow / shrink / reset gallery thumbnails.

## Video support
- Videos are scanned and shown alongside images
  (mp4, mov, m4v, avi, mkv, webm, mpg, mpeg, 3gp) with a play badge and
  poster-frame thumbnails.
- Full view embeds an inline player (autoplay, floating controls).
  - **Single-click** (or `Space`): play / pause; at the end of a clip it
    restarts from the beginning.
  - **Double-click**: back to the gallery.
  - Images keep the original semantics: single-click closes the full view.
- Containers macOS cannot decode (some MKV/AVI/WebM) are handed to the
  system default video player automatically, instead of showing a black view.
- Optional ffmpeg/ffprobe fallback (fixed allowlist paths
  `/usr/local/bin`, `/opt/homebrew/bin`, never `$PATH`) generates poster
  frames and reads dimensions for files AVFoundation refuses to open.
  The app works without ffmpeg installed; it just skips those extras.

## Privacy / safety notes
- No network access is introduced. The only external process ever executed is
  the optional ffmpeg/ffprobe allowlist above, used solely to decode a
  thumbnail/dimensions of a user-selected local file.
- Deletion continues to move files to the Trash (recoverable) in all views.
