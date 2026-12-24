import AppKit
import AVFoundation
import CoreGraphics
import CryptoKit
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

// MARK: - Persistent thumbnail cache (1 GB cap)

/// Disk cache for thumbnails so large 8K galleries do not need to be decoded
/// again on every launch. Files are named by a SHA-256 of (path, size, mtime)
/// and total size is capped at 1 GB with least-recently-used eviction.
final class ThumbnailDiskCache: @unchecked Sendable {
	static let shared = ThumbnailDiskCache()
	static let byteLimit: Int64 = 1_073_741_824   // 1 GB

	private let directory: URL
	var directoryURL: URL { directory }
	private let queue = DispatchQueue(label: "com.local.imageviewer.thumbnail-disk-cache", qos: .utility)
	private var sizes: [String: Int64] = [:]
	private var dates: [String: Date] = [:]
	private var totalBytes: Int64 = 0
	private var indexLoaded = false

	private init() {
		let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
			?? URL(fileURLWithPath: NSTemporaryDirectory())
		let bundle = Bundle.main.bundleIdentifier ?? "com.local.imageviewer"
		directory = caches.appendingPathComponent(bundle, isDirectory: true)
			.appendingPathComponent("Thumbnails", isDirectory: true)
	}

	static func key(for url: URL, size: CGFloat, modificationDate: Date?) -> String {
		let mtime = modificationDate?.timeIntervalSince1970 ?? 0
		let input = "\(url.path)|\(Int(size.rounded()))|\(Int64(mtime))"
		let digest = SHA256.hash(data: Data(input.utf8))
		return digest.map { String(format: "%02x", $0) }.joined() + ".jpg"
	}

	func image(forKey key: String) -> NSImage? {
		queue.sync {
			loadIndexLocked()
			let url = directory.appendingPathComponent(key)
			guard let data = try? Data(contentsOf: url), let image = NSImage(data: data) else {
				if sizes[key] != nil { removeLocked(key) }
				return nil
			}
			// Touch in the in-memory LRU index.
			dates[key] = Date()
			return image
		}
	}

	func store(cgImage: CGImage, forKey key: String) {
		let rep = NSBitmapImageRep(cgImage: cgImage)
		guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else { return }
		queue.async {
			self.loadIndexLocked()
			do {
				try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
				try data.write(to: self.directory.appendingPathComponent(key), options: .atomic)
			} catch { return }
			let newSize = Int64(data.count)
			let oldSize = self.sizes[key] ?? 0
			self.sizes[key] = newSize
			self.dates[key] = Date()
			self.totalBytes += newSize - oldSize
			self.evictIfNeededLocked()
		}
	}

	func totalSize() -> Int64 {
		queue.sync { loadIndexLocked(); return totalBytes }
	}

	func clearAll() {
		queue.sync {
			loadIndexLocked()
			for key in sizes.keys { try? FileManager.default.removeItem(at: directory.appendingPathComponent(key)) }
			sizes.removeAll(); dates.removeAll(); totalBytes = 0
		}
	}

	private func loadIndexLocked() {
		guard !indexLoaded else { return }
		indexLoaded = true
		try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		guard let urls = try? FileManager.default.contentsOfDirectory(
			at: directory,
			includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
			options: [.skipsHiddenFiles]
		) else { return }
		for url in urls {
			guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
			      let size = values.fileSize else { continue }
			let key = url.lastPathComponent
			sizes[key] = Int64(size)
			dates[key] = values.contentModificationDate ?? .distantPast
			totalBytes += Int64(size)
		}
		if totalBytes > Self.byteLimit { evictIfNeededLocked() }
	}

	private func removeLocked(_ key: String) {
		try? FileManager.default.removeItem(at: directory.appendingPathComponent(key))
		if let size = sizes.removeValue(forKey: key) { totalBytes -= size }
		dates[key] = nil
	}

	private func evictIfNeededLocked() {
		guard totalBytes > Self.byteLimit else { return }
		for (key, _) in dates.sorted(by: { $0.value < $1.value }) {
			if totalBytes <= Self.byteLimit { break }
			removeLocked(key)
		}
	}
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

/// Serves an MP4/MOV file to AVFoundation with two fixes applied in memory:
/// 1. The HEVC sample-entry fourcc `hev1` is rewritten to `hvc1` (AVFoundation
///    refuses `hev1` videos — common among 8K downloads).
/// 2. If the `moov` box sits at the end of the file (not "faststart"), it is
///    moved to the front and every `stco`/`co64` chunk offset is adjusted so
///    AVFoundation can read headers without streaming the whole multi-GB file.
/// Nothing is copied or written; reads are served on demand through
/// AVAssetResourceLoader.
final class VideoTagPatchLoader: NSObject, AVAssetResourceLoaderDelegate {
	private struct Box {
		let type: String
		let offset: Int64
		let size: Int64
	}
	private struct Segment {
		let virtualStart: Int64
		let virtualEnd: Int64
		let originalStart: Int64?
		let data: Data?
	}

	private let fileURL: URL
	private let virtualSize: Int64
	private let segments: [Segment]

