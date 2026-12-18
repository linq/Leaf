import Foundation
import LeafCore

/// Production AssetStore adapter storing media in the `./assets/` Asset Folder adjacent to a Document.
final class FileSystemAssetStore: AssetStore {
    func storeAsset(data: Data, suggestedFilename: String, relativeTo documentURL: URL?) throws -> String {
        guard let documentURL else {
            throw AssetStoreError.unsavedDocument
        }
        let assetsDir = documentURL.deletingLastPathComponent().appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)

        let candidate = AssetNaming.uniqueFilename(suggested: suggestedFilename) { name in
            FileManager.default.fileExists(atPath: assetsDir.appendingPathComponent(name).path)
        }
        let targetURL = assetsDir.appendingPathComponent(candidate)
        try data.write(to: targetURL, options: .atomic)
        return "assets/\(candidate)"
    }

    func resolveAssetURL(relativePath: String, relativeTo documentURL: URL?) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL
        }
        guard let documentURL else { return nil }
        let baseDir = documentURL.deletingLastPathComponent()
        return URL(fileURLWithPath: trimmed, relativeTo: baseDir).standardizedFileURL
    }

    func readAsset(relativePath: String, relativeTo documentURL: URL?) throws -> Data {
        guard let url = resolveAssetURL(relativePath: relativePath, relativeTo: documentURL) else {
            throw AssetStoreError.assetNotFound(relativePath)
        }
        return try Data(contentsOf: url)
    }

    func readExternalFile(at fileURL: URL) throws -> Data {
        try Data(contentsOf: fileURL)
    }
}
