# dsh-search-out 产品需求文档（PRD）

| 项 | 值 |
| --- | --- |
| 产品名 | `dsh-search-out` — DeepSeek Harness 桌面搜索助手 |
| 文档版本 | 1.1（对应代码 `0.2.4`） |
| 状态 | 已实现并在真机验证；本文档作为后续开发基线 |
| 平台 | Windows 10 / 11（PowerShell 5.1 + WinForms + `Windows.Media.Ocr`） |
| 宿主 | DeepSeek Harness（DSH）插件，Cordis bundle |
| 依赖 | **零** npm 运行时依赖；模型调用复用 DSH 已配置的模型，不需要另配 API key |
| 许可 | MIT（代码）；`assets/pet/pet.png` 的授权状态见 [NOTICE](NOTICE) 第 2 节与本文 §12.1 |
| 配套文档 | [README.md](README.md) 面向使用者与安装排错；[PROGRESS.md](PROGRESS.md) 面向接手开发者，按轮次记录每次故障的定位过程与修法 |

> **本文档的定位**：README 回答「怎么用」，PROGRESS 回答「为什么代码长这样」，PRD 回答
> **「这个产品是什么、为谁解决什么问题、每个功能的验收标准是什么、下一步往哪走」**。
> 新增功能或改动行为前，先在这里确认它是否仍在产品边界内。

---

## 1. 产品定位与作用

### 1.1 一句话定义

**在桌面上常驻一个可拖拽的桌宠；框选屏幕上任意一块区域，就地把它翻译成中文/外文，或者针对它提一个问题，结果显示在桌宠旁边的轻量小窗里——全程不离开当前工作窗口。**

### 1.2 它解决的问题

DSH 本身是一个对话式 Agent 工作台：要问它「屏幕上这段英文是什么意思」，用户必须

1. 切到 DSH 窗口（丢失当前上下文）；
2. 截图 → 找文件 → 拖进输入框（或复制文字，但很多屏幕文字根本选不中：视频字幕、图片里的字、远程桌面、渲染后的 canvas、PDF 扫描件）；
3. 打字描述需求；
4. 等回答，然后在两个窗口之间来回对照。

这条链路对「一次性、小颗粒、就地要答案」的需求过重。典型的颗粒度是：一个报错弹窗、一行菜单、一段字幕、一个按钮标签、一张图表的坐标轴。这类需求的特征是**高频、短促、强上下文依赖**——一旦切走窗口，原文就可能消失（弹窗自动关闭、视频继续播放、Toast 淡出）。

`dsh-search-out` 把这条链路压缩成**一次拖拽**：屏幕先冻结成一张图，用户在冻结图上框选，松手点「翻译」，两秒后答案出现在桌宠旁边的小窗里，原文仍然在屏幕上可见、可对照。

### 1.3 产品边界（明确不做什么）

| 不做 | 原因 |
| --- | --- |
| 不做全局划词翻译（监听剪贴板 / 鼠标取词） | 需要常驻钩子，与杀软和输入法的冲突面太大；框选已覆盖同一需求的 95% |
| 不做 OCR 文字提取工具 | OCR 只是**兜底通道**，不是产品能力。产品的载荷是像素，不是转写文本（见 §5） |
| 不做多轮对话 | 一次框选 = 一个独立问题。需要多轮就该回 DSH 主界面，那里有完整会话 |
| 不做截图标注 / 贴图 | 已有大量成熟工具，不是本产品的差异化 |
| 不改 DSH 核心源码 | 只通过已文档化的 Cordis Service 交互（`llm`、`agentDefaultModel`、`attachments`、`commands`、`session/event`），保证随 DSH 升级不破裂 |
| 不跨平台 | 窗口层强绑定 Win32/WinForms。macOS/Linux 需要另写 shell（见 §13 路线图） |
| 不管理自己的模型凭据 | 复用 DSH 的 provider/adapter 体系，避免出现第二套 key 配置 |

---

## 2. 目标用户与使用场景

### 2.1 目标用户

主线用户是**已经在用 DSH 的开发者 / 重度桌面用户**，且已经配好了至少一个模型路由。他们不需要为这个插件额外申请 API key，这是产品能被顺手装上的前提。

### 2.2 核心场景

| # | 场景 | 触发方式 | 用户痛点 | 产品如何解决 |
| --- | --- | --- | --- | --- |
| S1 | **外文界面/文档就地翻译** | 单击桌宠 → 框选 → 翻译 | 切窗口截图太慢；有些文字选不中 | 冻结屏 → 框选 → 截图直送视觉模型 → 译文小窗，原文仍在屏上可对照 |
| S2 | **报错弹窗求解释** | 双击桌宠 → 框选 → 输入问题 | 弹窗随时会消失，来不及截图 | 框选瞬间屏幕已冻结；问题框预填提示语「这段报错是什么意思？」 |
| S3 | **视频/直播字幕翻译** | 单击桌宠 → 框选字幕条 | 字幕几秒就过去；播放器全屏时切不出去 | 冻结屏让字幕停在框选那一刻；小框选自动放大到可读尺寸（§5.2） |
| S4 | **图表/设计稿问答** | 双击 → 框选图表 → 「这个峰值是什么原因」 | 需要把图发过去再描述 | 框选区域作为图片附件 + 问题文本一起发出 |
| S5 | **DSH 授权提醒** | 自动（监听 `approval/asked`） | 在别的窗口干活时，DSH 卡在等授权，用户不知道 | 桌宠出现红点闪烁 + 气泡「DSH 需要你授权」；点气泡/桌宠把 DSH 窗口叫回前台 |
| S6 | **快速自检 / 排错** | `/searchout selftest`、`status`、`models`、`routes` | 出问题时不知道是模型、通道还是窗口层的问题 | 每个环节都有独立的可观测输出（§10） |

### 2.3 反场景（产品不该被这样用）

- **长文档整页翻译**：框选 2560×1600 全屏会得到一张大图，token 成本高、译文被截断到 4000 字。这类需求应该走文件路径（DSH 主界面 + 附件）。
- **需要多轮追问的分析**：每次框选都是无状态的独立请求。要追问就回 DSH。
- **对精度要求极高的 OCR 场景**（票据、合同数字）：兜底通道用的是 Windows 系统 OCR，精度有限；且产品的默认路径是「让模型看图」，不是「先转写再处理」，转写结果不作为可引用的事实来源。

---

## 3. 功能规格

功能编号用于后续开发与测试引用。

### F1 桌宠窗口（常驻载体）

**描述**：一个 192×192（可配 `petSize`，shell 内钳位 48–320）的无边框、透明、始终置顶、不进任务栏的 layered 窗口，逐像素 alpha 渲染用户提供的 sprite。

**交互契约**（移植自 `dsh-desktop-pet` 0.2.0，逐条映射见 [docs/shell-parity.md](docs/shell-parity.md)）：

