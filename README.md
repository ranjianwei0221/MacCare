<div align="center">
  <img src="docs/images/icon.png" alt="Mac Care Icon" width="96" />
  <h1>Mac Care</h1>
  <p>原生 SwiftUI / AppKit 编写的轻量级 macOS 系统健康监测、卡死急救与清理维护工具</p>
  <p>
    <img src="https://img.shields.io/badge/macOS-13.0%2B-007AFF?style=flat-square&logo=apple&logoColor=white" alt="macOS 13.0+" />
    <img src="https://img.shields.io/badge/Apple%20Silicon-arm64-34C759?style=flat-square" alt="Apple Silicon" />
    <img src="https://img.shields.io/badge/Swift-5-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5" />
    <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" />
    <a href="https://github.com/ranjianwei0221/MacCare/releases/tag/v4.0">
      <img src="https://img.shields.io/badge/Release-v4.0-orange?style=flat-square" alt="Release v4.0" />
    </a>
  </p>
</div>

零第三方依赖，打包体积约 2.6 MB。

## 界面预览

### 概览与健康评分
![Mac Care 概览与健康评分](docs/images/overview.png)

### 核心页面一览

<table>
  <tr>
    <td align="center" width="50%">
      <strong>卡死急救中心 &amp; 8 项组件一键重启</strong><br/><br/>
      <img src="docs/images/freeze-rescue.png" alt="卡死急救中心" />
    </td>
    <td align="center" width="50%">
      <strong>全量进程管理 &amp; 四级强杀策略</strong><br/><br/>
      <img src="docs/images/process-manager.png" alt="全量进程管理" />
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <strong>一键体检、过期缓存扫描 &amp; 深度空间清理</strong><br/><br/>
      <img src="docs/images/optimization.png" alt="清理与优化" />
    </td>
    <td align="center" width="50%">
      <strong>菜单栏常驻极速急救弹窗</strong><br/><br/>
      <img src="docs/images/menubar-rescue.png" alt="菜单栏极速急救" width="340" />
    </td>
  </tr>
</table>

## 核心功能

- **概览与健康评分**：实时采集 CPU 使用率、内核内存压力（`kern.memorystatus_vm_pressure_level` 与应用/联动/压缩/交换细分）、磁盘可用空间、系统负载与温控状态，给出综合健康评分与处理建议。
- **卡死急救中心 & 菜单栏守护**：
  - 自动检测不可中断等待（`U`）、僵尸进程（`Z`）、子进程风暴（PPID 扇出）、长期残留孤儿进程，以及 `kernel_task` 保护机制根因归因。
  - 一键重启 8 项常用系统组件：访达 (Finder)、程序坞 (Dock)、菜单栏与控制中心、输入法、iCloud 同步、音频服务、蓝牙守护进程、Spotlight 索引。
  - 开启「菜单栏极速急救」后，关闭主窗口可在菜单栏常驻轻量守护，支持导出诊断报告。
- **进程管理与分级强杀**：支持按 CPU、内存、累计耗时、异常优先排序及按全部/异常/应用/后台/系统筛选；内置四级终止策略（受保护 / 常规 / 系统·自恢复 / 系统·需管理员），支持优雅退出、`SIGKILL` 强杀及进程树自底向上终止。
- **清理与优化**：交互式勾选释放内存；按应用分组只读扫描过期缓存（默认跳过系统与常见办公/安全类应用缓存，自动保护 `.db` / `.sqlite` / `.plist` / `.lock` 等状态文件）；支持过期日志、开发缓存与废纸篓清理。
- **系统与自启**：展示设备硬件与电池健康档案，支持检查系统更新，以及用户级开机自启项（LaunchAgents）管理与异常退出识别。

## 下载与安装

- 运行环境：**macOS 13.0 (Ventura) 及以上**，预编译安装包适用于 **Apple Silicon (arm64)** Mac。
- 前往 [GitHub Releases](https://github.com/ranjianwei0221/MacCare/releases) 下载 `MacCare-v4.0-arm64.zip`。
- 解压后将 `MacCare.app` 拖入「应用程序 (`/Applications`)」文件夹。

### 首次打开说明

当前预编译版本使用 ad-hoc 签名（未经 Apple 公证）。若 macOS 提示“无法验证开发者”或“已损坏，无法打开”，请在终端执行以下命令移除隔离属性后重新打开：

```bash
xattr -cr /Applications/MacCare.app
```

## 从源码编译

需要 macOS 13.0+ 与 Xcode Command Line Tools（Intel Mac 可通过本机源码编译生成 `x86_64` 版本）：

```bash
git clone https://github.com/ranjianwei0221/MacCare.git
cd MacCare
./build.sh
```

编译完成后，应用包位于 `build/MacCare.app`。

## 许可证

本项目基于 [MIT License](LICENSE) 开源。
