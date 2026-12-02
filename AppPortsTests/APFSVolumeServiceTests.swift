import Foundation
import Testing
@testable import AppPorts

/// 记录调用并按参数返回 plist 的假执行器；测试不会触碰真实磁盘。
private final class APFSFixtureRunner: ShellCommandRunning, @unchecked Sendable {
    struct Call: Sendable { let executable: String; let arguments: [String] }

    private let lock = NSLock()
    private var recorded: [Call] = []
    private let handler: @Sendable (String, [String]) throws -> ShellCommandResult

    init(handler: @escaping @Sendable (String, [String]) throws -> ShellCommandResult) {
        self.handler = handler
    }

    var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func run(executable: String, arguments: [String], timeout: TimeInterval) async throws -> ShellCommandResult {
        lock.lock(); recorded.append(Call(executable: executable, arguments: arguments)); lock.unlock()
        return try handler(executable, arguments)
    }

    static func plist(_ value: [String: Any]) throws -> ShellCommandResult {
        ShellCommandResult(status: 0,
            standardOutput: try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0),
            standardError: Data(), timedOut: false)
    }

    static func ok() -> ShellCommandResult {
        ShellCommandResult(status: 0, standardOutput: Data(), standardError: Data(), timedOut: false)
    }
}

private let externalContainerUUID = "3E0A2C8B-1111-4A2B-9C1D-000000000001"
private let systemContainerUUID = "7F4B9D22-2222-4C3D-8E5F-000000000002"
private let newVolumeUUID = "A1B2C3D4-3333-4E5F-8A6B-000000000003"

private func containerPlist(reference: String, uuid: String, volumeNames: [String],
                            devicePrefix: String, physicalStore: String) -> [String: Any] {
    var volumes: [[String: Any]] = []
    for (index, name) in volumeNames.enumerated() {
        volumes.append(["APFSVolumeUUID": "\(uuid)-\(index)", "DeviceIdentifier": "\(devicePrefix)s\(index + 1)",
                        "Name": name, "CapacityConsumed": 1024])
    }
    return ["Containers": [[
        "ContainerReference": reference,
        "APFSContainerUUID": uuid,
        "CapacityCeiling": 4_000_000_000_000,
        "CapacityFree": 1_500_000_000_000,
        "PhysicalStores": [["DeviceIdentifier": physicalStore]],
        "Volumes": volumes
    ]]]
}

private func externalInventory() -> ExternalDiskInventory {
    ExternalDiskInventory(disks: [
        .init(deviceIdentifier: "disk5", connectionID: "boot:1", displayName: "data2",
              volumeUUIDs: [], containerUUIDs: [externalContainerUUID], mountPaths: ["/Volumes/data2"],
              deviceIdentifiers: ["disk5", "disk5s1", "disk5s9"])
    ])
}

private func makeStore() throws -> (store: APFSVolumeRecordStore, url: URL) {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("APFSVolumeTests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("apfs-volumes.plist")
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    return (APFSVolumeRecordStore(fileURL: url), url)
}

/// 按调用序号返回不同结果，供“建卷前后”两次容器快照使用。
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func next(_ key: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        let value = (counts[key] ?? 0) + 1
        counts[key] = value
        return value
    }
}