| 行为 | 规格 |
| --- | --- |
| 拖动 | 按住移动 ≥ **3 物理像素**才算拖拽，否则算点击；拖拽结束把位置写入 `~/.dsh/search-out/position.json` |
| 单击 | 触发 F2（框选翻译） |
| 双击 | 触发 F3（框选提问）；单击/双击用 **260ms** 定时器仲裁，避免单击误触发两次流程 |
| 右键 | 弹出菜单：翻译选中区域 / 截图提问 / 搜索助手设置 / 关闭桌宠 |
| 置顶 | `WS_EX_TOPMOST`，由 2 秒看门狗重新断言；**所有 `SetWindowPos` 一律带 `SWP_NOACTIVATE`** |
| 不抢焦点 | `WS_EX_NOACTIVATE` + `WS_EX_TOOLWINDOW`：桌宠永远不能成为前台窗口，否则它每次重绘都会把光标从提问框里抢走 |
| 状态徽标 | `idle` / `busy` / `alert`；`alert` 时右上角画红色 `!` 圆点，550ms 闪烁 |
| 位置钳位 | 启动位置按 `SystemInformation.VirtualScreen`（真实物理桌面）钳位，防止换显示器后桌宠落在屏外 |

**验收标准**
- AC-F1.1 拖动桌宠不触发框选流程。
- AC-F1.2 桌宠打开时，任意其他窗口的输入焦点不受影响（回归锁：`test/protocol.mjs` 的 `the caret survives the topmost watchdog`）。
- AC-F1.3 关闭并重开 DSH 后，桌宠出现在上次拖动的位置。
- AC-F1.4 用一个全屏覆盖窗压在上面，桌宠仍在最上层（`scripts/verify-topmost.ps1`）。

### F2 框选 → 翻译

**流程**

1. 单击桌宠（或右键菜单「翻译选中区域」，或 `/searchout translate`）。
2. **先截屏**（全屏虚拟桌面，所有显示器），再显示选择层——顺序很关键：选择层显示的是**冻结**的截图，所以不会有窗口遮挡被选中的像素，且屏幕坐标到图像坐标是 1:1。
3. 全屏压暗覆盖层（`alpha 140` 深色veil），鼠标十字光标。
4. 按住拖出选区；拖动过程实时显示未压暗的原图 + 青绿色边框 + `宽 x 高` 标签。
5. 松手：选区保持，下方浮出三个按钮 `翻译 (Enter)` / `提问 (A)` / `取消 (Esc)`。
6. 点「翻译」→ 裁剪 → 截图直送模型 → 「翻译结果」小窗。

**选区约束**

| 约束 | 值 | 行为 |
| --- | --- | --- |
| 最小尺寸 | 宽或高 < **8px** | 发 `select-too-small`，**覆盖层保持打开、请求 id 不变**，气泡提示「选区太小（WxH），请重新框选」，用户直接重画 |
| 最大尺寸 | 整屏 | 允许；裁剪后长边受 `MAX_CROP_EDGE = 2400` 约束（通过降低放大倍数实现，不裁剪内容） |
| 超时 | `selectTimeoutMs`，默认 **180s** | 超时按失败处理，关闭覆盖层并释放 busy |
| 取消 | `Esc` / 点「取消」/ 关闭覆盖层（含 Alt+F4、宿主关闭） | 一律回 `select-cancel`，且**带上这个窗口自己的 seq** |

**翻译规则**（system prompt，见 `lib/model.js` `translate()`）
1. 只输出译文本身，不解释、不加引号、不重复原文。
2. 内容主要是中文 → 译成英文；否则 → 译成简体中文。
3. 保留原有换行与条目结构；OCR 噪声导致的明显错字按上下文合理修正。
4. 区域内几乎没有可翻译的自然语言（只有图标/数字/代码符号）→ 只输出「未识别到可翻译的文字。」
5. 不输出思考过程、分析、标题或任何说明文字。
6. 输入可能来自 OCR，字词未必通顺，也要尽力给出最接近的译文，不要拒绝作答。

**验收标准**
- AC-F2.1 框选后返回的矩形是**绝对屏幕物理坐标**，与用户实际拖动的范围一致（DPI 150% 下同样成立）。
- AC-F2.2 结果小窗脚注显示实际路由、`截图直送` 或 `OCR 文本（降级）`、OCR 引擎名、耗时。
- AC-F2.3 一次失败的翻译必须在**结果小窗**里给出错误类别与下一步动作，不允许只闪一个气泡（§7.3）。
- AC-F2.4 连续两次框选互不串扰：第二次的确认不会被第一次的取消事件结算掉（回归锁：`test/protocol.mjs`）。

### F3 框选 → 提问

与 F2 共用 1–5 步，第 5 步点「提问 (A)」后：

6. 弹出提问框（480×192），标题「对选中区域提问」，输入区 456×76，下方提示语根据是否已有 OCR 文本切换：
   - 有文本 → 「例如：这段报错是什么意思？」
   - 无文本 → 「例如：图里这个按钮是做什么的？」
7. 用户输入问题，`Enter` 提交（`Shift+Enter` 换行），`Esc` 取消。
8. 裁剪图 + 问题一起发给模型 → 「问答结果」小窗。

**提问框的输入契约**（这是本产品最容易出问题的地方，规格写死）

| 要求 | 实现约束 |
| --- | --- |
| 打开即获得键盘 | `ForceForeground`（合成 ALT 敲击 + `AttachThreadInput` + `SwitchToThisWindow` 三重兜底），因为本进程的桌宠是 `WS_EX_TOOLWINDOW`，Windows 不认为它是合法激活源 |
| **拿到前台后绝不再注入 ALT** | ALT 落在已获焦控件上会打断输入法组合并把 WinForms 带进 alt-key 状态吞掉后续按键 |
| 光标常驻守护 | 200ms 一次，只做零注入的光标修复；已在输入框则完全 no-op |
| 尊重用户意图 | 用户 Tab/点击到按钮上时不抢回光标；用户敲了第一个字之后，永久停止抢前台（此后焦点丢失视为用户主动切走） |
| 中文输入法可用 | 自定义 `DshSoPromptBox` 跟踪 `WM_IME_STARTCOMPOSITION` / `WM_IME_ENDCOMPOSITION`；**组合期间 Enter / Esc / Space 一律不上抛**给脚本处理器，否则选候选词会被当成提交 |
| 不走对话框快捷键 | 提问框**不设** `KeyPreview`、不设 `AcceptButton` / `CancelButton`——两者都会经 `ProcessDialogKey` 在控件看到按键之前处理掉它，绕过上面的组合期守卫 |
| 字符计数 | 输入区下方实时显示 `N 字 · Enter 提问` |

**问答规则**（system prompt，见 `lib/model.js` `ask()`）
1. 直接回答，不复述问题，不写开场白/客套。
2. 答案要短，一般 1–3 句；只有问题要求列举或解释步骤时才用列表。
3. 严格限定在这块区域；区域里没有答案就说「这块区域里看不出…」并说明缺什么，不转而回答猜测的相关话题，不补充区域外知识。
4. 区域内容与问题无关（框选错了）就说「框选区域似乎与问题无关」，不硬答。
5. 只在不确定时说明不确定，不编造区域里不存在的信息。
6. 默认简体中文；问题本身是其他语言时才用该语言。
7. 不输出思考过程或分析。

**验收标准**
- AC-F3.1 提问框打开后，用户**不需要点一下**就能直接打字。
- AC-F3.2 连续打字 10 秒以上不中断（跨越 ≥5 个 2 秒看门狗周期）。回归锁：`test/protocol.mjs` 断言 `foreground ⇒ focused` 恒成立。
- AC-F3.3 中文输入法可以正常选候选词并上屏。回归锁：`prompt-info` 回报 `boxType == DshSoPromptBox`；真人手持 IME 的候选窗交互无法自动化，属人工验收项。
- AC-F3.4 真实按键注入能回显。回归锁：`scripts/e2e-prompt-typing.ps1` 输出 `PROMPT TYPING OK`。
- AC-F3.5 连续两轮提问不会复用上一轮答案。回归锁：`scripts/e2e-ask-rounds.ps1`。
- AC-F3.6 提问超时（默认 5 分钟）后流程干净退出，不留悬挂窗口、不长时间占用 busy。

