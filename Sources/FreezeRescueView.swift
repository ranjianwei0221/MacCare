import AppKit
import SwiftUI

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

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("持续异常排查").font(.title3.weight(.semibold))
                        Text("至少 3 次采样且持续 10 秒才提醒。高占用时请先确认任务进度。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        optimizer.selectedTab = 3
                        optimizer.smartOptimize()
                    } label: {
                        Label("智能优化", systemImage: "bolt.shield.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(optimizer.busy)
                    .help("双次核验采样并自动结束卡死/异常进程")

                    Button {
                        optimizer.refreshMetrics(forceProcesses: true)
                    } label: {
                        Label("立即采样", systemImage: "arrow.clockwise")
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
                        value: String(
                            format: "%.2f / %.2f · %d核", loadInfo.load1, loadInfo.load5, loadInfo.logicalCores),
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
                        value:
                            "\(optimizer.snapshot.memoryPressure.label) · \(Format.bytes(optimizer.snapshot.swapUsedBytes))",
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
                            Text("负载提示").font(.subheadline.weight(.semibold))
                            Text(hint).font(.caption).foregroundStyle(.primary)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }

                // 3. 持续高占用或等待列表
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("持续高占用或等待", systemImage: "bolt.heart.fill")
                            .font(.headline)
                            .foregroundStyle(optimizer.snapshot.freezeSuspects.isEmpty ? Color.primary : Color.red)
                        Spacer()
                        Text("共 \(optimizer.snapshot.freezeSuspects.count) 项")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    if !optimizer.snapshot.processesAvailable {
                        Text("进程信息暂不可用，请刷新后重试。").foregroundStyle(.secondary)
                    } else if optimizer.snapshot.freezeSuspects.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.title2).foregroundStyle(.green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("尚未检测到持续异常").font(.subheadline.weight(.medium))
                                Text("短暂繁忙会先记录到趋势中。需要时可查看进程详情。")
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
                        Label("子进程数量 · 仅供参考", systemImage: "point.3.connected.trianglepath.dotted")
                            .font(.headline)
                        ForEach(Array(optimizer.snapshot.ppidFanOuts.prefix(5).enumerated()), id: \.offset) { _, item in
                            HStack {
                                Text(item.parent?.displayName ?? "未知父进程")
                                    .fontWeight(.medium)
                                Text("PID \(String(item.ppid))")
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Text("\(item.childCount) 个子进程")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(item.childCount >= 12 ? .orange : .secondary)
                                if let parent = item.parent, parent.canTerminateTree {
                                    Button("查看进程树…") {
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
                        Label("重启系统组件", systemImage: "wrench.and.screwdriver.fill")
                            .font(.headline)
                        Spacer()
                        Text("确认后执行，并检查组件是否重新启动")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10
                    ) {
                        ForEach(SystemQuickAction.all) { action in
                            QuickActionCard(action: action, isRunning: optimizer.isRunning) {
                                optimizer.pendingQuickAction = action
                            }
                        }
                    }
                }
                .padding(14)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))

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
                            .background(
                                (suspect.severity == .critical ? Color.red : Color.orange).opacity(0.18), in: Capsule()
                            )
                            .foregroundStyle(suspect.severity == .critical ? .red : .orange)
                    }
                    Text(
                        "PID \(p.pid) · 运行 \(p.elapsedText) · 累计 CPU \(p.cpuTimeText) · 链: \(suspect.parentChainSummary)"
                    )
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

                if p.canTerminate {
                    if p.requiresAdminToTerminate {
                        Button("授权结束…") {
                            optimizer.pendingForceTerminate = true
                            optimizer.pendingTerminateTree = false
                            optimizer.pendingTerminateProcess = p
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.small)
                    } else if p.terminatePolicy == .restartableSystem {
                        Button("强制重启…") {
                            optimizer.pendingForceTerminate = true
                            optimizer.pendingTerminateTree = false
                            optimizer.pendingTerminateProcess = p
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.purple)
                        .controlSize(.small)
                    } else {
                        Button("退出…") {
                            optimizer.pendingForceTerminate = false
                            optimizer.pendingTerminateTree = false
                            optimizer.pendingTerminateProcess = p
                        }.buttonStyle(.bordered).controlSize(.small)
                        Button("强杀…") {
                            optimizer.pendingForceTerminate = true
                            optimizer.pendingTerminateTree = false
                            optimizer.pendingTerminateProcess = p
                        }.buttonStyle(.bordered).tint(.red).controlSize(.small)
                    }
                } else if p.isZombie {
                    Text("僵尸")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.secondary.opacity(0.18), in: Capsule())
                        .foregroundStyle(.secondary)
                }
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
                    Text("PID \(String(process.pid)) · PPID \(String(process.ppid)) · UID \(String(process.uid))")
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
                    value: chain.isEmpty
                        ? "PID \(process.ppid)" : chain.map { "\($0.displayName)(\($0.pid))" }.joined(separator: " → ")
                )
            }
            .padding(12)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))

            Text(process.terminatePolicy.descriptionText)
                .font(.caption)
                .foregroundStyle(process.isSessionDestructive ? .red : .secondary)

            if process.isSessionDestructive {
                Label("会话关键进程已受保护，仅供查看。", systemImage: "exclamationmark.octagon.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
            }

            if process.isUninterruptible {
                Label("该进程正处于不可中断等待 (U) 状态，强制结束信号会在内核 I/O 解除后生效。", systemImage: "hourglass.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if process.isZombie {
                HStack(spacing: 8) {
                    Label("僵尸进程已终止，正等待父进程 (PID \(process.ppid)) 回收。", systemImage: "info.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let parent = optimizer.snapshot.allProcesses.first(where: { $0.pid == process.ppid }) {
                        Button("查看父进程") {
                            optimizer.inspectedProcess = parent
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }

            HStack(spacing: 10) {
                Button("在访达中显示") {
                    optimizer.revealExecutable(process)
                }
                .buttonStyle(.bordered)

                Spacer()

                if process.canTerminate {
                    if process.canTerminateTree && process.childCount > 0 {
                        Button("查看进程树…", role: .destructive) {
                            optimizer.pendingForceTerminate = true
                            optimizer.pendingTerminateTree = true
                            optimizer.inspectedProcess = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                optimizer.pendingTerminateProcess = process
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                    }

                    if process.terminatePolicy == .normal {
                        Button("正常退出") {
                            optimizer.pendingForceTerminate = false
                            optimizer.pendingTerminateTree = false
                            optimizer.inspectedProcess = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                optimizer.pendingTerminateProcess = process
                            }
                        }
                        .buttonStyle(.bordered)

                        Button("强制结束…", role: .destructive) {
                            optimizer.pendingForceTerminate = true
                            optimizer.pendingTerminateTree = false
                            optimizer.inspectedProcess = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                optimizer.pendingTerminateProcess = process
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    } else if process.terminatePolicy == .restartableSystem {
                        Button("重启组件 (TERM)") {
                            optimizer.pendingForceTerminate = false
                            optimizer.pendingTerminateTree = false
                            optimizer.inspectedProcess = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                optimizer.pendingTerminateProcess = process
                            }
                        }
                        .buttonStyle(.bordered)

                        Button("强制结束 (KILL)…", role: .destructive) {
                            optimizer.pendingForceTerminate = true
                            optimizer.pendingTerminateTree = false
                            optimizer.inspectedProcess = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                optimizer.pendingTerminateProcess = process
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.purple)
                    } else if process.terminatePolicy == .privilegedSystem {
                        Button("管理员结束 (TERM)…") {
                            optimizer.pendingForceTerminate = false
                            optimizer.pendingTerminateTree = false
                            optimizer.inspectedProcess = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                optimizer.pendingTerminateProcess = process
                            }
                        }
                        .buttonStyle(.bordered)

                        Button("管理员强制结束 (KILL)…", role: .destructive) {
                            optimizer.pendingForceTerminate = true
                            optimizer.pendingTerminateTree = false
                            optimizer.inspectedProcess = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                optimizer.pendingTerminateProcess = process
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                    }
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
    @Environment(\.openWindow) private var openWindow
    private func show(_ tab: Int) {
        optimizer.selectedTab = tab
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
    var body: some View {
        let m = optimizer.snapshot
        let alert = m.sustainedLoad || optimizer.health.isCritical
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("MacCare 5.1", systemImage: "waveform.path.ecg").font(.headline)
                Spacer()
                Button {
                    optimizer.refreshNowForMenuBar()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }.buttonStyle(.borderless)
            }
            Text(alert ? "持续高负载或资源紧张" : optimizer.health.label)
                .font(.headline).foregroundStyle(alert ? Color.orange : Color.primary)
            Text(optimizer.health.recommendation).font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                MiniStat(title: "CPU", value: m.cpu.map { String(format: "%.0f%%", $0) } ?? "–")
                MiniStat(title: "内存压力", value: m.memoryPressure.label)
                MiniStat(title: "负载", value: String(format: "%.1f", m.loadInfo.load1))
                MiniStat(title: "温控", value: m.loadInfo.thermalLabel)
            }
            Divider()
            HStack {
                Text("应用占用").font(.headline)
                Spacer()
                Text(m.processDate.map { Format.time($0) } ?? "采集中").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(optimizer.groups.prefix(3)) { g in
                HStack {
                    ProcessIconView(pid: g.id, size: 18)
                    Text(g.root.displayName).lineLimit(1)
                    Spacer()
                    Text(String(format: "%.1f%%", g.cpu)).monospacedDigit()
                }
            }
            HStack(spacing: 6) {
                Button("查看诊断") { show(1) }
                Button("进程管理") { show(2) }
                Spacer()
                if alert || !m.freezeSuspects.isEmpty {
                    Button("智能优化") {
                        show(3)
                        optimizer.smartOptimize()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(optimizer.busy)
                } else {
                    Button("智能优化") {
                        show(3)
                        optimizer.smartOptimize()
                    }.disabled(optimizer.busy)
                }
                Button("体检") {
                    show(3)
                    optimizer.optimize()
                }.disabled(optimizer.busy)
            }.controlSize(.small)
            Divider()
            Text("常用组件").font(.caption).foregroundStyle(.secondary)
            if let a = optimizer.menuBarConfirmAction {
                Text("确认\(a.title)？请先保存工作。" + (a.requiresAdmin ? "需要管理员授权。" : "")).font(.caption)
                HStack {
                    Button("取消") { optimizer.menuBarConfirmAction = nil }
                    Spacer()
                    Button("继续", role: .destructive) {
                        optimizer.menuBarConfirmAction = nil
                        optimizer.runQuickAction(a)
                    }
                }
            } else {
                HStack {
                    ForEach(SystemQuickAction.all.filter { [.finder, .dock, .inputMethods, .audio].contains($0.kind) })
                    { a in
                        Button(
                            a.title.replacingOccurrences(of: "重启", with: "").components(separatedBy: " ").first
                                ?? a.title
                        ) {
                            optimizer.menuBarConfirmAction = a
                        }.disabled(optimizer.busy)
                    }
                }.controlSize(.small)
            }
            if !optimizer.actionResult.isEmpty {
                Text(optimizer.actionResult).font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Button("打开主窗口") { show(0) }.buttonStyle(.borderedProminent)
                Spacer()
                Button("完全退出") { NSApp.terminate(nil) }
            }
        }.frame(width: 320).padding(16)
            .onAppear { optimizer.refreshNowForMenuBar() }
            .onDisappear { optimizer.menuBarConfirmAction = nil }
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
