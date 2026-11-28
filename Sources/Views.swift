import SwiftUI
import AppKit

struct ContentView: View {
    @ObservedObject var optimizer: Optimizer

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("", selection: $optimizer.selectedTab) {
                Text("概览").tag(0)
                Text(optimizer.snapshot.freezeSuspects.isEmpty ? "卡死急救" : "卡死急救 (\(optimizer.snapshot.freezeSuspects.count))").tag(1)
                Text("进程管理").tag(2)
                Text("清理与优化").tag(3)
                Text("系统与自启").tag(4)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Group {
                switch optimizer.selectedTab {
                case 1: FreezeRescueView(optimizer: optimizer)
                case 2: ProcessManagerView(optimizer: optimizer)
                case 3: ScrollView { OptimizationView(optimizer: optimizer).padding(.trailing, 4) }
                case 4: ScrollView { SoftwareView(optimizer: optimizer).padding(.trailing, 4) }
                default: ScrollView { OverviewView(optimizer: optimizer).padding(.trailing, 4) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding(20)
        .frame(minWidth: 680, idealWidth: 740, minHeight: 580, idealHeight: 640)
        .onAppear {
            optimizer.start()
            optimizer.handleMainWindowVisibilityChanged(true)
        }
        .onDisappear {
            optimizer.handleMainWindowVisibilityChanged(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            optimizer.handleAppBecameActive()
        }
        .sheet(isPresented: $optimizer.showMemoryReleaseSheet) {
            MemoryReleaseSheet(optimizer: optimizer)
        }
        .sheet(isPresented: $optimizer.showCacheCleanSheet) {
            CacheCleanSheet(optimizer: optimizer)
        }
        .sheet(item: $optimizer.inspectedProcess) { process in
            ProcessInspectorSheet(process: process, optimizer: optimizer)
        }
        .alert(
            terminateAlertTitle,
            isPresented: Binding(
                get: { optimizer.pendingTerminateProcess != nil },
                set: { if !$0 { optimizer.pendingTerminateProcess = nil } }
            ),
            presenting: optimizer.pendingTerminateProcess
        ) { process in
            Button(terminateButtonTitle(for: process), role: .destructive) {
                optimizer.terminate(
                    process,
                    force: optimizer.pendingForceTerminate,
                    includeTree: optimizer.pendingTerminateTree
                )
            }
            Button("取消", role: .cancel) {
                optimizer.pendingTerminateProcess = nil
                optimizer.pendingTerminateTree = false
            }
        } message: { process in
            Text(terminateAlertMessage(for: process))
        }
        .alert(
            "需要管理员权限重启组件",
            isPresented: Binding(
                get: { optimizer.pendingQuickAction != nil },
                set: { if !$0 { optimizer.pendingQuickAction = nil } }
            ),
            presenting: optimizer.pendingQuickAction
        ) { action in
            Button("继续并授权", role: .destructive) {
                optimizer.runQuickAction(action)
            }
            Button("取消", role: .cancel) {
                optimizer.pendingQuickAction = nil
            }
        } message: { action in
            Text("「\(action.title)」需要 macOS 管理员验证。重启后系统会自动重新加载该服务。")
        }
    }

    private var terminateAlertTitle: String {
        if optimizer.pendingTerminateTree { return "强制结束整个进程树？" }
        if optimizer.pendingForceTerminate { return "强制结束进程？" }
        return "退出进程？"
    }

    private func terminateButtonTitle(for process: ProcessItem) -> String {
        if optimizer.pendingTerminateTree { return "结束进程树" }
        if process.terminatePolicy == .privilegedSystem { return "管理员授权强杀" }
        return optimizer.pendingForceTerminate ? "强制结束" : "退出"
    }

    private func terminateAlertMessage(for process: ProcessItem) -> String {
        var base: String
        if optimizer.pendingTerminateTree {
            base = "将向 \(process.displayName)（PID \(process.pid)）及其所有子进程发送强制终止信号。"
        } else {
            base = "将向 \(process.displayName)（PID \(process.pid)，占用 \(process.memoryText)）发送\(optimizer.pendingForceTerminate ? " SIGKILL 强制结束" : "退出")指令。"
        }

        if process.isSessionDestructive {
            base += "\n\n【高危警告】这是图形会话关键进程，结束它会立即注销当前桌面会话并关闭所有未保存窗口！"
        } else if process.terminatePolicy == .privilegedSystem {
            base += "\n\n这是高权限系统进程，继续将弹出 macOS Touch ID / 管理员密码验证。"
        } else if process.terminatePolicy == .restartableSystem {
            base += "\n\n这是系统组件或输入法进程，强制结束后 macOS 通常会自动重启恢复，但当前未保存状态会丢失。"
        } else {
            base += "未保存的数据将立即丢失。"
        }
        return base
    }
}

// MARK: - 概览

struct OverviewView: View {
    @ObservedObject var optimizer: Optimizer

    private var cpuText: String {
        guard let cpu = optimizer.snapshot.cpu else { return "读取中…" }
        return String(format: "%.1f%%", cpu)
    }

    private var memoryText: String {
        let s = optimizer.snapshot
        return String(format: "%.1f / %.0f GB", s.memoryUsedGB, s.memoryTotalGB)
    }

    private var memorySubtitle: String {
        let s = optimizer.snapshot
        let base = String(format: "应用 %.1f · 联动 %.1f · 压缩 %.1f GB", s.memoryAppGB, s.memoryWiredGB, s.memoryCompressedGB)
        if s.swapUsedBytes >= 64 * 1_048_576 {
            return "\(base) · 交换 \(Format.bytes(s.swapUsedBytes))"
        }
        return base
    }

    private var diskText: String {
        let free = optimizer.snapshot.diskFreeGB
        guard free >= 0 else { return "未知" }
        if optimizer.snapshot.diskTotalGB > 0 {
            return String(format: "%.0f / %.0f GB", free, optimizer.snapshot.diskTotalGB)
        }
        return String(format: "%.0f GB", free)
    }

    private var pressureColor: Color {
        switch optimizer.snapshot.memoryPressure {
        case .normal: return .green
        case .warning: return .orange
        case .critical: return .red
        }
    }

    private var showFreezeBanner: Bool {
        optimizer.snapshot.loadInfo.isOverloaded || !optimizer.snapshot.freezeSuspects.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeader(optimizer: optimizer)

            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("设备健康度").font(.caption).foregroundStyle(.secondary)
                    Text("\(optimizer.health.score) 分 · \(optimizer.health.label)")
                        .font(.title3.weight(.bold))
                }
                Spacer()
                Gauge(value: Double(optimizer.health.score), in: 0...100) {
                    EmptyView()
                } currentValueLabel: {
                    Text("\(optimizer.health.score)").font(.caption.weight(.bold))
                }
                .gaugeStyle(.accessoryCircularCapacity)
                .tint(optimizer.health.isCritical ? .red : (optimizer.health.score >= 80 ? .green : .orange))
            }
            .padding(16)
            .frame(maxWidth: .infinity)
            .background(.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))

            if showFreezeBanner {
                HStack(spacing: 10) {
                    Image(systemName: "bolt.heart.fill")
                        .font(.title3)
                        .foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("检测到系统高负载或疑似卡死进程")
                            .font(.subheadline.weight(.semibold))
                        Text("发现 \(optimizer.snapshot.freezeSuspects.count) 个异常进程，负载 \(String(format: "%.2f", optimizer.snapshot.loadInfo.load1)) / \(optimizer.snapshot.loadInfo.logicalCores) 核")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("进入卡死急救") {
                        optimizer.selectedTab = 1
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(.red)
                }
                .padding(12)
                .background(.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
            }

            HStack(spacing: 12) {
                MetricCard(title: "CPU 使用率", value: cpuText, icon: "cpu")
                MetricCard(title: "内存已用", value: memoryText, icon: "memorychip")
                MetricCard(title: "磁盘可用", value: diskText, icon: "internaldrive")
            }

            Text(memorySubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 6) {
                Label("智能建议", systemImage: "lightbulb.fill")
                    .font(.headline).foregroundStyle(.orange)
                Text(optimizer.health.recommendation).font(.callout)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("高占用进程").font(.headline)
                    Spacer()
                    Text("按 CPU 排序 · 共 \(optimizer.snapshot.totalProcessCount) 个进程")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if optimizer.snapshot.processes.isEmpty {
                    Text("进程列表暂不可用（当前环境限制了 ps 命令）")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(optimizer.snapshot.processes.prefix(5))) { process in
                        HStack(spacing: 8) {
                            ProcessIconView(pid: process.pid, size: 16)
                            Text(process.displayName).lineLimit(1)
                            Spacer()
                            Text(process.memoryText)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 68, alignment: .trailing)
                            Text(process.cpuText)
                                .monospacedDigit()
                                .foregroundStyle(process.isHighCPU ? .orange : .secondary)
                                .frame(width: 52, alignment: .trailing)
                        }
                        .font(.caption)
                    }
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 12) {
                HStack {
                    Image(systemName: "waveform.path.ecg").frame(width: 20).foregroundStyle(pressureColor)
                    Text("内存压力").foregroundStyle(.secondary)
                    Spacer()
                    Text(optimizer.snapshot.memoryPressure.label)
                        .fontWeight(.semibold)
                        .foregroundStyle(pressureColor)
                }
                .padding(10)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))

                HStack {
                    Image(systemName: "speedometer").frame(width: 20)
                        .foregroundStyle(optimizer.snapshot.loadInfo.isOverloaded ? .orange : .blue)
                    Text("负载 / 温控").foregroundStyle(.secondary)
                    Spacer()
                    Text("\(String(format: "%.1f", optimizer.snapshot.loadInfo.load1))/\(optimizer.snapshot.loadInfo.logicalCores) · \(optimizer.snapshot.loadInfo.thermalLabel)")
                        .fontWeight(.medium)
                }
                .padding(10)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            }
            .font(.callout)

            HStack(spacing: 12) {
                HStack {
                    Image(systemName: "clock").frame(width: 20).foregroundStyle(.blue)
                    Text("运行时间").foregroundStyle(.secondary)
                    Spacer()
                    Text(Format.uptime(optimizer.snapshot.uptimeSeconds)).fontWeight(.medium)
                }
                .padding(10)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))

