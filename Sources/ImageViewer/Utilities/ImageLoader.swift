import AppKit
import AVFoundation
import CoreGraphics
import ImageIO

// MARK: - Thumbnail cache

private final class ThumbnailCacheKey: NSObject {
	let url: URL
	let size: CGFloat
	let modificationDate: Date?

	init(url: URL, size: CGFloat, modificationDate: Date?) {
		self.url              = url
		self.size             = size
		self.modificationDate = modificationDate
	}

	override func isEqual(_ object: Any?) -> Bool {
		guard let other = object as? ThumbnailCacheKey else { return false }
		return url == other.url && size == other.size && modificationDate == other.modificationDate
	}

	override var hash: Int {
		var h = Hasher()
		h.combine(url)
		h.combine(size)
		h.combine(modificationDate)
		return h.finalize()
	}
}

private final class ThumbnailCache: @unchecked Sendable {
	static let shared = ThumbnailCache()

	private let cache = NSCache<ThumbnailCacheKey, NSImage>()

	init() { cache.countLimit = 400 }

	func get(_ url: URL, size: CGFloat, modificationDate: Date?) -> NSImage? {
		cache.object(forKey: ThumbnailCacheKey(url: url, size: size, modificationDate: modificationDate))
	}

	func set(_ url: URL, size: CGFloat, modificationDate: Date?, image: NSImage) {
		cache.setObject(image, forKey: ThumbnailCacheKey(url: url, size: size, modificationDate: modificationDate))
	}

	func removeAll() { cache.removeAllObjects() }
}

// MARK: - Full-image cache (prev/current/next + a few extras)

private final class FullImageCache: @unchecked Sendable {
	static let shared = FullImageCache()

	private let cache = NSCache<NSURL, NSImage>()

	init() { cache.countLimit = 8 }

	func get(_ url: URL) -> NSImage? { cache.object(forKey: url as NSURL) }
	func set(_ url: URL, image: NSImage) { cache.setObject(image, forKey: url as NSURL) }
	func removeAll() { cache.removeAllObjects() }
}

// MARK: - Pixel-size cache (16 bytes per entry, large limit is fine)

private final class PixelSizeCache: @unchecked Sendable {
	static let shared = PixelSizeCache()

	private let cache = NSCache<NSURL, NSValue>()

	init() { cache.countLimit = 2000 }

	func get(_ url: URL) -> CGSize? { cache.object(forKey: url as NSURL).map { $0.sizeValue } }
	func set(_ url: URL, size: CGSize) { cache.setObject(NSValue(size: size), forKey: url as NSURL) }
	func removeAll() { cache.removeAllObjects() }
}

// MARK: - Metadata cache (EXIF/IPTC dicts, capped to avoid excessive memory)

private final class MetadataCache: @unchecked Sendable {
	static let shared = MetadataCache()

	private let cache = NSCache<NSURL, NSDictionary>()

	init() { cache.countLimit = 100 }

	func get(_ url: URL) -> [String: Any]? { cache.object(forKey: url as NSURL) as? [String: Any] }
	func set(_ url: URL, meta: [String: Any]) { cache.setObject(meta as NSDictionary, forKey: url as NSURL) }
	func removeAll() { cache.removeAllObjects() }
}

// MARK: - ImageLoader

