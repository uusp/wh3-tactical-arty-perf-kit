# WH3 Tactical Artillery AI & Mega-Siege Performance Toolkit (v9.0+)

一套面向《全面战争：战锤3》（*Total War: WARHAMMER III* `v9.0+`）的**火炮战术索敌状态机补丁、PFH5 二进制打包工具链、NTFS 硬链接多预设管理器**，以及基于 **Windows 线程指令指针（RIP）栈采样与 WDDM 显存遥测** 的万人攻城单核卡顿排雷实测报告。

> **一键下载成品补丁包**：请直接前往右侧 [**Releases (`v1.0.0`)**](https://github.com/uusp/wh3-tactical-arty-perf-kit/releases/tag/v1.0.0) 下载 `WH3_9.0_TacticalArty_and_PerfKit_v1.0.0.zip`（同时提供启动器勾选版 `PFH5 Mod` 与引擎直载版 `PFH5 Movie`）。

---

## 核心模块一览

| 模块 | 文件 / 产物 | 解决的核心痛点 |
| :--- | :--- | :--- |
| **霰弹/溅射火炮自由射击防打单体 AI** | `src/smart_arty_avoid_single.lua`<br>`!smart_arty_avoid_single.pack` | 解决铁雹铳、焱霖火箭炮、天舟、地狱风暴火箭炮、风琴炮等在「自由开火」下浪费整轮齐射狂砸敌方单体领主/事务官、炸伤己方前排的顽疾；**100% 尊重玩家右键手动集火与坚守阵地状态**，零数据库表冲突，存档即插即用。 |
| **9.0 哈什瓦（白虎）终战卡结算修复** | `!fix_bhashiva_final_battle_v2.pack` | 修复 `bhashiva/final_battle/battle_script.lua` 过场回调 `cam` 空引用断链及场外残余单位阻塞胜利判定的恶性死档问题。 |
| **热门大包遗漏英文纯词条补完（2,776 条）** | `!!!!!!!!!!zh_cn_mods_supplement.pack` | 纯二进制 `UTF-16LE .loc` 字典补丁（**零第三方 Lua/XML 脚本覆盖**，上游模组更新绝不引发脚本回退报错），补齐 VCO、传奇人物、OvN、南方王国等模组漏翻词条。 |
| **NTFS 硬链接多大型预设秒切器** | `tools/Switch-WH3ModPreset.ps1` | 利用同卷 NTFS HardLink 在 `<2s` 内切换「超凡帝国大合集 / 旧世界地图 / SFO / 肉鸽爬塔 / 纯原版」，**零额外磁盘占用**，首次运行通过 `manifest.txt` 与 PFH 包头自动锁定 270+ 个官方原版文件白名单。 |
| **万人攻城防 PPT 单帧预算预设** | `configs/test_computation_*.txt` | 针对《远程算力和部队移动算力解锁》（Workshop `3838391564`）实测标定的「20v20 野战高响应甜点档」与「8 满编 1.38 万人攻城防锁死安全档」。 |

---

## 一、火炮自由射击重导向算法设计（`src/smart_arty_avoid_single.lua`）

全战系列原版自由开火（Fire-at-Will）默认优先锁定最先踏入射程的最近单位，导致敌方单骑领主/英雄冲锋时，后排火箭炮与霰弹枪把整轮高散布弹药倾泻在单模组目标上。

本模块以 `1800 ms` 低频心跳运行，核心约束是**绝不劫持玩家手操意图、绝不破坏坚守阵地（Guard Mode）导致炮兵推车前出送头**：

1. **手操指令回声去重（800 ms Echo Window）**：拦截 `Attack Unit`、`Move`、`Halt`、`Attack Ground` 命令回调；通过 `pending_echo` 时间窗区分「脚本重导向产生的内部指令回声」与「玩家真实右键点杀」，玩家一旦手动指定单体目标即刻写入 `manual_target_uid` 白名单，脚本绝不覆写。
2. **双阈值射界锥角防推车（Hysteresis Cone Filter）**：利用单位当前朝向向量 $\vec{f} = (\sin\theta, \cos\theta)$ 与目标位移向量的点积过滤射界：
   - **索敌切入角**：$\cos\alpha \ge 0.73$（半角 $\approx 43^\circ$），确保新目标严格处于火炮当前架设射界内，避免因转火触发炮架原地大角度洗牌；
   - **保持释放角**：$\cos\alpha \ge 0.64$（半角 $\approx 50^\circ$），提供滞回缓冲防止边界抖动；天舟、雷霆飞艇、陆地船、蒸汽坦克等 $360^\circ$ 全向载具自动走 `OMNI_ARC` 豁免分支。
3. **效用评分与友伤惩罚**：仅当单位静止、弹药充足、未进近战且当前被动锁定目标存活模组数 $\le 12$ 时，在射程与射界锥角内检索存活模组数 $\ge 24$ 的敌方密集方阵，按效用函数择优改绑并同步恢复 `defend` 与 `fire_at_will` 状态位：
   $$\text{Score} = 1.6 \times N_{\text{alive}} - 0.15 \times D - 18 \times \mathbb{I}_{\text{in\_melee}}$$

---

## 二、实战性能排雷报告：为什么 16 核高配打大型 Mod 攻城调最低画质仍卡成 PPT？

**测试基准环境**：AMD Ryzen 9 `8945HX`（16C/32T） / `48 GB` DDR5 / NVIDIA GeForce `RTX 5060 Laptop 8 GB`（`1920x1080` + DLSS Quality） / 挂载 65 个大型 Mod（约 `20.4 GB`），压测场景为《与龙同行》终战「终焉之时」卫北城攻防战（脚本同屏部署 **8 支满编、约 160 队共 13,792 名士兵**，为原版单派系 40 队同屏上限的 2 倍）。

在卡顿现场保持进程存活，通过 Win32 `OpenThread` + `GetThreadContext` 非侵入式采样线程 `RIP`（指令指针）与返回栈，并结合 WDDM 显卡进程内存计数器与 NVAPI 硬件状态抓出三大根因：

### 1. 战斗模拟单核 101% 饱和锁死（调低画质无效的直接原因）

| 遥测维度 | 压测异常值（PPT 现场） | 修复后实测值 | 根因定位 |
| :--- | :--- | :--- | :--- |
| **16 核 CPU 总利用率** | `18.0% ~ 21.0%`（~4.46 GHz） | `~20%` | 并非多核总算力不足或过热降频 |
| **主模拟线程单核占用** | **`101.0%`（`1515.6 ms / 1500 ms` 焊死）** | 恢复帧时间余量 | 战锤 3 战斗逻辑单线程时间片爆表 |
| **RTX 5060 3D 负载 / 频率** | `46.5%` @ `1972 MHz` / `65°C`（零降频） | 正常渲染 | GPU 处于等待 CPU 模拟帧的饥饿态 |
| **飞行控制汇编洞触发量** | **90 秒内触发 `36,652` 次（单场 `204,147` 次）** | `0` 次（万人战按需静默） | `RIP` 栈采样直接命中 `JIT_CAVE 0x7ff4fc5f01e8` |

- **单帧预算保险丝被击穿**：原版引擎设定的 `path_work_budget = 200`、`layout_per_tick = 1`、`quota_canshoot = 10`、`quota_volley = 3` 是防止多层攻城死路堵门的单帧时间片上限。若将算力解锁模组直接拉满至 `2000（10×）/ 16（16×）/ 127 / 127` 并开启移动自动索敌，在 1.38 万人城门混战时单核每 tick 被迫硬算 10 倍阻塞 A* 寻路与上百次城墙网格三维弹道遮挡。
- **开战 60 秒空军接战雪崩**：决战脚本在 `60,000 ms` 触发奸奇空军总攻，飞行起降模组的逐兵模受击与冲锋拦截代码洞高频扫描受击表，叠加上纯 Lua《战局保姆》的 $O(N \times M)$ 测距循环、CPU **布料物理模拟**及**永久尸体留存**（中后期数千具尸体持续占用实体物理与绘制队列），彻底锁死模拟单核。
- **工程解法**：常规 20v20 战役采用 `configs/test_computation_field_sweetspot.txt`（`350 / 3 / 32 / 32`）；超巨型 4~8 满编脚本攻城切至 `configs/test_computation_8army_siege_safe.txt`（`200 / 1 / 12 / 8`），以 C++ 原生版《追逃修复》替代纯 Lua《战局保姆》，并在画面高级设置关闭「布料模拟」、将「尸体留存」设为「30 秒」。

### 2. 8 GB 独显跨 PCIe 共享显存置换抖动（`NVIDIA Overlay` 后台泄漏 1.57 GB）

- **现场实测**：后台常驻的 `NVIDIA App` 浮窗进程 `NVIDIA Overlay.exe`（CEF 内核）单独泄漏占用了 **`1,571.6 MB` 专用物理显存**，叠加 `dwm.exe`（`1,393.5 MB`），游戏启动前 8 GB 独显仅剩约 `4.7 GB` 可用；开启游戏内「无限显存」+「极高贴图」加载 20 GB 模组后，总提交显存达 `11,682.4 MB`，**`846.7 MB` 活跃渲染缓冲溢出至跨 PCIe 总线的系统共享内存**，引发大地图推拉镜头与切场顿卡。
- **工程解法**：在 `NVIDIA App` 关闭游戏内覆盖（当场回收 `1,571.6 MB` 物理显存）；8 GB 独显挂载大型贴图包时**关闭「无限显存」并将贴图设为「高」**（实测游戏专用显存稳压在 `5,926.1 MB`，跨 PCIe 共享占用降至基线 `255.7 MB`，且避免引擎触发隐式画质降级）。

### 3. 战役大地图 `0 ms` 逐帧全树遍历定时器

- 静态审计 65 个活跃模组脚本发现，部分常用 UI/派系脚本（如政令悬浮窗调整、废墟揭示动画替换、招募 UI 遗留空回调）使用了 `real_timer.register_repeating(..., 0)`，导致战役大地图**每渲染一帧（60~144 Hz）就从 UI 根节点递归 DFS 遍历整棵组件树**。将其节流至 `200~250 ms`（空回调直接移除）可在零感知差异下消除大地图主线程无谓轮询。

---

## 三、从源码构建

环境仅需 Python 3.9+（纯标准库，无第三方依赖）：

```bash
python tools/build_pfh5_pack.py --out "!smart_arty_avoid_single.pack"
# 若需构建免启动器直载 Movie 包（PFH5 ptype=4）：
python tools/build_pfh5_pack.py --movie --out "!smart_arty_avoid_single.pack"
```

## License

[MIT](./LICENSE)
