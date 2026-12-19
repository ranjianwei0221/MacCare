import Foundation

// MARK: - 进程模型与分级强杀策略

enum ProcessKind: String, Equatable {
    case app  // 普通前台 GUI 应用 (.regular)
    case background  // 后台应用 / 用户进程
    case system  // 系统服务 / 守护进程 / 输入法

    var badgeText: String {
        switch self {
        case .app: return "应用"
        case .background: return "后台"
        case .system: return "系统"
        }
    }
}

enum TerminatePolicy: String, Equatable {
    case forbidden  // 内核/launchd/MacCare 自身，绝对不可结束
    case normal  // 当前用户的普通应用或后台进程
    case restartableSystem  // 当前用户级系统组件/输入法/Apple XPC，只读
    case privilegedSystem  // 非当前用户（root/_coreaudiod/_windowserver 等）系统进程，只读

    var badgeText: String {
        switch self {
        case .forbidden: return "受保护"
        case .normal: return "常规"
        case .restartableSystem: return "系统·可重启"
        case .privilegedSystem: return "系统·需授权"
        }
    }

    var descriptionText: String {
        switch self {
        case .forbidden:
            return "核心系统进程、桌面会话或 MacCare 自身，绝对禁止结束。"
        case .normal:
            return "当前用户的常规应用或后台进程，优先尝试正常退出；卡死时可强制结束。"
        case .restartableSystem:
            return "当前用户级系统组件或服务，卡死时可直接结束或强制结束，系统通常会自动重建。"
        case .privilegedSystem:
            return "系统级高权限进程，卡死时可通过管理员授权结束或强制结束；受 SIP 保护的进程可能无法直接终止。"
        }
    }
}

struct ProcessItem: Identifiable, Equatable {
    let pid: Int32
    let ppid: Int32
    let uid: UInt32
    let state: String
    let name: String
    let displayName: String
    let executablePath: String
    let bundleIdentifier: String?
    let cpu: Double
    let memoryBytes: Int64
    let elapsedSeconds: TimeInterval
    let cpuTimeSeconds: TimeInterval
    let childCount: Int
    let isHighCPU: Bool
    let isHighMemory: Bool
    let kind: ProcessKind
    let terminatePolicy: TerminatePolicy
    let isSessionDestructive: Bool
    let isSafeReleaseCandidate: Bool

    var stamp: ProcessStamp? = nil
    var id: Int32 { pid }
    var requiresAdminToTerminate: Bool { terminatePolicy == .privilegedSystem }
    var canTerminate: Bool { terminatePolicy != .forbidden && !isSessionDestructive && !isZombie && stamp != nil }
    var canTerminateTree: Bool {
        (terminatePolicy == .normal || terminatePolicy == .restartableSystem)
            && !isSessionDestructive && !isZombie && stamp != nil
    }
    var isSystemProcess: Bool { kind == .system }
    var isUninterruptible: Bool { state.hasPrefix("U") }
    var isZombie: Bool { state.hasPrefix("Z") }
    var isStopped: Bool { state.hasPrefix("T") }

    var cpuText: String { String(format: "%.1f%%", cpu) }
    var memoryText: String { Format.bytes(memoryBytes) }
    var elapsedText: String { Format.duration(elapsedSeconds) }
    var cpuTimeText: String { Format.duration(cpuTimeSeconds) }

    var stateLabel: String {
        if isUninterruptible { return "不可中断等待 (\(state))" }
        if isZombie { return "僵尸进程 (\(state))" }
        if isStopped { return "已暂停 (\(state))" }
        if state.hasPrefix("R") { return "运行中 (\(state))" }
        return "休眠/正常 (\(state))"
    }
}

enum ProcessSort: String, CaseIterable, Identifiable {
    case cpu
    case memory
    case cpuTime
    case abnormal

    var id: String { rawValue }
    var title: String {
        switch self {
        case .cpu: return "按 CPU"
        case .memory: return "按内存"
        case .cpuTime: return "累计耗时"
        case .abnormal: return "异常优先"
        }
    }
}

enum ProcessFilter: String, CaseIterable, Identifiable {
    case all
    case abnormal
    case app
    case background
    case system

    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .abnormal: return "异常"
        case .app: return "应用"
        case .background: return "后台"
        case .system: return "系统"
        }
    }
}

// MARK: - 卡死诊断与系统负载模型

enum FreezeSeverity: Int, Comparable, Equatable {
    case warning = 1
    case critical = 2