enum ImageLoader {
	static func thumbnail(for url: URL, size: CGFloat) async -> NSImage? {
		let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
		if let cached = ThumbnailCache.shared.get(url, size: size, modificationDate: mtime) { return cached }
		return await Task.detached(priority: .userInitiated) {
			// ImageIO also yields a poster frame for MP4/MOV, so try it for everything first.
			var cgImg: CGImage?
			if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
				let options: [CFString: Any] = [
					kCGImageSourceThumbnailMaxPixelSize: size,
					kCGImageSourceCreateThumbnailFromImageAlways: true,
					kCGImageSourceCreateThumbnailWithTransform: true,
				]
				cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
			}
			// Containers ImageIO cannot read (MKV/AVI/WebM…) fall back to AVFoundation.
			if cgImg == nil, FolderScanner.isVideo(url) {
				cgImg = videoPosterFrame(for: url, maxPixelSize: size)
			}
			// …and to ffmpeg for containers AVFoundation also refuses to open.
			if cgImg == nil, FolderScanner.isVideo(url) {
				cgImg = ffmpegPosterFrame(for: url)
			}
			guard let cgImg else { return nil }
			let img = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
			ThumbnailCache.shared.set(url, size: size, modificationDate: mtime, image: img)
			return img
		}.value
	}

	/// Whether AVFoundation can actually decode this video.
	/// Some MKV/AVI/WebM files are not readable by the system frameworks at all.
	static func isPlayableVideo(_ url: URL) async -> Bool {
		await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
			let asset = AVURLAsset(url: url)
			asset.loadValuesAsynchronously(forKeys: ["playable", "tracks"]) {
				var error: NSError?
				let loaded = asset.statusOfValue(forKey: "playable", error: &error) == .loaded
				let playable = loaded && asset.isPlayable
					&& asset.tracks.contains { $0.mediaType == .video }
				cont.resume(returning: playable)
			}
		}
	}

	/// Fixed allowlist of ffmpeg locations — never resolved from $PATH.
	private static let ffmpegCandidates = [
		"/usr/local/bin/ffmpeg", "/opt/homebrew/bin/ffmpeg",
	]
	private static let ffprobeCandidates = [
		"/usr/local/bin/ffprobe", "/opt/homebrew/bin/ffprobe",
	]

	/// Runs a short-lived helper binary with a timeout. Returns stdout on exit 0.
	private static func runTool(_ path: String, _ args: [String], timeout: TimeInterval) -> String? {
		let proc = Process()
		proc.executableURL = URL(fileURLWithPath: path)
		proc.arguments = args
		let out = Pipe()
		proc.standardOutput = out
		proc.standardError = FileHandle.nullDevice
		do { try proc.run() } catch { return nil }
		let deadline = Date().addingTimeInterval(timeout)
		while proc.isRunning, Date() < deadline {
			Thread.sleep(forTimeInterval: 0.05)
		}
		if proc.isRunning { proc.terminate(); return nil }
		guard proc.terminationStatus == 0 else { return nil }
		return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
	}

	/// Poster frame via ffmpeg for containers AVFoundation cannot open (some MKV/AVI/WebM).
	/// No-ops when ffmpeg is not installed. Blocking — call off the main thread.
	private static func ffmpegPosterFrame(for url: URL) -> CGImage? {
		guard let ffmpeg = ffmpegCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
		else { return nil }
		let out = FileManager.default.temporaryDirectory
			.appendingPathComponent("ivposter-\(UUID().uuidString).png")
		defer { try? FileManager.default.removeItem(at: out) }
		// -vf scale=-2:360 keeps the aspect ratio at thumbnail-ish height (no commas → no escaping).
		guard runTool(ffmpeg, ["-hide_banner", "-loglevel", "error", "-i", url.path,
		                       "-frames:v", "1", "-vf", "scale=-2:360", "-y", out.path],
		              timeout: 15) != nil else { return nil }
		guard let img = NSImage(contentsOf: out) else { return nil }
		return img.cgImage(forProposedRect: nil, context: nil, hints: nil)
	}

	/// Video dimensions via ffprobe when AVFoundation cannot open the file.
	private static func ffprobePixelSize(for url: URL) -> CGSize? {
		guard let ffprobe = ffprobeCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
		else { return nil }
		guard let out = runTool(ffprobe, ["-v", "error", "-select_streams", "v:0",
		                                  "-show_entries", "stream=width,height",
		                                  "-of", "csv=p=0", url.path],
		                         timeout: 10)?.trimmingCharacters(in: .whitespacesAndNewlines),
		      let comma = out.firstIndex(of: ",") else { return nil }
		let w = Double(out[..<comma]) ?? 0
		let h = Double(out[out.index(after: comma)...]) ?? 0
		guard w > 0, h > 0 else { return nil }
		return CGSize(width: w, height: h)
	}

	/// Extracts a poster frame from a video via AVFoundation. Blocking — call off the main thread.
	private static func videoPosterFrame(for url: URL, maxPixelSize: CGFloat) -> CGImage? {
		let asset = AVURLAsset(url: url)
		let generator = AVAssetImageGenerator(asset: asset)
		generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
		generator.appliesPreferredTrackTransform = true
		generator.requestedTimeToleranceBefore = .zero
		generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
		// Some files have no decodable frame at t=0; try a short offset as a fallback.
		for seconds in [0.0, 0.5, 2.0] {
			let time = CMTime(seconds: seconds, preferredTimescale: 600)
			if let cg = try? generator.copyCGImage(at: time, actualTime: nil) { return cg }
		}
		return nil
	}

	static func fullImage(for url: URL) async -> NSImage? {
		if let cached = FullImageCache.shared.get(url) { return cached }
		return await Task.detached(priority: .userInitiated) {
			guard let img = NSImage(contentsOf: url) else { return nil }
			FullImageCache.shared.set(url, image: img)
			return img
		}.value
	}

	/// Returns the actual pixel dimensions of the image file.
	static func pixelSize(for url: URL) async -> CGSize? {
		if let cached = PixelSizeCache.shared.get(url) { return cached }
		return await Task.detached(priority: .userInitiated) {
			var size: CGSize?
			if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
			   let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
			   let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
			   let h = props[kCGImagePropertyPixelHeight] as? CGFloat {
				size = CGSize(width: w, height: h)
			} else if FolderScanner.isVideo(url) {
				// Video track dimensions (needed for masonry layout aspect ratios).
				let asset = AVURLAsset(url: url)
				if let track = asset.tracks.first(where: { $0.mediaType == .video }) {
					let natural = track.naturalSize.applying(track.preferredTransform)
					let s = CGSize(width: abs(natural.width), height: abs(natural.height))
					if s.width > 0, s.height > 0 { size = s }
				}
				// Containers AVFoundation cannot open: ask ffprobe.
				if size == nil { size = ffprobePixelSize(for: url) }
			}
			guard let size, size.width > 0, size.height > 0 else { return nil }
			PixelSizeCache.shared.set(url, size: size)
			return size
		}.value
	}

	/// Returns the full ImageIO metadata dictionary for an image file.
	static func rawMetadata(for url: URL) async -> [String: Any]? {
		if let cached = MetadataCache.shared.get(url) { return cached }
		return await Task.detached(priority: .userInitiated) {
			guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
			guard let meta = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]
			else { return nil }
			MetadataCache.shared.set(url, meta: meta)
			return meta
		}.value
	}

	/// Warms the full-image cache for `url` at background priority.
	/// Safe to call speculatively — no-ops if already cached.
	static func prefetch(for url: URL) {
		guard !FolderScanner.isVideo(url) else { return }
		guard FullImageCache.shared.get(url) == nil else { return }
		Task.detached(priority: .background) {
			guard let img = NSImage(contentsOf: url) else { return }
			FullImageCache.shared.set(url, image: img)
		}
	}

	/// Clears the thumbnail cache (call when a folder is changed).
	static func clearThumbnailCache() {
		ThumbnailCache.shared.removeAll()
	}

	/// Clears only the full-size image cache (call on same-folder refresh to avoid stale decoded images
	/// while keeping thumbnail cache intact for existing files).
	static func clearFullImageCache() {
		FullImageCache.shared.removeAll()
	}

	/// Clears all caches (call on folder change to avoid serving stale decoded images).
	static func clearAllCaches() {
		ThumbnailCache.shared.removeAll()
		FullImageCache.shared.removeAll()
		PixelSizeCache.shared.removeAll()
		MetadataCache.shared.removeAll()
	}
}