                HStack {
                    Image(systemName: "cpu").frame(width: 20).foregroundStyle(.blue)
                    Text("芯片 / 系统").foregroundStyle(.secondary)
                    Spacer()
                    Text("\(optimizer.profile.chip) · \(optimizer.profile.osVersion)")
                        .fontWeight(.medium).lineLimit(1)
                }
                .padding(10)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            }
            .font(.callout)

            HStack {
                Text("更新于 \(Format.time(optimizer.snapshot.sampledAt)) · 采集耗时 \(Int(optimizer.snapshot.collectDuration * 1000)) ms")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Toggle("自动刷新", isOn: $optimizer.autoRefresh)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 4)
    }
}

// MARK: - 系统与自启

struct SoftwareView: View {
    @ObservedObject var optimizer: Optimizer
    @AppStorage("enableMenuBarGuardian") private var enableMenuBarGuardian = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageHeader(optimizer: optimizer)
            Text("系统档案与开机自启").font(.title3.weight(.semibold))

            VStack(alignment: .leading, spacing: 10) {
                InfoRow(title: "系统版本", value: optimizer.profile.osVersion, icon: "apple.logo")
                InfoRow(title: "处理器", value: optimizer.profile.chip, icon: "cpu")
                InfoRow(title: "设备型号", value: optimizer.profile.model, icon: "desktopcomputer")
                InfoRow(title: "电池状态", value: optimizer.profile.battery, icon: "battery.75")
                InfoRow(title: "电池健康", value: optimizer.profile.batteryHealth, icon: "heart.text.square")
                InfoRow(title: "已安装应用", value: optimizer.profile.appCount, icon: "square.grid.2x2")
                HStack {
                    InfoRow(title: "系统更新", value: optimizer.profile.softwareStatus, icon: "arrow.down.circle")
                    if optimizer.updateCheckRunning {
                        ProgressView().controlSize(.small).padding(.leading, 6)
                    }
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 12) {
                Button("检查系统更新") { optimizer.checkSoftwareUpdate() }
                    .buttonStyle(.borderedProminent)
                    .disabled(optimizer.updateCheckRunning)
                Button("重新读取设备信息") { optimizer.refreshProfile() }
                    .buttonStyle(.bordered)
                Spacer()
                Toggle("菜单栏常驻极速急救", isOn: $enableMenuBarGuardian)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            // 用户级 LaunchAgents 管理
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("用户级开机自启项 (LaunchAgents)", systemImage: "power.circle.fill")
                        .font(.headline)
                    Spacer()
                    Button {
                        optimizer.refreshLaunchAgents()
                    } label: {
                        Label(optimizer.isLoadingLaunchAgents ? "读取中…" : "刷新", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(optimizer.isLoadingLaunchAgents)
                }

                Text("仅扫描 ~/Library/LaunchAgents。停用会使用 launchctl 禁用加载，保留原始配置文件，随时可重新启用。")
                    .font(.caption).foregroundStyle(.secondary)

                if optimizer.launchAgents.isEmpty {
                    Text(optimizer.isLoadingLaunchAgents ? "正在读取自启配置…" : "未发现用户级 LaunchAgents 配置文件。")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    VStack(spacing: 6) {
                        ForEach(optimizer.launchAgents) { item in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(item.label).font(.callout.weight(.medium)).lineLimit(1)
                                        if let pid = item.pid {
                                            Text("运行中 PID \(pid)")
                                                .font(.caption2)
                                                .padding(.horizontal, 5).padding(.vertical, 1)
                                                .background(.green.opacity(0.15), in: Capsule())
                                                .foregroundStyle(.green)
                                        } else if item.isAbnormalExit, let code = item.lastExitStatus {
                                            Text("异常退出 (\(code))")
                                                .font(.caption2)
                                                .padding(.horizontal, 5).padding(.vertical, 1)
                                                .background(.orange.opacity(0.18), in: Capsule())
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    Text("\(item.programSummary) · \(item.fileName)")
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Button {
                                    optimizer.revealPath(item.plistPath)
                                } label: {
                                    Image(systemName: "folder")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button(item.isEnabled ? "停用" : "启用") {
                                    optimizer.toggleLaunchAgent(item)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .tint(item.isEnabled ? .orange : .blue)
                            }
                            .padding(8)
                            .background(.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))

            if !optimizer.actionResult.isEmpty {
                Label(
                    optimizer.actionResult,
                    systemImage: optimizer.actionResultIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(optimizer.actionResultIsWarning ? .orange : .green)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 4)
        .onAppear {
            if optimizer.launchAgents.isEmpty {
                optimizer.refreshLaunchAgents()
            }
        }
    }
}

// MARK: - 清理与优化

struct OptimizationView: View {
    @ObservedObject var optimizer: Optimizer

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageHeader(optimizer: optimizer)

            VStack(alignment: .leading, spacing: 8) {
                Text(optimizer.status).font(.headline)
                ProgressView(value: optimizer.progress).tint(.blue)
                Text(optimizer.detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)

                if !optimizer.lastCheckSteps.isEmpty {
                    Divider().padding(.vertical, 2)
                    ForEach(optimizer.lastCheckSteps) { step in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: step.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(step.ok ? .green : .orange)
                                .font(.caption)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(step.title).font(.caption.weight(.semibold))
                                Text(step.summary).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))

            Button {
                optimizer.optimize()
            } label: {
                Label(optimizer.isRunning ? "正在处理…" : "一键检查与优化", systemImage: "wand.and.stars")
                    .frame(maxWidth: .infinity).padding(.vertical, 7)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(optimizer.isRunning || optimizer.isScanningCaches)

            HStack(spacing: 12) {
                Button { optimizer.restartCacheServices() } label: {
                    Label("重启缓存服务", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered).disabled(optimizer.isRunning)

                Button { optimizer.refreshDesktop() } label: {
                    Label("刷新桌面", systemImage: "macwindow")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered).disabled(optimizer.isRunning)

                Button {
                    optimizer.prepareMemoryReleaseSheet()
                } label: {
                    Label("释放内存", systemImage: "memorychip.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .disabled(optimizer.isRunning || optimizer.memoryReleaseCandidates.isEmpty)
            }
            Text("「释放内存」会弹出可勾选列表，自动排除系统服务与输入法，且默认取消勾选你刚才正在使用的应用。")
                .font(.caption).foregroundStyle(.secondary)

            // 过期缓存卡片
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("过期应用缓存", systemImage: "internaldrive").font(.headline)
                    Spacer()
                    Picker("过期天数", selection: $optimizer.cacheDaysThreshold) {
                        Text("7 天前").tag(7)
                        Text("14 天前").tag(14)
                        Text("30 天前").tag(30)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: 90)
                    .disabled(optimizer.isScanningCaches || optimizer.isRunning)

                    Button {
                        optimizer.scanCaches()
                    } label: {
                        Label(optimizer.isScanningCaches ? "扫描中…" : "扫描", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(optimizer.isScanningCaches || optimizer.isRunning)
                }

                if let scan = optimizer.cacheScan {
                    Text("发现 \(scan.bundles.count) 个目录共 \(scan.count) 项 \(scan.daysThreshold) 天前修改的普通文件，约 \(Format.bytes(scan.totalBytes))（已跳过 \(scan.skippedBundles.count) 个系统/办公关键目录）。")
                        .font(.caption).foregroundStyle(.secondary)

                    if !scan.bundles.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(scan.bundles.prefix(3))) { group in
                                HStack {
                                    Text(group.bundleName).lineLimit(1)
                                    Spacer()
                                    Text("\(group.fileCount) 项 · \(Format.bytes(group.totalBytes))")
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                .font(.caption)
                            }
                            if scan.bundles.count > 3 {
                                Text("以及其他 \(scan.bundles.count - 3) 个目录…")
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        .padding(8)
                        .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                    }

                    HStack(spacing: 12) {
                        Button {
                            optimizer.prepareCacheCleanSheet()
                        } label: {
                            Label("按目录勾选清理…", systemImage: "checklist").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(.orange)
                        .disabled(scan.isEmpty || optimizer.isRunning)

                        Button {
                            optimizer.cacheScan = nil
                        } label: {
                            Label("清除结果", systemImage: "xmark").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                } else {
                    Text("扫描为只读操作。清理前可按应用目录查看体积并自由勾选；仅删除过期普通文件，保留目录、数据库与配置。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))

            // 深度空间清理（只读扫描：旧日志 / 开发缓存 / 废纸篓）
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("深度空间清理（只读扫描）", systemImage: "sparkles.rectangle.stack").font(.headline)
                    Spacer()
                    Button {
                        optimizer.scanExtraCleanup()
                    } label: {
                        Label(optimizer.isScanningExtraCleanup ? "扫描中…" : "扫描", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(optimizer.isScanningExtraCleanup || optimizer.isRunning)
                }

                if let extra = optimizer.extraCleanup {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("14 天前旧日志 (~/Library/Logs)").font(.callout.weight(.medium))
                                Text("\(extra.oldLogFiles.count) 个文件 · \(Format.bytes(extra.oldLogsBytes))（已保留 MacCare 日志）")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("清理旧日志") {
                                optimizer.cleanOldLogs()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(extra.oldLogFiles.isEmpty || optimizer.isRunning)
                        }

                        Divider()

                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("废纸篓 (~/.Trash)").font(.callout.weight(.medium))
                                Text("\(extra.trashItemCount) 项 · \(Format.bytes(extra.trashBytes))")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("清倒废纸篓", role: .destructive) {
                                optimizer.confirmEmptyTrash = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(.orange)
                            .disabled(extra.trashItemCount == 0 || optimizer.isRunning)
                        }

                        if !extra.devCaches.isEmpty {
                            Divider()
                            Text("可重建开发缓存（仅清理内部缓存，不影响源代码）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(extra.devCaches) { item in
                                let selected = optimizer.selectedDevCachePaths.contains(item.path)
                                HStack {
                                    Toggle("", isOn: Binding(
                                        get: { selected },
                                        set: { on in
                                            if on { optimizer.selectedDevCachePaths.insert(item.path) }
                                            else { optimizer.selectedDevCachePaths.remove(item.path) }
                                        }
                                    ))
                                    .labelsHidden()
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.title).font(.caption.weight(.medium))
                                        Text(item.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Text(Format.bytes(item.totalBytes))
                                        .font(.caption.monospacedDigit())
                                }
                            }
                            Button("清理所选开发缓存") {
                                optimizer.confirmCleanDev = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(.orange)
                            .disabled(optimizer.selectedDevCachePaths.isEmpty || optimizer.isRunning)
                        }
                    }
                    .padding(10)
                    .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                } else {
                    Text("按白名单安全扫描 14 天前旧日志、Xcode DerivedData / Homebrew / npm / pip / CocoaPods 缓存及废纸篓。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))

            if !optimizer.actionResult.isEmpty {
                Label(
                    optimizer.actionResult,
                    systemImage: optimizer.actionResultIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(optimizer.actionResultIsWarning ? .orange : .green)
            }

            HStack {
                Image(systemName: "checkmark.shield").foregroundStyle(.green)
                Text("不会删除个人文档或源代码").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("查看日志") { optimizer.showLog() }.buttonStyle(.link).font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 4)
        .alert("清倒废纸篓？", isPresented: $optimizer.confirmEmptyTrash) {
            Button("清倒废纸篓", role: .destructive) { optimizer.emptyTrash() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将永久删除废纸篓中的全部内容（约 \(Format.bytes(optimizer.extraCleanup?.trashBytes ?? 0))），操作不可撤销。")
        }
        .alert("清理所选开发缓存？", isPresented: $optimizer.confirmCleanDev) {
            Button("清理", role: .destructive) { optimizer.cleanSelectedDevCaches() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空已勾选的 \(optimizer.selectedDevCachePaths.count) 个开发缓存目录内容，下次构建或安装依赖时会自动重新下载/生成。")
        }
    }
}

// MARK: - 进程管理

struct ProcessManagerView: View {
    @ObservedObject var optimizer: Optimizer

    private var suspectPIDs: Set<Int32> {
        Set(optimizer.snapshot.freezeSuspects.map(\.process.pid))
    }

    private var displayed: [ProcessItem] {
        var base = optimizer.snapshot.allProcesses

        switch optimizer.processFilter {
        case .all:
            break
        case .abnormal:
            base = base.filter {
                suspectPIDs.contains($0.pid) || $0.isUninterruptible || $0.isZombie || $0.isStopped || $0.isHighCPU
            }
        case .app:
            base = base.filter { $0.kind == .app }
        case .background:
            base = base.filter { $0.kind == .background }
        case .system:
            base = base.filter { $0.kind == .system }
        }

        let query = optimizer.processSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            base = base.filter {
                $0.displayName.localizedCaseInsensitiveContains(query)
                    || $0.name.localizedCaseInsensitiveContains(query)
                    || $0.executablePath.localizedCaseInsensitiveContains(query)
                    || String($0.pid).contains(query)
            }
        }

        switch optimizer.processSort {
        case .cpu:
            base.sort { $0.cpu > $1.cpu }
        case .memory:
            base.sort { $0.memoryBytes > $1.memoryBytes }
        case .cpuTime:
            base.sort { $0.cpuTimeSeconds > $1.cpuTimeSeconds }
        case .abnormal:
            base.sort { lhs, rhs in
                let la = suspectPIDs.contains(lhs.pid) || lhs.isUninterruptible || lhs.isZombie
                let ra = suspectPIDs.contains(rhs.pid) || rhs.isUninterruptible || rhs.isZombie
                if la != ra { return la }
                return lhs.cpu > rhs.cpu
            }
        }

        return Array(base.prefix(150))
    }

    private func isHighlighted(_ process: ProcessItem) -> Bool {
        optimizer.processSort == .memory ? process.isHighMemory : process.isHighCPU
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PageHeader(optimizer: optimizer)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("全量进程管理").font(.title3.weight(.semibold))
                    Text("搜索覆盖全部 \(optimizer.snapshot.totalProcessCount) 个进程；支持强制结束用户级或管理员级卡死系统进程。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { optimizer.refreshMetrics(forceProcesses: true) } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
            }

            HStack(spacing: 8) {
                Picker("", selection: $optimizer.processFilter) {
                    ForEach(ProcessFilter.allCases) { f in
                        Text(f.title).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 245)

                Picker("", selection: $optimizer.processSort) {
                    ForEach(ProcessSort.allCases) { s in
                        Text(s.title).tag(s)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 105)

                TextField("全量搜索进程名 / 路径 / PID…", text: $optimizer.processSearchText)
                    .textFieldStyle(.roundedBorder)

                Button {
                    optimizer.prepareMemoryReleaseSheet()
                } label: {
                    Label("释放内存", systemImage: "memorychip.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.orange)
                .disabled(optimizer.isRunning || optimizer.memoryReleaseCandidates.isEmpty)
            }

            if displayed.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: optimizer.snapshot.allProcesses.isEmpty ? "exclamationmark.triangle" : "magnifyingglass")
                        .font(.title2).foregroundStyle(.orange)
                    Text(optimizer.snapshot.allProcesses.isEmpty ? "进程列表暂不可用" : "没有匹配的进程")
                        .font(.headline)
                    Text(optimizer.snapshot.allProcesses.isEmpty
                         ? "当前环境限制了 ps 命令，指标采集不受影响。"
                         : "请尝试其他关键词、切换分类筛选或清空搜索框。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
            } else {
                List(displayed) { process in
                    HStack(spacing: 10) {
                        ProcessIconView(pid: process.pid, size: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(process.displayName)
                                    .fontWeight(isHighlighted(process) ? .medium : .regular)
                                    .lineLimit(1)
                                Text(process.kind.badgeText)
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(badgeColor(process.kind).opacity(0.15), in: Capsule())
                                    .foregroundStyle(badgeColor(process.kind))
                                if process.terminatePolicy == .restartableSystem || process.terminatePolicy == .privilegedSystem {
                                    PolicyBadge(policy: process.terminatePolicy)
                                }
                                if process.isUninterruptible || process.isZombie {
                                    Text(process.state)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(.red.opacity(0.16), in: Capsule())
                                        .foregroundStyle(.red)
                                }
                            }
                            Text("PID \(process.pid) · 运行 \(process.elapsedText) · CPU累计 \(process.cpuTimeText)\(process.childCount > 0 ? " · \(process.childCount) 子进程" : "")")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(process.cpuText).monospacedDigit()
                                .foregroundStyle(process.isHighCPU ? .orange : .secondary)
                            Text(process.memoryText).monospacedDigit()
                                .foregroundStyle(process.isHighMemory ? .orange : .secondary)
                        }
                        .font(.caption)

                        Button {
                            optimizer.inspectedProcess = process
                        } label: {
                            Image(systemName: "info.circle")
                        }
                        .buttonStyle(.borderless)

                        Button(process.terminatePolicy == .normal ? "退出" : "强杀") {
                            optimizer.pendingForceTerminate = (process.terminatePolicy != .normal)
                            optimizer.pendingTerminateTree = false
                            optimizer.pendingTerminateProcess = process
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(process.terminatePolicy == .normal ? nil : .red)
                        .disabled(!process.canTerminate)
                    }
                    .padding(.vertical, 2)
                    .contextMenu {
                        Button("查看详情与父进程链") {
                            optimizer.inspectedProcess = process
                        }
                        Button("在访达中显示可执行文件") {
                            optimizer.revealExecutable(process)
                        }
                        Divider()
                        if process.terminatePolicy == .normal {
                            Button("优雅退出") {
                                optimizer.pendingForceTerminate = false
                                optimizer.pendingTerminateTree = false
                                optimizer.pendingTerminateProcess = process
                            }
                        }
                        Button(process.terminatePolicy == .privilegedSystem ? "管理员强杀 (SIGKILL)" : "强制结束 (SIGKILL)", role: .destructive) {
                            optimizer.pendingForceTerminate = true
                            optimizer.pendingTerminateTree = false
                            optimizer.pendingTerminateProcess = process
                        }
                        .disabled(!process.canTerminate)

                        if process.childCount > 0 && process.canTerminate {
                            Button("强制结束整个进程树 (\(process.childCount + 1))", role: .destructive) {
                                optimizer.pendingForceTerminate = true
                                optimizer.pendingTerminateTree = true
                                optimizer.pendingTerminateProcess = process
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }

            if !optimizer.actionResult.isEmpty {
                Label(
                    optimizer.actionResult,
                    systemImage: optimizer.actionResultIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(optimizer.actionResultIsWarning ? .orange : .green)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.top, 4)
    }

    private func badgeColor(_ kind: ProcessKind) -> Color {
        switch kind {
        case .app: return .blue
        case .background: return .secondary
        case .system: return .purple
        }
    }
}

// MARK: - 交互式释放内存 Sheet

struct MemoryReleaseSheet: View {
    @ObservedObject var optimizer: Optimizer

    private var candidates: [ProcessItem] { optimizer.memoryReleaseCandidates }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("选择要释放内存的进程").font(.title3.weight(.bold))
                    Text("已自动排除系统服务、输入法与 Apple XPC 进程；你刚才使用的应用默认不勾选。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack {
                Button("全选") {
                    optimizer.selectedMemoryReleasePIDs = Set(candidates.map(\.pid))
                }
                .buttonStyle(.bordered).controlSize(.small)

                Button("取消全选") {
                    optimizer.selectedMemoryReleasePIDs.removeAll()
                }
                .buttonStyle(.bordered).controlSize(.small)

                Spacer()
                Text("已选 \(optimizer.selectedMemoryReleasePIDs.count) 项 · 预计释放 \(Format.bytes(optimizer.selectedMemoryReleaseTotalBytes))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            List(candidates) { item in
                let isSelected = optimizer.selectedMemoryReleasePIDs.contains(item.pid)
                let isRecent = (item.pid == optimizer.lastExternalAppPID)
                HStack(spacing: 10) {
                    Toggle("", isOn: Binding(
                        get: { isSelected },
                        set: { checked in
                            if checked {
                                optimizer.selectedMemoryReleasePIDs.insert(item.pid)
                            } else {
                                optimizer.selectedMemoryReleasePIDs.remove(item.pid)
                            }
                        }
                    ))
                    .labelsHidden()

                    ProcessIconView(pid: item.pid, size: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(item.displayName).lineLimit(1)
                            if isRecent {
                                Text("刚才使用")
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(.blue.opacity(0.15), in: Capsule())
                                    .foregroundStyle(.blue)
                            }
                        }
                        Text("PID \(item.pid) · \(item.kind.badgeText)")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(item.memoryText)
                        .font(.callout.monospacedDigit().weight(.medium))
                        .foregroundStyle(item.isHighMemory ? .orange : .primary)
                }
                .padding(.vertical, 2)
            }
            .listStyle(.inset)
            .frame(minHeight: 240)

            HStack {
                Button("取消") {
                    optimizer.showMemoryReleaseSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(role: .destructive) {
                    optimizer.terminateSelectedMemoryHogs()
                } label: {
                    Text("退出所选 (\(optimizer.selectedMemoryReleasePIDs.count))")
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(optimizer.selectedMemoryReleasePIDs.isEmpty || optimizer.isRunning)
            }
        }
        .padding(20)
        .frame(width: 520, height: 420)
    }
}

// MARK: - 按目录勾选清理缓存 Sheet

struct CacheCleanSheet: View {
    @ObservedObject var optimizer: Optimizer

    private var bundles: [CacheBundleGroup] {
        optimizer.cacheScan?.bundles ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("选择要清理的过期缓存目录").font(.title3.weight(.bold))
                Text("仅删除 \(optimizer.cacheScan?.daysThreshold ?? 7) 天前修改的普通文件，不会删除目录结构、数据库或配置文件。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            HStack {
                Button("全选") {
                    optimizer.selectedCacheBundles = Set(bundles.map(\.bundleName))
                }
                .buttonStyle(.bordered).controlSize(.small)

                Button("取消全选") {
                    optimizer.selectedCacheBundles.removeAll()
                }
                .buttonStyle(.bordered).controlSize(.small)

                Spacer()
                Text("已选 \(optimizer.selectedCacheBundles.count) 个目录 · \(optimizer.selectedCacheFileCount) 项 · \(Format.bytes(optimizer.selectedCacheTotalBytes))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            List(bundles) { group in
                let isSelected = optimizer.selectedCacheBundles.contains(group.bundleName)
                HStack(spacing: 10) {
                    Toggle("", isOn: Binding(
                        get: { isSelected },
                        set: { checked in
                            if checked {
                                optimizer.selectedCacheBundles.insert(group.bundleName)
                            } else {
                                optimizer.selectedCacheBundles.remove(group.bundleName)
                            }
                        }
                    ))
                    .labelsHidden()

                    Image(systemName: "folder.fill").foregroundStyle(.blue)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.bundleName).lineLimit(1)
                        Text("\(group.fileCount) 个过期文件")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(Format.bytes(group.totalBytes))
                        .font(.callout.monospacedDigit().weight(.medium))
                }
                .padding(.vertical, 2)
            }
            .listStyle(.inset)
            .frame(minHeight: 240)

            HStack {
                Button("取消") {
                    optimizer.showCacheCleanSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(role: .destructive) {
                    optimizer.cleanSelectedCaches()
                } label: {
                    Text("清理所选 (\(Format.bytes(optimizer.selectedCacheTotalBytes)))")
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(optimizer.selectedCacheBundles.isEmpty || optimizer.isRunning)
            }
        }
        .padding(20)
        .frame(width: 540, height: 440)
    }
}

// MARK: - 通用组件

struct ProcessIconView: View {
    let pid: Int32
    let size: CGFloat

    var body: some View {
        if let icon = NSRunningApplication(processIdentifier: pid)?.icon {
            Image(nsImage: icon)
                .resizable()
                .frame(width: size, height: size)
        } else {
            Image(systemName: "gearshape.fill")
                .resizable()
                .scaledToFit()
                .frame(width: size - 4, height: size - 4)
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
        }
    }
}

struct PageHeader: View {
    @ObservedObject var optimizer: Optimizer

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "gauge.with.dots.needle.67percent")
                .font(.system(size: 30)).foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Mac Care").font(.system(size: 22, weight: .bold))
                Text("系统状态、卡死急救与安全优化 · v4.0").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(Int(optimizer.snapshot.collectDuration * 1000)) ms")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Circle().fill(optimizer.isRunning ? .orange : .green).frame(width: 10, height: 10)
        }
        .padding(.bottom, 2)
    }
}

struct InfoRow: View {
    let title: String
    let value: String
    let icon: String

    var body: some View {
        HStack {
            Image(systemName: icon).frame(width: 20).foregroundStyle(.blue)
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).fontWeight(.medium).lineLimit(1)
        }
    }
}

struct MetricCard: View {
    let title: String
    let value: String
    let icon: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.title3).foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value).font(.headline).monospacedDigit().lineLimit(1)
            }
            Spacer()
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }
}
