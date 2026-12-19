import Darwin
import Foundation

#if !TESTING
    #error("请运行 test.sh，测试只能使用临时目录")
#endif

var total = 0
func check(_ value: Bool, _ msg: String) {
    guard value else {
        print("FAIL \(msg)")
        exit(1)
    }
    print("PASS \(msg)")
    total += 1
}
let fm = FileManager.default
let home = SafeFiles.home
check(home.lastPathComponent.hasPrefix("fixtures-") && !fm.fileExists(atPath: home.path), "独立测试目录")
try fm.createDirectory(at: home, withIntermediateDirectories: true)

func create(_ path: URL, age: Int = 40) throws {
    try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("old".utf8).write(to: path)
    try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-Double(age) * 86400)], ofItemAtPath: path.path)
}
let group = CacheScanner.cacheRoot.appendingPathComponent("Test")
for f in [
    "stale.bin", "updated.tmp", "new.bin", "changed.dat", "main.db", "main.sqlite", "main.sqlite-shm",
    "main.sqlite-wal", "main.db-wal", "main.sqlite-journal", "main.db-shm", "state.plist", "foo.lock", "a.json",
] {
    try create(group.appendingPathComponent(f), age: f == "new.bin" ? 1 : 40)
}
try create(CacheScanner.cacheRoot.appendingPathComponent("com.apple.test/ignore.bin"))
try create(CacheScanner.cacheRoot.appendingPathComponent("com.tencent.cache/x.tmp"))
try create(CacheScanner.cacheRoot.appendingPathComponent("Homebrew/only-deep.cache"))
try create(group.appendingPathComponent("LevelDB/item.log"))
let alias = group.appendingPathComponent("alias")
try fm.createSymbolicLink(at: alias, withDestinationURL: group.appendingPathComponent("new.bin"))
let scan = CacheScanner.scan()
let selected = Set(scan.bundles.flatMap { $0.files.map { $0.url.lastPathComponent } })
check(selected == ["updated.tmp", "changed.dat", "stale.bin"], "保护近期文件、数据库配套文件、系统目录及链接")
check(CacheScanner.scan(maxFilesPerBundle: 1).incomplete, "标记不完整的扫描")
try Data("new bytes".utf8).write(to: group.appendingPathComponent("updated.tmp"))
try Data("abc".utf8).write(to: group.appendingPathComponent("changed.dat"), options: .atomic)
try create(group.appendingPathComponent("after-scan.tmp"))
let cr = CacheScanner.clean(bundles: scan.bundles)
check(cr.removed == 1 && cr.skipped == 2 && cr.reclaimedBytes == 3, "只删未变化的旧缓存，跳过改写和同大小替换")
check(fm.fileExists(atPath: group.appendingPathComponent("after-scan.tmp").path), "保留扫描后新增文件")
let logs = ExtraCleaner.logsRoot
for f in ["one.log", "two.log", "MacCare5.log", "not-log.dat"] { try create(logs.appendingPathComponent(f)) }
try create(ExtraCleaner.trashRoot.appendingPathComponent("normal.tmp"))
try create(ExtraCleaner.trashRoot.appendingPathComponent("keep/file.tmp"))
let extra = ExtraCleaner.scanAll()
check(extra.oldLogFiles.count == 2 && extra.trashItemCount == 1 && extra.devCaches.count == 1, "日志过滤、废纸篓顶层范围和开发缓存白名单")
try Data("new log".utf8).write(to: logs.appendingPathComponent("one.log"))
let lr = SafeFiles.clean([(logs, extra.oldLogFiles)], kind: .logs)
check(lr.removed == 1 && lr.skipped == 1, "跳过刚刚更新的日志")
try create(ExtraCleaner.trashRoot.appendingPathComponent("later.tmp"))
try create(CacheScanner.cacheRoot.appendingPathComponent("Homebrew/new.cache"))
let tr = SafeFiles.clean([(ExtraCleaner.trashRoot, extra.trashFiles)], kind: .trash)
check(
    tr.removed == 1 && fm.fileExists(atPath: ExtraCleaner.trashRoot.appendingPathComponent("later.tmp").path)
        && fm.fileExists(atPath: ExtraCleaner.trashRoot.appendingPathComponent("keep/file.tmp").path), "保留新增废纸篓文件和文件夹")
let dr = ExtraCleaner.cleanDev(extra.devCaches)
check(
    dr.removed == 1 && fm.fileExists(atPath: CacheScanner.cacheRoot.appendingPathComponent("Homebrew/new.cache").path),
    "不递归清空开发目录")

