import AppKit
import Darwin
import Foundation

// MARK: - 线程安全日志（支持按大小轮转）

final class Logger {
    static let shared = Logger()

    private let queue = DispatchQueue(label: "local.mac-care.log", qos: .utility)
    private let formatter = ISO8601DateFormatter()
    private let maxBytes: Int64 = 1024 * 1024
    let fileURL: URL

    init() {
        fileURL = SafeFiles.home
            .appendingPathComponent("Library/Logs/MacCare5.log")
    }

    func log(_ message: String) {
        let now = Date()
        queue.async {
            let line = "[\(self.formatter.string(from: now))] \(message)\n"
            let fm = FileManager.default
            try? fm.createDirectory(at: self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            if let attributes = try? fm.attributesOfItem(atPath: self.fileURL.path),
                let size = attributes[.size] as? NSNumber, size.int64Value > self.maxBytes
            {
                let rotated = self.fileURL.appendingPathExtension("1")
                try? fm.removeItem(at: rotated)
                try? fm.moveItem(at: self.fileURL, to: rotated)
            }

            guard let data = line.data(using: .utf8) else { return }
            if fm.fileExists(atPath: self.fileURL.path),
                let handle = try? FileHandle(forWritingTo: self.fileURL)
            {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            } else {
                try? data.write(to: self.fileURL)
            }
        }
    }
}

enum LaunchAgentControl {
    private static let agentsDirPath: String =
        FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents").path + "/"

    static func setEnabled(_ item: LaunchAgentItem, enabled: Bool) -> (text: String, ok: Bool) {
        guard item.plistPath.hasPrefix(agentsDirPath),
            item.plistPath.hasSuffix(".plist"),
            FileManager.default.fileExists(atPath: item.plistPath),
            !item.label.isEmpty
        else {
            return ("路径或标签无效，仅支持管理 ~/Library/LaunchAgents 下的配置", false)
        }

        let domain = "gui/\(getuid())"
        let serviceTarget = "\(domain)/\(item.label)"

        if enabled {
            let enableRes = Command.run("/bin/launchctl", ["enable", serviceTarget], timeout: 5)
            let bootRes = Command.run("/bin/launchctl", ["bootstrap", domain, item.plistPath], timeout: 5)
            if bootRes.succeeded || enableRes.succeeded {
                Logger.shared.log("启用 LaunchAgent：\(item.label)")
                return ("已启用并尝试加载 \(item.label)", true)
            }
            return ("启用失败：\(bootRes.output.trimmingCharacters(in: .whitespacesAndNewlines))", false)
        } else {
            _ = Command.run("/bin/launchctl", ["bootout", domain, item.plistPath], timeout: 5)
            let disableRes = Command.run("/bin/launchctl", ["disable", serviceTarget], timeout: 5)
            if disableRes.succeeded {
                Logger.shared.log("禁用 LaunchAgent：\(item.label)")
                return ("已停用 \(item.label)（保留配置文件，可随时恢复）", true)
            }
            return ("停用失败：\(disableRes.output.trimmingCharacters(in: .whitespacesAndNewlines))", false)
        }
    }
}

// MARK: - 维护动作、分级强杀与卡死急救

enum Maintenance {
    static func flushDNS() -> (text: String, ok: Bool) {
        let local = Command.run("/usr/bin/dscacheutil", ["-flushcache"], timeout: 5)
        let responder = Command.run("/usr/bin/killall", ["-HUP", "mDNSResponder"], timeout: 5)
        if local.succeeded && responder.succeeded {
            return ("DNS 缓存已完整刷新", true)
        }
        return (local.succeeded ? "已刷新本地解析缓存，未确认系统服务刷新。" : "未能验证 DNS 刷新，请稍后重试。", local.succeeded)
    }

