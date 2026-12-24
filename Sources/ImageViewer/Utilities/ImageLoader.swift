import AppKit
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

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

// MARK: - HEVC `hev1` compatibility

/// AVFoundation refuses MP4/MOV files whose HEVC sample entry is tagged `hev1`
/// (many 8K HEVC downloads): it reports `isPlayable == false` and a zero
/// presentation size even though the same bitstream plays as `hvc1`. This
/// resource-loader delegate serves the file bytes with just those fourcc
/// bytes rewritten on the fly — no copy, no modification of the original.
final class VideoTagPatchLoader: NSObject, AVAssetResourceLoaderDelegate {
	static let hvc1 = Data("hvc1".utf8)
	static let hev1 = Data("hev1".utf8)
	static let stsd = Data("stsd".utf8)

	let fileURL: URL
	let fileSize: Int64
	let patchOffsets: [Int64]

	init?(fileURL: URL, patchOffsets: [Int64]) {
		guard let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
		      size > 0 else { return nil }
		self.fileURL = fileURL
		self.fileSize = Int64(size)
		self.patchOffsets = patchOffsets
	}

	/// Byte offsets of `hev1` sample-entry fourccs inside the `moov` box's
	/// `stsd` boxes. Empty for non-MP4/MOV or already-`hvc1` files.
	static func patchOffsets(for url: URL) -> [Int64] {
		let ext = url.pathExtension.lowercased()
		guard ext == "mp4" || ext == "mov" || ext == "m4v" else { return [] }
		guard let sizeValue = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
		      let fh = try? FileHandle(forReadingFrom: url) else { return [] }
		defer { try? fh.close() }
		let fileSize = Int64(sizeValue)
		var offset: Int64 = 0
		while offset + 8 <= fileSize {
			guard (try? fh.seek(toOffset: UInt64(offset))) != nil,
			      let header = try? fh.read(upToCount: 16), header.count >= 8 else { break }
			let size32 = be32(header, 0)
			let type = String(bytes: header[4..<8], encoding: .ascii) ?? ""
			var boxSize = Int64(size32)
			if size32 == 1 {
				guard header.count >= 16 else { break }
				boxSize = Int64(be64(header, 8))
			} else if size32 == 0 {
				boxSize = fileSize - offset
			}
			guard boxSize >= 8 else { break }
			if type == "moov" {
				let length = Int(min(boxSize, 64 * 1024 * 1024))
				guard (try? fh.seek(toOffset: UInt64(offset))) != nil,
				      let moov = readExactly(fh, count: length) else { return [] }
				var result: [Int64] = []
				var searchStart = moov.startIndex
				while let range = moov.range(of: stsd, in: searchStart..<moov.endIndex) {
					let pos = moov.distance(from: moov.startIndex, to: range.lowerBound)
					if pos + 20 <= moov.count {
						let start = moov.index(range.lowerBound, offsetBy: 16)
						let end = moov.index(start, offsetBy: 4)
						if moov[start..<end] == hev1 {
							result.append(offset + Int64(pos + 16))
						}
					}
					searchStart = moov.index(after: range.lowerBound)
				}
				return result
			}
			offset += boxSize
		}
		return []
	}

	private static func be32(_ data: Data, _ offset: Int) -> UInt32 {
		let base = data.startIndex + offset
		return (UInt32(data[base]) << 24) | (UInt32(data[base + 1]) << 16)
			| (UInt32(data[base + 2]) << 8) | UInt32(data[base + 3])
	}

	private static func be64(_ data: Data, _ offset: Int) -> UInt64 {
		let base = data.startIndex + offset
		var value: UInt64 = 0
		for i in 0..<8 { value = (value << 8) | UInt64(data[base + i]) }
		return value
	}

	private static func readExactly(_ fh: FileHandle, count: Int) -> Data? {
		var data = Data()
		data.reserveCapacity(count)
		while data.count < count {
			guard let chunk = try? fh.read(upToCount: count - data.count), !chunk.isEmpty else { return nil }
			data.append(chunk)
		}
		return data
	}

	func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
	                    shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
		if let info = loadingRequest.contentInformationRequest {
			info.contentLength = fileSize
			info.isByteRangeAccessSupported = true
			info.contentType = UTType(filenameExtension: fileURL.pathExtension)?.identifier ?? "public.mpeg-4"
		}
		guard let dataRequest = loadingRequest.dataRequest else {
			loadingRequest.finishLoading()
			return true
		}
		let start = max(0, Int64(dataRequest.requestedOffset))
		let end: Int64
		if dataRequest.requestsAllDataToEndOfResource {
			end = fileSize
		} else {
			let remaining = max(0, fileSize - start)
			let requested = Int64(clamping: dataRequest.requestedLength)
			end = start + min(requested, remaining)
		}
		let url = fileURL
		let offsets = patchOffsets
		DispatchQueue.global(qos: .userInitiated).async {
			guard let fh = try? FileHandle(forReadingFrom: url) else {
				loadingRequest.finishLoading(with: NSError(domain: "ImageViewer.VideoPatch", code: 1))
				return
			}
			defer { try? fh.close() }
			do { try fh.seek(toOffset: UInt64(start)) } catch {
				loadingRequest.finishLoading(with: error)
				return
			}
			var pos = start
			let chunkSize = 4 * 1024 * 1024
			while pos < end {
				if loadingRequest.isCancelled { return }
				let count = Int(min(Int64(chunkSize), end - pos))
				guard let chunk = try? fh.read(upToCount: count), !chunk.isEmpty else { break }
				var out = chunk
				for off in offsets where off >= pos && off + 4 <= pos + Int64(out.count) {
					let local = Int(off - pos)
					out.replaceSubrange(local..<(local + 4), with: VideoTagPatchLoader.hvc1)
				}
				dataRequest.respond(with: out)
				pos += Int64(out.count)
			}
			loadingRequest.finishLoading()
		}
		return true
	}
}

