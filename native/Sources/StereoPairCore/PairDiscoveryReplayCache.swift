import Foundation

struct PairDiscoveryReplayCache {
    private static let capacity = 256
    private static let lifetime: TimeInterval = 60

    private var acceptedAt: [Data: Date] = [:]

    mutating func accept(nonce: Data, at date: Date) -> Bool {
        acceptedAt = acceptedAt.filter {
            date.timeIntervalSince($0.value) < Self.lifetime
        }
        guard acceptedAt[nonce] == nil,
              acceptedAt.count < Self.capacity else {
            return false
        }
        acceptedAt[nonce] = date
        return true
    }
}
