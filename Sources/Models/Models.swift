import Foundation

struct FileItem: Identifiable, Sendable, Hashable {
    let id: String
    let url: URL
    let name: String
    let byteCount: Int64
    let isDirectory: Bool

    var isAppBundle: Bool {
        isDirectory && url.pathExtension.lowercased() == "app"
    }
}

struct VolumeInfo: Sendable, Equatable {
    let totalCapacity: Int64
    let availableCapacity: Int64

    var usedCapacity: Int64 {
        max(0, totalCapacity - availableCapacity)
    }
}

struct ScanUpdate: Sendable {
    let topFolders: [FileItem]
    let topFiles: [FileItem]
    let scannedItemCount: Int
    let skippedItemCount: Int
    let currentTopLevelName: String?
    let isFinal: Bool
}

enum ScanState: Equatable, Sendable {
    case idle
    case scanning
    case finished
    case failed(String)
}

enum DeleteFeedback: Equatable, Sendable {
    case success(String)
    case failure(String)

    var message: String {
        switch self {
        case .success(let message), .failure(let message):
            return message
        }
    }

    var isFailure: Bool {
        if case .failure = self {
            return true
        }
        return false
    }
}

enum ByteFormat {
    private static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func string(from byteCount: Int64) -> String {
        formatter.string(fromByteCount: byteCount)
    }
}
