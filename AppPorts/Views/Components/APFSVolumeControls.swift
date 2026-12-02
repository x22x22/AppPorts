import AppKit
import SwiftUI

@MainActor
final class APFSVolumeController: ObservableObject {
    static let shared = APFSVolumeController()

    @Published private(set) var records: [APFSVolumeRecord] = []
    @Published private(set) var states: [String: APFSVolumeService.MountState] = [:]
    @Published private(set) var containers: [APFSVolumeService.Container] = []
    @Published private(set) var isWorking = false
    @Published private(set) var isLoadingContainers = false
    @Published var errorMessage: String?
    @Published var pendingDeletion: APFSVolumeRecord?
    /// 由“目标存储”的菜单项触发，避免卷入口再占用一个独立按钮。
    @Published var showsCreation = false

    private let service: APFSVolumeService
    private let store: APFSVolumeRecordStore

    init(disk: DiskUtility = DiskUtility(), store: APFSVolumeRecordStore = .shared) {
        self.service = APFSVolumeService(disk: disk, store: store)
        self.store = store
        reloadRecords()
    }

    func reloadRecords() {
        do { records = try store.volumes().sorted { $0.createdAt < $1.createdAt } }
        catch { errorMessage = error.localizedDescription }
    }

    func reloadStates() async {
        var refreshed: [String: APFSVolumeService.MountState] = [:]
        for record in records { refreshed[record.volumeUUID] = await service.state(of: record) }
        states = refreshed
    }

    /// 读取可建卷的容器。空列表不是错误：面板自己会把“没有外置 APFS 磁盘”说清楚，
    /// 菜单一打开就弹提示反而打扰。
    func reloadContainers() {
        guard !isLoadingContainers else { return }
        isLoadingContainers = true
        Task { @MainActor in
            defer { isLoadingContainers = false }
            do { containers = try await service.containers() }
            catch {
                containers = []
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 打开创建面板：先刷新记录与磁盘列表，磁盘列表在面板里显示加载状态。
    func requestCreation() {
        guard AppInstallationLocation.confirmIfNeeded() else { return }
        errorMessage = nil
        reloadRecords()
        showsCreation = true
        reloadContainers()
    }

    func state(of record: APFSVolumeRecord) -> APFSVolumeService.MountState? {
        states[record.volumeUUID]
    }

    func create(name: String, in container: APFSVolumeService.Container, onReady: @escaping (URL) -> Void) {
        perform(onReady: onReady) { try await self.service.create(name: name, in: container) }
    }

    func mount(_ record: APFSVolumeRecord, onReady: @escaping (URL) -> Void) {
        perform(onReady: onReady) { try await self.service.mount(record) }
    }

    func unmount(_ record: APFSVolumeRecord) {
        perform { _ = try await self.service.unmount(record); return record }
    }

    func delete(_ record: APFSVolumeRecord) {
        perform { try await self.service.delete(record); return record }
    }

    private func perform(onReady: ((URL) -> Void)? = nil,
                         _ work: @escaping () async throws -> APFSVolumeRecord) {
        let operations = AppOperationState.shared
        guard !isWorking, let token = operations.begin() else { return }
        isWorking = true
        errorMessage = nil
        operations.startTask(for: token) {
            defer {
                self.isWorking = false
                operations.finish(token)
            }
            let lock = OperationLock()
            guard await lock.acquire(timeout: OperationLock.appWaitTimeout) else {
                self.errorMessage = lock.diagnosticFailure(scope: .global).localizedDescription
                return
            }
            defer { lock.release() }
            do {
                let record = try await work()
                // 建卷可能成功而挂载失败，记录此时已写入，失败路径也必须重读。
                self.reloadRecords()
                await self.reloadStates()
                onReady?(URL(fileURLWithPath: record.mountPath))
            } catch {
                self.reloadRecords()
                await self.reloadStates()
                self.errorMessage = error.localizedDescription
                AppLogger.shared.logContext("APFS 卷操作失败",
                    details: [("error", error.localizedDescription)], level: "ERROR")
            }
        }
    }
}

struct APFSVolumeCreationSheet: View {
    let containers: [APFSVolumeService.Container]
    let isLoading: Bool
    let reload: () -> Void
    let onCreate: (APFSVolumeService.Container, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedUUID: String?
    @State private var name = "AppPorts"
    @State private var errorMessage: String?

    private var selected: APFSVolumeService.Container? {
        containers.first { $0.uuid == selectedUUID } ?? containers.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("创建 APFS 卷".localized).font(AppDialogTypography.title)
            if isLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取磁盘…".localized).foregroundStyle(.secondary)
                }
            } else if containers.isEmpty {
                Text("没有找到可用的外置 APFS 磁盘。请连接已格式化为 APFS 的外置磁盘。".localized)
                    .font(AppDialogTypography.body).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("取消".localized) { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("重试".localized, action: reload)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("磁盘".localized).font(AppDialogTypography.body).foregroundStyle(.secondary)
                    VStack(spacing: 2) {
                        ForEach(containers) { container in
                            containerRow(container)
                        }
                    }
                }
                TextField("卷名称".localized, text: $name)
                Text("卷与磁盘共享可用空间，不设容量上限，不需要预先分配大小。".localized)
                    .font(AppDialogTypography.body).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red).font(AppDialogTypography.body)
                }
                HStack {
                    Button("取消".localized) { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("创建并使用".localized) {
                        guard let selected else { return }
                        do {
                            try APFSVolumeService.validateName(name)
                            onCreate(selected, name)
                        } catch { errorMessage = error.localizedDescription }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(24)
        .appDialogTypography()
        .frame(width: 520)
        .onAppear {
            if containers.isEmpty { reload() }
            if selectedUUID == nil { selectedUUID = containers.first?.uuid }
        }
    }

    /// 一行一块物理盘：标题是产品名，副行是设备号、盘容量、已有卷数与可用空间。
    @ViewBuilder
    private func containerRow(_ container: APFSVolumeService.Container) -> some View {
        let isSelected = (selectedUUID ?? containers.first?.uuid) == container.uuid
        Button {
            selectedUUID = container.uuid
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(container.displayName)
                        .font(.system(size: 13, weight: .medium))
                    Text(containerDetail(container))
                        .font(AppDialogTypography.body)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04))
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(container.reference)
    }

    private func containerDetail(_ container: APFSVolumeService.Container) -> String {
        var parts = [container.physicalDevice]
        if let size = container.diskTotalBytes {
            parts.append(LocalizedByteCountFormatter.string(fromByteCount: size))
        }
        if !container.volumeNames.isEmpty {
            parts.append(String(format: "已有 %d 个卷".localized, container.volumeNames.count))
        }
        if let free = container.freeBytes {
            parts.append(String(format: "可用 %@".localized,
                                LocalizedByteCountFormatter.string(fromByteCount: free)))
        }
        return parts.joined(separator: " · ")
    }
}