### F4 结果小窗

| 属性 | 规格 |
| --- | --- |
| 尺寸 | 宽固定 420；高 = 34（标题栏）+ 正文 + 24（脚注，有 meta 时）+ 16，正文高度用 `MeasureString` 按**换行后**的真实高度计算，下限 96、上限 460，总高不超过 `虚拟屏高 - 24` |
| 位置 | 桌宠右侧 10px；右侧放不下则放左侧；纵向钳位在屏内 |
| 内容 | 只读多行 `TextBox`（可选中、可 Ctrl+A/Ctrl+C），顶部标题「翻译结果」/「问答结果」/「翻译失败」/「提问失败」/「搜索助手设置」/「模型自检」 |
| 操作 | 标题栏可拖动；`复制` 按钮一键复制全文；`X` 关闭；获得焦点后 `Esc` 关闭 |
| 焦点 | `SetTopMost`（带 `SWP_NOACTIVATE`）而**不是** `BringToFront()`：结果窗不能把键盘从用户正在做的事里抢走，所以提供 `复制` 按钮替代「先点一下再 Ctrl+C」 |
| 截断 | 正文超过 `MAX_RESULT_CHARS = 4000` 字截断并追加「…（已截断）」 |
| 降级说明 | 若本次不是截图直送，正文顶部追加一行说明降级原因（§5.4） |

**验收标准**
- AC-F4.1 长单行译文不被压成 96px 高的窄条，内容无需滚动即可看到大部分。
- AC-F4.2 打开结果小窗不会抢走其他窗口的输入焦点。
- AC-F4.3 `复制` 按钮点击后按钮文字变为「已复制」，剪贴板内容等于结果全文。

### F5 审批提醒（与 DSH 的集成点）

| 事件 | 行为 |
| --- | --- |
| `session/event` → `approval/asked` | 桌宠进入 `alert` 状态（红点闪烁），气泡「DSH 需要你授权」，气泡变为可点击 |
| 框选进行中收到 `approval/asked` | **不打断**选择流程，只弹一条 6 秒气泡「DSH 需要你授权（框选完成后处理）」 |
| 点击气泡或桌宠 | 调 `focusDshWindow`：按 `matchTitles`（逗号分隔、包含匹配）找 DSH 窗口并前置；找不到则打开 `webUrl`（默认 `http://127.0.0.1:<webServer.port>`）；两者都失败气泡「没找到 DSH 窗口」 |
| `approval/decided` | 清除 alert，气泡恢复不可点击，状态回到 `busy`/`idle` |
| `tool/call` 且工具名匹配 | 同样清除 alert（兜底：某些路径不发 `approval/decided`） |
| `/searchout approval` / `approval-done` | 手动模拟这两个事件，用于不触发真实授权也能验证链路 |

**验收标准**
- AC-F5.1 模拟 `approval/asked` 后桌宠出现红点闪烁与气泡。
- AC-F5.2 点击气泡能把 DSH 窗口叫到前台，或在无窗口时打开网页。
- AC-F5.3 `approval/decided` 后 alert 状态清除（`/searchout status` 显示 `alert=none`）。

### F6 气泡（状态反馈层）

圆角卡片，显示在桌宠上方（上方放不下则下方），最大文本宽 300，最小 120×40。

| tone | 用途 | 背景 |
| --- | --- | --- |
| `info` | 一般提示 | 卡片白 |
| `busy` | 流程进行中（含每秒更新的「翻译中… Ns」秒表） | 淡青 |
| `alert` | 错误、授权提醒、选区太小 | 淡红 |

**关键约束**：气泡窗体必须是 `ShowWithoutActivation`（`DshSoQuietForm`）。气泡每秒重绘一次进度、还可能在用户打字时突然到达（授权提醒），如果它会抢激活，输入框的光标就会被反复夺走。

**验收标准**
- AC-F6.1 进度气泡每秒更新秒数，看起来不像卡死。
- AC-F6.2 气泡出现/消失不改变任何窗口的输入焦点。
- AC-F6.3 几何与色调未变化时不重复发 `window` 事件（避免事件文件无意义膨胀）。

---

## 4. 命令规格：`/searchout`

在 DSH 输入框执行。

| 子命令 | 作用 |
| --- | --- |
| （空）/ `translate` | 启动框选翻译流程 |
| `ask` | 启动框选提问流程 |
| `ocr image` / `ocr auto` / `ocr ocr` | 运行时切换输入通道（见 §5.1） |
| `model <provider>/<model>` | 运行时钉死模型路由 |
| `model default` / `model auto` | 恢复跟随 DSH 默认模型 |
| `models` | **列出模型目录里全部模型，并标出哪些支持图片输入**（数据源同 DSH GUI 的模型选择器） |
| `routes` | 列出本次会按顺序尝试的路由，每条标注「能看图 / 纯文本 / 未声明 / 不在目录里」 |
| `debug on` / `off` / `status` | **排查开关**：保存实际发出的裁剪图到 `~/.dsh/search-out/debug/`（留最近 20 张），并把问题、OCR 文本、模型回答前 200 字写进日志。会话级，默认关（见 §7.3） |
| `selftest` | 真跑一次模型翻译（不需要框选），弹「模型自检」小窗；用于区分「模型不通」和「窗口层坏了」 |
| `status` | 一行状态：`shell= busy= alert= ocr= input= model= fallback=` |
| `settings` | 弹只读设置概览小窗 |
| `approval` / `approval-done` | 模拟授权事件（Debug） |
| `reset` | 关闭所有小窗，busy 与授权状态复位 |
| `hide` | 停止桌宠进程 |
| `pet` / `show` | 拉起桌宠（若已关闭） |

**验收标准**
- AC-F7.1 未知子命令返回用法说明而不是静默失败。
- AC-F7.2 `status` 与 `models` 的输出足以判断「截图会发给哪个模型」，无需读日志。

---

## 5. 输入通道策略（产品核心决策）

这一章是本产品最重要的技术-产品决策，单独成章。后续任何改动都要先读这里。

### 5.1 三种通道

| `ocr` 配置 | 含义 |
| --- | --- |
| `image`（**默认**） | **框选区域直接作为图片附件发送。** 当前模型不支持图片时，自动换到模型目录里能吃图的路由。OCR 只在「全目录无视觉模型」或「图片调用失败」时作为兜底 |
| `auto` | 与 `image` 等价，保留为兼容别名 |
| `ocr` | 从不发图，只发 Windows OCR 转写的文本（给刻意要最便宜路径的纯文本用户） |

**产品立场：载荷是像素，不是转写文本。** 用户要的是「把这块屏幕给模型看」，不是「把这块屏幕转成文字再给模型看」。

### 5.2 小框选自动放大（阈值由实测决定）

小选区直接发原图会失败：100% 缩放的桌面上界面文字只有 12–15px 高，一个 `64x20` 的框选整块落进视觉编码器的一个 patch，文字在重采样里混叠成噪点，模型只能回「未识别到可翻译的文字」；部分服务商还会因尺寸过小直接返回 400。

