import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var optimizer: Optimizer
    var body: some View {
        HStack(spacing: 0) {
            NavigationPanel(optimizer: optimizer)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                PageHeader(optimizer: optimizer)
                if !optimizer.actionResult.isEmpty {
                    HStack {
                        Image(
                            systemName: optimizer.actionResultIsWarning
                                ? "exclamationmark.triangle.fill" : "info.circle.fill"
                        )
                        .foregroundStyle(optimizer.actionResultIsWarning ? .orange : .blue)
                        Text(optimizer.actionResult).font(.callout).lineLimit(3)
                        Spacer()
                        Button {
                            optimizer.actionResult = ""
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("关闭提示")
                    }.padding(9).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
                }
                Group {
                    switch optimizer.selectedTab {
                    case 1: FreezeRescueView(optimizer: optimizer)
                    case 2: ProcessManagerView(optimizer: optimizer)
                    case 3: ScrollView { OptimizationView(optimizer: optimizer).padding(.trailing, 4) }
                    case 4: ScrollView { SoftwareView(optimizer: optimizer).padding(.trailing, 4) }
                    default: ScrollView { OverviewView(optimizer: optimizer).padding(.trailing, 4) }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }.padding(20)
        }.frame(minWidth: 900, minHeight: 590)
            .onAppear {
                optimizer.start()
                optimizer.handleMainWindowVisibilityChanged(true)
            }
            .onDisappear { optimizer.handleMainWindowVisibilityChanged(false) }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                optimizer.handleAppBecameActive()
            }
            .sheet(item: $optimizer.reviewedFiles) { review in FileReview(optimizer: optimizer, review: review) }
            .sheet(isPresented: $optimizer.showMemoryReleaseSheet) { MemoryReleaseSheet(optimizer: optimizer) }
            .sheet(isPresented: $optimizer.showCacheCleanSheet) { CacheCleanSheet(optimizer: optimizer) }
            .sheet(item: $optimizer.inspectedProcess) { process in
                ProcessInspectorSheet(process: process, optimizer: optimizer)
            }
            .sheet(item: $optimizer.pendingTerminateProcess) { process in
                ExitReview(process: process, optimizer: optimizer)
            }
            .alert(
                "确认维护操作",
                isPresented: Binding(
                    get: { optimizer.pendingQuickAction != nil }, set: { if !$0 { optimizer.pendingQuickAction = nil } }
                ), presenting: optimizer.pendingQuickAction
            ) { action in
                Button("继续", role: .destructive) { optimizer.runQuickAction(action) }
                Button("取消", role: .cancel) {}
            } message: { action in
                Text(
                    action.title + " · " + action.subtitle + (action.requiresAdmin ? "\n需要管理员验证。" : "")
                        + (action.kind == .dns ? "" : "\n操作可能中断当前任务，请先保存工作。"))
            }
    }
}