/// An `AVURLAsset` wrapper that transparently fixes `hev1` → `hvc1` videos.
/// Keep this handle alive (or the asset's resource loader loses its delegate).
final class VideoAsset {
	let asset: AVURLAsset
	private let patchLoader: VideoTagPatchLoader?

	init(url: URL) {
		let offsets = VideoTagPatchLoader.patchOffsets(for: url)
		guard !offsets.isEmpty,
		      let loader = VideoTagPatchLoader(fileURL: url, patchOffsets: offsets) else {
			asset = AVURLAsset(url: url)
			patchLoader = nil
			return
		}
		let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension
		var components = URLComponents()
		components.scheme = "ivvideo"
		components.host = "local"
		components.path = "/\(UUID().uuidString).\(ext)"
		let proxyURL = components.url ?? URL(string: "ivvideo://local/patched.mp4")!
		let patched = AVURLAsset(url: proxyURL)
		patched.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "com.local.imageviewer.video-patch"))
		asset = patched
		patchLoader = loader
	}
}

/// Video thumbnails run through a small concurrency gate: AVFoundation can
/// stall when many high-resolution HEVC decoder sessions are opened at once.
/// Image thumbnails are unaffected.
private actor VideoThumbnailGate {
	static let shared = VideoThumbnailGate()
	private let limit = 2
	private var active = 0
	private var waiters: [CheckedContinuation<Void, Never>] = []

	func acquire() async {
		if active < limit {
			active += 1
			return
		}
		await withCheckedContinuation { waiters.append($0) }
	}

	func release() {
		if waiters.isEmpty {
			active -= 1
		} else {
			waiters.removeFirst().resume()
		}
	}
}

// MARK: - ImageLoader

enum ImageLoader {
	static func thumbnail(for url: URL, size: CGFloat) async -> NSImage? {
		let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
		if let cached = ThumbnailCache.shared.get(url, size: size, modificationDate: mtime) { return cached }
		let isVideo = FolderScanner.isVideo(url)
		if isVideo { await VideoThumbnailGate.shared.acquire() }
		let img = await Task.detached(priority: .userInitiated) { () -> NSImage? in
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
			if cgImg == nil, isVideo {
				cgImg = videoPosterFrame(for: url, maxPixelSize: size)
			}
			// …and to ffmpeg for containers AVFoundation also refuses to open.
			if cgImg == nil, isVideo {
				cgImg = ffmpegPosterFrame(for: url)
			}
			guard let cgImg else { return nil }
			let img = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
			ThumbnailCache.shared.set(url, size: size, modificationDate: mtime, image: img)
			return img
		}.value
		if isVideo { await VideoThumbnailGate.shared.release() }
		return img
	}

	/// Whether AVFoundation can actually decode this video.
	/// Some MKV/AVI/WebM files are not readable by the system frameworks at all.
	static func isPlayableVideo(_ url: URL) async -> Bool {
		let video = VideoAsset(url: url)
		let asset = video.asset
		return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
			asset.loadValuesAsynchronously(forKeys: ["playable", "tracks"]) {
				withExtendedLifetime(video) {
					var error: NSError?
					let loaded = asset.statusOfValue(forKey: "playable", error: &error) == .loaded
					let playable = loaded && asset.isPlayable
						&& asset.tracks.contains { $0.mediaType == .video }
					cont.resume(returning: playable)
				}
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
		guard runTool(ffmpeg, ["-hide_banner", "-loglevel", "error", "-threads", "2",
		                       "-i", url.path, "-frames:v", "1",
		                       "-vf", "scale=-2:360", "-y", out.path],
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
		let video = VideoAsset(url: url)
		return withExtendedLifetime(video) {
			let generator = AVAssetImageGenerator(asset: video.asset)
			generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
			generator.appliesPreferredTrackTransform = true
			generator.requestedTimeToleranceBefore = .zero
			generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
			// Prefer a moment slightly into the clip: t=0 is often a black/fade-in
			// frame. Fall back to earlier times for very short clips.
			for seconds in [2.0, 0.5, 0.0] {
				let time = CMTime(seconds: seconds, preferredTimescale: 600)
				if let cg = try? generator.copyCGImage(at: time, actualTime: nil) { return cg }
			}
			return nil
		}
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
				// Plain AVURLAsset suffices: track metadata loads even for hev1
				// files AVFoundation refuses to play (routing it through the
				// patched resource loader would make header probing very slow).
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
