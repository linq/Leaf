import AppKit
import CoreGraphics
import Foundation
import ImageIO
import LeafCore
import UniformTypeIdentifiers

enum ImageAssetError: Error, LocalizedError, Equatable, Sendable {
    case emptySource
    case invalidURL(String)
    case assetNotFound(String)
    case httpError(Int)
    case networkFailure(String)
    case decodeFailed

    var errorDescription: String? {
        switch self {
        case .emptySource:
            return "Image path is empty."
        case .invalidURL(let raw):
            return "Invalid image URL: \(raw)"
        case .assetNotFound(let path):
            return "Image not found: \(path)"
        case .httpError(let status):
            return "HTTP \(status) while loading image."
        case .networkFailure(let detail):
            return "Failed to fetch image: \(detail)"
        case .decodeFailed:
            return "Unsupported or corrupted image data."
        }
    }
}

struct ImageCacheKey: Hashable, Sendable {
    let source: String
    let documentDirectoryPath: String?
    let maxPixelWidth: Int
    let maxPixelHeight: Int
}

final class DecodedImage: @unchecked Sendable {
    let cgImage: CGImage
    let intrinsicPixelSize: CGSize
    let decodedPixelSize: CGSize
    let memoryBytes: Int

    init(
        cgImage: CGImage,
        intrinsicPixelSize: CGSize,
        decodedPixelSize: CGSize,
        memoryBytes: Int
    ) {
        self.cgImage = cgImage
        self.intrinsicPixelSize = intrinsicPixelSize
        self.decodedPixelSize = decodedPixelSize
        self.memoryBytes = memoryBytes
    }
}

/// Decodes local and remote image bytes via ImageIO directly into display-sized bitmaps
/// without retaining full-resolution uncompressed pixel buffers in memory.
enum ImageIODownsampler {
    static func downsample(
        data: Data,
        targetPixelWidth: Int,
        maxPixelHeight: Int
    ) throws -> DecodedImage {
        try autoreleasepool {
            let clampedWidth = max(1, targetPixelWidth)
            let clampedHeight = max(1, maxPixelHeight)
            let sourceOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false
            ]
            guard let imageSource = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
                throw ImageAssetError.decodeFailed
            }

            let intrinsicSize = inspectIntrinsicPixelSize(from: imageSource)
            let maxThumbnailEdge = computeThumbnailMaxPixelSize(
                intrinsicSize: intrinsicSize,
                targetPixelWidth: clampedWidth,
                maxPixelHeight: clampedHeight
            )

            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxThumbnailEdge
            ]

            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
                imageSource,
                0,
                thumbnailOptions as CFDictionary
            ) else {
                throw ImageAssetError.decodeFailed
            }

            let decodedSize = CGSize(width: cgImage.width, height: cgImage.height)
            let resolvedIntrinsic = (intrinsicSize.width > 0 && intrinsicSize.height > 0)
                ? intrinsicSize
                : decodedSize
            let memoryBytes = max(1, cgImage.bytesPerRow * cgImage.height)

            return DecodedImage(
                cgImage: cgImage,
                intrinsicPixelSize: resolvedIntrinsic,
                decodedPixelSize: decodedSize,
                memoryBytes: memoryBytes
            )
        }
    }

    private static func inspectIntrinsicPixelSize(from source: CGImageSource) -> CGSize {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return .zero
        }
        let rawWidth = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let rawHeight = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        // EXIF orientations 5..8 rotate by 90°/270°, swapping visual width and height.
        if (5...8).contains(orientation) {
            return CGSize(width: rawHeight, height: rawWidth)
        }
        return CGSize(width: rawWidth, height: rawHeight)
    }

    private static func computeThumbnailMaxPixelSize(
        intrinsicSize: CGSize,
        targetPixelWidth: Int,
        maxPixelHeight: Int
    ) -> Int {
        guard intrinsicSize.width > 0 && intrinsicSize.height > 0 else {
            return max(1, min(targetPixelWidth, maxPixelHeight))
        }

        // Compute the exact aspect-preserving scale that fits inside (targetPixelWidth x maxPixelHeight)
        // without ever upscaling beyond intrinsic pixels (scale <= 1.0).
        let widthRatio = Double(targetPixelWidth) / intrinsicSize.width
        let heightRatio = Double(maxPixelHeight) / intrinsicSize.height
        // ImageIO and Core Animation can each hold a copy of a preview.
        // Budget ~3 MiB of RGBA pixels per copy, independent of Retina scale.
        let pixelBudget = 3 * 1024 * 1024 / 4
        let longest = max(intrinsicSize.width, intrinsicSize.height)
        let shortest = min(intrinsicSize.width, intrinsicSize.height)
        let displayEdge = ceil(longest * min(1.0, widthRatio, heightRatio))
        let budgetEdge = floor(sqrt(CGFloat(pixelBudget) * longest / shortest))
        return max(1, Int(min(displayEdge, budgetEdge)))
    }
}

