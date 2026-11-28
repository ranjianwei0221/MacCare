import SwiftUI
import AppKit

@main
struct MacCareApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var lifecycle
    @StateObject private var optimizer = Optimizer()
    @AppStorage("enableMenuBarGuardian") private var enableMenuBarGuardian = true

    var body: some Scene {
        WindowGroup("Mac Care", id: "main") {
            ContentView(optimizer: optimizer)
        }
        .defaultSize(width: 740, height: 640)

        MenuBarExtra(isInserted: $enableMenuBarGuardian) {
            MenuBarRescueView(optimizer: optimizer)
        } label: {
            let alert = optimizer.snapshot.loadInfo.isOverloaded || !optimizer.snapshot.freezeSuspects.isEmpty
            let cpuText = optimizer.snapshot.cpu.map { String(format: "%.0f%%", $0) } ?? ""
            Label(cpuText, systemImage: alert ? "exclamationmark.triangle.fill" : "gauge.with.dots.needle.67percent")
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
