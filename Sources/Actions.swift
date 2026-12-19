import AppKit
import Darwin
import Foundation

extension Maintenance {
    static func plan(_ root: ProcessItem, tree: Bool, all: [ProcessItem]) -> [ProcessItem] {
        guard tree else { return [root] }
        let byPID = Dictionary(all.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        return descendantPIDs(of: root.pid, in: all).compactMap { byPID[$0] } + [root]
    }
    static func allowed(_ p: ProcessItem) -> Bool {
        p.canTerminate && p.pid > 1 && p.pid != getpid() && !p.isSessionDestructive
            && !["loginwindow", "WindowServer", "MacCare", "MacCare5", "kernel_task", "launchd"].contains(p.name)
            && !p.executablePath.contains("/SystemExtensions/")
    }
    static func allowedForTree(_ p: ProcessItem) -> Bool {
        allowed(p) && p.uid == getuid() && p.canTerminateTree
    }
    static func matches(_ p: ProcessItem) -> Bool {
        guard allowed(p), let stamp = p.stamp, stamp.uid == p.uid, ProcessStamp.read(p.pid) == stamp else {
            return false
        }
        var buffer = [CChar](repeating: 0, count: 4096)
        let n = Int32(buffer.count)
        if proc_pidpath(p.pid, &buffer, UInt32(n)) > 0 {
            return String(cString: buffer) == p.executablePath
        }
        if p.uid != getuid() {
            let res = Command.run("/bin/ps", ["-o", "comm=", "-p", String(p.pid)], timeout: 2)
            let actual = res.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return res.succeeded && actual == p.executablePath
        }
        return false
    }
    static func samePlan(_ plan: [ProcessItem], _ updated: [ProcessItem]) -> Bool {
        guard !plan.isEmpty, plan.count == updated.count else { return false }
        let current = Dictionary(updated.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        return plan.allSatisfy { p in
            guard let other = current[p.pid], allowedForTree(p), allowedForTree(other) else { return false }
            return p.stamp == other.stamp && p.executablePath == other.executablePath && p.ppid == other.ppid
        }
    }
    static func appleScriptEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
    static func buildPrivilegedKillScript(targets: [ProcessItem], force: Bool, escalate: Bool) -> String? {
        guard !targets.isEmpty, targets.allSatisfy(allowed) else { return nil }
        var clauses: [String] = []
        for p in targets {
            let b64 = Data(p.executablePath.utf8).base64EncodedString()
            let pid = p.pid
            let uid = p.uid
            let check =
                "cur_uid=$(/bin/ps -o uid= -p \(pid) 2>/dev/null | /usr/bin/tr -d ' '); "
                + "cur_comm=$(/bin/ps -o comm= -p \(pid) 2>/dev/null | /usr/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//'); "
                + "exp_comm=$(/usr/bin/printf '%s' '\(b64)' | /usr/bin/base64 -d); "
                + "if [ \"$cur_uid\" = \"\(uid)\" ] && [ \"$cur_comm\" = \"$exp_comm\" ]; then "
            let body: String
            if force {
                body = "/bin/kill -KILL \(pid) 2>&1 || echo \"ERR:\(pid)\"; "
            } else if escalate {
                body =
                    "/bin/kill -TERM \(pid) 2>&1 || true; "
                    + "sleep 0.8; "
                    + "cur_uid2=$(/bin/ps -o uid= -p \(pid) 2>/dev/null | /usr/bin/tr -d ' '); "
                    + "cur_comm2=$(/bin/ps -o comm= -p \(pid) 2>/dev/null | /usr/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//'); "
                    + "if [ \"$cur_uid2\" = \"\(uid)\" ] && [ \"$cur_comm2\" = \"$exp_comm\" ]; then "
                    + "/bin/kill -KILL \(pid) 2>&1 || echo \"ERR:\(pid)\"; fi; "
            } else {
                body = "/bin/kill -TERM \(pid) 2>&1 || echo \"ERR:\(pid)\"; "
            }
            clauses.append(check + body + "fi")
        }
        return clauses.joined(separator: "; ")
    }
    static func runPrivilegedTerminate(
        _ targets: [ProcessItem], force: Bool, escalate: Bool
    ) -> (text: String, ok: Bool, sipBlocked: Bool, canceled: Bool) {
        guard let shell = buildPrivilegedKillScript(targets: targets, force: force, escalate: escalate) else {
            return ("包含受保护或无效的系统进程，未执行。", false, false, false)
        }
        let script = "do shell script \"\(appleScriptEscape(shell))\" with administrator privileges"
        let res = Command.run("/usr/bin/osascript", ["-e", script], timeout: 60)
        if res.output.contains("User canceled") || res.output.contains("-128") {
            return ("已取消管理员授权，未结束系统进程", false, false, true)
        }
        let sipBlocked = res.output.contains("Operation not permitted")
        if res.succeeded {
            return (sipBlocked ? "部分进程受 SIP 保护无法结束" : "已执行管理员结束请求", !sipBlocked, sipBlocked, false)
        }
        let trimmed = res.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.isEmpty ? "管理员结束失败" : trimmed, false, sipBlocked, false)
    }
    static func requestExit(
        _ targets: [ProcessItem], force: Bool, tree: Bool, escalate: Bool = false
    ) -> (text: String, ok: Bool) {
        let gate = tree ? allowedForTree : allowed
        guard let root = targets.last, targets.allSatisfy(gate) else {
            return ("包含受保护进程，本次未执行。", false)
        }
        if tree {
            let current = SystemProbe.processLists().all
            guard let liveRoot = current.first(where: { $0.pid == root.pid }),
                samePlan(targets, plan(liveRoot, tree: true, all: current))
            else {
                return ("进程树已经变化，请刷新并重新确认。", false)
            }
        }
        guard targets.allSatisfy(matches) else { return ("进程已变化或身份无法验证，请刷新后重试。", false) }
        let before = SystemProbe.memorySummary().pressure.label
        let userTargets = targets.filter { $0.uid == getuid() }
        let privilegedTargets = targets.filter { $0.uid != getuid() }
        var submitted = 0
        var sipBlocked = false

        for item in userTargets {
            guard matches(item) else { continue }
            if item.kind == .app && !force {
                guard let app = NSRunningApplication(processIdentifier: item.pid),
                    app.activationPolicy == .regular, matches(item)
                else { continue }
                if app.terminate() { submitted += 1 }
            } else if Darwin.kill(item.pid, force ? SIGKILL : SIGTERM) == 0 {
                submitted += 1
            }
        }

        if !userTargets.isEmpty {
            Thread.sleep(forTimeInterval: 0.9)
            if escalate && !force {
                var escalated = false
                for item in userTargets where matches(item) {
                    if Darwin.kill(item.pid, SIGKILL) == 0 {
                        escalated = true
                    }
                }
                if escalated {
                    Thread.sleep(forTimeInterval: 0.5)
                }
            }
        }

        if !privilegedTargets.isEmpty {
            let privRes = runPrivilegedTerminate(privilegedTargets, force: force, escalate: escalate)
            if privRes.canceled {
                let userExited = userTargets.filter { p in
                    !isProcessAlive(pid: p.pid) || (ProcessStamp.read(p.pid).map { $0 != p.stamp } ?? false)
                }.count
                if userTargets.isEmpty {
                    return (privRes.text, false)
                }
                return ("已取消系统进程授权 · 用户进程已退出 \(userExited)/\(userTargets.count)", false)
            }
            submitted += privilegedTargets.count
            sipBlocked = privRes.sipBlocked
            Thread.sleep(forTimeInterval: 0.6)
        }

        let exitedItems = targets.filter { p in
            !isProcessAlive(pid: p.pid) || (ProcessStamp.read(p.pid).map { $0 != p.stamp } ?? false)
        }
        let exited = exitedItems.count
        let remaining = targets.filter { p in
            isProcessAlive(pid: p.pid) && (ProcessStamp.read(p.pid).map { $0 == p.stamp } ?? true)
        }
        let pressure = SystemProbe.memorySummary().pressure.label
        var note = ""
        if exited != targets.count {
            note += " · 其余未确认，请检查保存提示"
        }
        if remaining.contains(where: { $0.isUninterruptible }) {
            note += " · 部分进程处于不可中断等待 (U)，需等待内核 I/O 恢复"
        }
        if sipBlocked {
            note += " · 部分进程受系统完整性保护 (SIP) 限制无法直接结束"
        }
        if exitedItems.contains(where: { $0.terminatePolicy == .restartableSystem || $0.terminatePolicy == .privilegedSystem }) {
            note += "（系统组件将按需自动重启）"
        }
        return (
            "已发送 \(submitted) 项 · 已退出 \(exited)/\(targets.count) · 内存压力 \(before) → \(pressure)" + note,
            exited == targets.count
        )
    }

    static func runAction(_ kind: SystemQuickAction.Kind) -> (text: String, ok: Bool) {
        if kind == .dns { return flushDNS() }
        let names: Set<String>
        var admin = false
        switch kind {
        case .finder: names = ["Finder"]
        case .dock: names = ["Dock"]
        case .desktop: names = ["Finder", "Dock"]
        case .cache: names = ["cfprefsd", "sharedfilelistd"]
        case .menuBar: names = ["SystemUIServer", "ControlCenter", "NotificationCenter"]
        case .inputMethods:
            names = ["TextInputMenuAgent", "TextInputSwitcher", "SCIM", "SogouInput", "BaiduInput", "Rime", "Squirrel"]
        case .icloud: names = ["cloudd", "bird"]
        case .audio:
            names = ["coreaudiod"]
            admin = true
        case .bluetooth:
            names = ["bluetoothd"]
            admin = true
        case .spotlight:
            names = ["mds_stores"]
            admin = true
        case .dns: return flushDNS()
        }
        func candidates() -> [ProcessItem] {
            SystemProbe.processLists().all.filter {
                names.contains($0.name) && !$0.isSessionDestructive && $0.terminatePolicy != .forbidden
                    && (admin || $0.uid == getuid())
                    && ($0.executablePath.hasPrefix("/System/") || $0.executablePath.hasPrefix("/usr/")
                        || (kind == .inputMethods && $0.executablePath.contains("/Input Methods/")))
            }
        }
        let old = candidates()
        guard !old.isEmpty else { return ("未找到正在运行的对应组件，未执行。", false) }
        if admin {
            guard let name = names.first else { return ("组件未找到", false) }
            let res = runPrivilegedKillall(daemon: name, title: name)
            guard res.ok else { return res }
        } else {
            var sent = 0
            for p in old {
                guard let id = p.stamp, id.uid == getuid(), id == ProcessStamp.read(p.pid), !p.isSessionDestructive
                else { continue }
                if Darwin.kill(p.pid, SIGTERM) == 0 { sent += 1 }
            }
            if sent == 0 { return ("组件状态已变化或请求未获允许。", false) }
            Thread.sleep(forTimeInterval: 1.0)
            for p in old {
                guard let id = p.stamp, id.uid == getuid(), id == ProcessStamp.read(p.pid), !p.isSessionDestructive,
                    isProcessAlive(pid: p.pid)
                else { continue }
                _ = Darwin.kill(p.pid, SIGKILL)
            }
        }
        for delay in [0.5, 1.0, 1.5] {
            Thread.sleep(forTimeInterval: delay)
            let fresh = candidates()
            let ok = old.allSatisfy { prev in
                !isProcessAlive(pid: prev.pid)
                    && fresh.contains { new in
                        new.executablePath == prev.executablePath && new.uid == prev.uid
                            && !old.contains(where: { $0.pid == new.pid })
                    }
            }
            if ok { return ("已检测到组件新实例 · " + Set(old.map(\.displayName)).sorted().joined(separator: "、"), true) }
        }
        return ("已发送重启请求，尚未确认全部组件恢复。部分服务会在使用时重新启动。", false)
    }
    private static func runPrivilegedKillall(daemon: String, title: String) -> (text: String, ok: Bool) {
        let script = "do shell script \"/usr/bin/killall \(daemon)\" with administrator privileges"
        let res = Command.run("/usr/bin/osascript", ["-e", script], timeout: 60)
        if res.succeeded {
            return ("已重启 \(title)", true)
        }
        if res.output.contains("User canceled") || res.output.contains("-128") {
            return ("已取消 \(title) 重启授权", false)
        }
        return ("\(title) 重启失败（可能当前未运行）", false)
    }

}