	/// Parses the file and prepares the virtualized layout. Returns nil for
	/// non-MP4/MOV files, files already tagged `hvc1`, or malformed files.
	init?(fileURL: URL) {
		let ext = fileURL.pathExtension.lowercased()
		guard ext == "mp4" || ext == "mov" || ext == "m4v" else { return nil }
		guard let attrs = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
		      let sizeValue = attrs.fileSize, sizeValue > 0,
		      let fh = try? FileHandle(forReadingFrom: fileURL) else { return nil }
		defer { try? fh.close() }
		let fileSize = Int64(sizeValue)

		var boxes: [Box] = []
		var offset: Int64 = 0
		while offset + 8 <= fileSize {
			guard (try? fh.seek(toOffset: UInt64(offset))) != nil,
			      let header = try? fh.read(upToCount: 16), header.count >= 8 else { break }
			let size32 = Self.be32(header, 0)
			let type = String(bytes: header[4..<8], encoding: .ascii) ?? ""
			var boxSize = Int64(size32)
			if size32 == 1 {
				guard header.count >= 16 else { break }
				boxSize = Int64(Self.be64(header, 8))
			} else if size32 == 0 {
				boxSize = fileSize - offset
			}
			guard boxSize >= 8, offset + boxSize <= fileSize else { break }
			boxes.append(Box(type: type, offset: offset, size: boxSize))
			offset += boxSize
		}
		guard let moovIndex = boxes.firstIndex(where: { $0.type == "moov" }) else { return nil }
		let moovBox = boxes[moovIndex]
		guard moovBox.size <= 64 * 1024 * 1024,
		      (try? fh.seek(toOffset: UInt64(moovBox.offset))) != nil,
		      let moovData = Self.readExactly(fh, count: Int(moovBox.size)),
		      moovData.count == Int(moovBox.size) else { return nil }

		// Sample-entry layout inside stsd: "stsd"(4) version/flags(4)
		// entry_count(4) size(4) format(4) — format is 16 bytes after "stsd".
		var fourccOffsets: [Int] = []
		var searchStart = moovData.startIndex
		while let range = moovData.range(of: Data("stsd".utf8), in: searchStart..<moovData.endIndex) {
			let pos = moovData.distance(from: moovData.startIndex, to: range.lowerBound)
			if pos + 20 <= moovData.count {
				let start = moovData.index(range.lowerBound, offsetBy: 16)
				let end = moovData.index(start, offsetBy: 4)
				if moovData[start..<end] == Data("hev1".utf8) {
					fourccOffsets.append(pos + 16)
				}
			}
			searchStart = moovData.index(after: range.lowerBound)
		}
		guard !fourccOffsets.isEmpty else { return nil }

		// Virtual order: ftyp first (if present), then moov, then the rest.
		var order: [Int] = []
		if let ftypIndex = boxes.firstIndex(where: { $0.type == "ftyp" }) { order.append(ftypIndex) }
		order.append(moovIndex)
		for index in boxes.indices where !order.contains(index) { order.append(index) }
		var newOffsets = [Int64](repeating: 0, count: boxes.count)
		var cursor: Int64 = 0
		for index in order {
			newOffsets[index] = cursor
			cursor += boxes[index].size
		}
		let virtualSize = cursor

		func remap(_ old: Int64) -> Int64? {
			for (index, box) in boxes.enumerated() where old >= box.offset && old < box.offset + box.size {
				if index == moovIndex { return nil }
				return newOffsets[index] + (old - box.offset)
			}
			return nil
		}

		var bytes = [UInt8](moovData)
		for patchOffset in fourccOffsets where patchOffset + 4 <= bytes.count {
			bytes.replaceSubrange(patchOffset..<(patchOffset + 4), with: [0x68, 0x76, 0x63, 0x31]) // "hvc1"
		}
		guard Self.adjustChunkOffsets(in: &bytes, remap: remap) else { return nil }
		let patchedMoov = Data(bytes)

		var built: [Segment] = []
		for index in order {
			let box = boxes[index]
			let vStart = newOffsets[index]
			if index == moovIndex {
				built.append(Segment(virtualStart: vStart, virtualEnd: vStart + Int64(patchedMoov.count),
				                     originalStart: nil, data: patchedMoov))
			} else {
				built.append(Segment(virtualStart: vStart, virtualEnd: vStart + box.size,
				                     originalStart: box.offset, data: nil))
			}
		}
		self.fileURL = fileURL
		self.virtualSize = virtualSize
		self.segments = built
	}

	private static let containerTypes: Set<String> = [
		"moov", "trak", "mdia", "minf", "stbl", "edts", "dinf", "udta", "mvex", "moof", "traf"
	]