    static func < (lhs: FreezeSeverity, rhs: FreezeSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var label: String {
        self == .critical ? "持续高占用" : "需关注"
    }
}

struct FreezeSuspect: Identifiable, Equatable {
    let process: ProcessItem
    let severity: FreezeSeverity
    let reasons: [String]
    let parentChainSummary: String

    var id: Int32 { process.pid }
}

struct SystemLoadInfo: Equatable {
    var load1: Double = 0
    var load5: Double = 0
    var load15: Double = 0
    var logicalCores: Int = max(1, ProcessInfo.processInfo.processorCount)
    var thermalState: ProcessInfo.ThermalState = .nominal

    var loadRatio: Double {
        load1 / Double(max(1, logicalCores))
    }

    var isOverloaded: Bool {
        loadRatio >= 1.5 || thermalState == .serious || thermalState == .critical
    }

    var thermalLabel: String {
        switch thermalState {
        case .nominal: return "正常"
        case .fair: return "微温"
        case .serious: return "发热降频"
        case .critical: return "过热严重"
        @unknown default: return "未知"
        }
    }

    static let empty = SystemLoadInfo()
}

// MARK: - 内存压力（源自 macOS 内核 kern.memorystatus_vm_pressure_level）

enum MemoryPressure: Int, Equatable {
    case normal = 1
    case warning = 2
    case critical = 4

    var label: String {
        switch self {
        case .normal: return "正常"
        case .warning: return "偏高"
        case .critical: return "危急"
        }
    }
}

struct MemorySummary: Equatable {
    var usedGB: Double = 0
    var compressedGB: Double = 0
    var swapBytes: Int64 = 0
    var pressure: MemoryPressure = .normal
}

// MARK: - 系统指标快照

struct MetricsSnapshot {
    var cpu: Double?
    var memoryUsedGB: Double = 0
    var memoryTotalGB: Double = 0
    var memoryAppGB: Double = 0
    var memoryWiredGB: Double = 0
    var memoryCompressedGB: Double = 0
    var memoryCachedGB: Double = 0
    var swapUsedBytes: Int64 = 0
    var memoryAvailableRatio: Double = 1
    var memoryPressure: MemoryPressure = .normal
    var diskFreeGB: Double = 0
    var diskTotalGB: Double = 0
    var uptimeSeconds: TimeInterval = 0
    var loadInfo: SystemLoadInfo = .empty
    var allProcesses: [ProcessItem] = []
    var processes: [ProcessItem] = []  // Top CPU
    var memoryProcesses: [ProcessItem] = []  // Top 物理内存
    var freezeSuspects: [FreezeSuspect] = []
    var ppidFanOuts: [(parent: ProcessItem?, ppid: Int32, childCount: Int)] = []
    var kernelTaskHint: String?
    var totalProcessCount: Int = 0
    var processesAvailable: Bool = true
    var processDate: Date?
    var sustainedLoad = false
    var sampledAt: Date = Date()
    var collectDuration: TimeInterval = 0

    static let empty = MetricsSnapshot()
}

// MARK: - 健康度评估

struct HealthAssessment {
    let score: Int
    let label: String
    let recommendation: String
    let isCritical: Bool

