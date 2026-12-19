import AppKit
import SwiftUI

@main
struct MacCareApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var lifecycle
    @StateObject private var optimizer = Optimizer()
    @AppStorage("enableMenuBarGuardian") private var enableMenuBarGuardian = true

    var body: some Scene {
        Window("MacCare 5.1", id: "main") {
            ContentView(optimizer: optimizer)
        }
        .defaultSize(width: 980, height: 736)

        MenuBarExtra(isInserted: $enableMenuBarGuardian) {
            MenuBarRescueView(optimizer: optimizer)
        } label: {
            let alert = optimizer.snapshot.sustainedLoad || optimizer.health.isCritical
            let cpuText = optimizer.snapshot.cpu.map { String(format: "%.0f%%", $0) } ?? ""
            Label(
                alert ? "负载提醒 " + cpuText : cpuText,
                systemImage: alert ? "exclamationmark.triangle.fill" : "waveform.path.ecg"
            ).labelStyle(.titleAndIcon)
        }
        .menuBarExtraStyle(.window)
    }
}

/// 当开启「菜单栏极速急救」时关闭主窗口保留轻量守护，否则关闭最后一个窗口即退出。
final class AppLifecycle: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        let keepInMenuBar = UserDefaults.standard.object(forKey: "enableMenuBarGuardian") as? Bool ?? true
        return !keepInMenuBar
    }
}