	private static func adjustChunkOffsets(in bytes: inout [UInt8], remap: (Int64) -> Int64?) -> Bool {
		func be32(_ i: Int) -> UInt32 {
			(UInt32(bytes[i]) << 24) | (UInt32(bytes[i + 1]) << 16)
				| (UInt32(bytes[i + 2]) << 8) | UInt32(bytes[i + 3])
		}
		func be64(_ i: Int) -> UInt64 {
			var value: UInt64 = 0
			for k in 0..<8 { value = (value << 8) | UInt64(bytes[i + k]) }
			return value
		}
		func put32(_ i: Int, _ v: UInt32) {
			bytes[i] = UInt8((v >> 24) & 255); bytes[i + 1] = UInt8((v >> 16) & 255)
			bytes[i + 2] = UInt8((v >> 8) & 255); bytes[i + 3] = UInt8(v & 255)
		}
		func put64(_ i: Int, _ v: UInt64) {
			for k in 0..<8 { bytes[i + k] = UInt8((v >> (56 - k * 8)) & 255) }
		}
		func walk(_ start: Int, _ end: Int) -> Bool {
			var p = start
			while p + 8 <= end {
				let size32 = Int(be32(p))
				let type = String(bytes: bytes[(p + 4)..<(p + 8)], encoding: .ascii) ?? ""
				var header = 8
				var boxSize = size32
				if size32 == 1 {
					guard p + 16 <= end else { return false }
					let s = be64(p + 8)
					guard s <= UInt64(Int.max) else { return false }
					boxSize = Int(s); header = 16
				} else if size32 == 0 {
					boxSize = end - p
				}
				guard boxSize >= header, p + boxSize <= end else { return false }
				if type == "stco" || type == "co64" {
					guard p + 16 <= p + boxSize else { return false }
					let count = Int(be32(p + 12))
					let entrySize = type == "stco" ? 4 : 8
					guard count >= 0, p + 16 + count * entrySize <= p + boxSize else { return false }
					for i in 0..<count {
						let entry = p + 16 + i * entrySize
						if type == "stco" {
							let old = Int64(be32(entry))
							guard let mapped = remap(old), mapped >= 0, mapped <= Int64(UInt32.max) else { return false }
							put32(entry, UInt32(mapped))
						} else {
							let old = be64(entry)
							guard old <= UInt64(Int64.max), let mapped = remap(Int64(old)), mapped >= 0 else { return false }
							put64(entry, UInt64(mapped))
						}
					}
				} else if containerTypes.contains(type) {
					if !walk(p + header, p + boxSize) { return false }
				}
				p += boxSize
			}
			return p == end
		}
		return walk(0, bytes.count)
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
			info.contentLength = virtualSize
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
			end = virtualSize
		} else {
			let remaining = max(0, virtualSize - start)
			let requested = Int64(clamping: dataRequest.requestedLength)
			end = start + min(requested, remaining)
		}
		let url = fileURL
		let segments = self.segments
		DispatchQueue.global(qos: .userInitiated).async {
			var fh: FileHandle?
			defer { try? fh?.close() }
			var originalPos: Int64 = -1
			var pos = start
			let chunkSize = 1024 * 1024
			while pos < end {
				if loadingRequest.isCancelled { return }
				guard let seg = segments.first(where: { pos >= $0.virtualStart && pos < $0.virtualEnd }) else { break }
				let limit = min(end, seg.virtualEnd)
				let count = Int(min(Int64(chunkSize), limit - pos))
				let out: Data?
				if let memory = seg.data {
					let local = Int(pos - seg.virtualStart)
					let upper = min(local + count, memory.count)
					out = local < upper ? memory.subdata(in: local..<upper) : nil
				} else if let originalStart = seg.originalStart {
					if fh == nil { fh = try? FileHandle(forReadingFrom: url) }
					guard let fh else {
						loadingRequest.finishLoading(with: NSError(domain: "ImageViewer.VideoPatch", code: 1))
						return
					}
					let target = originalStart + (pos - seg.virtualStart)
					if target != originalPos {
						do { try fh.seek(toOffset: UInt64(target)) } catch {
							loadingRequest.finishLoading(with: error)
							return
						}
					}
					out = try? fh.read(upToCount: count)
					originalPos = target + Int64(out?.count ?? 0)
				} else {
					out = nil
				}
				guard let out, !out.isEmpty else { break }
				dataRequest.respond(with: out)
				pos += Int64(out.count)
			}
			loadingRequest.finishLoading()
		}
		return true
	}
}

/// An `AVURLAsset` wrapper that transparently fixes `hev1` → `hvc1` (and
/// faststart layout) videos. Keep this handle alive (or the asset's resource
/// loader loses its delegate).
final class VideoAsset {
	let asset: AVURLAsset
	private let patchLoader: VideoTagPatchLoader?

	init(url: URL) {
		guard let loader = VideoTagPatchLoader(fileURL: url) else {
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
		let diskKey = ThumbnailDiskCache.key(for: url, size: size, modificationDate: mtime)
		// Persistent cache hit — decode off the main thread so a warm library appears instantly.
		let diskImage = await Task.detached(priority: .userInitiated) {
			ThumbnailDiskCache.shared.image(forKey: diskKey)
		}.value
		if let diskImage {
			ThumbnailCache.shared.set(url, size: size, modificationDate: mtime, image: diskImage)
			return diskImage
		}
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
			ThumbnailDiskCache.shared.store(cgImage: cgImg, forKey: diskKey)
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
