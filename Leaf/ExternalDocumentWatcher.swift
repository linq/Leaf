import Darwin
import Foundation

/// Watches a Document's parent directory via `DispatchSourceFileSystemObject` so both
/// in-place writes and atomic renames (such as `git checkout` or external editors) are observed.
final class ExternalDocumentWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.leaf.external-document-watcher", qos: .utility)
    private var source: DispatchSourceFileSystemObject?
    private var watchedDirectoryURL: URL?

    func watch(directoryURL: URL?, onChange: @escaping @Sendable () -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            let standardized = directoryURL?.standardizedFileURL
            if self.watchedDirectoryURL == standardized && self.source != nil {
                return
            }
            self.stopOnQueue()
            guard let targetURL = standardized else { return }

            let fd = open(targetURL.path, O_EVTONLY)
            guard fd >= 0 else { return }

            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .attrib, .extend],
                queue: self.queue
            )
            source.setEventHandler(handler: onChange)
            source.setCancelHandler {
                close(fd)
            }
            self.watchedDirectoryURL = targetURL
            self.source = source
            source.resume()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    private func stopOnQueue() {
        source?.cancel()
        source = nil
        watchedDirectoryURL = nil
    }

    deinit {
        source?.cancel()
    }
}
