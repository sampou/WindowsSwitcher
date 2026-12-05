# 调试记录：Dock 预览系列问题

> 本文件曾因沙盒清理被误删后重建；2026-11-23 之前的问题 1（卡片缩略图/大预览小图）
> 已修复并验证：卡片修复见 DockThumbnailGeometryTests，大预览改为实时窗口边界绘制。

---

# 问题 2 定案：Dock 预览顺序自动变化（2026-11-28 取证闭环）

症状：用户报告 Finder 窗口顺序"自己变回很多天前的排列"，A-B-C 会自行变成 C-A-B。
插桩日志（"Dock 预览窗口序列"）直接拍下机制：

```
11-28 12:24:37  公司架构(41) → MobileIMSDK(48) → CameraSDK(81947)
11-28 12:25:42  CameraSDK(40) → 公司架构(41) → MobileIMSDK(48)   ← 同标题窗口换了更小的 ID
11-28 12:27:11  公司架构(41) → MobileIMSDK(48) → CameraSDK(81947) ← 90 秒后复原
```

- 根因（假设 H10 证实）：CGWindowID 被系统回收复用。按 ID 升序的 Dock 排序，
  在 ID 漂移到回收的小号（40）时窗口瞬间跳到第一位，复原后跳回——顺序"自己变"。
- 修复：
  1. `WindowOrderStore.Entry` 增加 `firstSeen`（可选字段，旧快照解码为 nil）。
  2. `WindowOrderPersistence.mergedEntries`：新窗口记 firstSeen=now；旧记录沿用；
     旧版快照缺字段时用 lastSeen 回填。
  3. `DockPreviewManager.sortForDockPreview` 改为按身份键（bundleID+标题）读取
     firstSeen 升序（最旧在前）；无记录的窗口排最后、彼此按 CGWindowID 升序；
     同身份并列时按 CGWindowID 区分。提供注入 entries 的纯函数重载便于测试。
  4. CLAUDE.md 排序说明同步更新。
- 测试：新增 `testDockPreviewSortIgnoresRecycledWindowID`（复用 ID 40 vs 81947）、
  `testDockPreviewSortPlacesUnrecordedWindowsLast`；原有两条排序测试改用注入版。
  535 项测试全部通过（2026-11-28）。待用户打包复现。

---

# 历史问题索引（2026-11-23，均已修复待/已复现）

- 问题 3：同应用切换"切换不成功"→ 两层根因：①聚焦窗口占据列表首位被环绕导航踩中；
  ②方向键只改 VM 选中、激活读冻结会话下标，两者不同步（高亮与激活不一致）。
  最终定稿（用户选择）：与普通切换器逻辑一致——全部窗口显示、纯环绕导航、初始选中第二个；
  核心修复是导航写回 session.selectedIndex。
- 问题 4：切换后浏览器历史被改 → 方向键漏给前台应用（全局监听器无法消费事件，
  Chrome 中 Option+←/→ 是后退/前进）。修复：CGEvent Tap 面板可见时拦截方向键
  （布局快捷键 chord 放行），监听器保留为兜底。
- 问题 5：上下键反向 → 键码映射笔误（125=下、126=上），已修正。

# 插桩清理备忘

两个问题的取证插桩（大预览图像源/大预览frame偏差、Dock 预览窗口序列等 Logger.operation）
在问题全部解决后可移除；保留 DockThumbnailGeometryTests 回归测试。

---

# 问题 6：Dock 卡片小缩略图复发（2026-11-28）

- 症状：Finder 卡片缩略图"画面小+大空白边"，短暂后恢复；0.0.247（含全部修复）上复现。
- 用户确认形态：画面小+大空白边，短暂后恢复（非应用图标占位、非卡片变小、非持续）。
- 取证（operations.log 2026-11-28）：
  - 15:02:38 Finder 悬停 `ID 40 缓存=false`（命中2/3）；15:02:46 `ID 48 缓存=false`（命中2/3）
    ——第一次悬停的窗口第二次仍未命中，证明上次悬停的截图没有落缓存；
  - 复现时段（15:21-15:23）缓存命中 100%、无截图失败、大预览 pixels/frame 全部一致；
  - 排除：渲染几何（fill+zoom 数学上必然铺满）、排序回归、大预览路径。
