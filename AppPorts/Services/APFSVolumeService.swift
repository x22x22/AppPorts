import Foundation

/// 在外部磁盘的 APFS 容器里创建"不限容量"的卷，并管理 AppPorts 自己创建的卷。
///
/// 容量由容器动态分配：`diskutil apfs addVolume` 不传 `-quota` / `-reserve`，
/// 因此没有需要填写或校验的容量上限，也不存在"卷满了但盘还有空间"的情况。
/// 与磁盘映像（`.sparsebundle`）的差别见决策笔记，两者入口并列存在。
struct APFSVolumeService: Sendable {
    /// 可用于建卷的 APFS 容器。只包含外置磁盘上的容器。
    ///
    /// 容器是 synthesized 设备（`disk5`），它的名字往往取自分区卷名，不能作为"哪块盘"的标识。
    /// 展示与选择都以物理整盘（`disk4`）为准，容器只作为这块盘上的建卷位置。
    struct Container: Identifiable, Equatable, Sendable {
        /// 容器引用，例如 `disk5`。
        let reference: String
        let uuid: String
        /// 物理整盘设备，例如 `disk4`。
        let physicalDevice: String
        /// 物理盘产品名，例如 `Samsung SSD 990 PRO 4TB`；读取失败时为 nil。
        let mediaName: String?
        let busProtocol: String?
        /// 物理盘总容量；读取失败时为 nil。
        let diskTotalBytes: Int64?
        /// 容器容量与剩余空间。
        let totalBytes: Int64?
        let freeBytes: Int64?
        /// 容器内已有卷名，用于拒绝重名。
        let volumeNames: [String]

        var id: String { uuid }

        /// 主标题优先用产品名，找不到时退回设备号。
        var displayName: String { mediaName ?? physicalDevice }
    }

    enum MountState: Equatable, Sendable {
        case mounted(URL)
        case unmounted
        /// 卷不在线：磁盘未连接、卷已被删除，或身份无法核对。
        case unavailable
    }

    enum Failure: LocalizedError {
        case invalidName
        case containerUnavailable
        case noExternalAPFSDisk
        case nameTaken(String)
        case mountPointOccupied(String)
        case volumeCreationUnverified(String)
        case mountFailed(String)
        case unmountFailed(String)
        case identityMismatch(String)
        case volumeNotEmpty([String])
        case volumeStillPresent(String)

        var errorDescription: String? {
            switch self {
            case .invalidName:
                return "请输入有效的卷名称：不能为空、不能以点开头，且不能包含 / : 换行等字符。".localized
            case .containerUnavailable:
                return "所选磁盘的 APFS 容器已不可用，请重新连接磁盘后再试。".localized
            case .noExternalAPFSDisk:
                return "没有找到可用的外置 APFS 磁盘。请连接已格式化为 APFS 的外置磁盘。".localized
            case .nameTaken(let name):
                return String(format: "该磁盘上已有同名卷「%@」，请换一个名称。".localized, name)
            case .mountPointOccupied(let path):
                return String(format: "挂载位置已被占用：%@。请换一个卷名称。".localized, path)
            case .volumeCreationUnverified(let device):
                return String(format: "无法确认新卷已正确创建（%@）。请到“磁盘工具”中检查。".localized, device)
            case .mountFailed(let uuid):
                return String(format: "卷已创建，但未能挂载（%@）。可在卷管理中重新挂载或删除。".localized, uuid)
            case .unmountFailed(let uuid):
                return String(format: "卷仍处于挂载状态（%@）。请先在 Finder 中退出正在使用它的应用。".localized, uuid)
            case .identityMismatch(let uuid):
                return String(format: "卷身份与记录不一致（%@），已停止操作。".localized, uuid)
            case .volumeNotEmpty(let entries):
                return String(format: "卷内仍有数据（例如 %@），已取消删除。请先在 Finder 中处理这些文件。".localized,
                              entries.prefix(3).joined(separator: "、"))
            case .volumeStillPresent(let uuid):
                return String(format: "卷删除后仍能被检测到（%@），请到“磁盘工具”中确认。".localized, uuid)
            }
        }
    }