let uid = getuid()
let apps: [Int32: RunningAppMeta] = [
    60000: RunningAppMeta(localizedName: "示例浏览器", bundleIdentifier: "example.browser", isRegularApp: true)
]
func parsed(_ lines: [String]) -> [ProcessItem] {
    var items = SystemProbe.parseProcessOutput(
        lines.joined(separator: "\n"), runningApps: apps, currentUID: uid, currentPID: 90001)
    for i in items.indices { items[i].stamp = ProcessStamp(uid: items[i].uid, start: 123) }
    return items
}
let protectedRows = parsed([
    "188 1 88 Ss 0.1 01:00:00 0:02.00 12340 /System/Library/WindowServer",
    "421 1 \(uid) Ss 0.1 01:00:00 0:04.00 12300 /System/Library/loginwindow",
    "1 0 0 Ss 0.1 01:00:00 0:00.03 13500 /sbin/launchd",
    "0 0 0 R 66 01:00:00 0:00.03 123 /kernel_task",
    "431 1 \(uid) Ss 0.1 01:00:00 0:04.00 12300 /Applications/MacCare 5.0.app/Contents/MacOS/MacCare5",
])
check(
    protectedRows.count == 5 && protectedRows.allSatisfy { !$0.canTerminate && !Maintenance.allowed($0) },
    "保护桌面会话、系统关键进程与自身")
let root = "60000 1 \(uid) S 0.5 00:20:00 0:00.12 170000 /Applications/Browser.app/Contents/MacOS/Browser"
let many = parsed(
    [root] + (1...25).map { "\(60000+$0) 60000 \(uid) S 0 00:20:00 0:00.12 12000 /usr/local/bin/helper\($0)" })
let groups = AppGroup.build(many)
check(
    groups.count == 1 && groups[0].members.count == 26 && groups[0].bytes == (170000 + 25 * 12000) * 1024, "应用归组及内存汇总")
let tree = parsed([
    root, "60001 60000 \(uid) S 1 00:01:01 0:01.00 1234 /x/child",
    "60002 60001 \(uid) S 1 00:01:01 0:01.00 234 /x/grandchild",
])
let plan = Maintenance.plan(tree[0], tree: true, all: tree)
check(plan.map(\.pid) == [60002, 60001, 60000], "进程树完整预览")
check(Maintenance.samePlan(plan, plan) && !Maintenance.samePlan(plan, Array(plan.dropFirst())), "进程树清单变化中止")
var changed = plan
changed[0].stamp = ProcessStamp(uid: uid, start: 456)
check(!Maintenance.samePlan(plan, changed), "识别进程编号复用")
check(!Maintenance.samePlan(plan + protectedRows, plan + protectedRows), "禁止包含受保护项的整树操作")
let hot = parsed(["64001 1 \(uid) R 160 00:00:02 0:00.30 100000 /usr/local/bin/Render"])
let io = parsed(["64002 1 \(uid) U 0 00:00:02 0:00.30 100000 /usr/local/bin/Read"])
var tracker = Monitor()
func observe(_ items: [ProcessItem], _ seconds: Double, _ cpu: Double = 10) -> MetricsSnapshot {
    var m = MetricsSnapshot()
    m.sampledAt = Date(timeIntervalSince1970: seconds)
    m.allProcesses = items
    m.memoryTotalGB = 16
    m.memoryUsedGB = 8
    m.cpu = cpu
    m.diskFreeGB = 333
    tracker.record(&m, processes: true)
    return m
}
_ = observe(many, 1)
_ = observe(many, 7)
check(observe(many, 13).freezeSuspects.isEmpty, "25 个稳定空闲子进程不误报")
let kt = observe(protectedRows, 19)
check(
    kt.kernelTaskHint != nil && kt.kernelTaskHint?.contains("WindowServer") == false && kt.freezeSuspects.isEmpty,
    "内核负载提示不推荐结束其他进程")
check(observe(io, 25).freezeSuspects.isEmpty, "单次 I/O 等待不误报")
check(observe(hot, 31, 95).freezeSuspects.isEmpty, "短时高 CPU 不误报")
check(!observe(hot, 31.3, 95).sustainedLoad && !observe(hot, 37, 95).sustainedLoad, "手动连点不会触发持续告警")
let active = observe(hot, 43, 95)
check(
    active.sustainedLoad && active.freezeSuspects.count == 1 && Health.evaluate(active).isCritical
        && !Health.evaluate(active).recommendation.contains("强制"), "三次有效采样后提示并统一评分")
