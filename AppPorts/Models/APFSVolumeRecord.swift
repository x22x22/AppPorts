import Foundation

/// AppPorts 在外部磁盘的 APFS 容器里新建的卷。
///
/// 卷容量不是记录的一部分：`diskutil apfs addVolume` 不传 `-quota` / `-reserve`，
/// 卷与所在容器共享空间，因此没有可持久化的容量上限。
/// 身份只认 APFS Volume UUID——卷名和 `diskXsY` 设备号都可能被系统重新分配。
struct APFSVolumeRecord: Codable, Equatable, Identifiable, Sendable {
    /// APFS Volume UUID（大写）。唯一身份，不用卷名或设备号。
    var volumeUUID: String
    /// 所属 APFS 容器 UUID。用于确认卷仍在该容器内，而不是被整盘替换。
    var containerUUID: String
    /// 建卷时使用的卷名，仅用于展示与重新挂载时的提示。
    var name: String
    /// 建卷时系统给出的挂载点（通常是 `/Volumes/<卷名>`）。实际挂载点始终以 `diskutil info` 为准。
    var mountPath: String
    var createdAt: Date
    /// 建卷时所在整盘的设备号（`disk5`），仅用于展示，不参与身份判断。
    var physicalDiskIdentifier: String?

    var id: String { volumeUUID }

    init(volumeUUID: String, containerUUID: String, name: String, mountPath: String,
         createdAt: Date = Date(), physicalDiskIdentifier: String? = nil) {
        self.volumeUUID = volumeUUID.uppercased()
        self.containerUUID = containerUUID.uppercased()
        self.name = name
        self.mountPath = mountPath
        self.createdAt = createdAt
        self.physicalDiskIdentifier = physicalDiskIdentifier
    }

    /// 只允许系统在卷根自行创建、且不属于用户数据的条目。
    /// 删除卷之前要求卷根只剩这些条目，避免把有数据的卷当空卷删掉。
    static let volumeSystemArtifacts: Set<String> = [
        ".metadata_never_index", ".fseventsd", ".Spotlight-V100", ".Trashes",
        ".TemporaryItems", ".DS_Store", ".apdisk"
    ]
}
