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

## Browsing speed & folder navigation
- Mouse-wheel scrolling in the gallery is accelerated ×5 (precise
  trackpad deltas pass through 1:1; hold `Option` for 1:1 wheel too).
- `PageUp` / `PageDown` jump ~5 rows; `Home` / `End` go to the first / last item.
- A quick All / Images / Videos segment filter sits next to the search field.
- Recursive listings are grouped by folder: all media of one folder stays
  together, folders ordered by name.
- Small-image filter (on by default): images whose longest edge is below a
  threshold (240 / 320 / 480 / 640 px, adjustable in the filter popover) are
  hidden — useful for folders full of cached thumbnails. Videos are never
  hidden; the choice is remembered per folder.
- Folder hopper for deep recursive galleries: a toolbar menu lists every folder
  present in the gallery with item counts, and `[` / `]` jump to the previous /
  next folder block (so you can move across hundreds of subfolders quickly).
- Hidden folders and files (dot-folders and hidden-flag items) are included in
  scans, so libraries stored in e.g. `.hidden` show up automatically.
- Mouse-wheel acceleration scrolls the gallery's scroll view directly instead
  of synthesising global wheel events, and deferred scroll-to-selected work
  can no longer snap the grid back after you start scrolling.
- Fixed a 1 px hairline (sometimes white, sometimes black) across the top of
  full-screen image / video views: the gallery top bar was laid out with
  `.safeAreaInset`, which left a seam in the window layer tree; it is now a
  plain overlay with a top content margin.

## Video support
- HEVC files tagged `hev1` (most 8K downloads) now play inline and produce
  poster thumbnails. AVFoundation refuses `hev1`; the app serves the file
  through a resource loader that rewrites the sample-entry fourcc to `hvc1`
  on the fly — no copy and no modification of the original file.
- 8K galleries: video poster extraction is limited to two concurrent decodes
  (opening dozens of 8K HEVC sessions at once stalled AVFoundation), and
  posters are taken ~2 s in rather than at t=0, which was often a black
  fade-in frame.
- Thumbnail disk cache: generated thumbnails are stored under
  `~/Library/Caches/com.local.imageviewer/Thumbnails` (keyed by path + size +
  mtime), with least-recently-used eviction capped at **1 GB**. Warm launches
  show cached thumbnails immediately; memory cache stays small (400 items).
  Folder Settings shows the current cache size and path, with "Show in Finder"
  and "Clear" buttons.
- `hev1` MP4/MOV files whose `moov` box sits at the end of the file are now
  served as a virtual faststart file (moov moved to the front in memory and
  `stco`/`co64` chunk offsets adjusted), so AVFoundation no longer streams a
  multi-GB file just to reach the header.
- Videos are scanned and shown alongside images
  (mp4, mov, m4v, avi, mkv, webm, mpg, mpeg, 3gp) with a play badge and
  poster-frame thumbnails.
- Full view embeds an inline player (autoplay, floating controls).
  - **Single-click** (or `Space`): play / pause; at the end of a clip it
    restarts from the beginning.
  - **Double-click**: back to the gallery.
  - Images keep the original semantics: single-click closes the full view.
- **Smooth video opening**: the entrance zoom scales a lightweight poster
  frame instead of the player view, and the `AVPlayerView` is mounted only
  after the zoom transition has settled (the poster stays until the first
  video frame is ready, so there is no black flash either).
- **No stray black line**: when a clip's aspect ratio is only slightly off
  from the window's (letterbox bars ≤ 5% of the frame), the video fills the
  view instead of leaving a thin black bar (cropping only the outer few
  pixels). Larger aspect mismatches keep the standard letterbox.
- Containers macOS cannot decode (some MKV/AVI/WebM) are handed to the
  system default video player automatically, instead of showing a black view.
- Optional ffmpeg/ffprobe fallback (fixed allowlist paths
  `/usr/local/bin`, `/opt/homebrew/bin`, never `$PATH`) generates poster
  frames and reads dimensions for files AVFoundation refuses to open.
  The app works without ffmpeg installed; it just skips those extras.

## Review fixes
- Date-range filters now work in every sort order (modification dates are
  always cached instead of only when sorting by date).
- Dropping a folder onto the window goes through the same Touch ID lock check
  as opening it from the picker or recent-folder menu.
- A failed Move to Folder / Move to Trash no longer removes the item from the
  grid; only files actually moved or trashed disappear.
- Rapid paging no longer lets a slow earlier image/video load overwrite the
  current one, stale player-ready callbacks are ignored, and the player is
  paused/released when leaving a video.
- Deleting the last item while in full view exits cleanly (slideshow / zoom
  state is reset) instead of leaving full-view state behind.
- Metadata parsing no longer maps whole RAW/TIFF files just to look for a
  ComfyUI workflow, and refreshes when the shown image changes.

## Privacy / safety notes
- No network access is introduced. The only external process ever executed is
  the optional ffmpeg/ffprobe allowlist above, used solely to decode a
  thumbnail/dimensions of a user-selected local file.
- Deletion continues to move files to the Trash (recoverable) in all views.
