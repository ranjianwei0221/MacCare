import AppKit
import SwiftUI

private let accent = Color(red: 0.04, green: 0.43, blue: 0.87)
private let sea = Color(red: 0.01, green: 0.63, blue: 0.55)
private let violet = Color(red: 0.49, green: 0.35, blue: 0.86)

extension View {
    func surface(_ pad: CGFloat = 14) -> some View {
        self.padding(pad).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(.primary.opacity(0.075)))
    }
}

struct NavigationPanel: View {
    @ObservedObject var optimizer: Optimizer
    let labels = ["系统概览", "卡顿诊断", "进程管理", "清理与优化", "系统与自启"]
    let symbols = ["square.grid.2x2", "waveform.path.ecg", "list.bullet.rectangle", "sparkles", "gearshape"]
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 0) {
                    Text("MacCare").font(.system(size: 17, weight: .semibold, design: .rounded))
                    Text("5.1").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.top, 9).padding(.bottom, 20)
            ForEach(labels.indices, id: \.self) { i in
                let active = optimizer.selectedTab == i
                Button {
                    optimizer.selectedTab = i
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: symbols[i]).frame(width: 18)
                        Text(labels[i]).fontWeight(active ? .semibold : .regular)
                        Spacer(minLength: 0)
                        if i == 1 && !optimizer.snapshot.freezeSuspects.isEmpty {
                            Circle().fill(.orange).frame(width: 7, height: 7)
                        }
                    }
                    .padding(.horizontal, 10).frame(height: 35)
                    .foregroundStyle(active ? Color.white : Color.primary)
                    .background(active ? accent : .clear, in: RoundedRectangle(cornerRadius: 9))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            }
            Spacer()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Circle().fill(optimizer.autoRefresh ? sea : .secondary).frame(width: 7, height: 7)
                    Text(optimizer.autoRefresh ? "自动监测" : "已暂停").font(.callout)
                    Spacer()
                    Toggle("自动监测", isOn: $optimizer.autoRefresh).labelsHidden().toggleStyle(.switch).controlSize(.mini)
                        .onChange(of: optimizer.autoRefresh) {
                            if $0 { optimizer.refreshMetrics(forceProcesses: true) }
                        }
                }
                Text(optimizer.profile.chip).lineLimit(1)
                Text(optimizer.profile.osVersion).lineLimit(1)
            }.font(.caption).foregroundStyle(.secondary).padding(8)
        }.padding(12).frame(width: 158).background(.regularMaterial)
    }
}

