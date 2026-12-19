import AppKit
import Darwin
import Foundation

// MARK: - 智能优化模型

enum AbnormalCategory: String, Equatable {
    case uninterruptibleHang
    case sustainedSuspect
    case runawayCPU
    case criticalMemoryHog
    case zombieProcess

    var sortRank: Int {
        switch self {
        case .uninterruptibleHang: return 0
        case .sustainedSuspect: return 1
        case .runawayCPU: return 2
        case .criticalMemoryHog: return 3
        case .zombieProcess: return 4
        }
    }

    var label: String {
        switch self {
        case .uninterruptibleHang: return "不可中断卡死"
        case .sustainedSuspect: return "持续异常"
        case .runawayCPU: return "CPU 失控"
        case .criticalMemoryHog: return "严重内存占用"
        case .zombieProcess: return "僵尸进程"
        }
    }
}

struct AbnormalCandidate: Identifiable, Equatable {
    let process: ProcessItem
    let category: AbnormalCategory
    let reason: String
    let canAutoTerminate: Bool
    let requiresAdmin: Bool

    var id: Int32 { process.pid }
}

struct SmartProcessActionResult: Identifiable, Equatable {
    let id: Int32
    let process: ProcessItem
    let reason: String
    let method: String
    let succeeded: Bool
    let detail: String
}

struct SmartOptimizeReport {
    let executedAt: Date
    let beforeHealthScore: Int
    var afterHealthScore: Int
    let beforeCPU: Double?
    var afterCPU: Double?
    let beforeMemoryPressure: MemoryPressure
    var afterMemoryPressure: MemoryPressure
    var handledProcesses: [SmartProcessActionResult]
    var pendingPrivilegedProcesses: [AbnormalCandidate]
    var zombieProcesses: [AbnormalCandidate]
    let dnsFlushed: Bool
    let dnsMessage: String
    let cacheScan: CacheScanResult
    var steps: [CheckStepResult]

    var summary: String {
        let exited = handledProcesses.filter(\.succeeded).count
        let failed = handledProcesses.count - exited
        var parts: [String] = []
        if handledProcesses.isEmpty && pendingPrivilegedProcesses.isEmpty && zombieProcesses.isEmpty {
            parts.append("未发现卡死或持续异常进程")
        } else {
            if !handledProcesses.isEmpty {
                parts.append("已自动处理 \(exited)/\(handledProcesses.count) 个异常进程")
                if failed > 0 { parts.append("\(failed) 个未完全退出") }
            }
            if !pendingPrivilegedProcesses.isEmpty {
                parts.append("\(pendingPrivilegedProcesses.count) 个高权限系统进程需管理员授权结束")
            }
            if !zombieProcesses.isEmpty {
                parts.append("\(zombieProcesses.count) 个僵尸进程等待父进程回收")
            }
        }
        parts.append(dnsFlushed ? "DNS 已刷新" : "DNS 未确认")
        parts.append("可清理缓存 \(Format.bytes(cacheScan.totalBytes))")
        parts.append("健康分 \(beforeHealthScore) → \(afterHealthScore)")
        return parts.joined(separator: " · ")
    }
}

// MARK: - 智能优化引擎