因此截图通道有一条**下限**而不是无条件 1x：

```
长边 ≥ 768px（MIN_IMAGE_LONG_EDGE）→ 1x，原样发送
长边 <  768px → 放大到 ceil(768 / 长边)，步数上限 8（MAX_IMAGE_SCALE）
放大后长边仍受 MAX_CROP_EDGE = 2400 约束
```

| 框选尺寸 | 实际发给模型 | 倍数 |
| --- | --- | --- |
| 959×114 | 959×114 | 1x |
| 580×73 | 1160×146 | 2x |
| 351×313 | 1053×939 | 3x |
| 204×97 | 816×388 | 4x |
| 120×28 | 840×196 | 7x |
| 64×20 | 512×160 | 8x（上限） |

**两条设计约束，改动前必须重跑 `scripts/ab-filter.mjs`：**

1. **只看长边，不看短边。** 一条 959×114 的单行选区字高已经够读（真机实测成功），若加短边下限会把它无谓放大一倍、白烧 image token。这条写成 `test/scale.mjs` 的不变量：`长边 ≥768 必须 1x`、`长边 <768 必须 ≥2x`、`放大后不得超 2400px`。
2. **768 是测出来的，不是猜的。** 221px 宽的 9pt 单行在 bicubic 下得分为 `1x 73% / 2x 73% / 3x 68% / 4x 78% / 6x 70% / 8x 70%`，峰值在 4x；768 的下限正好把 204–221px 这一档送到 4x。50px 宽的 8pt 按钮更极端：`1x = 0%`，2x 起 75%。第一版猜的 384px 只能送到 2x，正是用户复报「认不出」的那个尺寸。

### 5.3 重采样滤镜：两条通道统一 bicubic

`crop.ps1` 曾长期注释着「NearestNeighbor 更好，bicubic 会把 CJK 细笔画糊成灰泥」。该结论是在 **24pt** 渲染样张上测的（`test/smoke.mjs` 的样张就是 24pt），对真实界面字号**完全反了**。用 8/9/11pt 样张重测（Windows OCR 作可读性探针，均值覆盖 2–8x）：

```
nearest  46.8%      bicubic  71.8%
逐倍数：  2x 60/72    3x 55/71    4x 56/74    6x 27/71    8x 36/71
```

nearest 把 12px 拉丁字形放大成色块，引擎直接读成汉字（`芒 引 禰 「`），且倍数越高越差。

| 通道 | 滤镜 | 依据 |
| --- | --- | --- |
| 截图直送 | `bicubic` | 上述实测 |
| OCR 兜底 | `bicubic` | 同一份实测（旧默认 nearest 已废） |

`-Filter nearest` 仍保留供实验，但**不是任何路径的默认值**。测量数据已写进 `crop.ps1` 头注释并注明「改回 nearest 前请先重跑 `scripts/ab-filter.mjs`」，防止后人再按 folklore 翻烧饼。

OCR 通道自己的放大规则（`scaleForRect`）仍独立于截图通道：面积 ≤ 240×160 → 3x；≤ 500×320 → 2x；否则 1x。依据是 Windows OCR 需要约 20px 字高。

### 5.4 降级必须可见

OCR 只在两种情况发生，**都不允许静默**：

1. 模型目录里没有任何模型支持图片输入；
2. 图片调用中途失败（模型拒收图片、服务商嫌尺寸小返回 400、附件库拒绝）。

降级时：结果正文**顶部**追加一行原因说明，脚注显示 `OCR 文本（降级）`，并弹一次气泡（同一原因只弹一次，避免每次翻译都唠叨）。

### 5.5 路由选择与回退

**选路顺序**

1. `config.provider` / `config.model`（或 `/searchout model` 的运行时覆盖）；
2. 否则 DSH 默认模型（`agentDefaultModel.currentSelection()`）。

**当前路由不支持图片时**（`preferVisionRoute: true`，默认），从 harness 模型目录里挑一个能吃图的：

- 数据源：`llm.listProviders()` + `llm.listModels(provider)`，与 DSH GUI 模型选择器同一数据源，**不硬编码任何模型名**；
- 排序：用户已列出的（`fallbackRoutes` / DSH 默认）→ 与当前路由同 provider 的（凭据、代理、额度通常跟着 provider 走）→ 目录顺序；
- **目录声明不可信**：`listModels` 的 `inputModalities` 是建议性的，适配器可能在 dispatch 时拒收图片。所以每个候选都要用 `prepareCall` 复核一次（按路由缓存），第一个通过的才采用，不通过的写日志试下一个；
- 目录扫描结果缓存 5 分钟（适配器可能运行期注册/重配）。

**调用失败时的回退**（`route × channel` 双层遍历）

错误先分类（`classifyError`）：`rate-limit` / `server` / `network` / `image-unsupported` / `aborted` / `other`。

| 情况 | 行为 |
| --- | --- |
| `aborted`（自己的总预算耗尽）、插件已 dispose | 立刻收手，不换路由（换了也只是延后同一个失败） |
| **图片通道失败（任何错误类型）** | **一定先在同一路由上降级到文字通道**，再考虑换路由。这条是 0.2.3 修的：原来 `other` 类错误直接 `break`，连已准备好的 OCR 降级都不试，于是「模型不收这张图」直接变成「什么结果都没有」 |
| `rate-limit` / `server` / `network` / `image-unsupported` | 换下一条候选路由 |
| 其他非瞬时错误（路由不存在、配置错误） | 停止，报错 |

全程受 `modelTimeoutMs`（默认 120s）总预算约束，超时不再尝试新路由。

### 5.6 空答复重试

推理型模型会把预算花在隐藏思考上，返回空 text block：

| 首次结果的 `finish` | 重试策略 |
| --- | --- |
| `max-tokens` | 放大 token 上限到 `min(12000, max(maxTokens×4, 4000))` 重试一次 |
| 其他（如 `stop`，思考完却什么都没说） | 放大预算无用；追加「请直接输出最终结果本身，不要输出思考过程/标题/前言」的提示重试一次 |

两次都空才返回诊断文本，且诊断文本必须包含 `finish` 原因、思考字数、chunk 类型统计——「模型没有返回内容」是一句没法排查的话。

---

## 6. 系统架构

### 6.1 进程模型

```
┌──────────────────────────────────────────┐
│ DSH 宿主进程（Node）                       │
│  └─ dsh-search-out 插件（lib/）            │
│      index.js   流程编排 / 命令 / 事件订阅   │
│      model.js   模型调用 / 选路 / 错误分类   │
│      shell.js   唯一知道线协议的地方         │
│      capture.js 截屏 + 裁剪                 │
│      ocr.js     OCR 兜底                   │
│      activate.js 把 DSH 窗口叫到前台        │
└──────────────┬───────────────────────────┘
               │ 两个 append-only JSONL 文件（%TEMP%）
               │   host → ui : ui-cmds.jsonl   （宿主 70ms 轮询写 / UI 60ms 读）
               │   ui → host : ui-events.jsonl （UI 写 / 宿主 70ms 增量读）
               ▼
┌──────────────────────────────────────────┐
│ 桌面 shell 进程（powershell.exe，STA）      │
│  assets/win/ui.ps1 + WinForms             │
│  拥有全部窗口：桌宠 / 气泡 / 选择层 /        │
│  提问框 / 结果窗 / 右键菜单                  │
└──────────────────────────────────────────┘
```