struct ExitReview: View {
    let process: ProcessItem
    @ObservedObject var optimizer: Optimizer
    var body: some View {
        let targets = optimizer.exitPlan
        let gate = optimizer.pendingTerminateTree ? Maintenance.allowedForTree : Maintenance.allowed
        let valid = !targets.isEmpty && targets.allSatisfy(gate)
        let force = optimizer.pendingForceTerminate
        let needsAdmin = targets.contains(where: \.requiresAdminToTerminate)
        let hasRestartable = targets.contains(where: { $0.terminatePolicy == .restartableSystem })
        let confirmTitle =
            needsAdmin
            ? (force ? "管理员强制结束" : "管理员结束")
            : (force ? "强制结束" : "退出")
        VStack(alignment: .leading, spacing: 13) {
            Text(
                optimizer.pendingTerminateTree
                    ? "确认结束进程树"
                    : (needsAdmin ? (force ? "确认管理员强制结束" : "确认管理员结束") : (force ? "确认强制结束" : "确认退出"))
            )
            .font(.title3.bold())
            Text("本次涉及 \(targets.count) 个进程。执行前将再次检查身份。").foregroundStyle(.secondary)
            List(targets) { p in
                HStack(spacing: 6) {
                    Text(p.displayName).lineLimit(1)
                    PolicyBadge(policy: p.terminatePolicy)
                    if p.isUninterruptible {
                        Text("U 不可中断")
                            .font(.caption2)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    if !gate(p) { Text("受保护").foregroundStyle(.orange).font(.caption) }
                    Text("PID \(String(p.pid))").foregroundStyle(.secondary).monospacedDigit()
                }
            }.frame(height: min(240, CGFloat(targets.count * 30 + 22)))
            if !optimizer.pendingTerminateTree {
                Toggle("强制结束 (SIGKILL) — 适用于卡死无响应进程", isOn: $optimizer.pendingForceTerminate)
                    .font(.callout)
            }
            if !valid {
                Text("清单包含受保护或无法验证的进程，已禁止执行。").foregroundStyle(.orange).font(.caption)
            } else if needsAdmin {
                Text("将请求管理员授权（触控 ID 或密码）以结束系统级高权限进程。受 SIP 保护的进程可能无法直接终止。")
                    .foregroundStyle(.orange).font(.caption)
            } else if hasRestartable {
                Text("系统组件结束后通常会由 macOS 自动重建。\(force ? "强制结束可能导致未保存状态丢失。" : "")")
                    .foregroundStyle(.secondary).font(.caption)
            } else {
                Text(force ? "强制结束可能导致未保存的更改丢失。" : "将请求正常退出。请先保存工作。")
                    .foregroundStyle(force ? Color.orange : Color.secondary).font(.caption)
            }
            HStack {
                Spacer()
                Button("取消") { optimizer.pendingTerminateProcess = nil }.keyboardShortcut(.cancelAction)
                Button(confirmTitle, role: .destructive) {
                    optimizer.terminate(process, force: force, includeTree: optimizer.pendingTerminateTree)
                }.disabled(!valid || optimizer.busy)
            }
        }.padding(20).frame(width: 500)
    }
}
struct SoftwareView: View {
    @ObservedObject var optimizer: Optimizer
    @AppStorage("enableMenuBarGuardian") private var enableMenuBarGuardian = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {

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
                Toggle("菜单栏监测与提醒", isOn: $enableMenuBarGuardian)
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
                                    optimizer.pendingAgent = item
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

        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 4)
        .alert(
            "确认更改自启设置",
            isPresented: Binding(
                get: { optimizer.pendingAgent != nil }, set: { if !$0 { optimizer.pendingAgent = nil } }),
            presenting: optimizer.pendingAgent
        ) { item in
            Button(item.isEnabled ? "停用" : "启用") { optimizer.toggleLaunchAgent(item) }
            Button("取消", role: .cancel) {}
        } message: { item in
            Text(item.label + (item.isEnabled ? " 将被停用，正在运行的服务可能停止。配置文件会保留。" : " 将被启用并尝试立即加载。"))
        }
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

