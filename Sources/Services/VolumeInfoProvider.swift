import Foundation

enum VolumeInfoError: Error {
    case missingCapacity
}

struct VolumeInfoProvider: Sendable {
    func fetchVolumeInfo() throws -> VolumeInfo {
        let homeURL = FileManager.default.homeDirectoryForCurrentUser
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]
        let values = try homeURL.resourceValues(forKeys: keys)

        guard
            let total = values.volumeTotalCapacity,
            let available = values.volumeAvailableCapacityForImportantUsage
        else {
            throw VolumeInfoError.missingCapacity
        }

        return VolumeInfo(
            totalCapacity: Int64(total),
            availableCapacity: Int64(available)
        )
    }
}