    static let initial = HealthAssessment(
        score: 100,
        label: "读取中…",
        recommendation: "正在采集系统指标…",
        isCritical: false
    )
}

enum Health {
    static func evaluate(_ m: MetricsSnapshot) -> HealthAssessment {
        var score = 100
        let cpu = m.cpu ?? 0
        if cpu > 85 { score -= 30 } else if cpu > 65 { score -= 15 } else if cpu > 45 { score -= 6 }

        switch m.memoryPressure {
        case .critical:
            score -= 32
        case .warning:
            score -= 16
        case .normal:
            if m.memoryAvailableRatio < 0.15 { score -= 8 }
        }

        if m.swapUsedBytes >= 4 * 1_073_741_824 {
            score -= 8
        }

        if m.diskFreeGB >= 0 && m.diskFreeGB < 10 {
            score -= 25
        } else if m.diskFreeGB >= 0 && m.diskFreeGB < 25 {
            score -= 10
        }

        if m.loadInfo.loadRatio >= 2.5 { score -= 18 } else if m.loadInfo.loadRatio >= 1.5 { score -= 10 }

        switch m.loadInfo.thermalState {
        case .critical: score -= 16
        case .serious: score -= 8
        default: break
        }

        let criticalSuspects = m.freezeSuspects.filter { $0.severity == .critical }
        if !criticalSuspects.isEmpty {
            score -= min(20, criticalSuspects.count * 10)
        } else if !m.freezeSuspects.isEmpty {
            score -= 5
        }

        if !criticalSuspects.isEmpty || m.memoryPressure == .critical || m.loadInfo.thermalState == .critical {
            score = min(score, 59)
        } else if !m.freezeSuspects.isEmpty || m.sustainedLoad || m.memoryPressure == .warning
            || (m.diskFreeGB >= 0 && m.diskFreeGB < 25) || m.loadInfo.isOverloaded || cpu > 65
        {
            score = min(score, 79)
        }
        let finalScore = max(0, min(100, score))
        let label = finalScore >= 80 ? "状态良好" : (finalScore >= 60 ? "需要关注" : "建议检查")
        var advice = "当前负载平稳，暂时无需操作。"
        if m.loadInfo.thermalState == .critical || m.loadInfo.thermalState == .serious {
            advice = "设备温度偏高，建议暂停高负载任务并保持通风。"
        } else if m.memoryPressure != .normal {
            advice = "内存压力\(m.memoryPressure.label)，请先保存工作，再退出暂时不用的应用。"
        } else if let suspect = m.freezeSuspects.first {
            advice = "\(suspect.process.displayName) 持续出现\(suspect.reasons.first ?? "较高占用")，请确认任务是否仍在进行。"
        } else if m.sustainedLoad || m.loadInfo.isOverloaded || cpu > 65 {
            advice = "系统较忙。若正在编译或导出，请等待任务完成，持续卡顿可查看诊断。"
        } else if m.diskFreeGB >= 0 && m.diskFreeGB < 25 {
            advice = "磁盘可用空间不足 25 GB，可扫描过期缓存并选择清理。"
        } else if finalScore < 80 {
            advice = "多项资源占用偏高，请查看趋势，并检查近期运行的任务。"
        } else if !m.processesAvailable {
            advice = "进程数据暂不可用，当前评分仅依据系统指标。"
        }

        return HealthAssessment(
            score: finalScore,
            label: label,
            recommendation: advice,
            isCritical: finalScore < 60
        )
    }
}

// MARK: - 设备档案

struct SystemProfile {
    var model: String = "读取中…"
    var chip: String = "读取中…"
    var osVersion: String = "读取中…"
    var battery: String = "读取中…"
    var batteryHealth: String = "读取中…"
    var softwareStatus: String = "未检查（点下方按钮）"
    var appCount: String = "读取中…"

    static let placeholder = SystemProfile()
}

// MARK: - 系统组件急救动作

struct SystemQuickAction: Identifiable {
    enum Kind: String, CaseIterable {
        case finder
        case dock
        case menuBar
        case inputMethods
        case icloud
        case audio
        case bluetooth
        case spotlight, dns, cache, desktop
    }

    let kind: Kind
    let title: String
    let subtitle: String
    let icon: String
    let requiresAdmin: Bool

    var id: String { kind.rawValue }

    static let dns = Self(kind: .dns, title: "刷新 DNS 缓存", subtitle: "仅用于网络解析异常", icon: "network", requiresAdmin: false)
    static let desktop = Self(
        kind: .desktop, title: "刷新桌面", subtitle: "将请求重启访达与程序坞", icon: "macwindow", requiresAdmin: false)
    static let cache = Self(
        kind: .cache, title: "重启缓存服务", subtitle: "将请求重启用户偏好和文件列表服务", icon: "arrow.clockwise", requiresAdmin: false)
    static let all: [SystemQuickAction] = [
        SystemQuickAction(
            kind: .finder, title: "重启访达 (Finder)", subtitle: "桌面无响应、文件夹卡转圈", icon: "macwindow", requiresAdmin: false),
        SystemQuickAction(
            kind: .dock, title: "重启程序坞 (Dock)", subtitle: "调度中心/切换窗口卡死", icon: "dock.rectangle", requiresAdmin: false),
        SystemQuickAction(
            kind: .menuBar, title: "重启菜单栏与控制中心", subtitle: "顶部状态栏卡死或图标消失", icon: "menubar.rectangle",
            requiresAdmin: false),
        SystemQuickAction(
            kind: .inputMethods, title: "重启输入法", subtitle: "中英文无法切换、候选框卡住", icon: "character.cursor.ibeam",
            requiresAdmin: false),
        SystemQuickAction(
            kind: .icloud, title: "重启 iCloud 同步", subtitle: "bird / cloudd 长期占满 CPU", icon: "icloud",
            requiresAdmin: false),
        SystemQuickAction(
            kind: .audio, title: "重启音频服务", subtitle: "系统无声音、蓝牙耳机卡顿", icon: "speaker.wave.2.fill", requiresAdmin: true),
        SystemQuickAction(
            kind: .bluetooth, title: "重启蓝牙守护进程", subtitle: "键鼠断连、蓝牙无响应", icon: "antenna.radiowaves.left.and.right",
            requiresAdmin: true),
        SystemQuickAction(
            kind: .spotlight, title: "重启 Spotlight 索引", subtitle: "mds_stores 持续读取磁盘", icon: "magnifyingglass",
            requiresAdmin: true),
    ]
}

// MARK: - 缓存扫描与深度清理模型

struct CacheFile: Identifiable {
    let url: URL
    let bytes: Int64
    let modified: Date
    let identity: FileStamp
    let cutoff: Date

