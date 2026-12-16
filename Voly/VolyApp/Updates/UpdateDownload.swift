import Foundation
import VolyHost

/// What can go wrong between asking GitHub and having the file.
nonisolated enum UpdateNetworkError: LocalizedError {
    case status(Int)
    case rateLimited
    case leftGitHub
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .status(let code): "GitHub answered with an error (\(code))."
        case .rateLimited: "GitHub is not answering more requests from this network for now. Try again later."
        case .leftGitHub: "The download was redirected away from GitHub, so it was not followed."
        case .tooLarge: "The download is larger than the release says it is."
        }
    }
}

/// One download of a release's disk image, with progress, that only ever
/// talks to GitHub: a redirect to anywhere else ends it.
nonisolated final class UpdateDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let expectedSize: Int
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?
    private var failure: (any Error)?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?

    init(to destination: URL, expectedSize: Int, onProgress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.expectedSize = expectedSize
        self.onProgress = onProgress
    }

    static func session(delegate: (any URLSessionDelegate)? = nil) -> URLSession {
        // No cookies, no cache, nothing kept on disk.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.httpAdditionalHeaders = ["User-Agent": "Voly"]
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    func run(from url: URL) async throws {
        guard ReleaseFeed.isAllowedDownloadLocation(url) else { throw UpdateNetworkError.leftGitHub }
        let session = Self.session(delegate: self)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let task = session.downloadTask(with: url)
                lock.withLock {
                    self.continuation = continuation
                    self.task = task
                    self.session = session
                }
                task.resume()
                // Cancelled before there was a task to cancel.
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            lock.withLock { task }?.cancel()
        }
    }

    private func fail(_ error: any Error, cancelling task: URLSessionTask) {
        lock.withLock { if failure == nil { failure = error } }
        task.cancel()
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let url = request.url, ReleaseFeed.isAllowedDownloadLocation(url) {
            completionHandler(request)
        } else {
            fail(UpdateNetworkError.leftGitHub, cancelling: task)
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesWritten <= Int64(expectedSize) else {
            fail(UpdateNetworkError.tooLarge, cancelling: downloadTask)
            return
        }
        onProgress(expectedSize > 0 ? Double(totalBytesWritten) / Double(expectedSize) : 0)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is gone when this returns, so it is moved here.
        do {
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw UpdateNetworkError.status(status) }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            lock.withLock { if failure == nil { failure = error } }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (continuation, failure) = lock.withLock {
            defer { self.continuation = nil }
            return (self.continuation, self.failure)
        }
        if let failure = failure ?? error {
            continuation?.resume(throwing: failure)
        } else {
            continuation?.resume()
        }
    }
}
