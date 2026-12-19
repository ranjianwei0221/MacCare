<div align="center">
  <img src="docs/images/icon.png" alt="Mac Care Icon" width="96" />
  <h1>Mac Care</h1>
  <p>原生 SwiftUI / AppKit 编写的轻量级 macOS 系统健康监测、卡死急救与清理维护工具</p>
  <p>
    <img src="https://img.shields.io/badge/macOS-13.0%2B-007AFF?style=flat-square&logo=apple&logoColor=white" alt="macOS 13.0+" />
    <img src="https://img.shields.io/badge/Apple%20Silicon-arm64-34C759?style=flat-square" alt="Apple Silicon" />
    <img src="https://img.shields.io/badge/Swift-5-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5" />
    <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" />
    <a href="https://github.com/ranjianwei0221/MacCare/releases/tag/v5.1">
      <img src="https://img.shields.io/badge/Release-v5.1-orange?style=flat-square" alt="Release v5.1" />
    </a>
  </p>
</div>

零第三方依赖，打包体积约 2.9 MB。

## v5.1 新增与优化

- **「智能优化」一键按钮**：在概览、卡顿诊断、清理与优化及菜单栏弹窗均提供入口。执行双次核验采样（间隔 1.5 秒）过滤瞬时波动，自动结束卡死/持续异常进程（先尝试优雅退出 / `SIGTERM`，超时无响应自动升级 `SIGKILL`），同步刷新 DNS、扫描过期缓存，并输出健康分与内存压力前后对比报告。
- **卡死系统进程终止能力**：
  - 用户级系统组件（如 `Finder`、`Dock`、`cfprefsd`、`cloudd`、`bird`、输入法等）支持直接重启或强制结束；重启超时未退出时自动升级 `SIGKILL`。
  - 高权限系统进程（`root` / 其他系统账户）通过 `sysctl kinfo_proc` 补充跨用户身份戳读取，支持管理员授权（触控 ID / 密码）结束或强制结束；路径经 Base64 编码防命令注入并在提权 shell 内二次核对 `UID` 与路径。
  - 对 SIP 保护、不可中断等待（`U`）与僵尸进程（`Z`）提供明确状态提示，核心会话进程（`WindowServer`、`loginwindow`、`launchd`、`kernel_task`、`MacCare5` 与 `SystemExtensions`）依然严格保护。
- **性能趋势图与应用归组**：支持 1 / 5 / 30 分钟趋势切换，进程列表支持按应用归组汇总 CPU 与内存。

## 界面预览

### 概览与健康评分
![Mac Care 概览与健康评分](docs/images/overview.png)

### 核心页面一览

<table>
  <tr>
    <td align="center" width="50%">
      <strong>卡顿诊断 &amp; 8 项系统组件一键重启</strong><br/><br/>
      <img src="docs/images/freeze-rescue.png" alt="卡顿诊断" />
    </td>
    <td align="center" width="50%">
      <strong>进程管理 &amp; 系统进程分级结束</strong><br/><br/>
      <img src="docs/images/process-manager.png" alt="进程管理" />
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <strong>智能优化、异常进程处置 &amp; 深度清理</strong><br/><br/>
      <img src="docs/images/optimization.png" alt="清理与优化" />
    </td>
    <td align="center" width="50%">
      <strong>菜单栏常驻监测 &amp; 一键智能优化</strong><br/><br/>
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
- **清理与优化**：「智能优化」自动处理异常进程并刷新 DNS；「一键安全体检」保持只读扫描。支持交互式勾选释放内存，按应用分组安全清理过期缓存（默认跳过系统与常见办公/安全类应用缓存，自动保护 `.db` / `.sqlite` / `.plist` / `.lock` 等状态文件），以及过期日志、开发缓存与废纸篓清理（清理前二次核对文件身份与时间）。
- **系统与自启**：展示设备硬件与电池健康档案，支持检查系统更新，以及用户级开机自启项（LaunchAgents）管理与异常退出识别。

## 下载与安装

- 运行环境：**macOS 13.0 (Ventura) 及以上**，预编译安装包适用于 **Apple Silicon (arm64)** Mac。
- 前往 [GitHub Releases](https://github.com/ranjianwei0221/MacCare/releases) 下载 `MacCare-v5.1-arm64.zip`。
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
./test.sh
./build.sh
```

编译完成后，应用包与压缩包位于 `build/` 下的新目录（具体路径记录在 `build/latest.txt`）。

## 许可证

本项目基于 [MIT License](LICENSE) 开源。