    var disk: DiskUtility
    var store: APFSVolumeRecordStore = .shared
    /// 只做路径存在性检查与卷根枚举；与 AppLogger 一致，按不可变引用使用。
    nonisolated(unsafe) var fileManager: FileManager = .default

    /// 系统自动挂载外置卷的位置。卷名冲突时系统会追加后缀，因此实际挂载点仍以 `diskutil info` 为准。
    static let defaultMountRoot = "/Volumes"

    /// 卷名规则与磁盘映像保持一致：空、带路径分隔符或隐藏名称都不接受。
    static func validateName(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == name, name != ".", name != "..",
              name.utf8.count <= 100, !name.hasPrefix("."),
              !name.contains(where: { $0 == "/" || $0 == ":" || $0.isNewline || $0 == "\0" }) else {
            throw Failure.invalidName
        }
    }

    /// 只列出外置磁盘上的 APFS 容器；内置磁盘容器永远不会出现在这里。
    func containers() async throws -> [Container] {
        let inventory = try await disk.ejectionInventory()
        let snapshots = try await disk.apfsContainerSnapshots()
        var mediaCache: [String: DiskUtility.PhysicalMediaInfo] = [:]
        var result: [Container] = []
        for snapshot in snapshots {
            guard let owner = inventory.disks.first(where: { candidate in
                !snapshot.physicalStoreDevices.isEmpty
                    && snapshot.physicalStoreDevices.allSatisfy { candidate.deviceIdentifiers.contains($0) }
            }) else { continue }
            let media: DiskUtility.PhysicalMediaInfo?
            if let cached = mediaCache[owner.deviceIdentifier] {
                media = cached
            } else {
                media = await disk.physicalMediaInfo(for: owner.deviceIdentifier)
                if let media { mediaCache[owner.deviceIdentifier] = media }
            }
            result.append(Container(
                reference: snapshot.reference,
                uuid: snapshot.uuid,
                physicalDevice: owner.deviceIdentifier,
                mediaName: media?.mediaName,
                busProtocol: media?.busProtocol,
                diskTotalBytes: media?.totalBytes,
                totalBytes: snapshot.totalBytes,
                freeBytes: snapshot.freeBytes,
                volumeNames: snapshot.volumeNames))
        }
        return result.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    /// 建卷并挂载到系统默认位置。建卷成功后立即写入记录：
    /// 即使随后挂载失败，用户也能在卷管理里找到并处理这个已经存在的卷。
    func create(name: String, in container: Container) async throws -> APFSVolumeRecord {
        try Self.validateName(name)
        let containers = try await containers()
        guard let current = containers.first(where: { $0.uuid == container.uuid }) else {
            throw Failure.containerUnavailable
        }
        if current.volumeNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            throw Failure.nameTaken(name)
        }
        let expectedMountPoint = Self.defaultMountRoot + "/" + name
        if fileManager.fileExists(atPath: expectedMountPoint) {
            throw Failure.mountPointOccupied(expectedMountPoint)
        }
        let device = try await disk.createAPFSVolume(inContainer: current.reference, name: name)
        let info = try await disk.volumeInfo(for: device)
        guard let uuid = info.volumeUUID, !uuid.isEmpty, info.isAPFS,
              info.volumeName == name else {
            throw Failure.volumeCreationUnverified(device)
        }
        var record = try store.upsert(APFSVolumeRecord(
            volumeUUID: uuid, containerUUID: current.uuid, name: name,
            mountPath: expectedMountPoint, physicalDiskIdentifier: current.physicalDevice))
        do {
            try await disk.mountAtDefaultLocation(uuid)
            let mounted = try await disk.volumeInfo(for: uuid)
            guard let path = mounted.mountPoint, !path.isEmpty else { throw Failure.mountFailed(uuid) }
            record.mountPath = path
            writeNeverIndexMarkerIfNeeded(at: URL(fileURLWithPath: path))
            return try store.upsert(record)
        } catch {
            AppLogger.shared.logContext("APFS 卷已创建但挂载失败",
                details: [("volume", uuid), ("name", name), ("error", error.localizedDescription)], level: "ERROR")
            throw error
        }
    }