enum SmartOptimizer {
    static func detectAbnormal(
        sample1: MetricsSnapshot,
        sample2: MetricsSnapshot,
        frontmostPID: Int32 = -1,
        currentPID: Int32 = SystemProbe.currentPID
    ) -> [AbnormalCandidate] {
        let map1 = Dictionary(sample1.allProcesses.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let suspectsByPID = Dictionary(
            sample2.freezeSuspects.map { ($0.process.pid, $0) }, uniquingKeysWith: { a, _ in a })

        var candidates: [AbnormalCandidate] = []
        var seen = Set<Int32>()

        for p2 in sample2.allProcesses {
            guard p2.terminatePolicy != .forbidden,
                !p2.isSessionDestructive,
                p2.pid > 1,
                p2.pid != currentPID,
                !seen.contains(p2.pid)
            else { continue }

            let matchedP1: ProcessItem? = {
                guard let prev = map1[p2.pid],
                    prev.executablePath == p2.executablePath,
                    prev.stamp == p2.stamp
                else { return nil }
                return prev
            }()

            let suspect = suspectsByPID[p2.pid]

            // 1. 僵尸进程：无法 kill，仅提示父进程回收
            if p2.isZombie && ((matchedP1?.isZombie ?? false) || suspect != nil) {
                seen.insert(p2.pid)
                candidates.append(
                    AbnormalCandidate(
                        process: p2,
                        category: .zombieProcess,
                        reason: "僵尸进程 (Z)，等待父进程 PID \(p2.ppid) 回收",
                        canAutoTerminate: false,
                        requiresAdmin: false
                    ))
                continue
            }

            let canAuto =
                (p2.terminatePolicy == .normal || p2.terminatePolicy == .restartableSystem) && p2.canTerminate
            let needsAdmin = (p2.terminatePolicy == .privilegedSystem) && p2.canTerminate

            // 2. 不可中断 I/O 卡死（连续两次采样均为 U 状态且运行 >= 15 秒）
            if p2.isUninterruptible, let p1 = matchedP1, p1.isUninterruptible, p2.elapsedSeconds >= 15 {
                seen.insert(p2.pid)
                candidates.append(
                    AbnormalCandidate(
                        process: p2,
                        category: .uninterruptibleHang,
                        reason: "连续处于不可中断等待 (U) · 已运行 \(p2.elapsedText)",
                        canAutoTerminate: canAuto,
                        requiresAdmin: needsAdmin
                    ))
                continue
            }

            // 3. Monitor 确认的持续异常（避免在非危急状态下自动关闭当前前台应用的仅内存提醒）
            if let s = suspect {
                let isMemoryOnly = s.reasons.allSatisfy { $0.contains("内存压力") }
                let skipFrontmostMemOnly =
                    isMemoryOnly && p2.kind == .app && p2.pid == frontmostPID && sample2.memoryPressure != .critical
                if !skipFrontmostMemOnly {
                    seen.insert(p2.pid)
                    candidates.append(
                        AbnormalCandidate(
                            process: p2,
                            category: .sustainedSuspect,
                            reason: s.reasons.joined(separator: "；"),
                            canAutoTerminate: canAuto,
                            requiresAdmin: needsAdmin
                        ))
                    continue
                }
            }

            // 4. 双次采样均持续 CPU 失控
            if let p1 = matchedP1 {
                let isApp = (p2.kind == .app)
                let cpuThreshold = isApp ? 120.0 : 90.0
                let minElapsed: TimeInterval = isApp ? 15 : 10
                if p2.cpu >= cpuThreshold && p1.cpu >= cpuThreshold && p2.elapsedSeconds >= minElapsed {
                    seen.insert(p2.pid)
                    candidates.append(
                        AbnormalCandidate(
                            process: p2,
                            category: .runawayCPU,
                            reason: String(format: "持续高 CPU 占用 %.0f%% → %.0f%%", p1.cpu, p2.cpu),
                            canAutoTerminate: canAuto,
                            requiresAdmin: needsAdmin
                        ))
                    continue
                }

                // 5. 内存压力危急时的超大后台常规进程
                if sample2.memoryPressure == .critical
                    && p2.kind == .background
                    && p2.terminatePolicy == .normal
                    && p2.memoryBytes >= 1_500_000_000
                    && p1.memoryBytes >= 1_500_000_000
                {
                    seen.insert(p2.pid)
                    candidates.append(
                        AbnormalCandidate(
                            process: p2,
                            category: .criticalMemoryHog,
                            reason: "内存压力危急时后台占用 \(p2.memoryText)",
                            canAutoTerminate: canAuto,
                            requiresAdmin: needsAdmin
                        ))
                    continue
                }
            }
        }

        return candidates.sorted { a, b in
            if a.category.sortRank != b.category.sortRank {
                return a.category.sortRank < b.category.sortRank
            }
            if a.process.cpu != b.process.cpu {
                return a.process.cpu > b.process.cpu
            }
            return a.process.memoryBytes > b.process.memoryBytes
        }
    }

    static func executeAutoTerminate(_ candidates: [AbnormalCandidate]) -> [SmartProcessActionResult] {
        var results: [SmartProcessActionResult] = []
        let targets = candidates.filter(\.canAutoTerminate)

        for candidate in targets {
            let p = candidate.process
            guard Maintenance.matches(p) else {
                let alive =
                    Maintenance.isProcessAlive(pid: p.pid)
                    && (ProcessStamp.read(p.pid).map { $0 == p.stamp } ?? false)
                let msg = alive ? "进程身份已变化，出于安全跳过" : "进程已自行退出"
                results.append(
                    SmartProcessActionResult(
                        id: p.pid,
                        process: p,
                        reason: candidate.reason,
                        method: alive ? "已跳过" : "已退出",
                        succeeded: !alive,
                        detail: msg
                    ))
                continue
            }

            var sent = false
            if p.kind == .app {
                if let app = NSRunningApplication(processIdentifier: p.pid),
                    app.activationPolicy == .regular,
                    Maintenance.matches(p)
                {
                    sent = app.terminate()
                }
                if !sent && Maintenance.matches(p) {
                    sent = (Darwin.kill(p.pid, SIGTERM) == 0)
                }
            } else {
                sent = (Darwin.kill(p.pid, SIGTERM) == 0)
            }

            if !sent {
                let res = SmartProcessActionResult(
                    id: p.pid,
                    process: p,
                    reason: candidate.reason,
                    method: "发送退出信号失败",
                    succeeded: false,
                    detail: "无法向进程发送退出信号（可能权限不足或已变化）"
                )
                Logger.shared.log("智能优化 · 失败 · \(p.displayName)(\(p.pid)) · \(res.detail)")
                results.append(res)
                continue
            }

            Thread.sleep(forTimeInterval: 0.9)
            let exitedGracefully =
                !Maintenance.isProcessAlive(pid: p.pid)
                || (ProcessStamp.read(p.pid).map { $0 != p.stamp } ?? false)

            if exitedGracefully {
                let method =
                    p.terminatePolicy == .restartableSystem ? "系统组件已自动重启" : "已自动正常退出"
                let res = SmartProcessActionResult(
                    id: p.pid,
                    process: p,
                    reason: candidate.reason,
                    method: method,
                    succeeded: true,
                    detail: "\(p.displayName) (PID \(p.pid)) 已退出"
                )
                Logger.shared.log("智能优化 · \(method) · \(p.displayName)(\(p.pid)) · \(candidate.reason)")
                results.append(res)
                continue
            }

            var killed = false
            if Maintenance.matches(p) {
                killed = (Darwin.kill(p.pid, SIGKILL) == 0)
                if killed {
                    Thread.sleep(forTimeInterval: 0.5)
                }
            }

            let exitedAfterKill =
                !Maintenance.isProcessAlive(pid: p.pid)
                || (ProcessStamp.read(p.pid).map { $0 != p.stamp } ?? false)

            let res: SmartProcessActionResult
            if exitedAfterKill {
                let method =
                    p.terminatePolicy == .restartableSystem
                    ? "系统组件已自动重启" : "卡死无响应，已自动强制结束"
                res = SmartProcessActionResult(
                    id: p.pid,
                    process: p,
                    reason: candidate.reason,
                    method: method,
                    succeeded: true,
                    detail: "正常退出超时，已升级 SIGKILL 结束 \(p.displayName) (PID \(p.pid))"
                )
            } else if p.isUninterruptible {
                res = SmartProcessActionResult(
                    id: p.pid,
                    process: p,
                    reason: candidate.reason,
                    method: "处于不可中断等待 (U)，已发送信号",
                    succeeded: false,
                    detail: "已发送 SIGTERM/SIGKILL，需等待内核 I/O 解除后自动终止"
                )
            } else {
                res = SmartProcessActionResult(
                    id: p.pid,
                    process: p,
                    reason: candidate.reason,
                    method: "未能确认退出",
                    succeeded: false,
                    detail: "已尝试正常退出与 SIGKILL，请刷新后人工核查"
                )
            }
            Logger.shared.log("智能优化 · \(res.method) · \(p.displayName)(\(p.pid)) · \(candidate.reason)")
            results.append(res)
        }

        return results
    }
}