    static func isProcessAlive(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// BFS 查找某进程的所有后代 PID（防环路，返回自底向上的顺序，不含 <= 1 与自身）。
    static func descendantPIDs(of rootPID: Int32, in allProcesses: [ProcessItem]) -> [Int32] {
        guard rootPID > 1 else { return [] }
        var childrenMap: [Int32: [Int32]] = [:]
        for p in allProcesses where p.pid > 1 && p.pid != getpid() {
            childrenMap[p.ppid, default: []].append(p.pid)
        }

        var layers: [[Int32]] = []
        var visited: Set<Int32> = [rootPID]
        var frontier: [Int32] = childrenMap[rootPID] ?? []

        while !frontier.isEmpty {
            var currentLayer: [Int32] = []
            var nextFrontier: [Int32] = []
            for pid in frontier where !visited.contains(pid) && pid > 1 && pid != getpid() {
                visited.insert(pid)
                currentLayer.append(pid)
                if let grandchildren = childrenMap[pid] {
                    nextFrontier.append(contentsOf: grandchildren)
                }
            }
            if !currentLayer.isEmpty {
                layers.append(currentLayer)
            }
            frontier = nextFrontier
        }

        return layers.reversed().flatMap { $0 }
    }
    // MARK: 诊断快照导出

    static func buildDiagnosticReportMarkdown(snapshot: MetricsSnapshot, profile: SystemProfile) -> String {
        var lines: [String] = []
        let nowText = ISO8601DateFormatter().string(from: snapshot.sampledAt)
        lines.append("# Mac Care 系统诊断快照")
        lines.append("")
        lines.append("- **采样时间**: \(nowText)")
        lines.append("- **进程采样** · " + (snapshot.processDate.map { ISO8601DateFormatter().string(from: $0) } ?? "暂不可用"))
        lines.append("- **设备型号**: \(profile.model) · \(profile.chip)")
        lines.append("- **系统版本**: \(profile.osVersion)")
        lines.append("- **运行时间**: \(Format.uptime(snapshot.uptimeSeconds))")
        lines.append("- **CPU 总占用**: \(snapshot.cpu.map { String(format: "%.1f%%", $0) } ?? "未知")")
        lines.append(
            "- **系统负载 (1m/5m/15m)**: \(String(format: "%.2f / %.2f / %.2f", snapshot.loadInfo.load1, snapshot.loadInfo.load5, snapshot.loadInfo.load15))（逻辑核心 \(snapshot.loadInfo.logicalCores) 核，温控：\(snapshot.loadInfo.thermalLabel)）"
        )
        lines.append(
            "- **内存使用**: \(String(format: "%.2f / %.0f GB", snapshot.memoryUsedGB, snapshot.memoryTotalGB))（应用 \(String(format: "%.2f", snapshot.memoryAppGB)) GB · 联动 \(String(format: "%.2f", snapshot.memoryWiredGB)) GB · 压缩 \(String(format: "%.2f", snapshot.memoryCompressedGB)) GB · 交换 \(Format.bytes(snapshot.swapUsedBytes)) · 压力：\(snapshot.memoryPressure.label)）"
        )
        lines.append(
            "- **磁盘可用**: \(snapshot.diskFreeGB >= 0 ? String(format: "%.1f / %.1f GB", snapshot.diskFreeGB, snapshot.diskTotalGB) : "未知")"
        )
        lines.append("")

        if let hint = snapshot.kernelTaskHint {
            lines.append("> **诊断提示**: \(hint)")
            lines.append("")
        }

        lines.append("## 持续高占用 / 异常进程 (\(snapshot.freezeSuspects.count))")
        if snapshot.freezeSuspects.isEmpty {
            lines.append("未发现持续异常，判断需连续采样。")
        } else {
            lines.append("| PID | 名称 | 分类/权限 | CPU | 内存 | 累计耗时 | 运行时长 | 状态 | 异常原因 | 父进程链 |")
            lines.append("|---:|---|---|---:|---:|---:|---:|---|---|---|")
            for s in snapshot.freezeSuspects {
                let p = s.process
                lines.append(
                    "| \(p.pid) | \(p.displayName) | \(p.terminatePolicy.badgeText) | \(p.cpuText) | \(p.memoryText) | \(p.cpuTimeText) | \(p.elapsedText) | \(p.state) | \(s.reasons.joined(separator: "；")) | \(s.parentChainSummary) |"
                )
            }
        }
        lines.append("")

        lines.append("## 子进程扇出排行 (PPID Fan-out >= 5)")
        if snapshot.ppidFanOuts.isEmpty {
            lines.append("未发现异常子进程扇出。")
        } else {
            for item in snapshot.ppidFanOuts {
                let name = item.parent?.displayName ?? "未知父进程"
                lines.append("- **\(name)** (PID \(item.ppid)): \(item.childCount) 个子进程")
            }
        }
        lines.append("")

        lines.append("## CPU 占用 Top 15")
        lines.append("| PID | 名称 | 权限层级 | CPU | 内存 | 状态 | 路径 |")
        lines.append("|---:|---|---|---:|---:|---|---|")
        for p in snapshot.processes.prefix(15) {
            lines.append(
                "| \(p.pid) | \(p.displayName) | \(p.terminatePolicy.badgeText) | \(p.cpuText) | \(p.memoryText) | \(p.state) | `\(p.executablePath)` |"
            )
        }
        lines.append("")

        lines.append("## 内存占用 Top 15")
        lines.append("| PID | 名称 | 权限层级 | 内存 | CPU | 状态 | 路径 |")
        lines.append("|---:|---|---|---:|---:|---|---|")
        for p in snapshot.memoryProcesses.prefix(15) {
            lines.append(
                "| \(p.pid) | \(p.displayName) | \(p.terminatePolicy.badgeText) | \(p.memoryText) | \(p.cpuText) | \(p.state) | `\(p.executablePath)` |"
            )
        }

        return lines.joined(separator: "\n") + "\n"
    }

    static func exportDiagnosticReport(
        snapshot: MetricsSnapshot,
        profile: SystemProfile,
        directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
    ) -> URL? {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "MacCare5-诊断报告-\(df.string(from: Date())).md"
        let targetURL = directory.appendingPathComponent(filename)
        let content = buildDiagnosticReportMarkdown(snapshot: snapshot, profile: profile)
        do {
            try content.write(to: targetURL, atomically: true, encoding: .utf8)
            Logger.shared.log("已导出诊断报告：\(targetURL.path)")
            return targetURL
        } catch {
            Logger.shared.log("导出诊断报告失败：\(error.localizedDescription)")
            return nil
        }
    }
}
