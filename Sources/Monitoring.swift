import Darwin
import Foundation

struct ProcessStamp: Equatable, Hashable {
    let uid: UInt32
    let start: UInt64
    static func read(_ pid: Int32) -> Self? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size {
            return Self(uid: info.pbi_uid, start: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
        }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var kinfo = kinfo_proc()
        var ksize = MemoryLayout<kinfo_proc>.stride
        let res = sysctl(&mib, UInt32(mib.count), &kinfo, &ksize, nil, 0)
        guard res == 0, ksize > 0 else { return nil }
        let tv = kinfo.kp_proc.p_un.__p_starttime
        guard tv.tv_sec >= 0, tv.tv_usec >= 0 else { return nil }
        let uid = kinfo.kp_eproc.e_ucred.cr_uid
        let start = UInt64(tv.tv_sec) * 1_000_000 + UInt64(tv.tv_usec)
        return Self(uid: uid, start: start)
    }
}

final class DiskCache {
    private var saved: (freeBytes: Int64, totalBytes: Int64)?
    private var measured: TimeInterval = -100
    func read(
        force: Bool = false, now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        measure: () -> (freeBytes: Int64, totalBytes: Int64)
    ) -> (freeBytes: Int64, totalBytes: Int64) {
        if !force, let saved, now >= measured, now - measured < 60 { return saved }
        let new = measure()
        saved = new
        measured = now
        return new
    }
}

struct Trend: Identifiable {
    var id: Date { time }
    let time: Date
    let cpu: Double
    let memory: Double
    let load: Double
}

struct Monitor {
    private struct Evidence {
        var first: Date
        var last: Date
        var count: Int
        mutating func observe(at now: Date) -> Bool {
            let gap = now.timeIntervalSince(last)
            if gap > 35 || gap < 0 {
                self = Self(first: now, last: now, count: 1)
            } else if gap >= 4 {
                count += 1
                last = now
            }
            return count >= 3 && last.timeIntervalSince(first) >= 10
        }
    }
    private struct Key: Hashable {
        let pid: Int32
        let stamp: ProcessStamp?
        let path: String
        let reason: String
    }
    private var streaks: [Key: Evidence] = [:]
    private var previous: [Int32: (ProcessStamp?, Int, Date)] = [:]
    private var overload: Evidence?
    private(set) var alert = false
    private(set) var history: [Trend] = []

