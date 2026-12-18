import Foundation

public enum AssetStoreError: Error, Equatable, Sendable {
    case assetNotFound(String)
    case unsavedDocument
}

/// External seam for persisting and reading image/media assets referenced by a Document.
/// LeafCore never touches the filesystem directly; callers inject a concrete adapter.
public protocol AssetStore: Sendable {
    func storeAsset(data: Data, suggestedFilename: String, relativeTo documentURL: URL?) throws -> String
    func resolveAssetURL(relativePath: String, relativeTo documentURL: URL?) -> URL?
    func readAsset(relativePath: String, relativeTo documentURL: URL?) throws -> Data
    func readExternalFile(at fileURL: URL) throws -> Data
}

public enum AssetNaming {
    public static func uniqueFilename(
        suggested: String,
        exists: (String) -> Bool
    ) -> String {
        let sanitized = suggested
            .split(separator: "/")
            .last
            .map(String.init) ?? "asset"
        let baseName = sanitized.isEmpty ? "asset" : sanitized
        if !exists(baseName) {
            return baseName
        }

        let nsName = baseName as NSString
        let stem = nsName.deletingPathExtension
        let ext = nsName.pathExtension
        var counter = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem)-\(counter)" : "\(stem)-\(counter).\(ext)"
            if !exists(candidate) {
                return candidate
            }
            counter += 1
        }
    }
}

/// Thread-safe in-memory AssetStore adapter for pure Swift tests and headless EditorSession use.
public final class InMemoryAssetStore: AssetStore, @unchecked Sendable {
    private let lock = NSLock()
    private var assets: [String: Data] = [:]
    private var externalFiles: [String: Data] = [:]
    private var _storeCount: Int = 0

    public init(initialAssets: [String: Data] = [:]) {
        self.assets = initialAssets
    }

    public var storeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _storeCount
    }

    public func registerExternalFile(at fileURL: URL, data: Data) {
        lock.lock()
        defer { lock.unlock() }
        externalFiles[Self.canonicalFileKey(for: fileURL)] = data
    }

    public func storeAsset(data: Data, suggestedFilename: String, relativeTo documentURL: URL?) throws -> String {
        lock.lock()
        defer { lock.unlock() }

        let filename = AssetNaming.uniqueFilename(suggested: suggestedFilename) { candidate in
            assets["assets/\(candidate)"] != nil
        }
        let relativePath = "assets/\(filename)"
        assets[relativePath] = data
        _storeCount += 1
        return relativePath
    }

    public func resolveAssetURL(relativePath: String, relativeTo documentURL: URL?) -> URL? {
        let normalized = Self.normalizedRelativeKey(relativePath)
        lock.lock()
        let exists = assets[normalized] != nil
        lock.unlock()
        guard exists else { return nil }
        if let documentURL {
            return URL(fileURLWithPath: normalized, relativeTo: documentURL.deletingLastPathComponent()).standardizedFileURL
        }
        return URL(string: "leaf-memory:///\(normalized)")
    }

    public func readAsset(relativePath: String, relativeTo documentURL: URL?) throws -> Data {
        let normalized = Self.normalizedRelativeKey(relativePath)
        lock.lock()
        let data = assets[normalized] ?? assets[relativePath]
        lock.unlock()
        guard let data else {
            throw AssetStoreError.assetNotFound(relativePath)
        }
        return data
    }

    public func readExternalFile(at fileURL: URL) throws -> Data {
        let key = Self.canonicalFileKey(for: fileURL)
        lock.lock()
        let data = externalFiles[key]
        lock.unlock()
        guard let data else {
            throw AssetStoreError.assetNotFound(fileURL.path)
        }
        return data
    }

    private static func normalizedRelativeKey(_ path: String) -> String {
        var result = path
        while result.hasPrefix("./") {
            result.removeFirst(2)
        }
        return result
    }

    private static func canonicalFileKey(for url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}
