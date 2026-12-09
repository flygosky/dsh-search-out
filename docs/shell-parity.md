# 壳子对照表：`dsh-desktop-pet` → `dsh-search-out`

这份文档说明「壳子」在哪些地方被复用、哪些地方被替换，以及为什么。

对照的参考实现是 `dsh-desktop-pet@0.2.0`（MIT，<https://github.com/sereinmono/dsh-desktop-pet>），
本机副本位于 `_ref/node_modules/dsh-desktop-pet/`（仅作参考，不参与运行）。

## 0. 先纠正一个前提：壳子不是 Electron

任务描述里提到 `app/main.js`、`app/pet.html`、`preload.js`。这个插件里没有这些文件——
`dsh-desktop-pet` 是 **Neutralino v6.9.0** 做的无边框覆盖层：

| 任务描述中的位置 | 实际位置 |
| --- | --- |
| `app/main.js`（窗口创建 / 托盘 / 拖动 / 像素命中） | `lib/index.js` 里的 `PetWindow` + `NeutralinoBackend`；窗口参数在 `assets/neutralino/neutralino.config.json` |
| `app/pet.html` + 渲染层脚本 | `assets/neutralino/resources/index.html` + `pet-render.js`（棋盘精灵用 canvas 切片） |
| `lib/index.js`（宿主拉起 Electron + IPC） | 同一个 `lib/index.js`：spawn Neutralino 二进制，用官方扩展 WebSocket 协议通信 |
| `preload.js`（IPC 桥） | 不存在；宿主与渲染层直接走 `app.broadcast` 事件 + `window.*` 原生方法 |

所以下面按**真实存在的**入口逐条对照。

## 1. 三个点击入口的原始现状

参考实现的行为（读代码确认，不是猜测）：

1. **左键单击**：`index.html` 的 `endDrag(cancelled)` 在 `moved === false` 时广播
   `pet.openWebui`，宿主收到后 `conn.call('os.open', { url })`——即**用默认浏览器打开
   DSH WebUI**。换言之左键单击不是空着，而是已经有绑定，本插件把它改成了「框选翻译」。
2. **拖动 vs 点击**：`pointerdown` 记录起点，`pointermove` 里
   `if (!dragStart.moved && Math.abs(dx) < 3 && Math.abs(dy) < 3) return`，
   `dx/dy` 已经乘过 `devicePixelRatio`，所以阈值是**3 物理像素**；超过阈值后每帧调用
   `Neutralino.window.move()` 并广播 `pet.dragMove`，松开广播 `pet.drag {x,y}`。
3. **右键菜单**：`#menu` 只有一个 `Close pet` 按钮 → 广播 `pet.close`。菜单是独立 `div`，
   文档级 `pointerdown` 用 `menu.contains(e.target)` 判定是否关闭，所以插入新项不会破坏原有逻辑。

## 2. 逐条对照：新实现落在哪里

| 壳子行为（参考实现） | 新实现（`assets/win/ui.ps1`） | 说明 |
| --- | --- | --- |
| 无边框 + 透明 + 置顶 + 不进任务栏 | `FormBorderStyle=None`、`ShowInTaskbar=false`、`TopMost=true`，并用 `UpdateLayeredWindow` 做逐像素 alpha | 逐像素 alpha 同时带来「透明像素点击穿透」，与壳子的像素命中语义一致 |
| 3 物理像素的点击/拖动阈值 | `Move-Press()`：`[Math]::Abs($dx) -lt 3 -and [Math]::Abs($dy) -lt 3` | 坐标改用 `Cursor.Position`（屏幕坐标），避免窗口移动后相对坐标漂移 |
| 未移动 → 单击动作 | `End-Press()`：`$wasDrag` 为假时走点击分支 | 新增了 260ms 的双击仲裁（壳子只有一个动作，这里有两个） |
| 拖动时切换奔跑动画 | 无 | 本插件只有静态精灵 + 状态徽标，不引入精灵表与动作系统 |
| 右键菜单（1 项 `Close pet`） | `ContextMenuStrip`：翻译 / 提问 / 设置 / 关闭 | 「最小追加」：保留关闭项，新增 3 项 |
| 窗口位置持久化 | `lib/index.js` 的 `loadPosition/savePosition` → `~/.dsh/search-out/position.json` | 同一个思路，换成插件自己的文件名 |
| 底部 25% 不放置交互内容（Windows 透明窗口死区） | 桌宠窗口 = 精灵尺寸，无底部留白；气泡/输入窗是独立窗口 | 本实现不依赖透明窗口的指针死区，见下方「已知差异」 |
| 宿主 → 渲染层 `app.broadcast` + 渲染层 → 宿主 `events.broadcast` | 两个 JSONL 文件（`ui-cmds.jsonl` / `ui-events.jsonl`）轮询，70ms | 不依赖 stdio（部分沙箱禁止子进程管道），UI 重启也不丢已发事件 |

## 3. 为什么窗口后端换了

- `dsh-desktop-pet` 需要 Neutralino 运行时二进制（`runtime/neutralino-win_x64.exe`），
  由 `postinstall` 从 GitHub Releases 下载。
- 本机 `runtime/` 是空的，全盘没有 `neutralino-win*.exe`，且**无外网**
  （GitHub 直连 `ECONNRESET`，无代理）。
- 结果：原壳子在本机无法启动，也无法靠安装脚本补齐。

因此在「不要重写窗口系统」与「能跑通优先」冲突时，本插件选择了后者，并明确披露：
窗口层用 PowerShell + WinForms 复刻上表列出的全部契约，视觉与外层行为对齐壳子，
内部实现换成零依赖的 Win32 路径。`assets/` 下**没有**打包 Neutralino 前端，
避免留下跑不起来的死代码。

如果将来能拿到 Neutralino 二进制，替换点只有一个：`lib/shell.js` 里的进程拉起部分
（`ShellBridge.start()`），事件协议与上层流程都不用改。

## 4. 已知差异（诚实清单）

1. **没有精灵表 / 动作系统**：壳子有 9 行动画（idle/running/waving/…），本插件是
   一张静态 PNG + 「!」徽标闪烁。
2. **没有 hover 跳跃动画**：仍会上报 `hover/unhover` 事件，但视觉上只做状态切换。
3. **拖动不夹取到屏幕边界**：壳子用 `clampDragTarget` 保证精灵完全可见；本实现允许拖到
   屏幕外（Win32 窗口仍可被系统拉回，但确实少了夹取逻辑）。
4. **多显示器**：壳子按单屏 `screen.width/height` 夹取；本实现按虚拟桌面（`VirtualScreen`）
   截图与铺满，桌宠本身定位在单个屏幕上。
5. **像素命中**：壳子靠 `canvas` 的命中区（方形窗口内全命中）；本实现靠逐像素 alpha，
   透明处不接收点击，比壳子更严格。