- 根因：悬停结束取消面板任务，但 inflight 截图任务独立运行已完成；
  `generateRealtimePreview/generatePreview` 的 `guard !Task.isCancelled, let image` 把
  已完成的截图丢弃、不写同步缓存（git blame：13a8cff，2026-10-18 引入）。
  快速划过程序坞 → 每次都未命中 → 每次都先显示占位图标/空缓存图 → "小缩略图反复出现"。
  （"上一版没遇到过"：0.0.247 当天 13:52 重启清空缓存后，快速滑动场景首次暴露该路径。）
- 修复：截图完成后无条件写缓存（updateSyncCache + 磁盘 cache.set），
  仅保留截图前的取消预检。面板 UI 更新仍由调用方取消语义控制，行为不变。
- 验证：535 项测试全部通过（2026-11-28）。待用户打包复现。

---

# 问题 7：新开窗口在程序坞预览中排到最前（2026-12-02）

- 症状：TRAE 刚打开一个窗口（index.vue — BigModelProxy, ID 122235），程序坞预览里它排第一，
  预期排最后。
- 取证（19:20-19:22 日志）：两个老窗口 Agent(85212)/CameraSDK(85213) 排其后；
  122235 的标题与历史窗口同名——重开了以前打开过、后来关闭的文件。
- 根因：Dock 排序的 firstSeen 以 bundleID+标题 为身份键，记录保留 30 天。
  重开同名文件命中旧记录、继承陈旧 firstSeen → 跳到最前。
  （排序比较器把"有记录"排前、"无记录"排最后，进一步放大了该问题。）
- 修复：
  1. `WindowOrderStore.resetFirstSeen(identityKey:at:)`：把身份键的 firstSeen 锚定为当前时间；
     记录不存在时创建（rank 0，下次落盘重编号，不影响切换器名次语义）。
  2. `WindowManager.getAllWindows` 枚举管线：收集需要重置的身份键——
     ① `WindowSnapshotReconciler` 的 windowCreated 事件（会话内新建窗口）；
     ② 标题从空变为非空（身份键此时才确立）。标题间正常变化（浏览器切标签）不重置。
     在 stateLock 之外统一落盘。
  3. 测试：`testResetFirstSeenAnchorsStaleRecordToNow`（陈旧记录锚定+名次不动）、
     `testResetFirstSeenCreatesEntryForUnknownIdentity`（新身份建记录；曾因幂等守卫误伤
     新建路径失败，已修正为先判存在再分支）。
- 语义注记：窗口在其它 Space 隐藏后回归（未最小化）会被视为"会话内新出现"→ 排到末尾，
  与"刚出现的窗口排最后"的预期一致。
- 验证：537 项测试全部通过（2026-12-02）。待用户打包复现。

## 问题 7 补丁：新窗口仍排最前（2026-12-03，用户复现）

- 症状：TRAE 新开窗口（125424）又排第一；关闭重开后正常（125453 排最后）。
- 取证（22:24:44-22:25:15）：创建瞬间生命周期日志标题="TRAE CN"（Electron 占位标题），
  4 秒后才变为真实标题 "index.vue — BigModelProxy"。创建时的 firstSeen 重置锚定了
  `cn.trae.app|TRAE CN` 这个错误键；标题就位后身份键切换，命中 122235 时代的陈旧记录
  → 排最前。重开能好是概率性的——重开那次创建瞬间标题恰好已是真实标题。
- 修复：`youngWindowCreationDates`（创建时间表，随窗口销毁清理）+
  `youngWindowIdentitySettleWindow = 30s`：创建后 30 秒内的标题变化视为"身份确立"，
  重新锚定 firstSeen；超时后的标题变化（浏览器切标签）不重置。空→非空转变规则保留。
- 验证：537 项测试全部通过（2026-12-03）。待用户打包复现。