**为什么用文件而不是 stdin/stdout**：某些沙箱模式禁止子进程使用管道 stdio（`spawn EPERM`）；文件通道永远可用，且 UI 重启不会丢掉已经发出的事件。

**为什么 UI 是独立进程**：WinForms 需要 STA 线程与自己的消息循环，不能跑在宿主的 Node 事件循环里。

**字节偏移增量读**：宿主侧不能每次 `readFileSync` 整个事件文件——事件文件只增不减，每 70ms 全量重读会让长会话退化成 O(n²)，表现为「桌宠像是不理人」。实现用 `openSync` + `readSync` 按字节偏移读，`StringDecoder` 兜住跨块的多字节字符，文件被截断时自动归零。

### 6.2 线协议

**host → ui（`cmd`）**：`bubble` / `bubble-clear` / `bubble-onclick` / `state` / `select` / `select-cancel` / `prompt` / `prompt-close` / `prompt-submit`（测试钩子）/ `prompt-type`（诊断钩子）/ `prompt-info`（诊断钩子）/ `result` / `result-close` / `pet-move` / `ping` / `quit`

**ui → host（`evt`）**：`boot` / `ready` / `click` / `doubleclick` / `menu` / `drag` / `hover` / `unhover` / `window` / `select-confirm` / `select-cancel` / `select-too-small` / `prompt-result` / `prompt-cancel` / `prompt-close` / `prompt-info` / `prompt-typed` / `result-close` / `bubble-click` / `closed` / `shell-exit` / `pong` / `error`

### 6.3 请求身份（seq）——最重要的协议不变量

**每个模态窗口必须用它自己被打开时的 seq 发事件，绝不允许读全局变量。**

违反这条会造成产品最隐蔽的一类故障：替换一个已打开的窗口时，旧窗口的 `FormClosed` 会用**新请求的 seq** 发一条 `cancel`，宿主立刻把新请求判成「用户取消」；用户随后在真正的新窗口上操作，产生的 `confirm` 没有任何人在等 —— 表现就是「框选了但永远等不到结果」。

实现：seq 存在窗口的 `Tag`（`@{ Seq; Settled }`）里；所有终态（confirm / cancel / too-small / close）由单点函数发出，且**先标记 Settled 再关窗**；替换窗口前先把旧窗标记为已结算。

宿主侧配套：
- `select()` 是**单 seq 循环**——`select-too-small` 不重发 `select` 命令，只是继续等同一个 seq（覆盖层本来就保持打开），用户直接重画；
- `waitFor(predicate, timeout, label, fromSeq)` 支持从指定序号重扫有界事件环，保证同一批 drain 里紧随其后的事件不被漏掉；
- `prompt()` 的「迟到结果」重扫从**请求开始时**的序号算起，而不是从当前时刻算起，因为 `prompt-result` 和 `prompt-close` 可能在同一批里以任意顺序到达。

回归锁：`test/protocol.mjs`。

### 6.4 焦点与置顶（UI 层最容易出错的地方）

| 规则 | 原因 |
| --- | --- |
| 任何 `SetWindowPos` 一律带 `SWP_NOACTIVATE` | 缺失这个标志的置顶重排会把键盘从提问框里抢走 |
| **禁止**用托管 `Form.TopMost` setter 做「摘掉再戴上」的 band 重排 | 该 setter 内部调用 `SetWindowPos` **不带** `SWP_NOACTIVATE`。改用原生 `DshSoLayer.ReTopMost()`（`HWND_NOTOPMOST → HWND_TOPMOST`，两跳都带 `NOACTIVATE`） |
| 提问框打开期间，桌宠完全不做 Z 序往返 | 即便带 `NOACTIVATE`，把桌宠移到提问框之上也没有任何收益，不值得冒险 |
| 气泡 / 结果窗用 `ShowWithoutActivation` 或 `SetTopMost`，**不用** `BringToFront()` | `BringToFront()` 就是不带 `NOACTIVATE` 的 `SetWindowPos(HWND_TOP)` |
| 合成 ALT 敲击只允许在「尚未拿到前台 **且** 用户还没打过字」时发生，每 800ms 最多一次，8 秒后彻底停手 | ALT 落在已获焦控件上会打断输入法组合，并把 WinForms 带进 alt-key 状态吞掉后续按键 |
| 光标修复用零注入路径，且组合期（`Composing`）与「用户已把焦点移到按钮上」时不动 | `Focus()` 会取消正在进行的输入法组合 |

### 6.5 生命周期与并发

| 机制 | 规格 |
| --- | --- |
| 每宿主一个锁文件 | `~/.dsh/search-out/shell-<hostpid>.pid`，内容 `{hostPid, shellPid}`。热重载会保留宿主 pid 但留下旧 shell；两个活着的 shell 意味着两个桌宠，而过期的那个会吞掉点击 |
| 启动时清理 | 杀掉「自己的锁文件」指向的残留 shell，以及「宿主进程已不存在」的孤儿 shell；**绝不碰兄弟宿主**（测试进程、第二个窗口）的锁 |
| `selecting` 互斥 | 选择层打开期间的第二次点击直接拒绝（带气泡提示），绝不允许两个流程共享同一事件流 |
| `busy` 互斥 + 陈旧恢复 | `BUSY_STALE_MS = max(200s, selectTimeoutMs + 20s)`。**必须大于最长合法等待**，否则恢复逻辑会把用户正在拖的选择层关掉 |
| busy 早退必须写日志 | 静默吞掉点击与「桌宠死了」无法区分 |
| 流程序号 | `flowSeq`；只有最新流程能清 busy，被恢复的旧流程不能清 |
| 壳子进程退出 | 立即 reject 所有在途 `waitFor`，不让流程干等 3–5 分钟超时 |
| 退出 | 先发 `quit`，2 秒后硬杀 |

### 6.6 状态与文件布局

```
~/.dsh/search-out/
  config.json                     用户配置，优先级最高（profile 不一定可写）
  position.json                   桌宠位置（拖动后写回）
  boot.log                        宿主侧文件日志（诊断主入口）
  shell-<hostpid>.pid             壳子进程锁

%TEMP%/dsh-search-out-<hostpid>/
  screen-<ts>.png                 全屏截图（最多保留 6 张，超出按 mtime 淘汰）
  selection-<ts>.png              裁剪结果
  shell-<ts>-<rand>/
    ui-cmds.jsonl                 host → ui
    ui-events.jsonl               ui → host
    ui.log                        UI 侧诊断日志（焦点、选择、确认）
```

截图必须放 `%TEMP%`：Windows OCR 经 WinRT `StorageFile` broker 进程读文件，读不到 DSH 工作区 ACL 内的路径（`0x80070005`）。

每次截图用唯一文件名：选择层用 `Image.FromFile` 会一直锁住文件直到 dispose，复用同一个文件名会让每隔一次的截图以通用 GDI+ 错误失败。

### 6.7 编码硬约束

**所有 `.ps1` 必须是 UTF-8 **with BOM** + CRLF。**

Windows PowerShell 5.1（Win10/11 自带的那个）把无 BOM 文件按 ANSI 读，含中文注释时会错 parse 到 `param()` 块绑不上位置参数的程度；同一文件在 PowerShell 7 下完全正常，所以这个坑在开发时极易漏掉。