    mutating func record(_ m: inout MetricsSnapshot, processes: Bool) {
        let now = m.sampledAt
        let busy = m.loadInfo.isOverloaded || (m.cpu ?? 0) >= 85 || m.memoryPressure == .critical
        if busy {
            if overload == nil { overload = Evidence(first: now, last: now, count: 1) }
            alert = overload!.observe(at: now)
        } else {
            overload = nil
            alert = false
        }
        history.removeAll { now.timeIntervalSince($0.time) > 1800 || $0.time > now }
        if let cpu = m.cpu, m.memoryTotalGB > 0 {
            if let last = history.last, now.timeIntervalSince(last.time) < 2 { history.removeLast() }
            history.append(Trend(time: now, cpu: cpu, memory: m.memoryUsedGB, load: m.loadInfo.load1))
        }
        if processes {
            var next: [Key: Evidence] = [:]
            var suspects: [FreezeSuspect] = []
            let all = Dictionary(m.allProcesses.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
            var counts: [Int32: (ProcessStamp?, Int, Date)] = [:]
            for p in m.allProcesses where p.terminatePolicy != .forbidden && !p.isSessionDestructive {
                var reasons: [String] = []
                var serious = false
                func sustained(_ kind: String, _ condition: Bool) -> Bool {
                    guard condition else { return false }
                    let key = Key(pid: p.pid, stamp: p.stamp, path: p.executablePath, reason: kind)
                    var e = streaks[key] ?? Evidence(first: now, last: now, count: 1)
                    let confirmed = e.observe(at: now)
                    next[key] = e
                    return confirmed
                }
                if sustained("io", p.isUninterruptible) {
                    reasons.append("持续等待 I/O")
                    serious = busy
                }
                if sustained("cpu", p.cpu >= 80) {
                    reasons.append("持续高负载 " + p.cpuText)
                    serious = serious || (p.cpu >= 150 && busy)
                }
                if sustained("memory", m.memoryPressure != .normal && p.memoryBytes >= 1_073_741_824) {
                    reasons.append("内存压力偏高时占用 " + p.memoryText)
                    serious = serious || m.memoryPressure == .critical
                }
                if sustained("zombie", p.isZombie) { reasons.append("等待父进程回收") }
                var growing = false
                if let old = previous[p.pid], old.0 == p.stamp, now.timeIntervalSince(old.2) <= 35 {
                    growing = p.childCount >= 12 && p.childCount >= old.1 + 4
                }
                counts[p.pid] = (p.stamp, p.childCount, now)
                if sustained("growth", growing) { reasons.append("子进程持续增加至 \(p.childCount) 个") }
                guard !reasons.isEmpty else { continue }
                let chain = SystemProbe.parentChain(for: p.pid, in: all)
                suspects.append(
                    FreezeSuspect(
                        process: p, severity: serious ? .critical : .warning,
                        reasons: reasons,
                        parentChainSummary: chain.isEmpty
                            ? "父进程 \(p.ppid)" : chain.map { $0.displayName }.joined(separator: " → ")))
            }
            previous = counts
            streaks = next
            m.freezeSuspects = suspects.sorted {
                $0.severity == $1.severity ? $0.process.cpu > $1.process.cpu : $0.severity > $1.severity
            }
            m.processDate = m.processesAvailable ? now : nil
            m.ppidFanOuts = m.allProcesses.filter { $0.childCount >= 5 && $0.pid > 1 && !$0.isSessionDestructive }
                .sorted { $0.childCount > $1.childCount }.prefix(10).map { (Optional($0), $0.pid, $0.childCount) }
            if m.allProcesses.contains(where: { $0.name == "kernel_task" && $0.cpu >= 40 }) {
                m.kernelTaskHint = "内核占用较高。请先检查温度、内存压力和后台任务，暂时无法定位到具体应用。"
            } else if alert && m.freezeSuspects.isEmpty {
                m.kernelTaskHint = "系统持续繁忙，暂未定位到具体应用。可查看趋势，等待后台任务完成。"
            } else {
                m.kernelTaskHint = nil
            }
        }
        m.sustainedLoad = alert
    }
}

struct AppGroup: Identifiable {
    let root: ProcessItem
    let members: [ProcessItem]
    let cpu: Double
    let bytes: Int64
    var id: Int32 { root.pid }
    static func build(_ input: [ProcessItem]) -> [AppGroup] {
        let map = Dictionary(input.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func package(_ p: ProcessItem) -> String? {
            let path = p.executablePath
            guard let end = path.range(of: ".app/") else { return nil }
            return String(path[..<end.upperBound])
        }
        var bundles: [String: Int32] = [:]
        for p in input where p.kind == .app {
            if let path = package(p) { bundles[path] = p.pid }
        }
        var groups: [Int32: [ProcessItem]] = [:]
        for p in input {
            var current = p
            var owner = p.pid
            for _ in 0..<16 {
                if current.kind == .app {
                    owner = current.pid
                    break
                }
                guard current.ppid > 1, let next = map[current.ppid], next.uid == p.uid else { break }
                current = next
            }
            if owner == p.pid && p.kind != .app, let path = package(p),
                let leader = bundles[path], map[leader]?.uid == p.uid
            {
                owner = leader
            }
            groups[owner, default: []].append(p)
        }
        return groups.compactMap { id, members in
            guard let root = map[id] else { return nil }
            return Self(
                root: root, members: members.sorted { $0.cpu > $1.cpu },
                cpu: members.reduce(0) { $0 + $1.cpu }, bytes: members.reduce(0) { $0 + $1.memoryBytes })
        }.sorted { $0.cpu == $1.cpu ? $0.bytes > $1.bytes : $0.cpu > $1.cpu }
    }
}

enum ProcessOrder {
    static func rows(_ input: [ProcessItem], sort: ProcessSort, suspects: Set<Int32>) -> [ProcessItem] {
        input.sorted { a, b in
            switch sort {
            case .cpu: return a.cpu > b.cpu
            case .memory: return a.memoryBytes > b.memoryBytes
            case .cpuTime: return a.cpuTimeSeconds > b.cpuTimeSeconds
            case .abnormal:
                let x = suspects.contains(a.pid)
                let y = suspects.contains(b.pid)
                return x == y ? a.cpu > b.cpu : x
            }
        }
    }
    static func groups(_ input: [AppGroup], ids: Set<Int32>, sort: ProcessSort, suspects: Set<Int32>) -> [AppGroup] {
        let matching = input.filter { $0.members.contains { ids.contains($0.pid) } }
        switch sort {
        case .cpu: return matching
        case .memory: return matching.sorted { $0.bytes > $1.bytes }
        case .cpuTime:
            let sums = Dictionary(
                uniqueKeysWithValues: matching.map { ($0.id, $0.members.reduce(0.0) { $0 + $1.cpuTimeSeconds }) })
            return matching.sorted { sums[$0.id, default: 0] > sums[$1.id, default: 0] }
        case .abnormal:
            let highlighted = Set(matching.filter { $0.members.contains { suspects.contains($0.pid) } }.map(\.id))
            return matching.sorted { a, b in
                let x = highlighted.contains(a.id)
                let y = highlighted.contains(b.id)
                return x == y ? a.cpu > b.cpu : x
            }
        }
    }
}
