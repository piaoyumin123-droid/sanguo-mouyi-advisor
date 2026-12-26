[![CI](https://github.com/piaoyumin123-droid/sanguo-mouyi-advisor/actions/workflows/ci.yml/badge.svg)](https://github.com/piaoyumin123-droid/sanguo-mouyi-advisor/actions/workflows/ci.yml)

# 「三国谋弈」实时策略决策与博弈分析系统 (Three Kingdoms Strategy Advisor)

🚀 **[在线交互沙盒 (Live Sandbox)](https://piaoyumin123-droid.github.io/sanguo-mouyi-advisor/demo.html)** · 📄 **[在线作品集详情页](https://piaoyumin123-droid.github.io/sanguo-mouyi-advisor/)**

> **English Overview**: A real-time strategy & game-theory decision HUD for *Three Kingdoms: Conquering the World* (Sanguo Mouyi mode), combining a macOS ScreenCaptureKit + ZNCC `<1ms` card-recognition HUD (`Swift`), a zero-dependency combinatorics/ICM engine (`Python`), and an interactive web sandbox (`demo.html`).

> **个人作品集项目｜0→1 独立产品设计与 Coding Agent 协同落地**  
> **作者**：Dawang｜**邮箱**：`piaoyumin123@gmail.com`

---

## 🔗 快速预览入口

| 入口 | 说明 | 访问方式 |
| :--- | :--- | :--- |
| **📄 在线作品集报告（3 页 A4 排版）** | 含系统架构图、三大核心算法、活动经济 ROI 审计图与 4 轮迭代复盘 | [在线打开作品集](https://piaoyumin123-droid.github.io/sanguo-mouyi-advisor/) / [`index.html`](./index.html) |
| **🎮 交互式算法试玩 Demo（无游戏环境验证）** | 浏览器沙盒版，支持「一键载入真实对局场景」体验实时胜率与高阶场 ICM | [在线打开 Demo](https://piaoyumin123-droid.github.io/sanguo-mouyi-advisor/demo.html) / [`demo.html`](./demo.html) |
| **🖥️ macOS 原生全自动看屏 HUD 源码** | 实战零手动输入版（ScreenCaptureKit 截屏 + 33 模板 ZNCC `<1ms` 认牌） | [`src/mouyi_live_hud.swift`](./src/mouyi_live_hud.swift) |
| **🐍 Python 量化核心引擎 & 单元测试** | 零依赖组合数学与博弈库，10/10 单元测试通过 | [`src/mouyi_engine.py`](./src/mouyi_engine.py) · [`tests/test_mouyi.py`](./tests/test_mouyi.py) |
| **📋 规范驱动开发文档（SDD）** | 完整需求 EARS 验收条目（R1.1–R1.11）与原子任务闭环记录 | [`SPEC.md`](./SPEC.md) |

---

## 👤 本人完成部分 vs Coding Agent 协同边界（透明说明）

为便于负责人与面试官准确评估个人贡献，本项目严格区分以下两部分：

1. **本人独立主导完成**：
   - **立项与业务抽象**：逆向拆解《三国：谋定天下》限时 6 人淘汰博弈玩法「三国谋弈」的非标规则（32 张牌 6 选 4 成阵、领军/前军/后军顺位、1–6 / 7–10 / 11+ 翻倍涨盲表、180,000 总兵力守恒定律）。
   - **活动经济系统审计**：构建数学期望模型对比初级场（抽水 12.5%）与高阶场（抽水 8.33%），量化拆解 94,170 商店总价构成（4,260 核心限定奖励 vs 89,910 随机宝箱溢出口袋），测算 994 枚军令上限与回本线（80 军功/局）。
   - **架构决策与 SDD 规范制定**：提出「中央争夺池 vs 桌面未入池筹码分离」「全桌 5 座位自动画像替代手动填风格」「32 张官方武将图鉴 ZNCC 模板匹配替代 OCR」等核心产品方案，并编写验收标准。
   - **实机测试与 4 轮根因排查**：在真实对局中连续定位并推动根治关键缺陷——包括翻前未表态对手污染多路胜率（对 8 胜率被腰斩至 31.7% 遭误弃）、核对官方 `顺子 > 两对` 牌型序、排查 Retina 屏增兵橙红章误判弃牌等，并完成最终作品集梳理。

2. **借助 Coding Agent 协同完成**：
   - **多端代码实现与迭代**：Python 量化引擎（`src/mouyi_engine.py`）、零依赖单文件交互 Demo（`demo.html`）以及 macOS 原生看屏置顶悬浮窗（`src/mouyi_live_hud.swift`，Swift + AppKit + ScreenCaptureKit + Vision + 33 模板 ZNCC 匹配，共 1,558 行）。
   - 全程由本人主导需求拆解、Review 核心公式与边界条件，并执行实机截图与单测闭环验收。

---

## 📊 核心量化指标

- **精确组合空间**：32 选 4 共 `35,960` 种组合全部通过单元测试恒等式校验（遵循官方序：`四条 > 同花顺 > 同花 > 三条 > 顺子 > 两对 > 一对 > 散牌`）。
- **亚毫秒视觉认牌**：从官方图鉴提取 32 武将立绘 + 1 暗牌背面共 33 套 `20×28×3` 零均值单位向量（`templates_33.bin`），3×3 微偏移 ZNCC 匹配单张耗时 `< 1 ms`，高/低清实机截图 100% 精准。
- **高阶场精确 ICM**：基于 Malmuth-Harville 算法与高阶场奖金 `[220, 140, 80, 0, 0, 0]` 实时求解跟注零亏平衡线 `(V_fold - V_lose) / (V_win - V_lose)`，自动切换 4 进 3 泡沫防守与进前 3 争冠进攻。
- **确定性零抖动推演**：采用 `SplitMix64` 状态哈希固定种子执行 6,000 次蒙特卡洛模拟，彻底消除同局势 EV 与指令闪烁。

---

## 📁 仓库结构

```text
sanguo-mouyi-advisor/
├── README.md                  # 项目总览与本人/Agent 分工说明
├── index.html                 # 3 页 A4 商业级作品集网页版（支持一键打印高清 PDF）
├── demo.html                  # 零依赖离线交互式军师面板（无游戏环境算法试玩）
├── SPEC.md                    # SDD 规范驱动开发文档（R1.1–R1.11 需求与任务闭环）
├── src/
│   ├── mouyi_live_hud.swift   # macOS 原生全自动看屏悬浮 HUD（ScreenCaptureKit + ZNCC）
│   └── mouyi_engine.py        # Python 3 组合数学与博弈核心引擎
└── tests/
    └── test_mouyi.py          # 10 项核心组合数学与博弈逻辑单元测试
```


---

## Engineering Trade-offs & 踩坑复盘

### 1. 牌面识别耗时优化：朴素循环 → 预归一化向量化 ZNCC
- **现象**：初期对 32 张武将模板逐像素计算 ZNCC，单张牌匹配耗时超过 10ms，叠加 6 张牌实时轮询会拖慢 HUD 刷新。
- **方案权衡**：放弃引入重型 OCR/CNN（模型体积大且冷启动慢），改为 **24×18 灰度 ROI 降采样 + 启动期预归一化模板矩阵**，推理期退化为一次矩阵-向量点积。
- **可复现 Benchmark**：运行 `python benchmarks/zncc_benchmark.py`（已接入 GitHub Actions CI 自动执行），可在 CI 日志中直接查看 32 模板朴素循环 vs 向量化 ZNCC 的实测单卡耗时与加速比。

### 2. macOS Retina 2x 缩放下的窗口截屏坐标偏移
- **现象**：`CGWindowListCreateImage` 返回的物理像素尺寸为逻辑坐标的 2 倍，直接按逻辑坐标裁剪 ROI 会偏出牌区。
- **修复**：在 Swift 端动态读取目标窗口所在屏幕的 `backingScaleFactor`，所有 ROI 锚点均以窗口相对比例存储并在裁剪前统一乘以缩放因子。