    func state(of record: APFSVolumeRecord) async -> MountState {
        guard let info = try? await disk.volumeInfo(for: record.volumeUUID),
              info.volumeUUID?.caseInsensitiveCompare(record.volumeUUID) == .orderedSame,
              info.isAPFS else { return .unavailable }
        if let path = info.mountPoint, !path.isEmpty { return .mounted(URL(fileURLWithPath: path)) }
        return .unmounted
    }

    @discardableResult
    func mount(_ record: APFSVolumeRecord) async throws -> APFSVolumeRecord {
        switch await state(of: record) {
        case .mounted:
            return record
        case .unavailable:
            throw Failure.identityMismatch(record.volumeUUID)
        case .unmounted:
            try await disk.mountAtDefaultLocation(record.volumeUUID)
            let mounted = try await disk.volumeInfo(for: record.volumeUUID)
            guard let path = mounted.mountPoint, !path.isEmpty else { throw Failure.mountFailed(record.volumeUUID) }
            var updated = record
            updated.mountPath = path
            return try store.upsert(updated)
        }
    }

    func unmount(_ record: APFSVolumeRecord) async throws {
        let info = try await disk.volumeInfo(for: record.volumeUUID)
        guard info.volumeUUID?.caseInsensitiveCompare(record.volumeUUID) == .orderedSame, info.isAPFS else {
            throw Failure.identityMismatch(record.volumeUUID)
        }
        guard let mountPoint = info.mountPoint, !mountPoint.isEmpty else { return }
        try await disk.unmount(mountPoint: URL(fileURLWithPath: mountPoint))
        let after = try await disk.volumeInfo(for: record.volumeUUID)
        guard after.mountPoint?.isEmpty ?? true else { throw Failure.unmountFailed(record.volumeUUID) }
    }

    /// 删除前必须证明卷内只剩系统条目。未挂载时先挂载以便检查，检查完再卸载。
    func delete(_ record: APFSVolumeRecord) async throws {
        let info = try await disk.volumeInfo(for: record.volumeUUID)
        guard info.volumeUUID?.caseInsensitiveCompare(record.volumeUUID) == .orderedSame, info.isAPFS else {
            throw Failure.identityMismatch(record.volumeUUID)
        }
        var mountPoint = info.mountPoint
        if mountPoint?.isEmpty ?? true {
            try await disk.mountAtDefaultLocation(record.volumeUUID)
            let mounted = try await disk.volumeInfo(for: record.volumeUUID)
            mountPoint = mounted.mountPoint
        }
        guard let path = mountPoint, !path.isEmpty else { throw Failure.mountFailed(record.volumeUUID) }
        let entries = try userDataEntries(at: URL(fileURLWithPath: path))
        guard entries.isEmpty else { throw Failure.volumeNotEmpty(entries) }
        try await disk.unmount(mountPoint: URL(fileURLWithPath: path))
        try await disk.deleteEmptyManagedVolume(record.volumeUUID)
        guard try await !disk.apfsVolumeIsPresent(record.volumeUUID, inContainer: record.containerUUID) else {
            throw Failure.volumeStillPresent(record.volumeUUID)
        }
        try store.remove(volumeUUID: record.volumeUUID)
    }

    /// 卷根里不属于系统条目的名字。读取失败直接抛出——不能把读不到的卷当成空卷。
    func userDataEntries(at root: URL) throws -> [String] {
        let names = try fileManager.contentsOfDirectory(atPath: root.path)
        return names.filter { !APFSVolumeRecord.volumeSystemArtifacts.contains($0) }.sorted()
    }

    /// 系统会把挂载的卷当普通外置卷索引；空标记写在卷根，跟着卷走，不需要系统设置。
    private func writeNeverIndexMarkerIfNeeded(at root: URL) {
        let marker = root.appendingPathComponent(".metadata_never_index")
        guard fileManager.fileExists(atPath: root.path),
              !fileManager.fileExists(atPath: marker.path) else { return }
        do { try Data().write(to: marker) }
        catch {
            AppLogger.shared.logContext("无法写入防索引标记",
                details: [("path", marker.path), ("error", error.localizedDescription)], level: "WARN")
        }
    }
}