    var id: String { url.path }
}

struct CacheBundleGroup: Identifiable {
    let bundleName: String
    let files: [CacheFile]
    let totalBytes: Int64

    var id: String { bundleName }
    var fileCount: Int { files.count }
}

struct CacheScanResult {
    var bundles: [CacheBundleGroup] = []
    var incomplete = false
    var scannedCount: Int = 0
    var skippedBundles: [String] = []
    var daysThreshold: Int = 7
    var duration: TimeInterval = 0
    var scanDate = Date()

    var totalBytes: Int64 { bundles.reduce(0) { $0 + $1.totalBytes } }
    var count: Int { bundles.reduce(0) { $0 + $1.fileCount } }
    var isEmpty: Bool { bundles.isEmpty }
}

struct CleanResult {
    let removed: Int
    let reclaimedBytes: Int64
    let failed: Int
    let cleanedBundleCount: Int
    var skipped = 0
    var message: String {
        "删除 \(removed) 项 · 文件大小 \(Format.bytes(reclaimedBytes)) · 已变化或跳过 \(skipped) 项 · 失败 \(failed) 项"
    }
}

struct CleanupItem: Identifiable {
    let files: [CacheFile]
    let id: String
    let title: String
    let path: String
    let itemCount: Int
    let totalBytes: Int64
}

struct ExtraCleanupScanResult {
    var incomplete = false
    var oldLogFiles: [CacheFile] = []
    var oldLogsBytes: Int64 = 0
    var devCaches: [CleanupItem] = []
    var trashFiles: [CacheFile] = []
    var trashItemCount: Int = 0
    var trashBytes: Int64 = 0
    var scannedAt: Date = Date()
}

// MARK: - 用户开机自启项 (LaunchAgents)

struct LaunchAgentItem: Identifiable, Equatable {
    let label: String
    let plistPath: String
    let programSummary: String
    let pid: Int32?
    let lastExitStatus: Int32?
    let isEnabled: Bool
    let isAbnormalExit: Bool

    var id: String { plistPath }
    var fileName: String { (plistPath as NSString).lastPathComponent }
}

// MARK: - 一键检查步骤结果

struct CheckStepResult: Identifiable {
    let id = UUID()
    let title: String
    let summary: String
    let ok: Bool
}

// MARK: - 格式化工具

enum Format {
    static func bytes(_ bytes: Int64) -> String {
        if bytes >= 1_073_741_824 { return String(format: "%.2f GB", Double(bytes) / 1_073_741_824) }
        if bytes >= 1_048_576 { return String(format: "%.1f MB", Double(bytes) / 1_048_576) }
        if bytes >= 1024 { return String(format: "%.0f KB", Double(bytes) / 1024) }
        return "\(max(0, bytes)) B"
    }

    static func uptime(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let minutes = (total % 3600) / 60
        return days > 0 ? "\(days) 天 \(hours) 小时" : "\(hours) 小时 \(minutes) 分"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        if total < 60 { return "\(total) 秒" }
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let minutes = (total % 3600) / 60
        if days > 0 { return "\(days) 天 \(hours) 小时" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
        let secs = total % 60
        return "\(minutes) 分 \(secs) 秒"
    }

    static func time(_ date: Date) -> String {
        DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .medium)
    }
}

struct ReviewList: Identifiable {
    let id = UUID()
    let trash: Bool
    let files: [CacheFile]
}
