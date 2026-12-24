# 环带斗牌求解器 (Huandai Card Solver)

[![Version](https://img.shields.io/badge/version-v6.2.0-38BDF8.svg)](CHANGELOG.md)
[![Platform](https://img.shields.io/badge/platform-Windows%2010%20%2F%2011-0EA5E9.svg)](#系统要求)
[![Dependencies](https://img.shields.io/badge/dependencies-Zero%20(Native%20Win%20PS%20%2B%20C%23)-10B981.svg)](#快速开始)
[![License](https://img.shields.io/badge/license-MIT-F59E0B.svg)](LICENSE)

面向《明日方舟：终末地》内置小游戏「环带斗牌」的**零依赖、纯本地离线 AI 求解与记牌悬浮工具**。内置纯 C# ONNX 推理引擎，直接加载开源斗地主强化学习模型 **DouZero-WP（ICML 2021）**，无需安装 Python、PyTorch 或 ONNX Runtime，解压双击即可运行。

> **免责与安全声明**
> - 本项目仅供**开源技术研究与本地单机/训练模式辅助参考**，与游戏官方无任何关联。
> - **纯本地离线只读运行**：零联网、不读取游戏内存、不访问游戏进程、不注入 DLL、不包含任何自动点击或键鼠模拟操作；所有出牌与夺权均由玩家参考后手动操作。
> - 请自行遵守游戏用户协议，使用本项目产生的一切风险由使用者自行承担。

---

## 核心特性

1. **严格顺时针牌桌建模（`我 → 左家 → 右家 → 我`）**
   - 精准映射 `landlord.onnx` / `landlord_up.onnx` / `landlord_down.onnx` 三套角色网络，避免逆时针错位导致的压错目标或非法出牌。
2. **开局两轮「夺权」全识别 + 贝叶斯条件决策**
   - 自动识别转盘选中的起始夺权黄旗（`▼⚑ / ◀⚑ / ▶⚑`）以及左右家 `抢夺上位` / `放弃` 气泡；
   - 按「累计 2 次夺权或两家皆弃即成军阀」规则，对剩余 37 张未知牌进行贝叶斯后验加权，动态计算当前条件军阀胜率、拓荒胜率以及抢成概率（自动标注 `二次锁死必成` / `两家皆弃必成` / `拥终审权` / `约XX%抢成`）。
3. **实时最优出牌求解 + 终局确定性校验**
   - 结合手牌、15 列外牌统计、底牌状态、左右家 HUD 真实余牌 OCR 与历史动作序列，数毫秒内输出最优出牌与备选方案；
   - 内置精确终局拦截（如压不住 1 张军阀直接给出 `0.0% 确定必败`，放 1 张队友直接给出 `100.0% 放队友必胜`）与 `无牌可出` 横幅硬拦截。
4. **双校验漏牌自动补全**
   - 结合斗地主合法压牌规则与对手 HUD 余牌差，自动修复因牌面叠压/反光偶发的单张漏识别（如对子 `K K` 漏成 `K`、三张/炸弹/唯一顺子缺张）。
5. **丝滑原生窗口体验**
   - **独立后台抓屏线程**（`AsyncVisionWorker`），彻底与界面线程解耦，拖动与缩放全程 60–144Hz 丝滑不卡顿；
   - **原生 `WindowChrome` 四边/四角等比自由放缩**（支持 Win11 硬件圆角、硬件半透明滑轨与尺寸持久化）；
   - **防录屏截屏开关**：默认开启（`WDA_EXCLUDEFROMCAPTURE`），截屏/录屏自动穿透隐藏且叠放游戏上方零遮挡；关闭后方便截屏/录屏，并自动屏蔽自识别；
   - **歌词式 2 行滚动出牌日志**（滚轮回溯 / 一键展开）、**终局自动待机 & 4 路自动开新局**、变化触发式轻量滚动日志（`logs\session-YYYYMMDD.log`）。

---

## 系统要求

- **操作系统**：Windows 10（2004 及以上）或 Windows 11（内置 Windows PowerShell 5.1 与 .NET Framework 4.x，无需任何额外环境）
- **游戏画面**：推荐 **16:9** 分辨率（窗口化或无边框全屏均可，程序自动锁定 `Endfield` 客户区坐标）

---

## 快速开始

1. 从右侧 **[Releases](../../releases)** 下载最新 `huandai-card-solver-v6.2.0-win64.zip` 并解压到任意文件夹（不要直接在压缩包里运行）；
2. **推荐（无黑框）**：双击 `启动环带斗牌求解器.vbs`；
3. **备用方式**：双击 `启动环带斗牌求解器.bat`；
4. 拖动顶部标题栏移动位置，拖动窗口四边/四角自由等比缩放；如需截屏/录屏拍到求解器，可在底部关闭 `防录屏` 开关（关闭后请勿将窗口盖住出牌区与手牌）。

> **提示**：首次在部分电脑上运行 `.vbs` / `.ps1` 脚本时，Windows Defender 或安全软件可能会提示未知发布者。本项目全部代码均为**明文可读源码**（不含任何闭源 `.exe`），你可以随时打开 `.ps1` / `.cs` 文件核验后再放行。

---

## 目录结构

```text
huandai-card-solver/
├── 启动环带斗牌求解器.vbs   # 无黑框启动入口（推荐）
├── 启动环带斗牌求解器.bat   # 命令行备用启动入口
├── huandai-helper.ps1       # WPF 悬浮窗界面、状态机、日志与 14 项自动化测试
├── HuandaiVision.cs         # 后台抓屏线程、牌面/HUD/夺权视觉识别、原生窗口缩放与防录屏
├── DouDizhuAI.cs            # 顺时针斗地主规则引擎、合法性校验、终局判定与 PIMC 兜底
├── DouZeroPure.cs           # 零依赖纯 C# ONNX 解析与 DouZero-WP 推理引擎
├── models/                  # DouZero-WP 预训练权重（约 17 MB，离线内置）
│   ├── landlord.onnx
│   ├── landlord_up.onnx
│   └── landlord_down.onnx
├── README.md
├── CHANGELOG.md
├── LICENSE
└── THIRD_PARTY_NOTICES.md
```

---

## 运行自动化测试

项目内置 14 套端到端自动化回归测试（涵盖顺时针角色、0%/100% 终局校验、50 局随机合法性压测、漏牌自动补全、贝叶斯两轮夺权单调性、防录屏切换、原生缩放与后台抓屏线程）：

```powershell
powershell.exe -STA -NoProfile -ExecutionPolicy Bypass -File .\huandai-helper.ps1 -TestOnly
```

若要额外运行本地实机截图回归测试，将无损截图目录设为环境变量即可：

```powershell
$env:HUANDAI_TEST_SHOTS = "你的本地截图目录"
powershell.exe -STA -NoProfile -ExecutionPolicy Bypass -File .\huandai-helper.ps1 -TestOnly
```

---

## 致谢与协议

- 神经网络模型权重来自开源项目 **[kwai/DouZero](https://github.com/kwai/DouZero)**（Apache-2.0 License，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)）。
- 本项目原创代码采用 **[MIT License](LICENSE)** 开源。
