import Foundation
@testable import Mediaflow

/// In-memory KeychainServiceProtocol so the container round-trips without SecItem.
nonisolated final class InMemoryKeychain: KeychainServiceProtocol, @unchecked Sendable {
    private var storage: [String: Data] = [:]
    private let lock = NSLock()

    func save(_ data: Data, for key: String) throws {
        lock.lock(); defer { lock.unlock() }
        storage[key] = data
    }
    func save(_ string: String, for key: String) throws {
        try save(Data(string.utf8), for: key)
    }
    func loadData(for key: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return storage[key]
    }
    func loadString(for key: String) throws -> String? {
        try loadData(for: key).flatMap { String(data: $0, encoding: .utf8) }
    }
    func delete(for key: String) throws {
        lock.lock(); defer { lock.unlock() }
        storage.removeValue(forKey: key)
    }
    func deleteAll() throws {
        lock.lock(); defer { lock.unlock() }
        storage.removeAll()
    }
}
