# AGComputerUse

[![Platform: macOS 15+](https://img.shields.io/badge/platform-macOS%2015%2B-000000?logo=apple)](https://www.apple.com/macos/)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Node.js 22+](https://img.shields.io/badge/Node.js-22%2B-339933?logo=node.js&logoColor=white)](https://nodejs.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](./LICENSE)

[English](./README.md) | **简体中文**

**面向 Google Antigravity 的 macOS 后台无感桌面自动化（Computer Use）插件。**

AGComputerUse 让 Antigravity 智能体能够**在后台**查看并操作 macOS 桌面应用——不抢占键盘焦点、不把被遮挡的窗口拉到前台、也不移动你的物理鼠标指针——让你安心继续当前工作，同时在完全可控的安全护栏下自动完成桌面任务。

---

## 核心使用特点

- **真正后台无感操作：** 在后台完成查看、点击、输入、快捷键、滚动和窗口管理，不打断你正在使用的窗口，也不会劫持鼠标光标。
- **响应快、省 Token、低开销：** 优先直接理解窗口界面结构，无需反复全屏截图，仅在确实需要视觉定位时按需截取单窗口画面，显著减少上下文膨胀与 CPU/电量消耗。
- **跨应用、中文输入与多屏兼容：** 覆盖 macOS 原生应用、Electron/Chromium 桌面应用及主流浏览器，完整支持中文/Unicode 输入、自适应键盘布局快捷键以及多显示器 Retina 坐标精准换算。
- **安全的前台回退（仅在你明确同意时）：** 默认始终采用无打扰后台交互；若个别应用确实需要前台焦点，会先征求你的明确确认，短暂完成操作后立即恢复原来的前台应用与鼠标位置。
- **开箱即用的应用分级安全护栏：** 内置实用权限分级（`deny`、`view_only`、`ask`、`allow`）——系统安全弹窗、Touch ID 认证和密码管理器默认严格拦截，浏览器默认只读，终端与 IDE 写入前弹窗确认，日常效率应用直接后台顺畅运行。
- **菜单栏实时状态与一键急停：** 菜单栏常驻轻量级 **`AG·CU`** 图标，可随时查看当前操作目标与系统权限状态，并支持一键**暂停所有自动化**或**立即终止守护进程**。
- **默认关闭、按需启用、一键装卸：** 插件默认以关闭状态安装，直到你在 Antigravity 中主动开启才会生效；提供引导式权限配置、策略文件热更新以及无残留卸载。

---

## 整体架构

```text
Google Antigravity
 ├── PreToolUse Hook (hooks.json -> scripts/pre-tool-guard.mjs)
 │     └── 工具执行前校验策略，并向 daemon.sock 登记短时授权票据
 ├── Rules & Skill (rules/AGENTS.md, skills/ag-computer-use/SKILL.md)
 └── Stdio MCP Server (mcp-server/dist/index.js — Node.js 22+ / TypeScript)
       │  JSON-RPC 2.0 over AF_UNIX (0600, 同 UID 校验)
       ▼
 AGComputerUseDaemon.app (Swift 6 LSUIElement 单例守护进程 + 菜单栏 AG·CU)
  ├── Perception : WindowRegistry · AXTreeExtractor · SnapshotStore · WindowCapturer
  ├── Execution  : Tier1AXExecutor · Tier2BackgroundInput · Tier3ForegroundInput · WindowManager
  └── Security   : PolicyEngine · PeerVerifier (KERN_PROCARGS2) · ApprovalAlertPresenter
```

---

## 环境要求

- **macOS 15.0+**（Apple Silicon 或 Intel）
- **Xcode Command Line Tools**，包含 **Swift 6.0+**（`swift --version`）
- **Node.js >= 22.0.0**（`node -v`）
- **Google Antigravity**

---

## 快速开始

### 1. 克隆、构建并安装

```bash
git clone https://github.com/realerikk0/AGComputerUse.git
cd AGComputerUse
make install
```

`make install`（即 `./scripts/install-plugin.sh`）会自动完成以下步骤：
1. 构建并代码签名 `AGComputerUseDaemon.app`，安装到 `~/Library/Application Support/AGComputerUse/AGComputerUseDaemon.app`。
2. 安装依赖并编译 `mcp-server/` 至 `mcp-server/dist/`。
3. 将插件安装到 `~/.gemini/config/plugins/ag-computer-use`（如需复制静态文件而非符号链接，可使用 `make install-copy`），并**仅在已安装目录内**生成适配 Electron 的 `mcp_config.json` 与 `hooks.json`，保持源码仓库整洁。
4. 若 `~/.gemini/config/ag-computer-use-policy.json` 不存在，自动生成默认安全策略文件（权限 `0600`）。

> **提示：** 如需自定义默认截图传递模式（`file`、`inline` 或 `none`），可传入 `--screenshot-mode` 参数：
> ```bash
> ./scripts/install-plugin.sh --screenshot-mode none
> ```

### 2. 在 Antigravity 中启用插件

1. 重启 **Google Antigravity**，使系统识别新安装的 `~/.gemini/config/plugins/ag-computer-use`。
2. 打开 **Settings → Plugins**，手动开启 **AG Computer Use**（插件默认配置 `"disabled": true`，需显式启用）。

### 3. 授予 macOS 系统权限（TCC）

在 Antigravity 中调用 `health_check`（或点击菜单栏 **`AG·CU`** 图标）打开系统设置并授予以下权限：

1. **系统设置 → 隐私与安全性 → 辅助功能（Accessibility）** → 开启 **AGComputerUseDaemon**。
2. **系统设置 → 隐私与安全性 → 录屏与系统录音（Screen & System Audio Recording）** → 开启 **AGComputerUseDaemon**（仅在使用 `screenshot_mode: "file"` 或 `"inline"` 时需要；纯辅助功能树模式 `"none"` 无需录屏权限）。

---

## 代码签名与权限持久化

macOS 会将“辅助功能”与“录屏”权限绑定到应用的代码签名身份。[`scripts/build-daemon-app.sh`](./scripts/build-daemon-app.sh) 会按以下优先级自动选择最佳签名证书：

1. 显式指定的 `CODESIGN_IDENTITY` 环境变量（若已设置）
2. 保留现有 `AGComputerUseDaemon.app` 已使用的有效签名证书（避免多证书机器重建后权限失效）
3. 钥匙串中任意有效的 `Developer ID Application: ...` 证书
4. 钥匙串中任意有效的 `Apple Development: ...` 证书
5. 本地自签名证书 `AGComputerUse Local Signing`
6. 临时签名（ad-hoc `-`）回退

> **没有 Apple Developer 账号？** 临时签名（ad-hoc）可直接运行，但每次重新编译守护进程后 macOS 可能会要求重新勾选权限。若想在不购买开发者账号的情况下跨构建持久化 TCC 权限，可在 **钥匙串访问 → 证书助理 → 创建证书** 中创建一个名为 **`AGComputerUse Local Signing`** 的“代码签名”自签名证书，然后重新执行 `make build-daemon`。

---

## 安全策略（`~/.gemini/config/ag-computer-use-policy.json`）

策略优先级：**硬编码系统安全底线** > `deny` > `view_only` > `ask` > `allow` > `default_tier`（默认 `ask`）。

| 级别 | 读取（`get_window_state`） | 写入（`act_element`、`bg_*`、`manage_window`） | 默认示例应用 |
| :--- | :---: | :---: | :--- |
| **`deny`** | 禁止（不发 AX IPC，标题脱敏） | 禁止 | Antigravity、1Password、Bitwarden、KeePassXC、Dashlane、钱包、金融类 + 硬编码系统安全底线 |
| **`view_only`** | 允许 | 禁止 | Safari、Chrome、Arc、Firefox、Brave、Edge |
| **`ask`** | 允许 | 需用户确认 | Terminal、iTerm2、Warp、Kitty、Ghostty、VS Code、Cursor、Xcode、Slack、邮件及未知应用 |
| **`allow`** | 允许 | 允许后台操作（`allow_foreground: true` 仍需确认） | 备忘录、计算器、文本编辑、预览、日历、提醒事项 |

你可以随时编辑 `~/.gemini/config/ag-computer-use-policy.json`，修改会自动热加载而无需重启守护进程。若配置文件 JSON 损坏或包含非法策略值，Hook 与守护进程都会自动**安全闭环（Fail-Closed，默认拒绝）**。

---

## 提供的 MCP 工具

| 工具名 | 说明 |
| :--- | :--- |
| `health_check` | 检查守护进程 PID、macOS 版本、TCC 权限状态、SkyLight 能力探测、暂停状态与当前策略摘要。 |
| `list_windows` | 列出打开的 macOS 窗口，包含 `window_id`、`bundle_id`、窗口标题、屏幕坐标、最小化状态及 `policy_tier`。 |
| `get_window_state` | 提取精简的交互式辅助功能树（带 `e1`、`e2` 等临时句柄）、多屏/Retina 坐标换算元数据以及可选的 `<=1280px` JPEG 单窗截图（`file` / `inline` / `none`）。 |
| `act_element` | 第一级语义操作（`press`、`confirm`、`set_value`、`focus`、`show_menu`、`increment`、`decrement`），在适用时自动回退至后台或前台输入。 |
| `bg_click` | 在目标窗口 `(x, y)` 发送后台点击，支持 `window_points`、`image_px`、`screen_points` 坐标系、左/中/右键、连击及修饰键。 |
| `bg_type` | 向目标窗口后台输入 Unicode/中文文本（可选先定位 `ref_id`），支持 `clear_existing` 与 `submit`。 |
| `bg_key` | 向目标窗口发送自适应键盘布局的按键或组合快捷键（`cmd`、`shift`、`alt`、`ctrl`），支持重复次数。 |
| `bg_scroll` | 在目标窗口 `(x, y)` 发送后台滚轮事件（沿用 Web 习惯：正数向下滚动，负数向上滚动）。 |
| `manage_window` | 移动、调整大小、设置边界、最小化、取消最小化、关闭窗口，或在显式传 `allow_foreground: true` 时激活窗口到前台。 |

---

## 开发、测试与卸载

```bash
make build        # 构建 Swift 守护进程 .app 与 TypeScript MCP Server
make test         # 运行 Swift 单元测试（-warnings-as-errors）与 MCP Server 测试集
make smoke        # 运行基于 Calculator.app 的真实后台无感冒烟测试
make verify       # 在剥离 PATH 的模拟 Electron 环境下运行端到端插件验证
make uninstall    # 卸载已安装插件并清理缓存（默认保留策略文件与 .app 以维持权限）
```

如需彻底清除（包括守护进程 `.app` 与用户策略文件）：

```bash
./scripts/uninstall-plugin.sh --purge-all
```

---

## 技术说明与局限性

- **SkyLight 私有符号依赖：** 第二级“无抬升窗口焦点”通过 `dlopen`/`dlsym` 动态加载 `SkyLight.framework` 中的 `SLPSPostEventRecordTo` 以及 `HIServices.framework` 中的 `_AXUIElementGetWindow` / `GetProcessForPID`。若未来 macOS 版本移除或变更这些符号，守护进程会平滑降级至公开 `CGEvent.postToPid` 与显式第三级回退，不会崩溃。
- **密码框与敏感信息脱敏：** 密码输入框（`AXSecureTextField` 的 role 或 subrole）不会被辅助功能 API 读取；常见 API Key/Token 在返回给模型前会被自动脱敏。但需注意视觉截图（`file` / `inline`）会如实记录屏幕上可见像素，请确保敏感应用保持在 `deny` 级别。
- **单用户本地通信隔离：** `daemon.sock` 创建于 `0700` 目录内且权限为 `0600`，连接建立时通过 `getpeereid`（同 UID 校验）以及 `LOCAL_PEERPID` / `KERN_PROCARGS2` 核验调用进程身份。

---

## 开源协议

本项目基于 [MIT License](./LICENSE) 开源。