            VStack(alignment: .leading, spacing: 8) {
                Text(optimizer.status).font(.headline)
                ProgressView(value: optimizer.progress).tint(.blue)
                Text(optimizer.detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)

                if !optimizer.lastCheckSteps.isEmpty {
                    if !optimizer.busy {
                        HStack {
                            if let scan = optimizer.cacheScan, !scan.isEmpty {
                                Button("选择过期缓存…") { optimizer.prepareCacheCleanSheet() }
                            }
                            if optimizer.snapshot.memoryPressure != .normal {
                                Button("选择退出应用…") { optimizer.prepareMemoryReleaseSheet() }
                            }
                            if !optimizer.snapshot.freezeSuspects.isEmpty || optimizer.snapshot.sustainedLoad {
                                Button("查看卡顿诊断") { optimizer.selectedTab = 1 }
                            }
                        }.controlSize(.small)
                    }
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

            HStack(spacing: 12) {
                Button {
                    optimizer.smartOptimize()
                } label: {
                    Label(optimizer.isRunning ? "正在优化…" : "智能优化", systemImage: "bolt.shield.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(optimizer.busy)
                .help("双次核验采样，自动结束卡死/异常进程，刷新 DNS 并扫描过期缓存")

                Button {
                    optimizer.optimize()
                } label: {
                    Label("一键安全体检", systemImage: "checkmark.shield")
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(optimizer.busy)
                .help("只读体检，不自动结束进程或修改系统设置")
            }

            if let report = optimizer.smartReport {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("智能优化报告", systemImage: "bolt.shield.fill")
                            .font(.headline)
                            .foregroundStyle(.blue)
                        Spacer()
                        Text("健康分 \(report.beforeHealthScore) → \(report.afterHealthScore)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.blue.opacity(0.14), in: Capsule())
                            .foregroundStyle(.blue)
                        Text("内存压力 \(report.beforeMemoryPressure.label) → \(report.afterMemoryPressure.label)")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.quaternary.opacity(0.8), in: Capsule())
                    }

                    if !report.handledProcesses.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("已处理异常进程 (\(report.handledProcesses.count))")
                                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(report.handledProcesses) { item in
                                HStack(spacing: 8) {
                                    Image(systemName: item.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                        .foregroundStyle(item.succeeded ? .green : .orange)
                                        .font(.caption)
                                    ProcessIconView(pid: item.process.pid, size: 18)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("\(item.process.displayName) (PID \(item.process.pid))")
                                            .font(.caption.weight(.medium)).lineLimit(1)
                                        Text(item.reason).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Text(item.method)
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background((item.succeeded ? Color.green : Color.orange).opacity(0.15), in: Capsule())
                                        .foregroundStyle(item.succeeded ? .green : .orange)
                                }
                            }
                        }
                    }

                    if !report.pendingPrivilegedProcesses.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(
                                "发现 \(report.pendingPrivilegedProcesses.count) 个需管理员授权的高权限卡死系统进程",
                                systemImage: "lock.shield.fill"
                            )
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                            ForEach(report.pendingPrivilegedProcesses) { candidate in
                                HStack(spacing: 8) {
                                    PolicyBadge(policy: candidate.process.terminatePolicy)
                                    Text("\(candidate.process.displayName) (PID \(candidate.process.pid))")
                                        .font(.caption.weight(.medium)).lineLimit(1)
                                    Text(candidate.reason).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                    Spacer()
                                }
                            }
                            Button {
                                optimizer.terminateSmartPrivileged()
                            } label: {
                                Label(
                                    "管理员强制结束全部异常系统进程 (\(report.pendingPrivilegedProcesses.count))",
                                    systemImage: "key.fill"
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.small)
                            .disabled(optimizer.busy)
                        }
                        .padding(10)
                        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                    }

                    if !report.zombieProcesses.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(
                                "发现 \(report.zombieProcesses.count) 个僵尸进程（需等待父进程回收）",
                                systemImage: "info.circle.fill"
                            )
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(report.zombieProcesses) { z in
                                Text("• \(z.process.displayName) (PID \(z.process.pid)) · \(z.reason)")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(14)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
            }

            HStack(spacing: 12) {
                Button {
                    optimizer.restartCacheServices()
                } label: {
                    Label("重启缓存服务", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered).disabled(optimizer.busy)

                Button {
                    optimizer.pendingQuickAction = .dns
                } label: {
                    Label("刷新 DNS", systemImage: "network").frame(maxWidth: .infinity).padding(.vertical, 6)
                }.buttonStyle(.bordered).disabled(optimizer.busy)
                Button {
                    optimizer.refreshDesktop()
                } label: {
                    Label("刷新桌面", systemImage: "macwindow")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered).disabled(optimizer.busy)

                Button {
                    optimizer.prepareMemoryReleaseSheet()
                } label: {
                    Label("选择退出应用", systemImage: "memorychip.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .disabled(optimizer.busy)
            }
            Text("仅列出占用 150 MB 及以上的普通应用，需手动选择。系统维护操作单独确认。")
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
                    .disabled(optimizer.busy)

                    Button {
                        optimizer.scanCaches()
                    } label: {
                        Label(optimizer.isScanningCaches ? "扫描中…" : "扫描", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(optimizer.busy)
                }

                if let scan = optimizer.cacheScan {
                    if scan.incomplete { Text("部分目录不可读或超过扫描上限，仅显示已确认的文件。").foregroundStyle(.orange).font(.caption) }
                    Text(
                        "发现 \(scan.bundles.count) 个目录共 \(scan.count) 项 \(scan.daysThreshold) 天前修改的普通文件，约 \(Format.bytes(scan.totalBytes))（已跳过 \(scan.skippedBundles.count) 个系统/办公关键目录）。"
                    )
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
                        .disabled(scan.isEmpty || optimizer.busy)

                        Button {
                            optimizer.cacheScan = nil
                        } label: {
                            Label("清除结果", systemImage: "xmark").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                } else {
                    Text("扫描为只读操作。清理前可按应用目录查看体积并自由勾选；会跳过已变化的文件和常见数据库文件。")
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
                    .disabled(optimizer.busy)
                }

                if let extra = optimizer.extraCleanup {
                    if extra.incomplete { Text("扫描不完整，部分目录不可读或达到扫描上限。").foregroundStyle(.orange).font(.caption) }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("14 天前旧日志 (~/Library/Logs)").font(.callout.weight(.medium))
                                Text(
                                    "\(extra.oldLogFiles.count) 个文件 · \(Format.bytes(extra.oldLogsBytes))（已保留 MacCare 日志）"
                                )
                                .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("选择日志…") {
                                optimizer.review(false)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(extra.oldLogFiles.isEmpty || optimizer.isRunning)
                        }

                        Divider()

                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("废纸篓 · 仅顶层普通文件").font(.callout.weight(.medium))
                                Text("\(extra.trashItemCount) 项 · \(Format.bytes(extra.trashBytes))")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("在访达中查看") { NSWorkspace.shared.open(ExtraCleaner.trashRoot) }.controlSize(.small)
                            Button("选择文件…") {
                                optimizer.review(true)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(.orange)
                            .disabled(extra.trashItemCount == 0 || optimizer.isRunning)
                        }

                        if !extra.devCaches.isEmpty {
                            Divider()
                            Text("开发缓存 · 仅扫描 14 天前的文件")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(extra.devCaches) { item in
                                let selected = optimizer.selectedDevCachePaths.contains(item.path)
                                HStack {
                                    Toggle(
                                        "",
                                        isOn: Binding(
                                            get: { selected },
                                            set: { on in
                                                if on {
                                                    optimizer.selectedDevCachePaths.insert(item.path)
                                                } else {
                                                    optimizer.selectedDevCachePaths.remove(item.path)
                                                }
                                            }
                                        )
                                    )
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

            HStack {
                Image(systemName: "checkmark.shield").foregroundStyle(.green)
                Text("清理前会再次检查文件身份、大小和修改时间").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("查看日志") { optimizer.showLog() }.buttonStyle(.link).font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 4)
        .alert("清理所选开发缓存？", isPresented: $optimizer.confirmCleanDev) {
            Button("清理", role: .destructive) { optimizer.cleanSelectedDevCaches() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清理已勾选的 \(optimizer.selectedDevCachePaths.count) 个开发缓存目录中已扫描且超过 14 天的文件。请先结束构建任务，后续可能需要重新生成缓存。")
        }
    }
}

// MARK: - 进程管理

struct ProcessManagerView: View {
    @ObservedObject var optimizer: Optimizer
    private func request(_ p: ProcessItem, force: Bool, tree: Bool = false) {
        optimizer.pendingForceTerminate = force
        optimizer.pendingTerminateTree = tree
        optimizer.pendingTerminateProcess = p
    }
    private func row(_ p: ProcessItem) -> some View {
        HStack(spacing: 9) {
            ProcessIconView(pid: p.pid, size: 20)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(p.displayName).lineLimit(1)
                    if p.terminatePolicy != .normal {
                        PolicyBadge(policy: p.terminatePolicy)
                    }
                    if p.isZombie {
                        Text("僵尸")
                            .font(.caption2)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.secondary.opacity(0.18), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    if p.isUninterruptible {
                        Text("U 卡死")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                Text("PID \(String(p.pid)) · 运行 \(p.elapsedText) · CPU 累计 \(p.cpuTimeText)").font(.caption)
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(p.cpuText).frame(width: 60, alignment: .trailing).foregroundStyle(
                p.isHighCPU ? Color.orange : Color.primary)
            Text(p.memoryText).frame(width: 82, alignment: .trailing).foregroundStyle(.secondary)
            Button {
                optimizer.inspectedProcess = p
            } label: {
                Image(systemName: "info.circle")
            }.buttonStyle(.borderless).help("进程详情")
            if !p.canTerminate {
                Button(p.isZombie ? "僵尸" : "受保护") {}
                    .controlSize(.small).buttonStyle(.bordered).disabled(true)
            } else if p.requiresAdminToTerminate {
                Button("授权结束") { request(p, force: true) }
                    .controlSize(.small).buttonStyle(.bordered).tint(.orange).disabled(optimizer.busy)
            } else if p.terminatePolicy == .restartableSystem {
                Button("重启") { request(p, force: false) }
                    .controlSize(.small).buttonStyle(.bordered).tint(.purple).disabled(optimizer.busy)
            } else {
                Button("退出") { request(p, force: false) }
                    .controlSize(.small).buttonStyle(.bordered).disabled(optimizer.busy)
            }
        }.monospacedDigit().padding(.vertical, 3).contentShape(Rectangle())
            .contextMenu {
                Button("查看详情") { optimizer.inspectedProcess = p }
                Button("在访达中显示") { optimizer.revealExecutable(p) }
                if p.canTerminate {
                    Divider()
                    Button(
                        p.requiresAdminToTerminate
                            ? "管理员结束 (TERM)"
                            : (p.terminatePolicy == .restartableSystem ? "重启组件 (TERM)" : "正常退出")
                    ) { request(p, force: false) }
                    Button(
                        p.requiresAdminToTerminate ? "管理员强制结束 (KILL)" : "强制结束 (KILL)",
                        role: .destructive
                    ) { request(p, force: true) }
                    if p.canTerminateTree && p.childCount > 0 {
                        Button("查看并结束进程树…", role: .destructive) { request(p, force: true, tree: true) }
                    }
                }
            }
    }
    @ViewBuilder private func groupedRow(_ group: AppGroup) -> some View {
        if group.members.count == 1 {
            row(group.root)
        } else {
            DisclosureGroup(
                isExpanded: Binding(
                    get: { optimizer.expanded.contains(group.id) },
                    set: { open in
                        if open { optimizer.expanded.insert(group.id) } else { optimizer.expanded.remove(group.id) }
                    })
            ) {
                ForEach(group.members) { p in row(p) }
            } label: {
                HStack {
                    ProcessIconView(pid: group.id, size: 22)
                    Text(group.root.displayName).fontWeight(.semibold).lineLimit(1)
                    Text("\(group.members.count) 个进程").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.1f%%", group.cpu)).monospacedDigit()
                    Text(Format.bytes(group.bytes)).monospacedDigit().foregroundStyle(.secondary).frame(
                        width: 85, alignment: .trailing)
                    Button("详情") { optimizer.inspectedProcess = group.root }.controlSize(.small).buttonStyle(.bordered)
                }.padding(.vertical, 5)
            }
        }
    }
    var body: some View {
        let suspectIDs = Set(optimizer.snapshot.freezeSuspects.map(\.process.pid))
        let terms = optimizer.processSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let sort = optimizer.processSort
        let filter = optimizer.processFilter
        let all = optimizer.snapshot.allProcesses
        let ids = Set(
            all.filter { p in
                let hit: Bool
                switch filter {
                case .all: hit = true
                case .abnormal: hit = suspectIDs.contains(p.pid)
                case .app: hit = p.kind == .app
                case .background: hit = p.kind == .background
                case .system: hit = p.kind == .system
                }
                return hit
                    && (terms.isEmpty || p.displayName.localizedCaseInsensitiveContains(terms)
                        || p.executablePath.localizedCaseInsensitiveContains(terms) || String(p.pid).contains(terms))
            }.map(\.pid))
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("显示", selection: $optimizer.grouped) {
                    Text("按应用归组").tag(true)
                    Text("独立进程").tag(false)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 190)
                Text("匹配 \(ids.count) / \(all.count)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("选择要退出的应用…") { optimizer.prepareMemoryReleaseSheet() }.disabled(optimizer.busy)
            }
            HStack(spacing: 10) {
                Picker("过滤", selection: $optimizer.processFilter) {
                    ForEach(ProcessFilter.allCases) { f in Text(f.title).tag(f) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 240)
                Picker("排序", selection: $optimizer.processSort) {
                    ForEach(ProcessSort.allCases) { s in Text(s.title).tag(s) }
                }.labelsHidden().frame(width: 112)
                TextField("搜索名称、路径或 PID", text: $optimizer.processSearchText).textFieldStyle(.roundedBorder)
            }
            if ids.isEmpty {
                Text(all.isEmpty ? "等待进程数据，请稍后刷新。" : "暂无匹配项目").foregroundStyle(.secondary).frame(
                    maxWidth: .infinity, maxHeight: .infinity)
            } else if optimizer.grouped {
                let data = ProcessOrder.groups(optimizer.groups, ids: ids, sort: sort, suspects: suspectIDs)
                List(data) { group in groupedRow(group) }.listStyle(.inset)
                Text("显示匹配项所属的完整分组。展开可查看各进程，汇总值为组内各项之和。").font(.caption).foregroundStyle(.secondary)
            } else {
                let data = ProcessOrder.rows(all.filter { ids.contains($0.pid) }, sort: sort, suspects: suspectIDs)
                List(data) { item in row(item) }.listStyle(.inset)
                Text("右键查看更多操作。用户级系统组件可重启/强杀，高权限系统进程支持管理员授权结束；内核与会话关键进程受保护。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
struct MemoryReleaseSheet: View {
    @ObservedObject var optimizer: Optimizer

    private var candidates: [ProcessItem] { optimizer.memoryList }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("选择要退出的应用").font(.title3.weight(.bold))
                    Text("仅请求正常退出，请先保存工作。列表显示采样时的占用，实际释放量可能不同。")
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
                Text(
                    "已选 \(optimizer.selectedMemoryReleasePIDs.count) 项 · 原占用 \(Format.bytes(optimizer.selectedMemoryReleaseTotalBytes))"
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            List(candidates) { item in
                let isSelected = optimizer.selectedMemoryReleasePIDs.contains(item.pid)
                let isRecent = (item.pid == optimizer.lastExternalAppPID)
                HStack(spacing: 10) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { isSelected },
                            set: { checked in
                                if checked {
                                    optimizer.selectedMemoryReleasePIDs.insert(item.pid)
                                } else {
                                    optimizer.selectedMemoryReleasePIDs.remove(item.pid)
                                }
                            }
                        )
                    )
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
                        Text("PID \(String(item.pid)) · \(item.kind.badgeText)")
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
                Text("仅删除 \(optimizer.cacheScan?.daysThreshold ?? 7) 天前修改的普通文件，会跳过已变化的文件和常见数据库文件。")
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
                Text(
                    "已选 \(optimizer.selectedCacheBundles.count) 个目录 · \(optimizer.selectedCacheFileCount) 项 · \(Format.bytes(optimizer.selectedCacheTotalBytes))"
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            List(bundles) { group in
                let isSelected = optimizer.selectedCacheBundles.contains(group.bundleName)
                HStack(spacing: 10) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { isSelected },
                            set: { checked in
                                if checked {
                                    optimizer.selectedCacheBundles.insert(group.bundleName)
                                } else {
                                    optimizer.selectedCacheBundles.remove(group.bundleName)
                                }
                            }
                        )
                    )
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
                    Text("永久删除所选 (\(Format.bytes(optimizer.selectedCacheTotalBytes)))")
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

struct FileReview: View {
    @ObservedObject var optimizer: Optimizer
    let review: ReviewList
    var body: some View {
        let marked = optimizer.markedPaths
        let size = review.files.filter { marked.contains($0.id) }.reduce(Int64(0)) { $0 + $1.bytes }
        VStack(alignment: .leading, spacing: 12) {
            Text(review.trash ? "选择废纸篓中的文件" : "选择过期日志").font(.title3.bold())
            Text(review.trash ? "仅显示顶层普通文件。保留文件夹、隐藏项和扫描后新增的文件。" : "仅列出超过 14 天的日志。扫描后发生变化的文件会被跳过。").font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("全选") { optimizer.markedPaths = Set(review.files.map(\.id)) }
                Button("取消全选") { optimizer.markedPaths = [] }
                Spacer()
                Text("已选 \(marked.count) 项 · \(Format.bytes(size))").monospacedDigit()
            }.controlSize(.small)
            List(review.files) { file in
                HStack {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { marked.contains(file.id) },
                            set: { on in
                                if on {
                                    optimizer.markedPaths.insert(file.id)
                                } else {
                                    optimizer.markedPaths.remove(file.id)
                                }
                            })
                    ).labelsHidden()
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Text(
                            file.url.deletingLastPathComponent().lastPathComponent + " · "
                                + file.modified.formatted(date: .abbreviated, time: .shortened)
                        ).font(.caption).foregroundStyle(.secondary)
                    }.help(file.url.path)
                    Spacer()
                    Text(Format.bytes(file.bytes)).monospacedDigit()
                    Button {
                        optimizer.revealPath(file.url.path)
                    } label: {
                        Image(systemName: "folder")
                    }.buttonStyle(.borderless)
                }
            }
            HStack {
                Button("取消") { optimizer.reviewedFiles = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("永久删除所选…", role: .destructive) { optimizer.deleteConfirmed = true }.disabled(
                    marked.isEmpty || optimizer.busy)
            }
        }.padding(20).frame(width: 555, height: 450)
            .alert("永久删除选中的 \(marked.count) 项？", isPresented: $optimizer.deleteConfirmed) {
                Button("永久删除", role: .destructive) { optimizer.deleteReviewed(review) }
                Button("取消", role: .cancel) {}
            } message: {
                Text("操作无法撤销，将重新核对文件身份及修改时间。")
            }
    }
}