struct APFSVolumeServiceTests {
    @Test func listsOnlyContainersOnExternalDisks() async throws {
        let runner = APFSFixtureRunner { _, arguments in
            if arguments == ["apfs", "list", "-plist"] {
                return try APFSFixtureRunner.plist(["Containers": [
                    ["ContainerReference": "disk5", "APFSContainerUUID": externalContainerUUID,
                     "CapacityCeiling": 4_000_000_000_000, "CapacityFree": 1_500_000_000_000,
                     "PhysicalStores": [["DeviceIdentifier": "disk5s1"]],
                     "Volumes": [["APFSVolumeUUID": "V1", "Name": "data2"]]],
                    ["ContainerReference": "disk3", "APFSContainerUUID": systemContainerUUID,
                     "CapacityCeiling": 1_000_000_000_000, "CapacityFree": 10_000_000_000,
                     "PhysicalStores": [["DeviceIdentifier": "disk3s2"]],
                     "Volumes": [["APFSVolumeUUID": "V2", "Name": "Macintosh HD"]]]
                ]])
            }
            throw CocoaError(.featureUnsupported)
        }
        let service = APFSVolumeService(
            disk: DiskUtility(runner: runner, commandTimeout: 5, ejectionInventory: { externalInventory() },
                              administratorRunner: nil),
            store: try makeStore().store)
        let containers = try await service.containers()
        #expect(containers.count == 1)
        #expect(containers.first?.reference == "disk5")
        // 展示以物理整盘为准，容器名（data2 等卷名）绝不作为"哪块盘"的标识。
        #expect(containers.first?.physicalDevice == "disk5")
        #expect(containers.first?.displayName == "disk5")
        #expect(containers.first?.volumeNames == ["data2"])
    }

    @Test func showsPhysicalDiskProductNameInsteadOfContainerVolumeName() async throws {
        let runner = APFSFixtureRunner { _, arguments in
            switch arguments {
            case ["apfs", "list", "-plist"]:
                return try APFSFixtureRunner.plist(containerPlist(
                    reference: "disk5", uuid: externalContainerUUID,
                    volumeNames: ["data2", "WeComCaches"], devicePrefix: "disk5", physicalStore: "disk5s1"))
            case ["info", "-plist", "disk5"]:
                return try APFSFixtureRunner.plist([
                    "DeviceIdentifier": "disk5", "MediaName": "Samsung SSD 990 PRO 4TB",
                    "BusProtocol": "PCI-Express", "TotalSize": 4_000_787_030_016])
            default:
                throw CocoaError(.featureUnsupported)
            }
        }
        let service = APFSVolumeService(
            disk: DiskUtility(runner: runner, commandTimeout: 5, ejectionInventory: { externalInventory() },
                              administratorRunner: nil),
            store: try makeStore().store)
        let container = try #require(try await service.containers().first)
        #expect(container.displayName == "Samsung SSD 990 PRO 4TB")
        #expect(container.physicalDevice == "disk5")
        #expect(container.diskTotalBytes == 4_000_787_030_016)
        #expect(container.volumeNames.count == 2)
        #expect(!container.displayName.contains("WeComCaches"))
    }

    @Test func createsVolumeWithoutAnyCapacityArgument() async throws {
        let (store, _) = try makeStore()
        let snapshots = CallCounter()
        let runner = APFSFixtureRunner { _, arguments in
            switch arguments {
            case ["apfs", "list", "-plist"]:
                return try APFSFixtureRunner.plist(containerPlist(
                    reference: "disk5", uuid: externalContainerUUID, volumeNames: ["data2"],
                    devicePrefix: "disk5", physicalStore: "disk5s1"))
            case ["apfs", "list", "-plist", "disk5"]:
                // 第一次是建卷前快照，之后是新卷已出现的快照。
                let names = snapshots.next("container") == 1 ? ["data2"] : ["data2", "AppPorts"]
                return try APFSFixtureRunner.plist(containerPlist(
                    reference: "disk5", uuid: externalContainerUUID, volumeNames: names,
                    devicePrefix: "disk5", physicalStore: "disk5s1"))
            case ["apfs", "addVolume", "disk5", "APFS", "AppPorts", "-nomount"]:
                return APFSFixtureRunner.ok()
            case ["info", "-plist", "disk5s2"]:
                return try APFSFixtureRunner.plist([
                    "DeviceIdentifier": "disk5s2", "VolumeUUID": newVolumeUUID,
                    "VolumeName": "AppPorts", "FilesystemType": "apfs", "APFSContainerReference": "disk5"])
            case ["mount", "-mountOptions", "noowners", newVolumeUUID]:
                return APFSFixtureRunner.ok()
            case ["info", "-plist", newVolumeUUID]:
                return try APFSFixtureRunner.plist([
                    "DeviceIdentifier": "disk5s2", "VolumeUUID": newVolumeUUID,
                    "VolumeName": "AppPorts", "FilesystemType": "apfs", "APFSContainerReference": "disk5",
                    "MountPoint": "/Volumes/AppPorts"])
            default:
                throw CocoaError(.featureUnsupported)
            }
        }
        let service = APFSVolumeService(
            disk: DiskUtility(runner: runner, commandTimeout: 5, ejectionInventory: { externalInventory() },
                              administratorRunner: nil),
            store: store)
        let container = try #require(try await service.containers().first)
        let record = try await service.create(name: "AppPorts", in: container)
        #expect(record.volumeUUID == newVolumeUUID)
        #expect(record.mountPath == "/Volumes/AppPorts")
        let addVolume = try #require(runner.calls.first { $0.arguments.first == "apfs" && $0.arguments.contains("addVolume") })
        #expect(!addVolume.arguments.contains("-quota"))
        #expect(!addVolume.arguments.contains("-reserve"))
        #expect(!addVolume.arguments.contains("-size"))
        #expect(try store.volumes().count == 1)
    }