`scripts/normalize-ps1.mjs` 负责规整，由 `npm run normalize`、`prepack` 和 `test/smoke.mjs` 三处调用——**任何编辑 `.ps1` 的工具都可能剥掉 BOM，所以测试每次跑都会自检并修复**。

---

## 7. 非功能需求

### 7.1 性能

| 指标 | 目标 | 现状（2560×1600，实机） |
| --- | --- | --- |
| 桌宠 shell 冷启动 | < 15s（`READY_TIMEOUT_MS`） | ~3–6s |
| 全屏截图 | < 1s | ~0.5–1.6s |
| 裁剪 | < 1s | ~0.3–0.5s |
| 命令通道延迟 | < 100ms | UI 60ms 轮询 + 宿主 70ms 轮询 |
| 端到端（框选确认 → 结果窗） | 主要取决于模型 | 截图直送典型 2–5s |
| 宿主轮询 CPU | 不随会话时长增长 | 事件文件字节偏移增量读，事件环上限 512 条 |

### 7.2 可靠性

- 任何 UI 事件处理器抛异常都不得弹出模态对话框：`SetUnhandledExceptionMode(CatchException)` + `ThreadException` / `AppDomain.UnhandledException` 只写日志。一个模态框会永久冻结整个 shell。
- 已关闭窗口的最后一个 `Paint` 事件不得抛异常（选择层的图像源挂在 `$script:selector` 上，关窗时会被 dispose）。
- 所有 `Add_Xxx` 事件处理器只能调 `$script:` 级函数或读 `$script:` 变量：处理器在 `Show-Xxx` 返回之后才执行，那时局部变量已经是 `$null`（`& $null` 会抛「不能对 null 值表达式调用方法」）。
- WinForms 定时器必须持有 `$script:` 级引用，否则会被 GC 回收、永不 tick。
- 图片源用 `Image.FromFile` 会锁文件，关窗时必须显式 `Dispose`。

### 7.3 可诊断性（产品要求，不是可选项）

**任何失败都必须让用户看得见、让开发者查得到。**

- 失败**必须**落结果小窗，写清错误类别（限流 / 上游 / 网络 / 不收图 / 超时）+ 下一步动作 + 截断后的原始错误 + 日志路径。只闪一个 5 秒气泡等同于没有反馈——用户无法区分「额度用尽」和「插件坏了」。
- 每一条早退路径都必须写 `boot.log`：`busy` 拒绝、`selecting` 拒绝、`select-too-small`、选择取消、提问取消。
- `boot.log` 的关键行契约（排错时按这个顺序读）：

```
apply start (log: <path>)                      ← 插件是否被加载
build 0.2.3 - input channel image (...)        ← 跑的是哪个版本、哪个通道
user config: {...}                             ← 用户配置是否生效
route check: <p>/<m> image=yes|no|unknown ...  ← 模型选到了吗、能不能看图
catalog scan: N models, M accept images        ← 目录扫描结果
vision fallback: <p>/<m> cannot take images -> screenshots will go to <p2>/<m2>
shell ready
flow: image support = ... -> screenshot
flow: capture / captured WxH
flow: crop rect={...}                          ← 用户实际拖的范围
flow: cropped WxH from wxh (scale Nx, bicubic, screenshot path)   ← 实际发出去的尺寸
flow: model call (translate, <p>/<m>, image)
answer: N chars, finish=stop, reasoning=N, chunks=...
flow: done in N.Ns, N chars, ...
flow failed (<mode>) [<kind>]: <msg> | <top 3 frames>
```

- UI 侧 `ui.log` 的关键行：`focus prompt: fg=... me=... foreground=... box=...`、`focus prompt: keeper stopped (<why>) after N ticks`、`sel down/up`（含 DPI 与 bounds 全量几何）、`confirm: mode=... seq=... rect=...`。
- 诊断命令 `prompt-info` 回报 `{seq, open, boxType, focused, composing, foreground, typing, keeper, ticks, text}`——「打不进字」时第一个该看的东西。
- **`/searchout debug on`（§7.4 隐私默认的唯一显式例外）**：「模型认不出小框选」在默认日志下无法判断是图不够清楚还是模型能力不足，因为日志只有尺寸和字符数。开启后把**实际发出的裁剪图**存到 `~/.dsh/search-out/debug/`（文件名含尺寸/倍数/滤镜，保留最近 20 张），并把问题原文、OCR 文本、模型回答前 200 字、实际路由与通道写进日志。会话级，`debug off` 关闭。下一轮再遇到「认不出」，第一件事是开它然后**打开那张 PNG 亲眼看**。
- 结果窗脚注直接显示发出去的尺寸（`截图直送 816x388`），不必翻日志就能判断放大是否生效。
- 测试不得污染用户真实的 `boot.log`：`DSH_SEARCH_OUT_LOG` 可改写路径，三套测试都指向临时文件。

### 7.4 隐私与安全

- 截图与裁剪结果只写 `%TEMP%`，进程退出时清理；最多保留 6 张全屏截图。
- 截图内容会发送给模型路由——这是产品功能本身，但必须在 README 中明示。
- 插件不读工作区、不改 DSH 源码、不持久化任何屏幕内容到用户目录。
- `boot.log` 只记录尺寸、字符数、路由名、错误摘要，**不记录**截图内容或 OCR 全文（仅记录字符数）。错误消息截断到 500 字，避免把上游返回的敏感 body 完整落盘。
- 唯一的显式例外是 `/searchout debug on`（§7.3）：它会把裁剪图落盘、把回答前 200 字写进日志。必须默认关闭、只在会话内生效、并在命令回执里明示落盘位置。

### 7.5 兼容性

- Windows 10 1809+（`Windows.Media.Ocr` 的最低版本）。
- 中文 OCR 需要系统安装 `zh-Hans` OCR 语言包；缺失时 OCR 兜底通道不可用（截图直送不受影响）。
- DPI：进程在创建任何窗口之前声明 `SetProcessDpiAwarenessContext(-4)`（回退 `SetProcessDPIAware`）。150% 缩放下若未声明，Windows 会虚拟化坐标，点击 x=190 会变成 285，导致每次框选都裁出 1.5 倍大的区域——这正是「小框选识别不到东西」的历史成因之一。
- 多显示器：截图与选择层覆盖整个虚拟桌面；桌宠定位目前只在单屏内钳位（已知限制，§11）。

---

## 8. 配置规格

优先级：`~/.dsh/search-out/config.json` **>** bundle patch 的 `config` **>** 代码默认值。
（用户文件优先是刻意的：profile 可能由应用独占管理、改不动 bundle，这是唯一的逃生口。）

