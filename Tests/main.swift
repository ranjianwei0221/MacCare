import Foundation
import Darwin

func assertCheck(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

// 1. CPU 采样、指标采集、负载与内存摘要
let sampler = CPUSampler()
_ = sampler.sample()
Thread.sleep(forTimeInterval: 0.6)

let metrics = SystemProbe.collect(sampler: sampler, includeProcesses: true)
let memSummary = SystemProbe.memorySummary()
print("CPU: \(metrics.cpu.map { String(format: "%.1f%%", $0) } ?? "nil")")
print(String(format: "负载: %.2f / %.2f / %.2f (%d核, 温控: %@)",
             metrics.loadInfo.load1, metrics.loadInfo.load5, metrics.loadInfo.load15,
             metrics.loadInfo.logicalCores, metrics.loadInfo.thermalLabel))
print(String(format: "内存: %.2f / %.0f GB (应用 %.2f / 联动 %.2f / 压缩 %.2f / 交换 %@)",
             metrics.memoryUsedGB, metrics.memoryTotalGB,
             metrics.memoryAppGB, metrics.memoryWiredGB, metrics.memoryCompressedGB,
             Format.bytes(metrics.swapUsedBytes)))
print("内核内存压力: \(metrics.memoryPressure.label)，总进程: \(metrics.totalProcessCount)，异常嫌疑: \(metrics.freezeSuspects.count)")
assertCheck(metrics.memoryTotalGB > 0, "memoryTotalGB 应大于 0")
assertCheck(metrics.memoryUsedGB > 0 && metrics.memoryUsedGB <= metrics.memoryTotalGB, "memoryUsedGB 应在合理范围")
assertCheck(metrics.diskFreeGB > 0, "diskFreeGB 应大于 0")
assertCheck(metrics.loadInfo.load1 >= 0 && metrics.loadInfo.logicalCores > 0, "负载与核心数应有效")
assertCheck(memSummary.usedGB > 0, "memorySummary 应有效")

// 2. 时长与 CPU 累计时间解析
assertCheck(abs(SystemProbe.parseElapsedSeconds("02:18:39") - (2 * 3600 + 18 * 60 + 39)) < 0.01, "hh:mm:ss 解析")
assertCheck(abs(SystemProbe.parseElapsedSeconds("3-04:12:05") - (3 * 86400 + 4 * 3600 + 12 * 60 + 5)) < 0.01, "dd-hh:mm:ss 解析")
assertCheck(abs(SystemProbe.parseCPUTimeSeconds("12:34.56") - (12 * 60 + 34.56)) < 0.01, "mm:ss.cc 解析")
assertCheck(abs(SystemProbe.parseCPUTimeSeconds("0:00.10") - 0.10) < 0.01, "0:00.10 解析")

// 3. 9 列 ps 解析、4 级强杀策略、含空格路径、会话高危标记与子进程计数
let myUID = SystemProbe.currentUID
let sampleOutput = """
      1     0     0 Ss     0.1 02:18:39   0:32.81  16000 /sbin/launchd
    188     1     0 Ss     3.2 02:18:30   1:10.00  95000 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer
    320     1     0 Us    95.0 02:00:00  45:00.00  80000 /System/Library/Frameworks/CoreServices.framework/Frameworks/Metadata.framework/Versions/A/Support/mds_stores
    689     1   \(myUID) Ss     2.1 02:18:00   0:12.00 209600 /System/Library/CoreServices/Finder.app/Contents/MacOS/Finder
  34060     1   \(myUID) Ss     0.5 01:00:00   0:05.00 337100 /Library/Input Methods/SogouInput.app/Contents/MacOS/SogouInput
  41803 28569   \(myUID) Ss     1.2 00:30:00   0:02.00 1024000 /System/Volumes/Preboot/Cryptexes/OS/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.EnhancedSecurity.xpc/Contents/MacOS/com.apple.WebKit.WebContent.EnhancedSecurity
  28569     1   \(myUID) Rs   165.0 01:05:00  35:00.00 450000 /Applications/WeChat.app/Contents/MacOS/WeChat
    728     1   \(myUID) Z      0.2 00:10:00   0:01.00 220000 /System/Library/PrivateFrameworks/Siri.framework/Siri AI
  50001     1   \(myUID) Ss     0.3 2-03:00:00  0:10.00 600000 /usr/local/bin/mcp-server
"""
let apps: [Int32: RunningAppMeta] = [
    28569: RunningAppMeta(localizedName: "微信", bundleIdentifier: "com.tencent.xinWeChat", isRegularApp: true)
]
let parsed = SystemProbe.parseProcessOutput(sampleOutput, runningApps: apps, currentUID: myUID, currentPID: 99999)
assertCheck(parsed.count == 9, "应解析出 9 个进程")

let launchd = parsed.first { $0.pid == 1 }!
assertCheck(launchd.terminatePolicy == .forbidden && !launchd.canTerminate && !launchd.isSafeReleaseCandidate, "launchd 应禁止结束")

let windowServer = parsed.first { $0.pid == 188 }!
assertCheck(windowServer.terminatePolicy == .privilegedSystem && windowServer.canTerminate && windowServer.isSessionDestructive && !windowServer.isSafeReleaseCandidate, "WindowServer 应为 privilegedSystem 且标记会话高危")

let mdsStores = parsed.first { $0.pid == 320 }!
assertCheck(mdsStores.terminatePolicy == .privilegedSystem && mdsStores.isUninterruptible && !mdsStores.isSessionDestructive, "root mds_stores 应为 privilegedSystem 且识别 U 状态")

let finder = parsed.first { $0.pid == 689 }!
assertCheck(finder.terminatePolicy == .restartableSystem && !finder.isSessionDestructive && !finder.isSafeReleaseCandidate, "Finder 应为 restartableSystem")

let sogou = parsed.first { $0.pid == 34060 }!
assertCheck(sogou.terminatePolicy == .restartableSystem && sogou.canTerminate && !sogou.isSafeReleaseCandidate && sogou.kind == .system, "输入法应为可强杀自恢复系统进程，且不进入批量内存释放")

let webkit = parsed.first { $0.pid == 41803 }!
assertCheck(webkit.terminatePolicy == .restartableSystem && !webkit.isSafeReleaseCandidate, "WebKit com.apple.* XPC 应为 restartableSystem 且不进入批量内存释放")

let siri = parsed.first { $0.pid == 728 }!
assertCheck(siri.terminatePolicy == .restartableSystem && siri.isZombie && siri.executablePath.hasSuffix("Siri AI"), "含空格路径应完整解析且识别 Z 状态")

let wechat = parsed.first { $0.pid == 28569 }!
assertCheck(wechat.displayName == "微信" && wechat.kind == .app && wechat.terminatePolicy == .normal && wechat.isSafeReleaseCandidate && wechat.childCount == 1, "微信应为 normal 并统计到 1 个子进程")

// 4. 卡死诊断、子进程风暴与 kernel_task 提示测试
var stormRows: [String] = [
    "  60000     1   \(myUID) Ss     5.0 00:30:00   0:10.00  50000 /usr/local/bin/parent-runner",
    "     99     0     0 Ss    65.0 02:18:00  15:00.00  10000 /kernel_task"
]
for i in 1...13 {
    stormRows.append("  \(60000 + i) 60000   \(myUID) Ss     1.0 00:10:00   0:01.00  10000 /usr/local/bin/worker-\(i)")
}
let combinedDiag = sampleOutput + "\n" + stormRows.joined(separator: "\n")
let diagProcs = SystemProbe.parseProcessOutput(combinedDiag, runningApps: apps, currentUID: myUID, currentPID: 99999)
let diag = SystemProbe.diagnoseFreezeSuspects(
    allProcesses: diagProcs,
    loadInfo: SystemLoadInfo(load1: 12.0, load5: 9.0, load15: 6.0, logicalCores: 8, thermalState: .serious),
    memoryPressure: .warning,
    memoryCompressedGB: 6.5,
    memoryTotalGB: 24.0
)
assertCheck(diag.suspects.contains { $0.process.pid == 320 && $0.severity == .critical }, "应检出 U 状态严重异常进程")
assertCheck(diag.suspects.contains { $0.process.pid == 728 }, "应检出 Z 状态僵尸进程")
assertCheck(diag.suspects.contains { $0.process.pid == 60000 }, "应检出子进程风暴父进程")
assertCheck(diag.suspects.contains { $0.process.pid == 50001 }, "应检出长期残留孤儿 mcp-server")
assertCheck(!diag.suspects.contains { $0.process.name == "kernel_task" }, "kernel_task 不应进入可强杀嫌疑列表")
assertCheck(diag.kernelTaskHint?.contains("切勿尝试结束它") == true, "应生成 kernel_task 智能归因提示")
assertCheck(diag.fanOuts.first?.ppid == 60000 && diag.fanOuts.first?.childCount == 13, "PPID 扇出统计应准确")

// 5. 进程树遍历（含环路保护，且自底向上排序）
let treeSample = """
  70000     1   \(myUID) Ss   1.0 00:10:00 0:01.00 10000 /usr/bin/root-proc
  70001 70000   \(myUID) Ss   1.0 00:10:00 0:01.00 10000 /usr/bin/child-a
  70002 70001   \(myUID) Ss   1.0 00:10:00 0:01.00 10000 /usr/bin/grandchild-b
  70003 70004   \(myUID) Ss   1.0 00:10:00 0:01.00 10000 /usr/bin/cycle-1
  70004 70003   \(myUID) Ss   1.0 00:10:00 0:01.00 10000 /usr/bin/cycle-2
"""
let treeProcs = SystemProbe.parseProcessOutput(treeSample, currentUID: myUID, currentPID: 99999)
let desc = Maintenance.descendantPIDs(of: 70000, in: treeProcs)
assertCheck(desc == [70002, 70001], "进程树后代应按自底向上顺序返回 [70002, 70001]")
let cycleDesc = Maintenance.descendantPIDs(of: 70003, in: treeProcs)
assertCheck(cycleDesc == [70004], "环路保护应正常终止并返回 [70004]")

// 6. 进程存活与拒绝保护校验
assertCheck(Maintenance.isProcessAlive(pid: getpid()), "自身进程应存活")
assertCheck(!Maintenance.isProcessAlive(pid: 999999), "不存在的 PID 不应存活")
assertCheck(!Maintenance.terminate(pid: 1, force: true).ok, "应拒绝结束 PID 1")
assertCheck(!Maintenance.terminate(pid: getpid(), force: true).ok, "应拒绝结束自身进程")
assertCheck(!Maintenance.terminatePrivileged(pid: 1, force: true).ok, "特权接口应拒绝 PID 1")
assertCheck(!Maintenance.terminatePrivileged(pid: getpid(), force: true).ok, "特权接口应拒绝自身进程")

// 7. 只读缓存扫描、深度清理只读扫描、电池健康、LaunchAgents 与诊断报告导出
let scan = CacheScanner.scan(olderThanDays: 7)
let extra = ExtraCleaner.scanAll(olderThanDays: 14)
let prof = SystemProbe.profile()
let agents = SystemProbe.scanUserLaunchAgents()
print("缓存扫描: \(scan.bundles.count) 个目录 / \(scan.count) 项 / \(Format.bytes(scan.totalBytes))")
print("深度只读扫描: 旧日志 \(extra.oldLogFiles.count) 项 / 开发缓存 \(extra.devCaches.count) 类 / 废纸篓 \(extra.trashItemCount) 项")
print("设备档案: \(prof.chip) / \(prof.model) / \(prof.osVersion) / \(prof.battery) / 电池健康: \(prof.batteryHealth)")
print("用户 LaunchAgents: \(agents.count) 项")
assertCheck(!prof.chip.isEmpty && !prof.osVersion.isEmpty && !prof.batteryHealth.isEmpty, "设备档案字段不应为空")

let tmpDir = FileManager.default.temporaryDirectory
let exportedURL = Maintenance.exportDiagnosticReport(snapshot: metrics, profile: prof, directory: tmpDir)
assertCheck(exportedURL != nil, "应成功导出诊断报告")
if let url = exportedURL {
    let md = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    assertCheck(md.contains("# Mac Care 系统诊断快照") && md.contains("疑似卡死"), "导出的 Markdown 报告内容应完整")
    try? FileManager.default.removeItem(at: url)
}

// 8. Command 超时防死锁测试
let timeoutRes = Command.run("/bin/sleep", ["5"], timeout: 0.3)
assertCheck(timeoutRes.timedOut && !timeoutRes.succeeded, "超时命令应及时终止并返回 timedOut=true")

print("ALL TESTS PASSED!")