    @Test func rejectsDuplicateNameBeforeTouchingTheDisk() async throws {
        let (store, _) = try makeStore()
        let runner = APFSFixtureRunner { _, arguments in
            if arguments == ["apfs", "list", "-plist"] {
                return try APFSFixtureRunner.plist(containerPlist(
                    reference: "disk5", uuid: externalContainerUUID, volumeNames: ["data2", "AppPorts"],
                    devicePrefix: "disk5", physicalStore: "disk5s1"))
            }
            throw CocoaError(.featureUnsupported)
        }
        let service = APFSVolumeService(
            disk: DiskUtility(runner: runner, commandTimeout: 5, ejectionInventory: { externalInventory() },
                              administratorRunner: nil),
            store: store)
        let container = try #require(try await service.containers().first)
        await #expect(throws: APFSVolumeService.Failure.self) {
            try await service.create(name: "AppPorts", in: container)
        }
        #expect(runner.calls.allSatisfy { !$0.arguments.contains("addVolume") })
        #expect(try store.volumes().isEmpty)
    }

    @Test(arguments: ["", " ", ".hidden", "a/b", "a:b", "a\nb", "a\0b", ".", ".."])
    func rejectsNamesThatCannotIdentifyOneVolume(name: String) {
        #expect(throws: APFSVolumeService.Failure.self) { try APFSVolumeService.validateName(name) }
    }

    @Test func refusesToDeleteVolumeThatStillHoldsUserData() async throws {
        let (store, _) = try makeStore()
        let mountRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("APFSVolumeDelete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: mountRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: mountRoot) }
        try Data("x".utf8).write(to: mountRoot.appendingPathComponent("photo.jpg"))

        let record = APFSVolumeRecord(volumeUUID: newVolumeUUID, containerUUID: externalContainerUUID,
                                      name: "AppPorts", mountPath: mountRoot.path)
        try store.upsert(record)
        let runner = APFSFixtureRunner { _, arguments in
            if arguments == ["info", "-plist", newVolumeUUID] {
                return try APFSFixtureRunner.plist([
                    "DeviceIdentifier": "disk5s9", "VolumeUUID": newVolumeUUID,
                    "VolumeName": "AppPorts", "FilesystemType": "apfs", "MountPoint": mountRoot.path])
            }
            throw CocoaError(.featureUnsupported)
        }
        let service = APFSVolumeService(
            disk: DiskUtility(runner: runner, commandTimeout: 5, ejectionInventory: { externalInventory() },
                              administratorRunner: nil),
            store: store)
        await #expect(throws: APFSVolumeService.Failure.self) { try await service.delete(record) }
        #expect(runner.calls.allSatisfy { !$0.arguments.contains("deleteVolume") })
        #expect(try store.volumes().count == 1)
    }

    @Test func unmountsOnlyTheRecordedVolume() async throws {
        let (store, _) = try makeStore()
        var mounted = true
        let runner = APFSFixtureRunner { _, arguments in
            switch arguments {
            case ["info", "-plist", newVolumeUUID]:
                let info: [String: Any] = mounted
                    ? ["DeviceIdentifier": "disk5s9", "VolumeUUID": newVolumeUUID,
                       "VolumeName": "AppPorts", "FilesystemType": "apfs", "MountPoint": "/Volumes/AppPorts"]
                    : ["DeviceIdentifier": "disk5s9", "VolumeUUID": newVolumeUUID,
                       "VolumeName": "AppPorts", "FilesystemType": "apfs"]
                return try APFSFixtureRunner.plist(info)
            case ["unmount", "/Volumes/AppPorts"]:
                mounted = false
                return APFSFixtureRunner.ok()
            default:
                throw CocoaError(.featureUnsupported)
            }
        }
        let record = APFSVolumeRecord(volumeUUID: newVolumeUUID, containerUUID: externalContainerUUID,
                                      name: "AppPorts", mountPath: "/Volumes/AppPorts")
        try store.upsert(record)
        let service = APFSVolumeService(
            disk: DiskUtility(runner: runner, commandTimeout: 5, ejectionInventory: { externalInventory() },
                              administratorRunner: nil),
            store: store)
        try await service.unmount(record)
        #expect(runner.calls.contains { $0.arguments == ["unmount", "/Volumes/AppPorts"] })
        #expect(try store.volumes().count == 1)
    }

    @Test func reportsUnavailableWhenVolumeIdentityNoLongerMatches() async throws {
        let runner = APFSFixtureRunner { _, arguments in
            guard arguments == ["info", "-plist", newVolumeUUID] else { throw CocoaError(.featureUnsupported) }
            return try APFSFixtureRunner.plist([
                "DeviceIdentifier": "disk5s9", "VolumeUUID": "REPLACED-VOLUME",
                "VolumeName": "Other", "FilesystemType": "apfs", "MountPoint": "/Volumes/Other"])
        }
        let service = APFSVolumeService(
            disk: DiskUtility(runner: runner, commandTimeout: 5, ejectionInventory: { externalInventory() },
                              administratorRunner: nil),
            store: try makeStore().store)
        let record = APFSVolumeRecord(volumeUUID: newVolumeUUID, containerUUID: externalContainerUUID,
                                      name: "AppPorts", mountPath: "/Volumes/AppPorts")
        #expect(await service.state(of: record) == .unavailable)
    }
}