| 键 | 默认 | 说明 |
| --- | --- | --- |
| `enabled` | `true` | `false` 则完全不启动 shell |
| `petSize` | `192` | 桌宠显示尺寸（物理像素），shell 内钳位 48–320 |
| `x` / `y` | 记忆值 → `1200,700` | 首次位置；之后拖动写回 `position.json`；shell 内按虚拟桌面钳位 |
| `ocr` | `image` | `image` 截图直送（默认）/ `auto` 同 image / `ocr` 只发文字 |
| `preferVisionRoute` | `true` | 当前模型纯文本时，自动从模型目录挑一个能吃图的路由。`false` = 绝不换模型（代价是只能退回 OCR） |
| `fallbackRoutes` | `[]` | `"provider/model"` 数组或逗号分隔字符串；限流/故障时按序尝试 |
| `fallbackToDefault` | `true` | 把 DSH 当前默认模型追加为最后一个备用路由 |
| `provider` / `model` | DSH 默认模型 | 钉死路由；两者必须同时给 |
| `modelTimeoutMs` | `120000` | 单次流程的模型总预算（含所有回退尝试） |
| `selectTimeoutMs` | `180000` | 框选窗口最长等待 |
| `matchTitles` | `DeepSeek Harness,DeepSeek,dsh,DSH` | 唤前台时按窗口标题包含匹配 |
| `webUrl` | `http://127.0.0.1:<webServer.port>` | 找不到窗口时退化为打开它 |
| `autoSelect` | `null` | **测试钩子**：给 `{x,y,w,h,mode}` 跳过鼠标框选 |
| `selftest` | `false` | 启动时真跑一次模型翻译并写日志 |
| `debug` | `false` | 等价于启动即执行 `/searchout debug on`：保存发出的裁剪图 + 回答预览（含屏幕内容，默认关） |

环境变量：`DSH_SEARCH_OUT_OCR_CMD`（外部 OCR 命令）、`DSH_SEARCH_OUT_PROVIDER` / `DSH_SEARCH_OUT_MODEL`（等价配置项）、`DSH_SEARCH_OUT_LOG`（改写日志路径）。

---

## 9. 测试与验收

### 9.1 自动化测试矩阵

| 套件 | 命令 | 覆盖 | 是否需要窗口 |
| --- | --- | --- | --- |
| 缩放决策 | `node test/scale.mjs` | `scaleForRect` / `scaleForImage` + 三条不变量（放大后不超 2400px 边长；长边 ≥768 必须 1x；长边 <768 必须 ≥2x） | 否 |
| 输入通道 | `node test/vision.mjs` | 能力探测与缓存、图片块顺序、`IMAGE_UNSUPPORTED`、空答复重试、附件库缺失时的降级 | 否 |
| 壳子冒烟 | `node test/smoke.mjs` | `.ps1` 编码自检、截图、裁剪、OCR、五类窗口、框选坐标回传 | 是 |
| **协议回归** | `node test/protocol.mjs` | **seq 身份不变量**（替换窗口不误发 cancel、too-small 不换 seq、过期 cancel 不结算在途请求、submit 与 close 同批不丢答案）+ **输入框焦点/IME 子类**（`foreground ⇒ focused` 跨看门狗周期恒成立） | 是 |
| 宿主接线 | `node test/plugin.mjs` | 真壳子 + 真截图 + 真 OCR + 桩 LLM 的完整编排、命令注册、审批事件 | 是 |
| 全套 | `npm run test:all` | 上述五个 | 是 |

### 9.2 真机脚本（需要真人或合成手势）

| 脚本 | 验证 |
| --- | --- |
| `scripts/e2e-prompt-typing.ps1` | **真实按键注入**能否回显（`PROMPT TYPING OK`）——输入框问题的最终裁判 |
| `scripts/e2e-real-input.ps1` | 真实输入路径 |
| `scripts/e2e-select.ps1` | 点击 → 拖框 → 点翻译 → 等结果卡片 |
| `scripts/e2e-ask.ps1` | 双击 → 拖框 → 提问 → 填问句 → 等答案 |
| `scripts/e2e-ask-rounds.ps1` | 连续两轮提问不复用上一轮答案 |
| `scripts/verify-selection-paint.ps1` | 拖框后截屏做像素比对，输出 `SELECTION VISIBLE` —— 唯一能客观证明「拖框看得见」的检查 |
| `scripts/verify-topmost.ps1` | 真实 z-order 验证桌宠在最上层 |
| `scripts/click-pet.ps1` | 给桌宠发一次合成左键 |
| `scripts/ocr-lab.ps1` | OCR 引擎对比实验台 |
| `scripts/ab-filter.mjs` | **重采样滤镜与放大倍数的实测台**：渲染 8/9/11pt 真实 UI 字号样张，跑遍「倍数 × 滤镜」组合并用 Windows OCR 打分。§5.2 的 768px 下限与 §5.3 的 bicubic 默认值都以它为依据；**改这两个常量前必须重跑** |

### 9.3 人工验收清单（无法自动化）

- [ ] 中文输入法可以正常选候选词并上屏（组合期守卫已由 `PROTOCOL OK` 锁定类型与焦点，候选窗交互必须真人验）
- [ ] 连续打字 30 秒不中断
- [ ] 9–11pt 的小框选（一行菜单文字）能翻出正确译文，而不是「未识别到可翻译的文字」
- [ ] 150% / 200% DPI 缩放下框选范围与实际一致
- [ ] 多显示器下框选副屏区域坐标正确
- [ ] 桌宠在全屏游戏/视频上方仍可见（或按预期被隐藏）

---

## 10. 已知限制与技术债

| # | 限制 | 影响 | 备注 |
| --- | --- | --- | --- |
| L1 | 无精灵动画与动作系统 | 桌宠是静态 PNG + 红点徽标 | 上游 `dsh-desktop-pet` 有 9 行动画，刻意未移植 |
| L2 | 拖动不夹取屏幕边界 | 可以把桌宠拖到屏外（启动时会钳位回来） | 上游有 `clampDragTarget` |
| L3 | 多显示器：框选覆盖虚拟桌面，但桌宠定位只在单屏内钳位 | 副屏用户需要手动拖过去 | |
| L4 | 无皮肤管理、无正则规则映射等复杂配置 | 刻意不做 | 保持配置面小 |
| L5 | 结果窗无 Markdown 渲染 | 模型返回的列表/代码块是纯文本 | |
| L6 | 每次框选都是无状态独立请求 | 不能追问 | 属于产品边界（§1.3） |
| L7 | OCR 兜底精度受限于 Windows 系统 OCR | 降级路径的译文质量明显低于截图直送 | 可用 `DSH_SEARCH_OUT_OCR_CMD` 接外部 OCR（PP-OCR / RapidOCR） |
| L8 | `boot.log` 与 `ui.log` 无轮转 | 长期使用会变大 | `boot.log` 单行截断 2000 字 |
| L9 | 中性 Neutralino 后端未落地 | 只有 WinForms 一种 shell | 替换点隔离在 `lib/shell.js` 的 `ShellBridge.start()` |

---

## 11. 发布前检查清单

### 11.1 阻塞项（必须在公开仓库前处理）

- [ ] **`assets/pet/pet.png` 的授权**：当前文件由 `scripts/import-pet.ps1` 从**用户提供的图片**派生，上游出处与许可**未确认**，不应假定可按 MIT 再分发。公开发布前二选一：
  - `powershell -NoProfile -ExecutionPolicy Bypass -File scripts/gen-pet.ps1` —— 用 System.Drawing 确定性画出占位 sprite，无第三方图片、无授权义务（**推荐默认**）；
  - 换成原创素材，或已核实许可的素材，再用 `import-pet.ps1 -Source <image>` 导入。
  详见 [NOTICE](NOTICE) 第 2 节。
- [ ] `package.json` 补 `repository` / `homepage` / `bugs` 字段（当前缺失，npm 与 GitHub 都会用到）
- [ ] 确认 `LICENSE`、`NOTICE` 中的第三方署名仍然准确（`dsh-desktop-pet` 0.2.0 的窗口契约移植，见 [docs/shell-parity.md](docs/shell-parity.md)）

