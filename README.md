# 环带斗牌求解器 (Huandai Card Solver)

[![Version](https://img.shields.io/badge/version-v6.4.3-38BDF8.svg)](CHANGELOG.md)
[![Platform](https://img.shields.io/badge/platform-Windows%2010%20%2F%2011%20PC-0EA5E9.svg)](#系统与画面要求必读)
[![Dependencies](https://img.shields.io/badge/dependencies-Zero%20(Single--File%20EXE)-10B981.svg)](#快速开始)
[![License](https://img.shields.io/badge/license-MIT-F59E0B.svg)](LICENSE)

面向《明日方舟：终末地》内置小游戏「环带斗牌」的**单文件、零依赖、纯本地离线 AI 求解与记牌悬浮工具**。内置纯 C# ONNX 推理引擎，直接打包开源斗地主强化学习模型 **DouZero-WP（ICML 2021）**，无需安装 Python、PyTorch、ONNX Runtime 或任何运行库，**下载单个 `.exe` 放到桌面双击即可运行**。

> **免责与安全声明**
> - 本项目仅供**开源技术研究与本地训练模式陪练参考**，与游戏官方无任何关联。
> - **纯本地离线只读运行**：零联网、不读取游戏内存、不访问游戏进程、不注入 DLL、不包含任何自动点击或键鼠模拟操作；所有出牌与夺权均由玩家参考后手动操作。
> - 请自行遵守游戏用户协议，**严禁用于破坏真人对局公平性的违规用途**，使用本项目产生的一切风险由使用者自行承担。

---

## 系统与画面要求（必读）

- **仅支持 Windows PC 端**：Windows 10（2004 及以上）或 Windows 11（内置 Windows PowerShell 5.1 与 .NET Framework 4.x，零外部依赖；**暂不支持手机、平板、macOS 或模拟器**）。
- **必须使用窗口模式 / 无边框窗口模式**：
  - 本工具以系统悬浮窗叠加显示在游戏上方，**不支持独占全屏**（独占全屏会遮挡悬浮窗并导致抓屏失败），请在游戏设置中切换为**窗口模式**或**无边框窗口模式**；
  - 程序会自动锁定 `Endfield` 窗口客户区坐标，窗口可随意拖动位置（但不要拖出屏幕边缘）。
- **支持的画面比例**：
  - 视觉定位区域基于标准 **16:9** 画面比例标定（推荐 `1920×1080`、`2560×1440`、`3840×2160`、`1600×900`、`1280×720` 等标准 16:9 分辨率，宽高比约 `1.75–1.80`）；
  - 暂不保证 **21:9 / 32:9 带鱼屏** 或极端非 16:9 比例下的定位精度（带鱼屏玩家可将游戏设为 **16:9 窗口模式**即可完美识别）。

---

## 关于「防录屏」开关的真正作用（重要说明）

界面底部的 **`防录屏`** 开关，**其设计初衷并不是为了“防录屏”，而是为了解决“视觉识别防自遮挡”问题**：
- **常态强烈建议保持开启（默认开启）**：底层调用 Windows 原生 `WDA_EXCLUDEFROMCAPTURE` 接口，让本求解器的视觉抓屏能够**直接穿透悬浮窗本身**读取背后的游戏牌面。开启后，你可以把求解器自由叠放在牌桌任意位置（甚至盖在顶部底牌上），完全不会遮挡识别视野；附带效果是 OBS 录屏和系统截屏也不会拍到悬浮窗。
- **仅在需要录屏 / 截图展示求解器时才关闭**：关闭后录屏与截屏可以正常拍到求解器，但此时悬浮窗也会挡住背后游戏画面；虽然底层已加入自遮挡屏蔽避免误读自身 UI 数字，**仍请务必把求解器拖动或自由缩放到不遮盖底牌、出牌区、手牌与左右玩家余牌数字的位置**（例如顶部边缘空白处或副屏）。

---

## 核心特性

1. **严格顺时针牌桌建模（`我 → 左家 → 右家 → 我`）**
   - 精准映射 `landlord.onnx` / `landlord_up.onnx` / `landlord_down.onnx` 三套角色网络，彻底杜绝逆时针错位导致的压错目标或非法推荐。
2. **开局两轮「夺权」全识别 + 贝叶斯条件决策**
   - 自动识别转盘选中的起始夺权黄旗（`▼⚑ / ◀⚑ / ▶⚑`）与左右家 `抢夺上位` / `放弃` 气泡；
   - 按「累计 2 次夺权或两家皆弃即成军阀」规则，对剩余 37 张未知牌进行贝叶斯后验加权，动态计算条件军阀胜率、拓荒胜率与抢成概率（`二次锁死必成` / `两家皆弃必成` / `拥终审权` / `约XX%抢成`）。
3. **实时最优出牌求解 + 严格终局胜率标定**
   - 结合手牌、15 列外牌统计、底牌状态、左右家 HUD 真实余牌 OCR 与历史动作序列，数毫秒内输出最优出牌与备选方案；
   - **抬牌预选防抖护盾**：对称化抬牌识别 + HUD 手牌数一致性校验，拨动预选手牌时零漏牌、胜率稳如磐石；
   - **真实胜率上限标定**：神经网络估计胜率严格限制在 `0.5%–99.5%`，仅在数学确定必胜/必败（一手致胜、放 1 张队友必胜、压不住 1 张军阀必败）时才显示 `100.0%` / `0.0%`。
4. **双校验缺张自动补全 + 非法牌型隔离**
   - 专项强化邻牌阴影下的桌面 `10` 识别；
   - 结合斗地主合法压牌规则与 HUD 余牌差，自动补全顺子/连对内部缺张（如 `K Q J 9 8 7 → K Q J 10 9 8 7`、`J J 9 9 → J J 10 10 9 9`）与对子/三张/炸弹漏张，并对无法补全的残缺动画严格隔离，绝不拿非法牌型参与计算。
5. **丝滑原生窗口体验**
   - **独立后台抓屏线程**（`AsyncVisionWorker`），拖动、缩放与点击全程 60–144Hz 零卡顿；
   - **原生 `WindowChrome` 四边/四角等比自由放缩**（支持 Win11 硬件圆角、硬件半透明滑轨与尺寸记忆）；
   - **歌词式 2 行滚动出牌日志**、**终局自动待机 & 4 路自动开新局**、变化触发式轻量滚动日志（`logs\session-YYYYMMDD.log`）。

---

## 快速开始

### 方式一：单文件绿色版（推荐）

1. 从右侧 **[Releases](../../releases)** 下载单个文件 **`HuandaiCardSolver-v6.4.3-win64.exe`**（约 16.3 MB，已内嵌全部模型与图标，无需解压、无需附带任何文件夹）；
2. 直接放到桌面或任意位置（可随意重命名为 `环带斗牌求解器.exe`），将游戏设为 **16:9 窗口模式或无边框窗口模式**；
3. 双击该 `.exe` 即可无黑框秒启（再次双击会自动唤起已打开的悬浮窗，不会重复多开）；
4. 拖动顶部标题栏移动位置，拖动四边/四角自由等比缩放；常态保持底部 `防录屏` 开启即可随意叠放。

> - **桌面零杂物**：独立单文件模式下，配置文件（`config.json`）与诊断日志（`logs/`）默认自动存放在 `%LocalAppData%\HuandaiCardSolver\`，不会在桌面生成多余文件；如需绿色便携模式，传入 `--portable` 参数或在同目录放置 `config.json` 即可。
> - **SmartScreen / 防误报说明**：本 `.exe` 未购买商业代码签名证书，首次从网页下载运行时 Windows SmartScreen 可能会提示“未知发布者”，点击「更多信息 → 仍要运行」即可。若更倾向完全自查自编译，可使用下方方式二，3 秒钟从明文源码自行编译出完全一致的单文件 `.exe`。

### 方式二：从源码直接运行或自行编译 EXE

本仓库全部源码完全透明，且编译**无需安装 Visual Studio 或 .NET SDK**（仅调用 Windows 10/11 自带的 .NET Framework 4.x `csc.exe`）：

```powershell
# 一键编译出单文件 dist\环带斗牌求解器.exe
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\build-exe.ps1

# 或免编译直接从源码运行
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\run-from-source.ps1
```

---

## 目录结构

```text
huandai-card-solver/
├── src/
│   ├── Program.cs               # 单文件 EXE 原生宿主（免解压内存直读模型、无黑框、单实例互斥）
│   ├── huandai-helper.ps1       # WPF 悬浮窗界面、状态机、日志与 16 项自动化测试
│   ├── HuandaiVision.cs         # 后台抓屏线程、牌面/HUD/夺权视觉识别、原生窗口缩放与防遮挡
│   ├── DouDizhuAI.cs            # 顺时针斗地主规则引擎、合法性校验、终局判定与 PIMC 兜底
│   ├── DouZeroPure.cs           # 零依赖纯 C# ONNX 解析与 DouZero-WP 推理引擎（支持文件/内存流直读）
│   ├── app.ico                  # 专属多尺寸程序图标（16–256px）
│   └── app.manifest             # PerMonitorV2 DPI 与无管理员权限清单（asInvoker）
├── models/                      # DouZero-WP 预训练权重（编译时自动 GZip 内嵌进 EXE）
│   ├── landlord.onnx
│   ├── landlord_up.onnx
│   └── landlord_down.onnx
├── scripts/
│   ├── build-exe.ps1            # 一键零依赖编译单文件 EXE
│   └── run-from-source.ps1      # 开发者源码直跑与测试入口
├── README.md
├── CHANGELOG.md
├── LICENSE
└── THIRD_PARTY_NOTICES.md
```

---

## 遇到 Bug / 识别异常如何反馈？（3 步搞定）

1. **一键导出脱敏日志**：点击悬浮窗右下角 **`日志`** 按钮，程序会自动在桌面生成一份 **`环带斗牌求解器-诊断报告-YYYYMMDD-HHMMSS.txt`** 并打开文件夹选中它；
   - 报告仅包含屏幕分辨率、DPI、游戏窗口比例、权重加载状态与文字版状态机轨迹，**已自动脱敏，不含你的电脑用户名、本地路径、游戏截图或 UID**；
2. **提交到 GitHub Issues（推荐，支持直接拖拽文件）**：
   - 打开本仓库的 **[Issues → New Issue](../../issues/new)**；
   - 简单写一句你遇到的问题（例如“第几回合漏识别了什么牌”或“无法启动”），然后**直接把桌面上那个 `.txt` 报告文件用鼠标拖进 GitHub 输入框里**，点提交即可；
3. 如果没有 GitHub 账号，也可以直接把桌面导出的 `.txt` 文件通过 B 站私信发送给作者。

---

## 运行自动化测试

项目内置 **18 套**端到端自动化回归测试，支持单文件 EXE 与源码双模式验证：

```powershell
# 测试单文件 EXE
.\dist\环带斗牌求解器.exe -TestOnly

# 或测试源码
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\run-from-source.ps1 -TestOnly
```

若要额外运行本地实机截图回归测试，将无损截图目录设为环境变量即可：

```powershell
$env:HUANDAI_TEST_SHOTS = "你的本地截图目录"
.\dist\环带斗牌求解器.exe -TestOnly
```

---

## 致谢与协议

- 神经网络模型权重来自开源项目 **[kwai/DouZero](https://github.com/kwai/DouZero)**（Apache-2.0 License，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)）。
- 本项目原创代码采用 **[MIT License](LICENSE)** 开源。
