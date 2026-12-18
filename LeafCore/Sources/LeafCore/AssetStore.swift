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

    public init(initialAssets: [String: Data] = [:]) {
        self.assets = initialAssets
    }

    public func storeAsset(data: Data, suggestedFilename: String, relativeTo documentURL: URL?) throws -> String {
        lock.lock()
        defer { lock.unlock() }

        let filename = AssetNaming.uniqueFilename(suggested: suggestedFilename) { candidate in
            assets["assets/\(candidate)"] != nil
        }
        let relativePath = "assets/\(filename)"
        assets[relativePath] = data
        return relativePath
    }

    public func resolveAssetURL(relativePath: String, relativeTo documentURL: URL?) -> URL? {
        lock.lock()
        let exists = assets[relativePath] != nil
        lock.unlock()
        guard exists else { return nil }
        if let documentURL {
            return documentURL.deletingLastPathComponent().appendingPathComponent(relativePath)
        }
        return URL(string: "leaf-memory:///\(relativePath)")
    }

    public func readAsset(relativePath: String, relativeTo documentURL: URL?) throws -> Data {
        lock.lock()
        let data = assets[relativePath]
        lock.unlock()
        guard let data else {
            throw AssetStoreError.assetNotFound(relativePath)
        }
        return data
    }
}