### 11.2 发布质量项

- [ ] `npm run test:all` 五套全绿
- [ ] `node scripts/normalize-ps1.mjs` 报告 `ps1 already normalized`（所有 `.ps1` 带 BOM + CRLF）
- [ ] `npm pack --dry-run` 检查 tarball 内容符合 `package.json` 的 `files`（`lib` `assets` `docs` `scripts` `cordis.patch.yml` `README.md` `NOTICE` `LICENSE`；`test/` 与 `PROGRESS.md`/`PRD.md` 只在 Git 仓库里，不进 tarball）
- [ ] README 的安装步骤在**干净环境**下走通一次（`link:` 与标准安装两条路径）
- [ ] 版本号在 `package.json` 与 `lib/index.js` 的 `build x.y.z` 日志行中一致（当前均为 `0.2.3`）

---

## 12. 路线图（后续开发依据）

按「产品价值 / 实现成本 / 风险」排序。每项都标出它触碰本文档的哪一节，改动时需同步更新。

### P1 近期（补齐现有承诺）

| 项 | 说明 | 触碰章节 |
| --- | --- | --- |
| R1 多显示器桌宠定位 | 桌宠位置按当前所在屏幕钳位，而不是只按主屏；`position.json` 增加屏幕标识，显示器拓扑变化时自动迁回可见区域 | §6.5 §7.5 L3 |
| R2 结果窗 Markdown 渲染 | 至少支持列表、代码块、粗体；模型回答「步骤类」问题时纯文本可读性差 | §3 F4 L5 |
| R3 拖动边界夹取 | 桌宠不能被拖出虚拟桌面 | §3 F1 L2 |
| R4 日志轮转 | `boot.log` / `ui.log` 按大小轮转（如 2MB × 3） | §7.3 L8 |

### P2 中期（扩展能力，仍在产品边界内）

| 项 | 说明 | 触碰章节 |
| --- | --- | --- |
| R5 结果窗内追问一次 | 在结果窗底部加一个单行输入，允许就**同一张裁剪图**追问一次（仍是单图单问，不引入多轮会话状态）。这是 S2/S4 场景的高频后续动作 | §1.3 §3 F4 |
| R6 历史面板 | 最近 N 次框选的缩略图 + 结果，可回看、可复制。注意隐私：默认只存内存，落盘需显式开启 | §7.4 |
| R7 外部 OCR 的开箱支持 | 为 `DSH_SEARCH_OUT_OCR_CMD` 提供 RapidOCR/PP-OCR 的配置样例与下载脚本，让降级路径的质量可控 | §5.3 L7 |
| R8 快捷通道 | 全局热键直接框选（不必先点桌宠）；需要评估与系统/其他软件热键的冲突面 | §3 F1 |
| R9 结果窗动作按钮 | 「复制到剪贴板」已有；增加「发到 DSH 会话」（把裁剪图 + 问题作为附件送进当前 session），打通与主界面的单向通路 | §1.3 §3 F4 |

### P3 长期（需要架构决策）

| 项 | 说明 | 触碰章节 |
| --- | --- | --- |
| R10 跨平台 shell | macOS / Linux 需要各自的窗口层。替换点已隔离在 `lib/shell.js` 的 `ShellBridge`：只要新 shell 实现同一套 JSONL 线协议与 seq 身份不变量，`lib/index.js` 以下全部复用。**移植时必须原样保留 §6.3 与 §6.4 的全部不变量**，那两处是三个月里最贵的教训 | §6.1 §6.3 §6.4 |
| R11 精灵动画 | 与 `dsh-desktop-pet` 的动作系统对齐（idle / busy / alert 的帧动画） | §3 F1 L1 |
| R12 Neutralino / WebView 后端 | 用 Web 技术重写 UI 层，换取更丰富的渲染（直接解决 R2）。代价是引入运行时二进制与更大的分发体积 | §6.1 L9 |

### 明确不做

见 §1.3 产品边界。任何落在该表内的需求，先改 PRD 再改代码。

---

## 13. 术语表

| 术语 | 含义 |
| --- | --- |
| 宿主（host） | DSH 进程；插件的 `lib/` 运行在其中 |
| 壳子 / shell | `assets/win/ui.ps1` 启动的独立 PowerShell STA 进程，拥有全部窗口 |
| 选择层 / selector | 显示冻结截图、让用户拖框的全屏覆盖窗 |
| 提问框 / prompt | 输入问题的小窗（`DshSoPromptBox` 承载输入） |
| 结果窗 / result | 显示译文或答案的可拖动小窗 |
| 通道（channel） | 送给模型的载荷形式：`image`（裁剪后的像素）或 `ocr text`（转写文本） |
| 路由（route） | `provider/model` 二元组，一次模型调用的目标 |
| 目录（catalog） | `llm.listProviders()` + `llm.listModels()` 返回的可用模型清单，与 DSH GUI 模型选择器同源 |
| seq | 一次模态请求的身份号。**窗口必须用自己被打开时的 seq 发事件**（§6.3） |
| 降级（degrade） | 图片通道不可用时改用 OCR 文本通道；必须可见（§5.4） |
| band / 置顶带 | Windows 的 topmost Z 序层级；重排它必须带 `SWP_NOACTIVATE`（§6.4） |

---

## 14. 变更历史

| 版本 | 日期 | 摘要 |
| --- | --- | --- |
| 0.2.4 | 2026-12-09 | 实测驱动的小框选修复：新增 `scripts/ab-filter.mjs`，据其结果把截图通道长边下限 384→**768**（204px 选区从 2x 提到实测最优的 4x）、两条通道滤镜统一为 **bicubic**（nearest 46.8% vs bicubic 71.8%，推翻 24pt 样张上的旧结论）；修 `via fallback route` 的引用比较假信号；结果窗补左边界钳制（桌宠被拖到屏幕左边缘时结果窗会开在屏外）；`autoSelect` 测试钩子不再被真实鼠标打断；新增 `/searchout debug on` 与结果脚注的发送尺寸 |
| 0.2.3 | 2026-12-09 | 修复小框选：截图通道新增 384px 长边下限（最多 8x，bicubic），`crop.ps1` 倍数钳位 4→8 并新增 `-Filter`；图片通道失败一律先降级到文字通道再考虑换路由；补齐 `busy` 早退与 `select-too-small` 的日志盲区；启动路由检查加重试 |
| 0.2.2 | 2026-12-07 | 输入通道默认改为 `image`（截图直送）；新增模型目录扫描与视觉路由自动选择（带适配器复核）；新增 `/searchout models`、`/searchout routes` |
| 0.2.1 | 2026-12-07 | 修复提问框无法输入（2s 置顶看门狗抢焦点 + ALT 注入打断 IME）与中文输入（新增 `DshSoPromptBox` 组合期守卫）；修复框选无结果（seq 身份错乱）；错误改落结果小窗；新增路由回退；事件文件改字节偏移增量读；新增 `test/protocol.mjs` |
| 0.2.0 | 2026-12-07 | 截图优先的输入通道；DPI 感知；两级 token 重试 |

> 更早的逐轮故障定位记录见 [PROGRESS.md](PROGRESS.md)（按轮次倒序，含日志证据与因果链）。
