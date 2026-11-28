import SwiftUI
import AppKit

// MARK: - 卡死急救主页

struct FreezeRescueView: View {
    @ObservedObject var optimizer: Optimizer

    private var loadInfo: SystemLoadInfo { optimizer.snapshot.loadInfo }

    private var loadColor: Color {
        if loadInfo.loadRatio >= 2.0 { return .red }
        if loadInfo.loadRatio >= 1.2 { return .orange }
        return .green
    }

    private var thermalColor: Color {
        switch loadInfo.thermalState {
        case .critical: return .red
        case .serious: return .orange
        case .fair: return .yellow
        default: return .green
        }
    }

    private var pressureColor: Color {
        switch optimizer.snapshot.memoryPressure {
        case .normal: return .green
        case .warning: return .orange
        case .critical: return .red
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PageHeader(optimizer: optimizer)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("卡死急救中心").font(.title3.weight(.semibold))
                        Text("基于系统负载、进程状态与父子进程链归因卡顿源，支持强杀用户级或管理员级系统进程。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        optimizer.refreshMetrics(forceProcesses: true)
                    } label: {
                        Label("立即扫描", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        optimizer.exportDiagnosticReport()
                    } label: {
                        Label("导出诊断", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                // 1. 负载、温控与内存压力条
                HStack(spacing: 10) {
                    RescueStatPill(
                        icon: "speedometer",
                        title: "系统负载 (1m/5m)",
                        value: String(format: "%.2f / %.2f · %d核", loadInfo.load1, loadInfo.load5, loadInfo.logicalCores),
                        tint: loadColor
                    )
                    RescueStatPill(
                        icon: "thermometer.medium",
                        title: "温控状态",
                        value: loadInfo.thermalLabel,
                        tint: thermalColor
                    )
                    RescueStatPill(
                        icon: "memorychip",
                        title: "内存压力 / 交换",
                        value: "\(optimizer.snapshot.memoryPressure.label) · \(Format.bytes(optimizer.snapshot.swapUsedBytes))",
                        tint: pressureColor
                    )
                }

                // 2. 智能归因提示（如 kernel_task 保护机制 / 高负载风暴）
                if let hint = optimizer.snapshot.kernelTaskHint {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.title3)
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("系统保护与根因诊断").font(.subheadline.weight(.semibold))
                            Text(hint).font(.caption).foregroundStyle(.primary)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }

                // 3. 疑似卡死 / 异常进程列表
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("疑似卡死 / 异常进程", systemImage: "bolt.heart.fill")
                            .font(.headline)
                            .foregroundStyle(optimizer.snapshot.freezeSuspects.isEmpty ? Color.primary : Color.red)
                        Spacer()
                        Text("共 \(optimizer.snapshot.freezeSuspects.count) 项")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    if optimizer.snapshot.freezeSuspects.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.title2).foregroundStyle(.green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("当前未检测到明显卡死或失控进程").font(.subheadline.weight(.medium))
                                Text("若仍感觉某个系统组件（如访达、程序坞、输入法或音频）无响应，可直接使用下方一键重启，或前往「进程管理」搜索强杀。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("前往进程管理") {
                                optimizer.selectedTab = 2
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(12)
                        .background(.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    } else {
                        VStack(spacing: 8) {
                            ForEach(optimizer.snapshot.freezeSuspects) { suspect in
                                SuspectRow(suspect: suspect, optimizer: optimizer)
                            }
                        }
                    }
                }
                .padding(14)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))

                // 4. 子进程扇出（如果有 >= 5 子进程的父进程）
                if !optimizer.snapshot.ppidFanOuts.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("子进程扇出排查 (PPID Fan-out)", systemImage: "point.3.connected.trianglepath.dotted")
                            .font(.headline)
                        ForEach(Array(optimizer.snapshot.ppidFanOuts.prefix(5).enumerated()), id: \.offset) { _, item in
                            HStack {
                                Text(item.parent?.displayName ?? "未知父进程")
                                    .fontWeight(.medium)
                                Text("PID \(item.ppid)")
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Text("\(item.childCount) 个子进程")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(item.childCount >= 12 ? .orange : .secondary)
                                if let parent = item.parent, parent.canTerminate {
                                    Button("结束进程树") {
                                        optimizer.pendingForceTerminate = true
                                        optimizer.pendingTerminateTree = true
                                        optimizer.pendingTerminateProcess = parent
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .tint(.red)
                                }
                            }
                            .font(.callout)
                        }
                    }
                    .padding(14)
                    .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                }

                // 5. 系统组件一键重启急救箱
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("系统组件一键急救重启", systemImage: "wrench.and.screwdriver.fill")
                            .font(.headline)
                        Spacer()
                        Text("重启后 macOS 会自动恢复组件")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                        ForEach(SystemQuickAction.all) { action in
                            QuickActionCard(action: action, isRunning: optimizer.isRunning) {
                                if action.requiresAdmin {
                                    optimizer.pendingQuickAction = action
                                } else {
                                    optimizer.runQuickAction(action)
                                }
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
            .padding(.trailing, 4)
            .padding(.top, 4)
        }
    }
}

private struct RescueStatPill: View {
    let icon: String
    let title: String
    let value: String
    let tint: Color

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption2).foregroundStyle(.secondary)
                Text(value).font(.caption.monospacedDigit().weight(.semibold)).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct SuspectRow: View {
    let suspect: FreezeSuspect
    @ObservedObject var optimizer: Optimizer

    private var p: ProcessItem { suspect.process }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ProcessIconView(pid: p.pid, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(p.displayName).fontWeight(.semibold).lineLimit(1)
                        PolicyBadge(policy: p.terminatePolicy)
                        Text(suspect.severity.label)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background((suspect.severity == .critical ? Color.red : Color.orange).opacity(0.18), in: Capsule())
                            .foregroundStyle(suspect.severity == .critical ? .red : .orange)
                    }
                    Text("PID \(p.pid) · 运行 \(p.elapsedText) · 累计 CPU \(p.cpuTimeText) · 链: \(suspect.parentChainSummary)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(p.cpuText).monospacedDigit().fontWeight(.semibold)
                        .foregroundStyle(p.cpu >= 80 ? .red : .primary)
                    Text(p.memoryText).monospacedDigit()
                        .foregroundStyle(p.isHighMemory ? .orange : .secondary)
                }
                .font(.caption)

                Button("详情") {
                    optimizer.inspectedProcess = p
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(role: .destructive) {
                    optimizer.pendingForceTerminate = true
                    optimizer.pendingTerminateTree = false
                    optimizer.pendingTerminateProcess = p
                } label: {
                    Text(p.terminatePolicy == .privilegedSystem ? "管理员强杀" : "强制结束")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(.red)
                .disabled(!p.canTerminate)
            }

            HStack(spacing: 6) {
                ForEach(suspect.reasons, id: \.self) { reason in
                    Text(reason)
                        .font(.caption2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
                        .foregroundStyle(.red)
                }
            }
        }
        .padding(10)
        .background(.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct QuickActionCard: View {
    let action: SystemQuickAction
    let isRunning: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                Image(systemName: action.icon)
                    .font(.title3)
                    .foregroundStyle(action.requiresAdmin ? .orange : .blue)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(action.title)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if action.requiresAdmin {
                            Text("管理员")
                                .font(.caption2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.orange.opacity(0.16), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                    }
                    Text(action.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .disabled(isRunning)
    }
}

struct PolicyBadge: View {
    let policy: TerminatePolicy

    private var color: Color {
        switch policy {
        case .forbidden: return .secondary
        case .normal: return .blue
        case .restartableSystem: return .purple
        case .privilegedSystem: return .orange
        }
    }

    var body: some View {
        Text(policy.badgeText)
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}

// MARK: - 进程详情检查器 Sheet

struct ProcessInspectorSheet: View {
    let process: ProcessItem
    @ObservedObject var optimizer: Optimizer

    private var chain: [ProcessItem] {
        optimizer.parentChain(for: process)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ProcessIconView(pid: process.pid, size: 36)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(process.displayName).font(.title3.weight(.bold))
                        PolicyBadge(policy: process.terminatePolicy)
                    }
                    Text("PID \(process.pid) · PPID \(process.ppid) · UID \(process.uid)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 8) {
                DetailLine(label: "二进制名", value: process.name)
                if let bundleID = process.bundleIdentifier {
                    DetailLine(label: "Bundle ID", value: bundleID)
                }
                DetailLine(label: "当前状态", value: process.stateLabel)
                DetailLine(label: "CPU / 内存", value: "\(process.cpuText) · \(process.memoryText)")
                DetailLine(label: "运行时长 / 累计 CPU", value: "\(process.elapsedText) · \(process.cpuTimeText)")
                DetailLine(label: "直接子进程数", value: "\(process.childCount) 个")
                DetailLine(label: "可执行路径", value: process.executablePath)
                DetailLine(
                    label: "父进程调用链",
                    value: chain.isEmpty ? "PID \(process.ppid)" : chain.map { "\($0.displayName)(\($0.pid))" }.joined(separator: " → ")
                )
            }
            .padding(12)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))

            Text(process.terminatePolicy.descriptionText)
                .font(.caption)
                .foregroundStyle(process.isSessionDestructive ? .red : .secondary)

            if process.isSessionDestructive {
                Label("警告：结束此进程会导致当前图形会话立即注销并关闭所有窗口！", systemImage: "exclamationmark.octagon.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
            }

            HStack(spacing: 10) {
                Button("在访达中显示") {
                    optimizer.revealExecutable(process)
                }
                .buttonStyle(.bordered)

                Spacer()

                if process.canTerminate {
                    if process.childCount > 0 {
                        Button("结束进程树", role: .destructive) {
                            optimizer.pendingForceTerminate = true
                            optimizer.pendingTerminateTree = true
                            optimizer.pendingTerminateProcess = process
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                    }

                    if process.terminatePolicy == .normal {
                        Button("优雅退出") {
                            optimizer.pendingForceTerminate = false
                            optimizer.pendingTerminateTree = false
                            optimizer.pendingTerminateProcess = process
                        }
                        .buttonStyle(.bordered)
                    }

                    Button(process.terminatePolicy == .privilegedSystem ? "管理员强杀 (SIGKILL)" : "强制结束 (SIGKILL)", role: .destructive) {
                        optimizer.pendingForceTerminate = true
                        optimizer.pendingTerminateTree = false
                        optimizer.pendingTerminateProcess = process
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }

                Button("关闭") {
                    optimizer.inspectedProcess = nil
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

private struct DetailLine: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 110, alignment: .leading)
            Text(value)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - 菜单栏极速守护弹窗 (MenuBarExtra)

struct MenuBarRescueView: View {
    @ObservedObject var optimizer: Optimizer
    @AppStorage("enableMenuBarGuardian") private var enableMenuBarGuardian = true
    @Environment(\.openWindow) private var openWindow

    private var topTargets: [ProcessItem] {
        if !optimizer.snapshot.freezeSuspects.isEmpty {
            return Array(optimizer.snapshot.freezeSuspects.prefix(3).map(\.process))
        }
        return Array(optimizer.snapshot.processes.filter(\.canTerminate).prefix(3))
    }

    private var quickItems: [SystemQuickAction] {
        SystemQuickAction.all.filter {
            $0.kind == .finder || $0.kind == .dock || $0.kind == .inputMethods || $0.kind == .audio
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Mac Care 极速急救", systemImage: "bolt.shield.fill")
                    .font(.headline)
                Spacer()
                Button {
                    optimizer.refreshNowForMenuBar()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
            }

            HStack(spacing: 8) {
                MiniStat(title: "CPU", value: optimizer.snapshot.cpu.map { String(format: "%.0f%%", $0) } ?? "--")
                MiniStat(title: "内存压力", value: optimizer.snapshot.memoryPressure.label)
                MiniStat(title: "负载", value: String(format: "%.1f", optimizer.snapshot.loadInfo.load1))
                MiniStat(title: "温控", value: optimizer.snapshot.loadInfo.thermalLabel)
            }

            if let proc = optimizer.menuBarConfirmProcess {
                VStack(alignment: .leading, spacing: 6) {
                    Text("确认强制结束「\(proc.displayName)」(PID \(proc.pid))？")
                        .font(.caption.weight(.semibold))
                    Text(proc.terminatePolicy == .privilegedSystem
                         ? "将请求管理员密码以执行 SIGKILL。"
                         : "未保存数据将丢失，系统组件将自动重启。")
                        .font(.caption2).foregroundStyle(.secondary)
                    HStack {
                        Button("取消") { optimizer.menuBarConfirmProcess = nil }
                            .buttonStyle(.bordered).controlSize(.small)
                        Spacer()
                        Button("确认强杀", role: .destructive) {
                            optimizer.menuBarConfirmProcess = nil
                            optimizer.terminate(proc, force: true)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.small).tint(.red)
                    }
                }
                .padding(8)
                .background(.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            } else if let action = optimizer.menuBarConfirmAction {
                VStack(alignment: .leading, spacing: 6) {
                    Text("确认执行「\(action.title)」？")
                        .font(.caption.weight(.semibold))
                    HStack {
                        Button("取消") { optimizer.menuBarConfirmAction = nil }
                            .buttonStyle(.bordered).controlSize(.small)
                        Spacer()
                        Button("立即执行") {
                            optimizer.menuBarConfirmAction = nil
                            optimizer.runQuickAction(action)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.small).tint(.orange)
                    }
                }
                .padding(8)
                .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            Divider()

            Text(optimizer.snapshot.freezeSuspects.isEmpty ? "高占用进程 Top 3" : "疑似卡死 / 异常进程")
                .font(.caption.weight(.semibold))
                .foregroundStyle(optimizer.snapshot.freezeSuspects.isEmpty ? Color.secondary : Color.red)

            if topTargets.isEmpty {
                Text("点击右上角刷新按钮以拉取实时进程")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(topTargets) { item in
                    HStack(spacing: 8) {
                        ProcessIconView(pid: item.pid, size: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.displayName).font(.caption).lineLimit(1)
                            Text("\(item.cpuText) · \(item.memoryText)")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("强杀") {
                            optimizer.menuBarConfirmAction = nil
                            optimizer.menuBarConfirmProcess = item
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(.red)
                        .disabled(!item.canTerminate)
                    }
                }
            }

            Divider()

            Text("常用系统组件重启")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(quickItems) { action in
                    Button {
                        if action.requiresAdmin {
                            optimizer.menuBarConfirmProcess = nil
                            optimizer.menuBarConfirmAction = action
                        } else {
                            optimizer.runQuickAction(action)
                        }
                    } label: {
                        Text(action.title.replacingOccurrences(of: "重启", with: ""))
                            .font(.caption)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if !optimizer.actionResult.isEmpty {
                Text(optimizer.actionResult)
                    .font(.caption2)
                    .foregroundStyle(optimizer.actionResultIsWarning ? .orange : .green)
                    .lineLimit(2)
            }

            Divider()

            Toggle("关闭主窗口后保留菜单栏急救", isOn: $enableMenuBarGuardian)
                .toggleStyle(.checkbox)
                .font(.caption)

            HStack {
                Button("打开主窗口") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                    optimizer.handleMainWindowVisibilityChanged(true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Spacer()

                Button("完全退出") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 340)
        .onAppear {
            optimizer.refreshNowForMenuBar()
        }
    }
}

private struct MiniStat: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.caption.monospacedDigit().weight(.semibold)).lineLimit(1)
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
    }
}