/// Thread-safe LRU cache with a strict decoded bitmap memory byte ceiling.
final class DownsampledImageLRUCache: @unchecked Sendable {
    private final class Node {
        let key: ImageCacheKey
        var value: DecodedImage
        weak var prev: Node?
        var next: Node?

        init(key: ImageCacheKey, value: DecodedImage) {
            self.key = key
            self.value = value
        }
    }

    let maxMemoryBytes: Int

    private let lock = NSLock()
    private var entries: [ImageCacheKey: Node] = [:]
    private var head: Node?
    private var tail: Node?
    private var _currentMemoryBytes: Int = 0
    private var _evictionCount: Int = 0

    init(maxMemoryBytes: Int) {
        self.maxMemoryBytes = max(0, maxMemoryBytes)
    }

    var currentMemoryBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return _currentMemoryBytes
    }

    var entryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    var evictionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _evictionCount
    }

    func image(for key: ImageCacheKey) -> DecodedImage? {
        lock.lock()
        defer { lock.unlock() }

        guard let node = entries[key] else {
            return nil
        }
        moveToHead(node)
        return node.value
    }

    func insert(_ image: DecodedImage, for key: ImageCacheKey) {
        lock.lock()
        defer { lock.unlock() }

        if let existing = entries[key] {
            _currentMemoryBytes -= existing.value.memoryBytes
            removeNode(existing)
            entries.removeValue(forKey: key)
        }

        // Strict budget invariant: never admit a single image larger than maxMemoryBytes.
        guard image.memoryBytes <= maxMemoryBytes else {
            return
        }

        let node = Node(key: key, value: image)
        entries[key] = node
        insertAtHead(node)
        _currentMemoryBytes += image.memoryBytes

        while _currentMemoryBytes > maxMemoryBytes, let victim = tail {
            _currentMemoryBytes -= victim.value.memoryBytes
            entries.removeValue(forKey: victim.key)
            removeNode(victim)
            _evictionCount += 1
        }
    }

    func removeEntries(forSource source: String) {
        lock.lock()
        defer { lock.unlock() }

        let matchingKeys = entries.keys.filter { $0.source == source }
        for key in matchingKeys {
            if let node = entries.removeValue(forKey: key) {
                _currentMemoryBytes -= node.value.memoryBytes
                removeNode(node)
            }
        }
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }

        entries.removeAll()
        head = nil
        tail = nil
        _currentMemoryBytes = 0
    }

    private func insertAtHead(_ node: Node) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil {
            tail = node
        }
    }

    private func moveToHead(_ node: Node) {
        guard head !== node else { return }
        removeNode(node)
        insertAtHead(node)
    }

    private func removeNode(_ node: Node) {
        let prev = node.prev
        let next = node.next
        if let prev {
            prev.next = next
        } else {
            head = next
        }
        if let next {
            next.prev = prev
        } else {
            tail = prev
        }
        node.prev = nil
        node.next = nil
    }
}

/// Bounds concurrent ImageIO downsampling operations to prevent simultaneous high-res
/// scanline scratch buffers from spiking physical memory footprint.
private actor ImageDecodeGate {
    private var isOccupied = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    func acquire() async throws {
        try Task.checkCancellation()
        if !isOccupied {
            isOccupied = true
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.enqueueOrResume(waiterID: waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func enqueueOrResume(
        waiterID: UUID,
        continuation: CheckedContinuation<Void, Error>
    ) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
        } else if !isOccupied {
            isOccupied = true
            continuation.resume()
        } else {
            waiters.append((waiterID, continuation))
        }
    }

    func release() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
            return
        }
        isOccupied = false
    }

    private func cancelWaiter(id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }
}

/// Coordinates local AssetStore reads, cancellable async network fetches,
/// off-main-thread ImageIO downsampling, and byte-bounded LRU caching.
final class ImageAssetPipeline: @unchecked Sendable {
    typealias RemoteImageFetcher = @Sendable (URL) async throws -> Data

    let cache: DownsampledImageLRUCache
    private let remoteFetcher: RemoteImageFetcher
    private let decodeGate = ImageDecodeGate()

    init(
        maxMemoryBytes: Int = 8 * 1024 * 1024,
        remoteFetcher: RemoteImageFetcher? = nil
    ) {
        self.cache = DownsampledImageLRUCache(maxMemoryBytes: maxMemoryBytes)
        self.remoteFetcher = remoteFetcher ?? Self.defaultRemoteFetcher
    }

    func cacheKey(
        source: String,
        documentURL: URL?,
        targetPixelWidth: Int,
        maxPixelHeight: Int
    ) -> ImageCacheKey {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let dirPath = ImageData.isRemoteSource(trimmed)
            ? nil
            : documentURL?.deletingLastPathComponent().standardizedFileURL.path
        return ImageCacheKey(
            source: trimmed,
            documentDirectoryPath: dirPath,
            maxPixelWidth: max(1, targetPixelWidth),
            maxPixelHeight: max(1, maxPixelHeight)
        )
    }