struct APFSVolumeRecordStoreTests {
    @Test func roundTripsRecordsAndRemovesByUUID() throws {
        let (store, _) = try makeStore()
        // plist 的 <date> 只到秒，使用整秒时间才能逐字段比较。
        let record = APFSVolumeRecord(volumeUUID: newVolumeUUID, containerUUID: externalContainerUUID,
                                      name: "AppPorts", mountPath: "/Volumes/AppPorts",
                                      createdAt: Date(timeIntervalSinceReferenceDate: 800_000_000))
        try store.upsert(record)
        #expect(try store.volumes() == [record])
        var updated = record
        updated.mountPath = "/Volumes/AppPorts-1"
        try store.upsert(updated)
        #expect(try store.volumes().count == 1)
        #expect(try store.volumes().first?.mountPath == "/Volumes/AppPorts-1")
        try store.remove(volumeUUID: newVolumeUUID)
        #expect(try store.volumes().isEmpty)
    }

    @Test func refusesToOverwriteAnUnreadableDocument() throws {
        let (store, url) = try makeStore()
        try Data("not a plist".utf8).write(to: url)
        #expect(throws: (any Error).self) { _ = try store.volumes() }
        #expect(throws: (any Error).self) {
            try store.upsert(APFSVolumeRecord(volumeUUID: newVolumeUUID, containerUUID: externalContainerUUID,
                                              name: "AppPorts", mountPath: "/Volumes/AppPorts"))
        }
        #expect(try Data(contentsOf: url) == Data("not a plist".utf8))
    }
}