let calm = observe(many, 49)
check(!calm.sustainedLoad && calm.freezeSuspects.isEmpty && Health.evaluate(calm).score == 100, "负载恢复后自动解除")
_ = observe(hot, 55)
_ = observe(hot, 61)
check(observe(hot, 130).freezeSuspects.isEmpty, "采样中断后重新计数")
for i in 0...400 { _ = observe([], 200 + Double(i * 6)) }
check(tracker.history.count == 301, "仅保留最近 30 分钟趋势")
let cache = DiskCache()
var measured = 0
for t in [0, 5, 30, 60, 61] {
    _ = cache.read(force: t == 61, now: Double(t)) {
        measured += 1
        return (10, 40)
    }
}
check(measured == 3, "60 秒缓存与强制刷新")
let opt = Optimizer()
opt.cacheScan = scan
opt.prepareCacheCleanSheet()
check(opt.selectedCacheBundles.isEmpty, "缓存默认不勾选")
opt.cacheDaysThreshold = 30
check(
    opt.cacheScan == nil && opt.selectedMemoryReleasePIDs.isEmpty && opt.selectedDevCachePaths.isEmpty,
    "切换阈值后旧清单失效，批量操作默认未选")
opt.extraCleanup = extra
opt.review(true)
check(opt.reviewedFiles?.trash == true && opt.markedPaths.isEmpty && !opt.deleteConfirmed, "废纸篓逐项预览默认不勾选")
opt.review(false)
check(opt.reviewedFiles?.trash == false && opt.markedPaths.isEmpty, "日志逐项预览默认不勾选")
let dummy = Process()
dummy.executableURL = URL(fileURLWithPath: "/bin/sleep")
dummy.arguments = ["8"]
try dummy.run()
let sampler = CPUSampler()
_ = sampler.sample()
Thread.sleep(forTimeInterval: 0.25)
let live = SystemProbe.collect(sampler: sampler, includeProcesses: true)
check(live.cpu != nil && live.memoryTotalGB > 0 && live.totalProcessCount > 0 && live.diskFreeGB > 0, "本机只读采集")
check(live.allProcesses.first { $0.pid == getpid() }?.canTerminate == false, "本机日志与进程信息隔离")
if let justLaunched = live.allProcesses.first(where: { $0.pid == dummy.processIdentifier }) {
    check(
        justLaunched.name == "sleep" && justLaunched.ppid == getpid() && Maintenance.matches(justLaunched),
        "测试子进程路径与启动身份匹配")
    let exitResult = Maintenance.requestExit([justLaunched], force: false, tree: false)
    check(exitResult.ok && !dummy.isRunning, "仅对刚创建的测试子进程验证退出和结果反馈")
} else {
    check(false, "未采集到测试子进程")
}
let report = Maintenance.buildDiagnosticReportMarkdown(snapshot: active, profile: .placeholder)
check(report.contains("进程采样") && report.contains("Render"), "诊断报告含时间与结果")
check(SystemProbe.parseElapsedSeconds("3-04:12:05") == 274325.0, "运行时长解析")
check(abs(SystemProbe.parseCPUTimeSeconds("12:34.56") - 754.56) < 0.01, "CPU 时间解析")
let timeout = Command.run("/bin/sleep", ["2"], timeout: 0.1)
check(timeout.timedOut && !timeout.succeeded, "超时保护")

// MARK: - 5.1 新增：系统进程权限、kinfo_proc 身份戳、防注入脚本、智能优化与强杀升级

let sysItems = parsed([
    "70001 1 \(uid) S 0.5 00:10:00 0:01.00 50000 /System/Library/CoreServices/Finder.app/Contents/MacOS/Finder",
    "70002 1 0 S 0.5 00:10:00 0:01.00 50000 /usr/libexec/some_daemon",
    "70003 1 \(uid) Z 0.0 00:10:00 0:00.00 0 /usr/local/bin/dead_child",
])
check(
    sysItems[0].terminatePolicy == .restartableSystem && sysItems[0].canTerminate
        && !sysItems[0].requiresAdminToTerminate && Maintenance.allowed(sysItems[0]),
    "用户级系统组件支持重启与强制结束")
check(
    sysItems[1].terminatePolicy == .privilegedSystem && sysItems[1].canTerminate
        && sysItems[1].requiresAdminToTerminate && Maintenance.allowed(sysItems[1])
        && !Maintenance.allowedForTree(sysItems[1]),
    "高权限系统进程需管理员授权且禁止整树结束")
check(!sysItems[2].canTerminate && !Maintenance.allowed(sysItems[2]), "僵尸进程不可直接结束")

let pid1Stamp = ProcessStamp.read(1)
check(pid1Stamp != nil && pid1Stamp?.uid == 0, "kinfo_proc 回退可读取 root 进程身份戳")

let trickyPath = "/usr/libexec/evil\"; touch /tmp/maccare_pwned; `id`"
let trickyItem = ProcessItem(
    pid: 71000, ppid: 1, uid: 0, state: "R", name: "evil", displayName: "evil",
    executablePath: trickyPath, bundleIdentifier: nil, cpu: 120, memoryBytes: 1000,
    elapsedSeconds: 30, cpuTimeSeconds: 10, childCount: 0, isHighCPU: true, isHighMemory: false,
    kind: .system, terminatePolicy: .privilegedSystem, isSessionDestructive: false,
    isSafeReleaseCandidate: false, stamp: ProcessStamp(uid: 0, start: 999))
