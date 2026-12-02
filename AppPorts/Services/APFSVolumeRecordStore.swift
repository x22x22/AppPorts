import Foundation

/// AppPorts 创建的 APFS 卷清单。
///
/// 只记录 AppPorts 自己建的卷；用户手工建的卷不在这里，也不会被卷管理功能操作。
/// 记录损坏时抛错并保留原文件，不做静默重建——否则会丢失"这个卷由 AppPorts 创建"的证据。
final class APFSVolumeRecordStore: @unchecked Sendable {
    static let shared = APFSVolumeRecordStore()

    /// 测试宿主会在单个测试注入 fixture 之前先构造共享实例，因此整个进程内
    /// 测试默认文件必须落在用户 Application Support 之外。
    private static let isolatedTestFileURL: URL? = {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                || NSClassFromString("XCTestCase") != nil || NSClassFromString("XCTest.XCTestCase") != nil else { return nil }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("AppPortsTestAPFSVolumes-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("apfs-volumes.plist")
    }()

    private static var defaultFileURL: URL {
        if let isolatedTestFileURL { return isolatedTestFileURL }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("AppPorts/apfs-volumes.plist")
    }

    private static let registryLock = NSLock()
    private static var fileLocks: [String: NSLock] = [:]
    private static func lock(for url: URL) -> NSLock {
        registryLock.lock()
        defer { registryLock.unlock() }
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path
        if let existing = fileLocks[key] { return existing }
        let value = NSLock()
        fileLocks[key] = value
        return value
    }

    enum StoreError: LocalizedError, Sendable {
        case unreadable
        case unsupportedSchema(Int)
        var errorDescription: String? {
            "APFS 卷记录无法读取，记录文件已保留，未继续更改。".localized
        }
    }

    private struct Document: Codable, Equatable {
        var schemaVersion = 1
        var volumes: [APFSVolumeRecord] = []
    }

    private let fileURL: URL
    private let fileManager = FileManager.default
    private let lock: NSLock
    private let writeData: @Sendable (Data, URL) throws -> Void

    init(fileURL: URL? = nil,
         writeData: @escaping @Sendable (Data, URL) throws -> Void = { try DurableFileIO.write($0, to: $1) }) {
        let resolved = fileURL ?? Self.defaultFileURL
        self.fileURL = resolved
        self.lock = Self.lock(for: resolved)
        self.writeData = writeData
    }

    var fileURLForDiagnostics: URL { fileURL }

    /// 读不到文件视为"还没有卷"；文件存在但内容不可解析则报错，避免把损坏当空清单覆盖掉。
    func volumes() throws -> [APFSVolumeRecord] {
        lock.lock()
        defer { lock.unlock() }
        return try readLocked().volumes
    }

    func record(volumeUUID: String) throws -> APFSVolumeRecord? {
        let target = volumeUUID.uppercased()
        return try volumes().first { $0.volumeUUID == target }
    }

    /// 新增或更新。同一 UUID 重复写入视为更新（重新挂载会刷新 mountPath）。
    @discardableResult
    func upsert(_ record: APFSVolumeRecord) throws -> APFSVolumeRecord {
        lock.lock()
        defer { lock.unlock() }
        var document = try readLocked()
        if let index = document.volumes.firstIndex(where: { $0.volumeUUID == record.volumeUUID }) {
            document.volumes[index] = record
        } else {
            document.volumes.append(record)
        }
        try writeLocked(document)
        return record
    }

    func remove(volumeUUID: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var document = try readLocked()
        document.volumes.removeAll { $0.volumeUUID == volumeUUID.uppercased() }
        try writeLocked(document)
    }

    private func readLocked() throws -> Document {
        guard fileManager.fileExists(atPath: fileURL.path) else { return Document() }
        guard let data = try? Data(contentsOf: fileURL) else { throw StoreError.unreadable }
        guard let document = try? PropertyListDecoder().decode(Document.self, from: data) else {
            throw StoreError.unreadable
        }
        guard document.schemaVersion == 1 else { throw StoreError.unsupportedSchema(document.schemaVersion) }
        return document
    }

    private func writeLocked(_ document: Document) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        try writeData(encoder.encode(document), fileURL)
    }
}
