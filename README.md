# TALOS Orbit (Intel x86_64 适配版)

> **Fork 说明**：本项目复刻自上游开源项目 [Hanhan758/talos-orbit](https://github.com/Hanhan758/talos-orbit)（v2.5.1），针对 **Intel 芯片 Mac（`x86_64`）** 进行了原生编译与适配，保留原项目的全部功能、界面设计与开源许可声明。
>
> - 原项目地址：<https://github.com/Hanhan758/talos-orbit>
> - 本仓库适配内容：
>   - 支持在 Intel (`x86_64`) Mac 上原生编译与运行 SwiftUI 客户端与 Rust 引擎（不再受限于 `arm64` / Apple Silicon）。
>   - 界面架构标识自动识别 `x86_64` / `arm64`（在 Intel Mac 上显示 `Intel x86_64`）。
>   - 打包脚本 `scripts/release-cask.sh` 按本机 `uname -m` 动态生成对应架构的归档包名。

面向 macOS（支持 Intel x86_64 与 Apple Silicon）的原生系统监测与存储管理工具。查看哪些目录增长最快，区分可重建的缓存和需要保留的工作资料，在清理或去重前核对影响范围。

**macOS 14 及以上 · Intel (x86_64) / Apple Silicon · SwiftUI + Rust**

[下载 v2.5.1（arm64 ZIP）](https://github.com/Hanhan758/talos-orbit/releases/download/v2.5.1/TALOS-Orbit-2.5.1-arm64.zip) · [SHA-256 校验文件](https://github.com/Hanhan758/talos-orbit/releases/download/v2.5.1/TALOS-Orbit-2.5.1-arm64.zip.sha256) · [发行说明](https://github.com/Hanhan758/talos-orbit/releases/tag/v2.5.1) · [安装与升级](#安装与升级) · [终端命令](#终端命令) · [许可](#许可)

![Orbit 浅色概览，磁盘容量圆环、系统活动与存储体检入口](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/09-overview-light.png)

本页 19 张截图沿用 v2.4.1 SwiftUI 视图使用示例数据离屏渲染。部分原生控件和材质使用静态兼容样式，路径、项目及读数仅作演示。

## v2.5.1 有什么变化

| 操作 | 新版行为 |
| --- | --- |
| 只读 CLI 别名 | `clean`、`orphans`、`ai-audit`、`ports`、`tools` 在 `--json` 下统一走零落盘只读通道（不创建密钥、不写计划、不返回 `planId` / `stopToken`），`--dry-run` 为兼容保留的空操作；人类可读汇总不再把受保护项计入"可安全释放"。 |
| 进程生命周期与客户端稳定性 | 修复未启动 `Process` 调用 `terminate()` 的闪退竞态；`applicationWillTerminate` 退出时同步清理子进程；处理 `SIGPIPE`；`serve` 通道增加 60s 请求超时且不自动重试；`teardownServe` 不再跨线程关闭正在读取的句柄。 |
| 安全边界与清理规则 | 修改锁新增进程存活与启动时间比对防 PID 复用，归档文件名校验并追加随机后缀；`.gemini/tmp`、`.qwen/tmp` 降级为 `reviewSlim` 并保护 `logs.json`、`checkpoint-*.json` 与 `chats/`；内置保护补充 `/usr/local/**` 与 `/opt/homebrew/**`；清理候选去重改为大小写不敏感。 |
| 去重与系统监测 | `lsof` 改为分批仅查目标文件并容忍无关告警；扫描时报告遗留 `.orbit-share-*` 暂存文件；目录同步补 `F_FULLFSYNC`；`ioreg` 加超时并移除 `join().unwrap()` panic 路径。 |
| MCP 与信号处理 | 改用无 `SA_RESTART` 的 `sigaction` 处理 SIGTERM/SIGINT；区分非法 UTF-8（`-32700`）与超长行；校验 JSON-RPC `id` 类型；明确 `orbit_tools` 的 `openWorldHint: true` 与 `--version` 行为；只读 CLI 别名跳过读 stdin。 |
| 发布脚本与界面细节 | 发布脚本默认 `mktemp -d`、校验 `Info.plist` 与 `Cargo.toml` 版本一致并自动生成 `.sha256`；确认弹窗执行前核对当前计划 id 快照；菜单栏 HUD 监听嵌套 `AiEcosystemStore`；`TalosBallWebView` 改用 `callAsyncJavaScript` 并补 `dismantleNSView`。 |

> 历史版本 `v2.5.0` 主要变更（已包含于本版）：

| 操作 | 新版行为 |
| --- | --- |
| AI 生态管家与清理 | 声明式覆盖 64+ 主流 AI 工具与启发式发现，统一按 `wholeDir` 子项展开口径统计，避免受保护子项掩盖可清理缓存；设置更新保护目录后同步重置并重扫 `AiEcosystemStore`。 |
| 只读 MCP 与 CLI | 新增零依赖 `orbit mcp` stdio 服务（7 个诊断/预览工具），走独立零落盘只读通道：不创建密钥或计划文件、不返回 `planId` / `stopToken`，并校验 JSON-RPC 2.0、空参数与 4 MiB 单行上限。 |
| 清理与安全边界 | 默认生产构建不再接受 `TALOS_ORBIT_SANDBOX_TRASH` 环境变量旁路，强制经原生 `NSFileManager` 移入废纸篓；重复文件扫描前置剪枝统一使用大小写不敏感自定义保护匹配。 |
| 客户端并发与错误提示 | 计划生成与全盘审计走独立进程避免 `serve` 重试双落盘；修复退出时 `terminateAll()` 主线程死锁隐患，区分主动取消与引擎异常退出并输出退出码/诊断摘要。 |
| 界面与视觉 | 全宽 Bento 磁贴与星轨视图、真实对象 Logo 替换及统一 L1 语义令牌；移除仓库遗留的 `TalosAskpass` 死代码。 |

> 历史版本 `v2.4.1` 安全性变更（已包含于本版）：

| 操作 | 行为 |
| --- | --- |
| 检查构建目录 | 可清理和受保护容量分开显示。同名目录列出所属项目，点击图例可按技术栈筛选。 |
| APFS 去重 | 交换前后核对文件身份、摘要、属性和占用状态。遇到并发写入或状态不明时优先保留两个版本，回执提供复核位置。 |
| 卸载应用 | 先核对应用本体。身份不明、重新运行、受保护或本体移除失败时，保留关联资料。 |
| 查看和停止进程 | 按进程展示监听地址，不采集完整命令行。停止前再次核对进程实例与监听端点。 |
| 检查项目与备份 | 工作树限于所选目录。修复默认备份入口，损坏或无法核验的清单会显示提示。 |
| 更新开发工具 | 按需探测工具，核对来源、权限和运行状态。Homebrew 更新前复核版本，完成后检查实际安装版本。 |

主程序和内置引擎分别签名并启用强化运行时，安装包不再包含旧密码助手。请先阅读[签名与安装说明](#安装与升级)。

## 从存储体检开始

### 这周哪些目录增长最快？

从概览底部或侧栏打开「存储体检 → 增长趋势」。首次检查建立基准，应用运行时默认每天记录一次常用目录。选择 1 天、7 天或 30 天对比变化。只有一天数据时，页面用圆环显示当天构成。

![增长趋势展示选定范围的总量、采样曲线和每个目录的变化](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/11-growth.png)

在「设置 → 保护与操作记录 → 容量历史」中可以暂停记录、清除容量采样或选择保留 7、30、91 个自然日。暂停后仍可手动查看本次统计。清除历史不会移除原文件或会话。自选目录的项目名会用本机密钥生成代号后再保存。

<details>
<summary>查看容量历史与保护设置</summary>

![设置中的容量历史开关、保留天数、清除历史与保护目录](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/19-settings.png)

</details>

### AI 会话里，图片和音频占多少？

「AI 资产」按类别展示总体占用，点圆环或图例筛选。打开「存储体检 → AI 深查」后，点「开始检查」才会分析近期会话与编辑器快照。

![AI 深查用圆环展示图片、音频和其他数据的占比，重复媒体单独显示](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/12-ai-depth.png)

左侧圆环以本次分析的日志文本为分母。右侧小环以其中的媒体为分母，计算同一文件内重复编码的比例。重复内容已经计入会话容量，**不能当作可释放空间**。

- 默认分析最近 7 天修改的 Codex 未压缩日志，每类最多 4,096 份、12 GiB，不解压历史文件。页面只显示汇总结果。
- Cursor 或 Grok Build 的快照来源由本机索引估算。快照包含某个目录，不能据此推断用户发送过消息或发生过上传。
- 点开列表行可查看路径和详细数据。右上角的信息按钮可查看统计范围与覆盖限制。

### 如何判断构建产物能否处理？

「构建产物」按 Rust、Node.js、Python、Swift 等类别展示分布。点「可清理」查看能加入清单的项目，点锁或信息按钮查看保留原因。近期活跃项目和 Git 工作树不默认勾选。包含已识别源码、数据库或交付文件的目录会整体保留。

![构建产物按技术栈分组，区分受保护与可清理容量，列出项目和目录](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/04-build-artifacts.png)

### 如何保留两份文件并共享存储？

在「重复文件」选择目录和大小下限。Orbit 先比对大小，再以 SHA-256 核对内容。左侧是保留来源，右侧是副本。展开一行可检查完整路径。所有副本默认不选中，下图展示手动选择后的状态。

![APFS 重复文件核对，展示来源、副本和可优化空间](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/13-duplicates.png)

确认后，符合条件的同卷文件通过 APFS 克隆共享数据块，保留两个独立路径。后续写入会重新占用空间。请先停止正在编辑或同步这些文件的任务，重要资料另做备份。如果回执提示部分完成，请先核对两个版本再继续。

### 哪些内容需要保留？

| 页面 | 核查范围 |
| --- | --- |
| 项目状态 | 查看本地工作树、未提交改动与合入状态。以本地主检出 HEAD 为基准，不刷新远端。要检查范围外的关联目录，请选择共同父目录。子模块需单独核验。 |
| 库与备份 | 常用位置只核对元数据。选择目录后可启用 SHA-256 验证支持的普通资源。未核验与缺失分开报告。文件校验不能代替恢复演练。 |
| 保护中心 | 内置保护覆盖会话、模型、凭据、数据库及常见源码和交付目录。可另加自定义路径。文件类型无法覆盖所有情况，重要资料应主动加入保护。 |

<details>
<summary>查看项目状态、库与备份、保护中心</summary>

![本地项目和工作树按需留意、待复核及保留分类](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/14-projects.png)

![库与备份核对清单及伴随文件，标记需要留意的项目](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/15-backups.png)

![保护中心展示内置类别和自定义保护范围](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/16-protection.png)

</details>

## 系统监测与日常管理

圆环中心显示磁盘可用空间。磁盘地图按文件身份去重硬链接，分别显示独占与共享容量。部分共享的 APFS 数据仍按克隆组估算。权限不足时统计可能不完整。

首次启动默认浅色，升级保留已有偏好。支持深色和跟随系统，右上角的黑洞由 Metal 绘制。打开「减弱动态效果」后显示静帧。

在「系统监测 → 网络」点按或拖动曲线，回看同一时刻的下载和上传速率。蓝色实线表示下载，青色虚线表示上传。最近 40 次采样保留在内存中，点列表按钮可查看数值。

![网络监测的下载和上传双曲线与环形时间刻度](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/17-network.png)

<details>
<summary>展开查看深色概览、AI 资产、端口、监测和应用管理等页面</summary>

#### 深色概览

![深色概览与立体磁盘圆环](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/01-cockpit.png)

#### AI 资产

![模型、配置、会话和缓存的分类占用](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/10-ai-assets.png)

#### 端口管理

同一进程监听的多个地址和端口会合并显示。停止该进程会影响全部相关连接，请先保存工作。如果确认期间进程发生变化，刷新后再核对。

![端口管理按进程合并监听地址](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/18-ports.png)

#### CPU 与内存

![按时间刻度回看 CPU 峰值与高占用进程](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/07-monitor.png)

#### 磁盘地图

![磁盘地图显示独占和共享空间](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/03-disk-sunburst.png)

#### 缓存清理

点选一行即可查看影响。选择「核对所选」并再次确认后，文件才会移入废纸篓。文件仍在废纸篓时，可用空间可能不会立即增加。

![缓存检查器标出需要重新下载的项目](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/08-clean-review.png)

![同一份缓存清单的气泡视图](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/02-clean-bubbles.png)

#### 应用管理与开发工具

![应用图标视图、运行和保护标识](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/05-apps-grid.png)

![开发工具的安装来源与更新状态](https://raw.githubusercontent.com/Hanhan758/talos-orbit/v2.4.1/docs/screenshots/06-dev-tools.png)

</details>

## 安装与升级

### 下载应用

1. 从 [GitHub Release](https://github.com/Hanhan758/talos-orbit/releases/tag/v2.5.1) 下载 `TALOS-Orbit-2.5.1-arm64.zip`。
2. 在下载目录运行下方命令，将输出与[发行页](https://github.com/Hanhan758/talos-orbit/releases/tag/v2.5.1)上的 SHA-256 对照。若不一致，请勿打开。
3. 升级前先在菜单栏退出 Orbit。解压 ZIP，将 `TALOS Orbit.app` 拖到“应用程序”文件夹。

```sh
shasum -a 256 TALOS-Orbit-2.5.1-arm64.zip
# 如已同时下载同名 .sha256 文件，也可以直接核验
shasum -a 256 -c TALOS-Orbit-2.5.1-arm64.zip.sha256
```

已发布的 `TALOS-Orbit-2.5.1-arm64.zip` SHA-256 为 `55b0880a9d159a01bd545c33c2e8d5172b383b497c477d0f49d19587070376a9`，与 Homebrew 配方一致。

本版主程序与引擎使用本地 ad-hoc 签名，已启用 Hardened Runtime。未使用 Developer ID，未经过 Apple 公证。macOS 可能阻止首次启动。如果系统无法验证来源，请核对下载地址和摘要，或按下方说明从源码构建。

### Homebrew

新版配方保留 macOS 的下载隔离检查。首次安装会同时注册 `orbit` 终端命令。

```sh
brew tap Hanhan758/talos-orbit https://github.com/Hanhan758/talos-orbit
brew install --cask talos-orbit
```

通过 Homebrew 安装的用户可以在退出 Orbit 后升级。

```sh
brew update
brew upgrade --cask talos-orbit
```

## 终端命令

```sh
orbit status             # 硬件负载与可用空间
orbit ai-audit           # 只读盘点 AI 资产
orbit clean --dry-run    # 预览缓存清单
orbit orphans --dry-run  # 预览疑似卸载残留
orbit ports              # 查看监听端口
orbit tools              # 查看开发工具
orbit status --json      # 供脚本读取
orbit ai-depth --json    # 在本机按需分析近期会话与快照索引
orbit mcp                # 启动零落盘只读 MCP stdio 服务
```

直接下载 ZIP 的用户也可以调用包内引擎。例如，应用安装在默认位置时运行以下命令。

```sh
"/Applications/TALOS Orbit.app/Contents/Resources/Tools/talos-orbit-engine" status --human
```

## 从源码构建（Intel x86_64 / Apple Silicon）

准备 Swift 6 工具链（推荐 Xcode 26）、macOS SDK 和支持 Rust 2024 edition 的工具链。进入仓库根目录后运行以下命令。构建输出写到新的临时目录，不会覆盖现有安装。

```sh
(cd engine && cargo test --locked)
(cd app && swift test)
out="$(mktemp -d)"
./scripts/build-app.sh "$out"
open "$out/TALOS Orbit.app"
```

## 许可

TALOS Orbit 采用 [Source-Available Non-Commercial License](LICENSE)。本次发行面向个人学习、非商业研究与技术交流。请保留品牌、版权和组件许可声明。

等待动画使用 [sam70361/emotion-ball](https://github.com/sam70361/emotion-ball/tree/b406eeb20a1b1ae0084d4006e77cc74e28be009d) 的引擎和表情数据。球形角色的视觉形象禁止商用。详见 [来源记录](app/Resources/TalosBall/runtime/SOURCE_ATTRIBUTION.md)、[组件许可](app/Resources/TalosBall/runtime/LICENSE)、[商业许可说明](app/Resources/TalosBall/runtime/LICENSE-COMMERCIAL.md) 和 [NOTICE](app/Resources/TalosBall/runtime/NOTICE.md)。

Rust 依赖的版本、来源和许可见[第三方组件声明](app/Resources/Rust-Licenses.txt)。这些许可也随安装包提供。