let privScript = Maintenance.buildPrivilegedKillScript(targets: [trickyItem], force: true, escalate: false)
check(
    privScript != nil && !(privScript?.contains("touch /tmp/maccare_pwned") ?? true)
        && !(privScript?.contains("`id`") ?? true),
    "管理员强杀脚本对路径进行 Base64 编码防命令注入")
check(Maintenance.buildPrivilegedKillScript(targets: protectedRows, force: true, escalate: false) == nil,
    "管理员强杀脚本拒绝受保护进程")

func makeSnap(_ items: [ProcessItem], pressure: MemoryPressure = .normal, suspects: [FreezeSuspect] = []) -> MetricsSnapshot {
    var m = MetricsSnapshot()
    m.allProcesses = items
    m.memoryPressure = pressure
    m.freezeSuspects = suspects
    return m
}
let s1Items = parsed([
    "72001 1 \(uid) R 110 00:00:20 0:10.00 50000 /usr/local/bin/bg_spin",
    "72002 1 \(uid) R 140 00:00:20 0:10.00 50000 /Applications/Browser.app/Contents/MacOS/Browser",
    "72003 1 \(uid) U 0 00:00:20 0:01.00 50000 /usr/libexec/hang_io",
    "72004 1 0 R 110 00:00:20 0:10.00 50000 /usr/libexec/root_spin",
    "72005 1 \(uid) R 150 00:00:05 0:02.00 50000 /usr/local/bin/new_fast",
    "72006 1 \(uid) R 120 00:00:20 0:10.00 50000 /usr/local/bin/spike_once",
    "72007 1 \(uid) Z 0 00:00:20 0:00.00 0 /usr/local/bin/zombie_proc",
    "188 1 88 U 300 01:00:00 0:02.00 12340 /System/Library/WindowServer",
])
let s2Items = parsed([
    "72001 1 \(uid) R 105 00:00:22 0:12.00 50000 /usr/local/bin/bg_spin",
    "72002 1 \(uid) R 135 00:00:22 0:12.00 50000 /Applications/Browser.app/Contents/MacOS/Browser",
    "72003 1 \(uid) U 0 00:00:22 0:01.00 50000 /usr/libexec/hang_io",
    "72004 1 0 R 105 00:00:22 0:12.00 50000 /usr/libexec/root_spin",
    "72005 1 \(uid) R 150 00:00:07 0:04.00 50000 /usr/local/bin/new_fast",
    "72006 1 \(uid) R 5 00:00:22 0:10.00 50000 /usr/local/bin/spike_once",
    "72007 1 \(uid) Z 0 00:00:22 0:00.00 0 /usr/local/bin/zombie_proc",
    "188 1 88 U 300 01:00:02 0:02.00 12340 /System/Library/WindowServer",
])
let detected = SmartOptimizer.detectAbnormal(sample1: makeSnap(s1Items), sample2: makeSnap(s2Items), currentPID: 90001)
let detectedPIDs = Set(detected.map(\.process.pid))
check(
    detectedPIDs == Set([72001, 72002, 72003, 72004, 72007]),
    "智能优化双次核验精准识别异常进程并过滤短时/新启动/受保护进程")
check(
    detected.filter(\.canAutoTerminate).map(\.process.pid).sorted() == [72001, 72002, 72003],
    "智能优化正确区分可自动结束的常规与用户级系统进程")
check(
    detected.filter(\.requiresAdmin).map(\.process.pid) == [72004],
    "智能优化将高权限异常系统进程标记为需管理员授权")
check(
    detected.filter { $0.category == .zombieProcess }.map(\.process.pid) == [72007],
    "智能优化单独标记僵尸进程且不自动强杀")

let stubborn = Process()
stubborn.executableURL = URL(fileURLWithPath: "/bin/sh")
stubborn.arguments = ["-c", "trap '' TERM; exec /bin/sleep 10"]
try stubborn.run()
Thread.sleep(forTimeInterval: 0.25)
let stubbornSnap = SystemProbe.processLists().all
if let stubbornItem = stubbornSnap.first(where: { $0.pid == stubborn.processIdentifier }) {
    let escalated = Maintenance.requestExit([stubbornItem], force: false, tree: false, escalate: true)
    check(escalated.ok && !stubborn.isRunning, "忽略 TERM 的测试进程可自动升级 SIGKILL 并结束")
} else {
    stubborn.terminate()
    check(false, "未采集到忽略 TERM 的测试子进程")
}

print("TOTAL \(total) passed")