    func cachedImage(
        source: String,
        documentURL: URL?,
        targetPixelWidth: Int,
        maxPixelHeight: Int
    ) -> DecodedImage? {
        let key = cacheKey(
            source: source,
            documentURL: documentURL,
            targetPixelWidth: targetPixelWidth,
            maxPixelHeight: maxPixelHeight
        )
        return cache.image(for: key)
    }

    func loadImage(
        source: String,
        assetStore: any AssetStore,
        documentURL: URL?,
        targetPixelWidth: Int,
        maxPixelHeight: Int
    ) async throws -> DecodedImage {
        try Task.checkCancellation()

        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ImageAssetError.emptySource
        }

        let clampedWidth = max(1, targetPixelWidth)
        let clampedHeight = max(1, maxPixelHeight)
        let key = cacheKey(
            source: trimmed,
            documentURL: documentURL,
            targetPixelWidth: clampedWidth,
            maxPixelHeight: clampedHeight
        )
        if let cached = cache.image(for: key) {
            return cached
        }

        let decoded: DecodedImage
        if ImageData.isRemoteSource(trimmed) {
            guard let url = URL(string: trimmed) else {
                throw ImageAssetError.invalidURL(trimmed)
            }
            let rawData: Data
            do {
                rawData = try await remoteFetcher(url)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ImageAssetError {
                throw error
            } catch {
                if (error as NSError).code == NSURLErrorCancelled {
                    throw CancellationError()
                }
                throw ImageAssetError.networkFailure(error.localizedDescription)
            }

            try Task.checkCancellation()

            try await decodeGate.acquire()
            do {
                try Task.checkCancellation()
                decoded = try await runCancellableDetached {
                    try Task.checkCancellation()
                    return try ImageIODownsampler.downsample(
                        data: rawData,
                        targetPixelWidth: clampedWidth,
                        maxPixelHeight: clampedHeight
                    )
                }
                await decodeGate.release()
            } catch {
                await decodeGate.release()
                throw error
            }
        } else {
            // Serialize local file read + ImageIO downsample inside `decodeGate` so concurrent loads
            // never hold multiple uncompressed/compressed image buffers in memory simultaneously.
            try await decodeGate.acquire()
            do {
                try Task.checkCancellation()
                decoded = try await runCancellableDetached {
                    try autoreleasepool {
                        try Task.checkCancellation()
                        let rawData: Data
                        if trimmed.lowercased().hasPrefix("file://"),
                           let fileURL = URL(string: trimmed) {
                            do {
                                rawData = try assetStore.readExternalFile(at: fileURL)
                            } catch {
                                throw ImageAssetError.assetNotFound(trimmed)
                            }
                        } else {
                            do {
                                rawData = try assetStore.readAsset(relativePath: trimmed, relativeTo: documentURL)
                            } catch {
                                throw ImageAssetError.assetNotFound(trimmed)
                            }
                        }
                        try Task.checkCancellation()
                        return try ImageIODownsampler.downsample(
                            data: rawData,
                            targetPixelWidth: clampedWidth,
                            maxPixelHeight: clampedHeight
                        )
                    }
                }
                await decodeGate.release()
            } catch {
                await decodeGate.release()
                throw error
            }
        }

        try Task.checkCancellation()
        cache.insert(decoded, for: key)
        return decoded
    }

    private func runCancellableDetached<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let worker = Task.detached(priority: .userInitiated) {
            try operation()
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func defaultRemoteFetcher(url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw ImageAssetError.httpError(http.statusCode)
        }
        return data
    }
}

/// Shared NSPasteboard inspection and image-payload extraction used by both FlowTextView and EditorCanvasHost.
enum ImagePasteboard {
    static func containsImage(_ pasteboard: NSPasteboard) -> Bool {
        if !extractImageFileURLs(from: pasteboard).isEmpty {
            return true
        }
        return pasteboard.availableType(from: [.png, .tiff]) != nil
    }

    static func extractImageFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return []
        }
        return urls.filter { isImageFileURL($0) }
    }

    static func isImageFileURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else {
            return false
        }
        return type.conforms(to: .image)
    }

    static func extractImageData(from pasteboard: NSPasteboard) -> (data: Data, suggestedFilename: String)? {
        if let pngData = pasteboard.data(forType: .png), !pngData.isEmpty {
            return (pngData, "screenshot.png")
        }
        if let tiffData = pasteboard.data(forType: .tiff),
           let bitmap = NSBitmapImageRep(data: tiffData),
           let pngData = bitmap.representation(using: .png, properties: [:]),
           !pngData.isEmpty {
            return (pngData, "screenshot.png")
        }
        return nil
    }
}
