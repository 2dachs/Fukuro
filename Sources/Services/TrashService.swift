import AppKit
import Foundation

enum TrashError: Error, LocalizedError {
    case nothingToMove

    var errorDescription: String? {
        switch self {
        case .nothingToMove:
            return "移動対象が見つかりませんでした"
        }
    }
}

protocol TrashRecycling: Sendable {
    func recycle(_ urls: [URL]) async throws -> [URL]
    /// Returns original URL -> URL inside the Trash.
    func recycleReturningDestinations(_ urls: [URL]) async throws -> [URL: URL]
}

extension TrashRecycling {
    func recycle(_ url: URL) async throws -> [URL] {
        try await recycle([url])
    }

    func recycleReturningDestinations(_ urls: [URL]) async throws -> [URL: URL] {
        let moved = try await recycle(urls)
        return Dictionary(uniqueKeysWithValues: moved.map { ($0, $0) })
    }
}

struct TrashService: TrashRecycling {
    private let recycler: @Sendable ([URL]) throws -> Void
    private let destinationRecycler: (@Sendable ([URL]) async throws -> [URL: URL])?

    init(
        recycler: @escaping @Sendable ([URL]) throws -> Void = { urls in
            try NSWorkspace.shared.recycle(urls)
        },
        destinationRecycler: (@Sendable ([URL]) async throws -> [URL: URL])? = nil
    ) {
        self.recycler = recycler
        self.destinationRecycler = destinationRecycler
    }

    func recycleReturningDestinations(_ urls: [URL]) async throws -> [URL: URL] {
        let uniqueURLs = Self.deduplicatedExistingURLs(urls)
        guard !uniqueURLs.isEmpty else { throw TrashError.nothingToMove }

        if let destinationRecycler {
            return try await destinationRecycler(uniqueURLs)
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.main.async {
                NSWorkspace.shared.recycle(uniqueURLs) { destinations, error in
                    // Partial success still reports what was moved.
                    if let error, destinations.isEmpty {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: destinations)
                    }
                }
            }
        }
    }

    func recycle(_ urls: [URL]) async throws -> [URL] {
        let uniqueURLs = Self.deduplicatedExistingURLs(urls)
        guard !uniqueURLs.isEmpty else { throw TrashError.nothingToMove }

        let recycler = self.recycler
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.main.async {
                do {
                    try recycler(uniqueURLs)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        return uniqueURLs
    }

    static func deduplicatedExistingURLs(
        _ urls: [URL],
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []

        for url in urls {
            let standardized = url.standardizedFileURL
            let path = standardized.path
            guard !seen.contains(path) else { continue }
            guard fileExists(path) else { continue }
            seen.insert(path)
            result.append(standardized)
        }

        return result
    }
}