struct PageHeader: View {
    @ObservedObject var optimizer: Optimizer
    var body: some View {
        HStack(spacing: 10) {
            Text(["系统概览", "卡顿诊断", "进程管理", "清理与优化", "系统与自启"][optimizer.selectedTab])
                .font(.system(size: 21, weight: .semibold))
            Spacer()
            if optimizer.busy { ProgressView().controlSize(.small) }
            Text(optimizer.snapshot.memoryTotalGB == 0 ? "采集中…" : "\(Format.time(optimizer.snapshot.sampledAt)) 更新")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Button {
                optimizer.refreshMetrics(forceProcesses: true, forceDisk: true)
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("刷新系统、磁盘和进程信息").keyboardShortcut("r", modifiers: .command)
        }.padding(.bottom, 2)
    }
}

struct OverviewView: View {
    @ObservedObject var optimizer: Optimizer
    private var m: MetricsSnapshot { optimizer.snapshot }
    private var h: HealthAssessment { optimizer.health }
    private var ready: Bool { m.memoryTotalGB > 0 }
    private var banner: some View {
        HStack(spacing: 18) {
            ZStack {
                Circle().stroke(.white.opacity(0.21), lineWidth: 6)
                Circle().trim(from: 0, to: ready ? CGFloat(h.score) / 100 : 0)
                    .stroke(
                        h.score >= 80 ? Color(red: 0.45, green: 0.96, blue: 0.84) : Color.orange,
                        style: StrokeStyle(lineWidth: 6, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                Text(ready ? "\(h.score)" : "–").font(.system(size: 26, weight: .semibold, design: .rounded))
            }.frame(width: 76, height: 76).accessibilityLabel("健康评分 \(h.score)")
            VStack(alignment: .leading, spacing: 6) {
                Text(h.label).font(.system(size: 20, weight: .semibold))
                Text(h.recommendation).font(.callout).lineSpacing(3).opacity(0.94).fixedSize(
                    horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            VStack(spacing: 8) {
                Button {
                    optimizer.selectedTab = 3
                    optimizer.smartOptimize()
                } label: {
                    Label("智能优化", systemImage: "bolt.shield.fill")
                        .font(.callout.weight(.semibold)).padding(.horizontal, 14).padding(.vertical, 8)
                        .frame(minWidth: 118)
                        .foregroundStyle(Color(red: 0.02, green: 0.27, blue: 0.52))
                        .background(.white, in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(.plain).disabled(optimizer.busy)
                    .help("双次核验采样，自动结束卡死/异常进程，刷新 DNS 并扫描过期缓存")

                Button {
                    optimizer.selectedTab = 3
                    optimizer.optimize()
                } label: {
                    Label("安全体检", systemImage: "checkmark.shield")
                        .font(.caption.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 5)
                        .frame(minWidth: 118)
                        .foregroundStyle(.white)
                        .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).disabled(optimizer.busy)
                    .help("只读扫描，之后可选择要清理的文件和退出的应用")
            }
        }.padding(20).foregroundStyle(.white)
            .background(
                LinearGradient(
                    colors: [
                        Color(red: 0.08, green: 0.23, blue: 0.48), Color(red: 0.03, green: 0.39, blue: 0.59),
                        Color(red: 0.01, green: 0.48, blue: 0.53),
                    ], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 16))
    }
    private var charts: some View {
        let samples = optimizer.history.filter {
            m.sampledAt.timeIntervalSince($0.time) <= Double(optimizer.minutes * 60)
        }
        let elapsed = max(0, m.sampledAt.timeIntervalSince(samples.first?.time ?? m.sampledAt))
        return VStack(spacing: 10) {
            HStack {
                Text("性能趋势").font(.headline)
                Text(samples.isEmpty ? "等待采样" : "已记录 " + Format.duration(elapsed)).font(.caption).foregroundStyle(
                    .secondary)
                Spacer()
                Picker("时间范围", selection: $optimizer.minutes) {
                    Text("1 分钟").tag(1)
                    Text("5 分钟").tag(5)
                    Text("30 分钟").tag(30)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 205).controlSize(.small)
            }
            HStack(spacing: 10) {
                TrendTile(
                    title: "CPU 使用率", metric: m.cpu.map { String(format: "%.1f%%", $0) } ?? "–",
                    hint: "温控 · " + m.loadInfo.thermalLabel,
                    tint: accent, points: samples, key: \.cpu, limit: 100)
                TrendTile(
                    title: "已用内存",
                    metric: ready ? String(format: "%.1f / %.0f GB", m.memoryUsedGB, m.memoryTotalGB) : "–",
                    hint: "内存压力 · " + m.memoryPressure.label, tint: sea, points: samples, key: \.memory,
                    limit: max(1, m.memoryTotalGB))
                TrendTile(
                    title: "1 分钟平均负载", metric: String(format: "%.2f", m.loadInfo.load1),
                    hint: "逻辑核心 · \(m.loadInfo.logicalCores) 核", tint: violet, points: samples, key: \.load,
                    limit: max(Double(m.loadInfo.logicalCores), samples.map(\.load).max() ?? 0))
            }
        }
    }
    private var resources: some View {
        VStack(spacing: 10) {
            HStack {
                Text("资源占用").font(.headline)
                Text("按应用汇总 · CPU 降序").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("全部进程  ›") { optimizer.selectedTab = 2 }.buttonStyle(.link)
            }
            if optimizer.groups.isEmpty {
                Text(ready ? "进程列表暂不可用，请刷新。" : "正在读取进程…").foregroundStyle(.secondary)
            }
            ForEach(optimizer.groups.prefix(4)) { group in
                Button {
                    optimizer.inspectedProcess = group.root
                } label: {
                    HStack(spacing: 9) {
                        ProcessIconView(pid: group.id, size: 19)
                        Text(group.root.displayName).lineLimit(1)
                        if group.members.count > 1 {
                            Text("\(group.members.count) 个进程").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(Format.bytes(group.bytes)).foregroundStyle(.secondary).monospacedDigit()
                        Text(String(format: "%.1f%%", group.cpu)).frame(width: 69, alignment: .trailing)
                            .monospacedDigit()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.surface()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            banner
            charts
            HStack(spacing: 14) {
                Image(systemName: "internaldrive").foregroundStyle(accent)
                Text("可用空间")
                Text(ready && m.diskFreeGB >= 0 ? String(format: "%.1f / %.0f GB", m.diskFreeGB, m.diskTotalGB) : "–")
                    .monospacedDigit()
                if m.diskTotalGB > 0 {
                    ProgressView(value: max(0, min(1, m.diskFreeGB / m.diskTotalGB))).tint(sea)
                        .help("可用空间占比")
                }
                Button("管理空间") { optimizer.selectedTab = 3 }.buttonStyle(.link)
            }.surface(12)
            resources
            HStack {
                Text(
                    String(
                        format: "应用 %.1f · 联动 %.1f · 压缩 %.1f GB", m.memoryAppGB, m.memoryWiredGB, m.memoryCompressedGB))
                Text("交换 " + Format.bytes(m.swapUsedBytes))
                Spacer()
                Text("运行 " + Format.uptime(m.uptimeSeconds))
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }.padding(1)
    }
}

struct TrendTile: View {
    let title: String, metric: String, hint: String
    let tint: Color
    let points: [Trend]
    let key: KeyPath<Trend, Double>
    let limit: Double
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text(title).font(.callout).foregroundStyle(.secondary)
                Spacer()
            }
            Text(metric).font(.system(size: 21, weight: .semibold, design: .rounded)).monospacedDigit().lineLimit(1)
                .minimumScaleFactor(0.8)
            Canvas { ctx, size in
                for i in 1...3 {
                    var grid = Path()
                    let y = size.height * CGFloat(i) / 3
                    grid.move(to: .init(x: 0, y: y))
                    grid.addLine(to: .init(x: size.width, y: y))
                    ctx.stroke(
                        grid, with: .color(.secondary.opacity(0.18)), style: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
                }
                guard let a = points.first, let b = points.last else { return }
                let span = max(25, b.time.timeIntervalSince(a.time))
                var path = Path()
                var start = CGPoint.zero
                var end = CGPoint.zero
                var prev: Date?
                func draw() {
                    var fill = path
                    fill.addLine(to: CGPoint(x: end.x, y: size.height))
                    fill.addLine(to: CGPoint(x: start.x, y: size.height))
                    fill.closeSubpath()
                    ctx.fill(
                        fill,
                        with: .linearGradient(
                            Gradient(colors: [tint.opacity(0.30), tint.opacity(0.02)]), startPoint: .zero,
                            endPoint: CGPoint(x: 0, y: size.height)))
                    ctx.stroke(
                        path, with: .color(tint), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
                for sample in points {
                    let x = 3 + (size.width - 6) * (1 - b.time.timeIntervalSince(sample.time) / span)
                    let y = 3 + (size.height - 6) * (1 - min(1, max(0, sample[keyPath: key] / limit)))
                    let pt = CGPoint(x: x, y: y)
                    if let prev, sample.time.timeIntervalSince(prev) > 35 {
                        draw()
                        path = Path()
                    }
                    if path.isEmpty {
                        start = pt
                        path.move(to: pt)
                    } else {
                        path.addLine(to: pt)
                    }
                    end = pt
                    prev = sample.time
                }
                draw()
                ctx.fill(Path(ellipseIn: CGRect(x: end.x - 3, y: end.y - 3, width: 6, height: 6)), with: .color(tint))
            }.frame(height: 48).padding(.vertical, 3)
            Text(hint).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).surface(13)
    }
}
