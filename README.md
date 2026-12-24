# BuiltinDisplay

macOS 菜单栏小工具：合上盖子之外的另一种「只用外接屏」方案——一键关闭 MacBook 内置屏幕，只保留外接显示器；拔掉外接屏后会自动把内置屏点亮。

> 底层使用 macOS 私有 API `CGSConfigureDisplayEnabled`（与 BetterDisplay 的 "Disconnect Display" 同类做法），不依赖第三方库，原生 Swift / AppKit。

## 功能

- 菜单栏图标一键**关闭内置屏** / **打开内置屏**（图标不变形，只变色：绿底白图案 = 内置屏已关、只用外接屏；白底绿图案 = 内置屏开）
- 记住你的选择（`~/.builtin-display-desired`），在锁屏/解锁、睡眠唤醒、插拔外接屏后自动恢复「只用外接屏」状态
- **没有外接屏时自动打开内置屏**（避免拔线后黑屏）
- 事件驱动（`CGDisplayRegisterReconfigurationCallback`）+ 5 秒兜底轮询；检查逻辑在全新的短命子进程里执行，避免长时间运行进程的显示器列表过期
- 菜单里附带系统状态：CPU 使用率 / 温度、GPU 温度、内存占用、负载（1/5/15 分钟）、电池电量与供电状态（打开菜单时刷新一次，也可点「刷新状态」手动刷新，两次刷新间隔至少 5 秒；鼠标悬停图标也能看到）
- 自带命令行版 `builtin-display`：`list | status | off | on`

## 环境要求

- Apple Silicon Mac（M 系列；Intel 未测试，可能可用）
- macOS 13 及以上（在 macOS 15.7 / Swift 6.2 上测试通过）
- Xcode Command Line Tools（`swiftc`）
- 温度读取需要 [smctemp](https://github.com/narugit/smctemp)：`brew tap narugit/tap && brew install smctemp`（可选；没装时温度显示不可用，其余指标不受影响）

## 构建

```bash
./scripts/build.sh
```

产物：

- `build/BuiltinDisplay.app` —— 菜单栏 App（ad-hoc 签名，双击或 `open build/BuiltinDisplay.app` 运行）
- `build/builtin-display` —— 命令行工具

安装到「应用程序」并设为登录自启：

```bash
cp -R build/BuiltinDisplay.app /Applications/
open /Applications/BuiltinDisplay.app
# 系统设置 → 通用 → 登录项 里添加 BuiltinDisplay（或用 System Events 加登录项）
```

## 使用

点菜单栏图标：

- **关闭内置屏（只用外接屏）**：关闭内置屏，并记住该状态
- **打开内置屏**：恢复内置屏，并记住该状态
- **CPU / GPU / 内存 / 负载 / 电池**：只读状态行（打开菜单时刷新；手动刷新需间隔 ≥ 5 秒）
- **刷新状态**：重新读取当前显示器状态
- **退出**：退出 App（退出后不再自动维持/恢复状态）

行为说明：

| 期望状态 | 情况 | 动作 |
|---|---|---|
| 关闭内置屏 (`off`) | 有外接屏 | 内置屏保持关闭（若被锁屏/唤醒重置打开，会自动再关掉） |
| 关闭内置屏 (`off`) | 无外接屏 | 自动打开内置屏（安全兜底）；外接屏重新插上后会自动再关掉内置屏 |
| 打开内置屏 (`on`) | 任意 | 保持内置屏开启 |

### 命令行

```bash
./build/builtin-display list     # 列出在线显示器
./build/builtin-display status   # 内置屏开/关 + 活动外接屏数量
./build/builtin-display off      # 关闭内置屏（无活动外接屏时拒绝执行）
./build/builtin-display on       # 打开内置屏
```

## 实现要点 / 踩过的坑

- 调用过 `CGSConfigureDisplayEnabled` 的进程，自身的显示器列表会过期且不再感知后续显示变化。所以 App 里所有状态查询、调和操作都交给每次新起的短命子进程（`--status` / `--reconcile`）。
- 拔掉外接屏后 macOS 有时会留下一个**无名幽灵屏**（1920×1080@60，`NSScreen.localizedName == ""`，`system_profiler` 显示为 `Display`）仍标记为 active。统计外接屏时只算有名字的真实屏幕，否则拔线后不会触发内置屏恢复。
- 锁屏/解锁、睡眠唤醒会重置显示配置（把内置屏重新打开），因此必须持久化「期望状态」并在每次显示配置变化事件后自动调和，而不是只在点击时执行一次。
- 菜单栏图标用 AppKit `NSStatusItem` + bundle 内的 PNG（`isTemplate = false`）；SwiftUI `MenuBarExtra` 里程序绘制的 `NSImage` 会渲染为空白。
- 仅用事件驱动会漏掉睡眠/唤醒、部分扩展坞/KVM 的插拔通知，所以保留 5 秒兜底轮询（每次一个 5ms 内退出的子进程，开销可忽略）。

## 目录结构

```
builtin-display.swift       命令行工具源码
ui/MenuBarApp.swift         菜单栏 App 源码（AppKit + CoreGraphics）
ui/status_active.png        菜单栏图标：内置屏已关（绿底白图案）
ui/status_inactive.png      菜单栏图标：内置屏开（白底绿图案）
ui/make_status_icons.swift  生成上面两个图标
ui/make_icon.swift          生成 App 图标 icon_1024.png
ui/icon_1024.png            App 图标源图
scripts/build.sh            构建 App 包 + 命令行工具
```

## 已知限制

- 依赖 macOS 私有 API，系统大版本升级后可能失效。
- 未公证（ad-hoc 签名）；拷贝到其他机器首次打开需右键 → 打开，或 `xattr -dr com.apple.quarantine BuiltinDisplay.app`。
- 同一时间只管理「内置屏」与「外接屏」两种角色；多外接屏场景未专门测试。

## License

MIT
