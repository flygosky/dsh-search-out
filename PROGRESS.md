# dsh-search-out 实现说明（交接）

> **暂停点：2026-12-09 22:40。** 所有改动已落盘、5 套自测全绿，没有半成品状态。
> 下面「暂停时的现场」一节写清了当前跑的是什么、下次从哪继续。

## 暂停时的现场

| 项 | 状态 |
| --- | --- |
| 插件加载 | `include:search-out` = active，已按标准 bundle 装进 profile（列表可见） |
| 版本 | `0.2.4`（十九轮修输入框与框选无结果；二十轮改为**截图直送**；二十一轮修小框选被当缩略图发；二十二轮用实测把放大下限提到 768px、滤镜统一 bicubic） |
| 小框选 | 长边 <768px 自动放大（最多 8x，bicubic）；`node scripts/ab-filter.mjs` 可复现滤镜与倍数的实测依据 |
| 排查开关 | `/searchout debug on` 保存实际发出的裁剪图 + 回答前 200 字（会话级，默认关） |
| 输入通道 | **`ocr: image`**：框选区域原样作为图片附件发送，不再先过 OCR |
| 实际发图路由 | DSH 默认模型 `example-text-only/example-flash` 是纯文本，启动时自动复核目录并改走 `example-official/example-flash`（`boot.log` 的 `vision fallback` 行） |
| 桌宠窗口 | `192x192`，`0x90088`（含 TOPMOST），完整落在 2560×1600 屏内 |
| 桌宠形象 | 用户提供的图，`assets/pet/pet.png`（256×256，白底已透明化） |
| 三条链路 | 框选翻译 / 截图提问 / 审批提醒，均在真机跑通过 |
| 模型回退 | 主路由限流/故障时按 `fallbackRoutes` → DSH 默认模型依次重试；`/searchout routes`、`/searchout models` 可查 |
| 自测 | `SMOKE OK`、`PLUGIN OK`、`PROTOCOL OK`、`SCALE OK`、`VISION OK` 全绿（`npm run test:all`） |
| 未验证项 | 中文输入法在**真人手持 IME** 下的候选窗手感（组合期守卫与焦点保持已由 `PROTOCOL OK` 锁定，候选窗交互无法自动化） |

**下次可以接着做的（都非阻塞）：**

1. 用户实测小框选，若仍不准，先看 `boot.log` 的 `crop rect` 是否等于实际拖的范围；
2. 桌面宠物 `petSize` 若还想调整，改 `lib/index.js` 的默认值（或 profile 里加 `config.petSize`），
   改完 `/searchout hide` → `/searchout pet`；
3. 想再换形象：`powershell -File scripts/import-pet.ps1 -Source <图>`（必须先停桌宠，文件被锁）。

**回滚方式**：profile 的 `package.json.bak-20261207-163538` 与
`cordis.patch.yml.bak-20261207-163538` 是改成标准安装之前的备份。

状态：**已加载并在真实 DSH 里跑通完整链路**。合成等价手势「点击桌宠 → 拖框 300,300→900,640 →
点翻译」拿到真实模型译文并弹出结果卡片（420×258），`select-confirm` 回传
`{x:450,y:450,w:900,h:510}`（物理像素）。收尾后只剩桌宠一个窗口。

## 第二十二轮：小框选仍然认不出（已完成，0.2.4）

用户复报：「框选区域较小的话，无法识别图片和返回结果的问题依然存在」。

**先查证据，不猜。** `boot.log` 显示 0.2.3 上线后用户 22:11 的两次尝试**都成功了**：

```
22:11:39 cropped 408x194 from 204x97 (scale 2x, bicubic, screenshot path)
22:11:39 ocr skipped (screenshot only)
22:11:39 model call (translate, example-vision/example-vl, image)
22:11:43 answer: 25 chars, finish=stop, reasoning=913
22:11:43 flow: done in 3.4s, 25 chars
```

没有任何 `flow failed` / `too small` / `timed out`。所以「没返回结果」的准确描述是：
**结果回来了，但内容是「认不出来」**——输出 25 字、思考烧掉 913 字，是典型的「看了图但读不出字」。

### 我上一轮的判断错了一半

我在 0.2.3 把模型通道的滤镜从 nearest 换成 bicubic，然后在复报时**自己怀疑这一步改错了**，
理由是 `crop.ps1` 里有条旧注释说 bicubic 会把 CJK 细笔画糊成灰泥。这次没有再靠推理，
写了 `scripts/ab-filter.mjs` 实测：渲染 8/9/11pt 的真实 UI 字号样张，把每个「倍数 × 滤镜」
组合跑一遍 Windows OCR 打分。

```
verdict (mean similarity, scales > 1)
   nearest    n=15  mean=46.8%
   bicubic    n=15  mean=71.8%

per scale   2x 60/72   3x 55/71   4x 56/74   6x 27/71   8x 36/71
```

**bicubic 全面胜出，倍数越高差距越大。** nearest 把 12px 拉丁字形放大成色块，OCR 直接读成
汉字（`芒 引 禰 「`）。那条旧注释是在 **24pt** 大字上测的（`test/smoke.mjs` 的样张就是 24pt），
对真实界面字号不成立——我批评自己「擅自外推」，结果外推的方向恰好是对的，但**方法仍然错**：
两次都不该靠外推。测量数据已写进 `crop.ps1` 头注释，并注明「改回 nearest 前请先重跑该脚本」。

顺带把 OCR 兜底通道也从 nearest 改成 bicubic——同一个测量，同一个结论。

### 真正的问题是放大倍数不够

同一份数据里，221px 宽的 9pt 单行：

```
1x 73%   2x 73%   3x 68%   4x 78%   6x 70%   8x 70%
```

峰值在 **4x**。而 0.2.3 的 384px 长边下限只把 204px 的选区送到 2x——正是用户报的那个尺寸。
50px 宽的 8pt 按钮更极端：1x 得 **0%**（OCR 完全读不出），2x 起就是 75%。

改法：`MIN_IMAGE_LONG_EDGE` 384 → **768**，正好把 204px 送到 4x、221px 送到 4x。
只按**长边**判定是刻意的：959×114 这种宽而扁的单行选区字高已经够读（用户 21:44 实测成功），
若加一条短边下限会把它无谓放大一倍、白烧 token。`test/scale.mjs` 把这条写成不变量：
`长边 ≥768 必须 1x`、`长边 <768 必须 ≥2x`、`放大后不得超 2400px`。

### 顺带修的三个

1. **`via fallback route` 是假信号**：`usedRoute === route` 是引用比较，而 `routeCandidates()`
   里 `push({provider, model})` 造的是新对象，永远不相等——每条成功的日志都在谎报走了备用路由。
   改成 `provider/model` 字符串比较，并打印「实际用了哪条 / 本来想要哪条」。
2. **结果窗缺左边界钳制**：`ui.ps1` 只检查了右/下，提问框却有左钳制。用户 21:52 把桌宠拖到过
   `x=-87`（半屏外），那种位置下结果窗会整个开在屏幕左侧外面——字面意义的「没有返回结果」。
3. **`autoSelect` 测试钩子被真实鼠标打断**：钩子 armed 了 350ms 定时器，期间一次真实 MouseDown
   会清空预设矩形，导致 `Confirm-Selection` 报 `0x0`。现在 `auto` 模式下忽略鼠标（钩子本来就
   文档化为「跳过鼠标」）；`Confirm-Selection` 在没有选区时也不再发假事件，改为静默保持覆盖层打开。

### 新增 `/searchout debug on`

「认不出来」在过去无法从外部判断是图的问题还是模型的问题：日志按设计只记字符数、不记屏幕内容
（PRD §7.4 的隐私要求，这条不变）。调试开关是显式 opt-in 的例外：

- 把**实际发出的裁剪图**存到 `~/.dsh/search-out/debug/`（保留最近 20 张，文件名含尺寸/倍数/滤镜）；
- `boot.log` 追加问题原文、OCR 文本、模型回答前 200 字、实际路由与通道；
- 会话级生效，`debug off` 关闭，结果窗脚注也改成 `截图直送 816x388` 直接显示发出去的尺寸。

下一轮如果还有「认不出」，第一件事是 `debug on` 然后打开那张 PNG 亲眼看。

## 第二十一轮：小框选发出去的是缩略图（已完成，0.2.3）

用户上报：「框选区域较小的话，无法识别图片和返回结果」。

第二十轮把输入通道改成截图直送时，顺手把放大逻辑一起关掉了——`cropSelection` 的
`upscale: !useImage` 在图片通道下恒为 `false`，而 `false` 当时就等于「scale 1」。
理由是「视觉模型不需要放大，放大只是多花 image token」。这对大选区成立，对小选区完全错：

```
rect        图片通道(修前)      图片通道(修后)
240x60      240x60    7186B     480x120   13363B
120x28      120x28    1795B     480x112    6777B
 64x20       64x20     738B     384x120    4943B
 32x16       32x16     359B     256x128    3382B
  8x8         8x8      157B      64x64      413B
```

视觉编码器按固定 patch 切图（常见 28px / 336px 网格）。`64x20` 整块落进一个 patch，
文字在重采样里混叠成噪点，模型只能回「未识别到可翻译的文字」；部分服务商还会因尺寸
过小直接 400 拒收。

改法：

1. **`scaleForImage()`**：长边不足 `MIN_IMAGE_LONG_EDGE = 384`（粗网格的一个完整 tile）
   就放大到够为止，步数上限 `MAX_IMAGE_SCALE = 8`；长边已 ≥384 的一律 1x，大选区行为
   完全不变、不多花一个 token。OCR 通道的 `scaleForRect()` 原样保留。
2. **`crop.ps1` 的倍数钳位从 4 提到 8**，否则 `32x16` 这类只能到 4x。
3. **重采样滤镜按消费方分开**：新增 `-Filter nearest|bicubic`。OCR 仍用 NearestNeighbor
   （注释里记着实测：bicubic 会把 CJK 细笔画糊成灰泥，比不放大更差）；发给视觉模型改用
   HighQualityBicubic，因为最近邻放大的棋盘状伪影对编码器就是噪声。
4. **图片通道失败一律先降级到文字通道再谈放弃**。原来 `classifyError` 判成 `other`
   （比如服务商 400 拒收小图）会直接 `break walk`，连同一路线上已经准备好的 OCR 降级
   都不试，于是「模型不收这张图」直接变成「什么结果都没有」。
5. 补齐两处日志盲区：`busy` 早退和 `select-too-small` 以前都不写 `boot.log`，
   「我框了但什么都没发生」根本无法与流程卡死区分。现在两者都落日志，
   `cropped` 行同时打印源尺寸、目标尺寸、倍数与滤镜。
6. 启动路由检查加 6 次 ×5s 重试：`agentDefaultModel` 在插件 apply 时常常还没就绪，
   原来只留一行 `no model route` 就把整段诊断丢掉了。

回归锁在 `test/scale.mjs`，新增 `scaleForImage` 用例与两条不变量：放大后不得超过
2400px 边长上限；长边 ≥384 的选区必须保持 1x（防止反过来把大选区也放大、白烧 token）。

本机实测（0.2.3 启动日志）：

```
build 0.2.3 - input channel image (screenshot is the payload)
route check: example-official/example-flash image=yes efforts=["off","low","high","max"] ocr=image
```

默认模型已经是 `image=yes`，截图直送不再需要回退，`vision fallback` 行按设计不出现。

## 第二十轮：框选区域必须直接当图片发（已完成，0.2.2）

用户明确要求：「直接将所框选的区域当作图片发过去，不是读取图片上的文字后再发送」。

第十九轮虽然修好了「拿不到结果」，但输入通道的默认值仍是 `ocr: 'auto'`——它会在探测到
当前路由是纯文本时**主动降级到 OCR**。而本机 DSH 默认模型恰好就是
`example-text-only/example-flash`（`image=["text"]`），所以每一次框选都还在走 OCR，翻译结果
依旧是 `搜索未知` 那种转写垃圾。修 bug 修对了，但没修到用户真正要的行为。

改法：

1. **默认通道改为 `image`**：截图就是载荷本身，OCR 只剩两个触发条件——目录里没有任何
   模型支持图片，或图片调用中途失败。两者都会在结果正文顶部写明降级原因，脚注显示
   `OCR 文本（降级）`，不再静默。
2. **`pickImageRoute` → `rankImageRoutes`**：不再靠 `fallbackRoutes` 手工列举，改为直接问
   harness 自己的模型目录（`llm.listProviders()` + `llm.listModels(provider)`，与 GUI 模型
   选择器同一数据源），返回**排序后的全部**候选：用户已列出的 → 同 provider 的 → 目录顺序。
3. **目录声明不可信**：`listModels` 的 `inputModalities` 是建议性的，适配器可能在 dispatch
   时拒收图片。所以 `findVisionRoute` 逐个用 `routeImageSupport`（走真实 `prepareCall`，
   按路由缓存）复核，第一个通过的才采用，不通过的写日志并试下一个。
4. **启动即出结论**：`route check` 之后紧跟 `catalog scan` 与 `vision fallback` 两行，
   不用等一次真实框选就知道截图会发到哪条路由。
5. 新增 `/searchout models`：列出目录全部模型、标出哪些支持图片、当前用的是哪条；
   `/searchout routes` 同步标注每条候选「能看图 / 纯文本 / 未声明 / 不在目录里」。

本机实测（`boot.log`）：

```
build 0.2.2 - input channel image (screenshot is the payload)
user config: {"ocr":"image","preferVisionRoute":true,"fallbackToDefault":true}
route check: example-text-only/example-flash image=no efforts=[] defaultEffort=null ocr=image
catalog scan: 30 models, 14 accept images
vision fallback: example-text-only/example-flash cannot take images -> screenshots will go to example-official/example-flash
```

没有出现 `adapter disagrees` 行，说明 `example-official/example-flash` 经 `prepareCall`
复核后确实收图。

`~/.dsh/search-out/config.json` 已改为 `{ "ocr": "image", "preferVisionRoute": true,
"fallbackToDefault": true }`，原来钉死的纯文本路由 `example-text-only/example-flash` 已移除
（备份在同目录 `config.json.bak-before-image-direct`）。移除后主路由回落到 DSH 默认模型，
而默认模型本身就是那条纯文本路由，所以实际发图走的是上面复核出来的视觉路由。

## 第十九轮：三个上报故障的根因定位与修复（已完成）

用户上报：①框选翻译图片拿不到结果；②提问框打不进字；③打几个字母就打不动；④打不出中文。
前十八轮都在猜焦点问题，这一轮先从**证据**入手，两个日志文件直接给出了答案。

### 证据一：`%TEMP%\dsh-search-out-<pid>\shell-*\ui.log`

```
22:02:20.556 focus prompt: ok=True fg=14092872 me=14092872
22:02:21.867 focus prompt: retry 5
22:02:23.888 focus prompt: retry 13
22:02:25.892 focus prompt: retry 21
22:02:27.893 focus prompt: gave up
```

`fg == me` 说明提问窗**就是前台窗口**，可 `retry` 每 2.0 秒出现一次——`$held` 的判据是
`IsForeground -and promptBox.Focused`，所以掉的是 `Focused`。而 2.0 秒正是 `$topmostTimer`
的周期。retry 编号 5→13→21 每次跳 8（=2s / 250ms），中间 7 个 tick 都是 held，只有紧跟
看门狗之后的那一个掉焦点。**因果链闭合。**

根因：`Assert-TopMost $petForm -Toggle` 走的是托管 `Form.TopMost = $false; $true`，而
WinForms 的 setter 内部是 `SetWindowPos(hwnd, HWND_TOP, 0,0,0,0, SWP_NOMOVE|SWP_NOSIZE)`
——**没有 `SWP_NOACTIVATE`**。代码里第 505 行的注释已经写过「toggling TopMost 会让打字变成
不可能」，但只在 `Update-Pet` 里规避了，2 秒看门狗那条路径漏掉了。焦点守护随后每 250ms 调
`ForceForeground` 抢回来，而它内部会注入一次合成 ALT 敲击——ALT 落在已获得焦点的控件上会
打断输入法组合并把 WinForms 带进 alt-key 状态，这就是「中文打不出来」和「几个字母后失灵」。
守护 24 次（6 秒）后 `gave up`，之后再没有任何机制把光标还回来。

修法（`assets/win/ui.ps1`）：

1. `DshSoLayer` 新增 `ReTopMost()` / `SetNotTopMost()`，`HWND_NOTOPMOST → HWND_TOPMOST`
   两跳都带 `SWP_NOACTIVATE`；`Assert-TopMost -Toggle` 改走它，全脚本不再有托管 `TopMost` 写回。
2. 看门狗在提问框打开期间对桌宠只做普通 assert，完全不做 Z 序往返。
3. 新增 `DshSoQuietForm`（`ShowWithoutActivation => true`）给气泡用：`Show-Bubble` 每秒一次的
   进度气泡、以及提问过程中突然到达的授权气泡，都会用 `Form.Show()` 抢走激活。
4. 焦点守护拆成三层：`Focus-PromptBox`（只修光标、零注入、组合期不动、用户主动切到按钮时不动）、
   `Test-PromptFocus`（判定）、`Focus-Prompt`（含 ALT，仅在**未拿到前台且用户还没打字**时、
   每 800ms 最多一次、8 秒后彻底停手）。守护改为常驻 200ms，成为永久安全网。
5. 新增 `DshSoPromptBox`：跟踪 `WM_IME_STARTCOMPOSITION` / `WM_IME_ENDCOMPOSITION`，组合期间
   `OnKeyDown` 与 `ProcessCmdKey` 一律不上抛，Enter/Esc 归输入法。同时提问框**不设**
   `KeyPreview`、不设 `AcceptButton`/`CancelButton`——两者都会走 `ProcessDialogKey`，绕过组合期守卫。

### 证据二：`~/.dsh/search-out/boot.log`

```
13:57:20 flow: capture → captured            (没有后续 crop)
13:57:30 flow: capture → captured            (没有后续 crop)
14:02:32 flow failed (translate): timed out waiting for region selection
```

14:02:32 减 3 分钟正好是 13:59:32——那是**插件热重载之前**那一轮 `select()` 的超时，
说明宿主侧存在「请求被悄悄结算掉、promise 只能等满超时」的路径。顺着 `Show-Selector` 读到根因：

`Invoke-UiCommand 'select'` 先写 `$script:selSeq = cmd.seq`，再调 `Show-Selector`；后者开头
`Close-Selector` 关掉旧窗，旧窗 `FormClosed` 读的是**全局** `$script:selSeq`（已经是新 seq），
于是给新请求发了一条 `select-cancel`。宿主立刻把新请求判成「用户取消」并返回；用户随后在
新框选层上拖框、点「翻译」，`select-confirm` 带着同一个 seq 发出，但**已经没有人在等**——
表现就是「框选之后永远等不到翻译结果」。`select-too-small` 会主动触发这条替换路径，所以
「先失手拖了个太小的框」几乎必然导致后续全部失效。

修法：

- `lib/shell.js`：`select()` 改成单 seq 循环——`select-too-small` 不再重发 `select`，
  只是继续等同一个 seq，并通过 `onTooSmall` 回调让宿主提示「选区太小，请重新框选」。
  `waitFor` 支持 `fromSeq` 重扫，同一批 drain 里紧随其后的 confirm 不会被漏掉。
- `assets/win/ui.ps1`：seq 存进窗口自己的 `Tag`（`@{ Seq; Settled }`），提问框同理；
  替换窗口时先把旧窗标记为已结算，`FormClosed` 就不再替新请求发声。所有终态
  （confirm / cancel / too-small / close）都由 `Confirm-Selection` / `Cancel-Selection`
  单点发出，且**先结算后关窗**。
- `select-cancel` 命令以前发的是**不带 seq** 的裸事件，宿主的判据永远不匹配，只能等满
  3 分钟超时；现在统一带上 seq。

### 模型侧：429 之后什么都没有

`boot.log` 里 a private provider 路由连续两次 `429 quota_exceeded`（图片通道失败 → OCR 通道重试
→ 同一路由再次 429），流程只闪了一个 5 秒气泡。用户视角就是「框选了、转了、什么都没有」。

修法（`lib/index.js` + `lib/model.js`）：

- `routeCandidates()`：主路由 → `config.fallbackRoutes` → DSH 默认模型，去重后形成尝试序列。
- `runFlow` 改成「路由 × 通道」双层遍历：每条路由先按其图片能力选通道，失败后降级到另一通道；
  `classifyError()` 把错误分成 `rate-limit / server / network / image-unsupported / aborted / other`，
  只有前三类和「不收图」才继续换路，`aborted`（自己的总预算耗尽）立刻收手。
- 彻底失败时不再只闪气泡，而是弹出**「翻译失败」结果小窗**，写清错误类别、下一步动作
  （`/searchout model <provider>/<model>`）和截断后的原始错误。
- `complete()` 的空答复重试扩展：`finish=max-tokens` 仍然放大 4 倍预算；**其他**空答复
  （思考完就 stop）改为追加「直接输出答案本身」的提示重试一次，因为放大预算对这种情况无效。
- OCR 只认出 <4 个字且选区较小时，自动放大一档重识别一次，取更长的结果。

### 顺带修掉的宿主侧问题

| 问题 | 修法 |
| --- | --- |
| `drain()` 每 70ms `readFileSync` 整个事件文件（只增不减）→ O(n²) | 改成 `openSync` + `readSync` 按**字节偏移**增量读，`StringDecoder` 兜住跨块的多字节字符，文件被截断时自动归零 |
| `this.events` 数组无限增长 | 改成 512 条有界环 + 绝对序号 `eventSeq`，`waitFor` 用序号而非数组下标 |
| 壳子进程退出后，等待中的 `select()`/`prompt()` 要各自等满 3~5 分钟 | `failWaiters()` 在 `exit` / `error` / `stop()` 时立即拒绝所有 waiter |
| `Show-Bubble` 每次连发两条一模一样的 `window` 事件 | 只在几何/色调真的变化时发一条（`bubbleSig`），`Hide-Bubble` 时清空签名 |
| `BUSY_STALE_MS = 150s` **小于** 框选超时 180s → 恢复逻辑会把用户正在拖的框选层关掉 | 改为 `max(200s, selectTimeoutMs + 20s)`，且 `selectTimeoutMs` 可配 |
| `flow failed` 日志里 `split('\\n')` 转义写错，整段堆栈挤成一行 | 改成 `split('\n').slice(1,4)`，只留最上面 3 帧 |
| 结果小窗高度按 `\n` 行数算，长单行译文被压进 96px | 用 `MeasureString` 量换行后的真实高度，并按屏幕高度封顶；头部加「复制」按钮（窗口不抢焦点，Ctrl+C 需要先点一下） |
| 测试跑完把 `fake/fake-1` 的日志写进用户真实的 `boot.log` | `log.js` 支持 `DSH_SEARCH_OUT_LOG` 覆盖，三套测试都指向临时文件 |

### 新增自测

`test/protocol.mjs`（`npm run test:protocol`）——上面两个根因的回归锁，不需要动鼠标：

- **宿主侧**（不开窗口，直接驱动 `ShellBridge`）：too-small 后同一请求仍能被 confirm 结算、
  too-small 不重发 `select`、过期 cancel 不会结算在途请求、submit 与 close 同批到达时不丢答案、
  纯 cancel 快速返回 null。
- **壳子侧**（真起 `ui.ps1`）：替换框选层不产生任何 cancel、`select-cancel` 带 seq 且只发一条、
  提问框类型是 `DshSoPromptBox`、**跨过 2 秒看门狗后 `foreground ⇒ focused` 恒成立**、
  替换提问框不产生 close/cancel、中文经 JSONL 往返无损、submit 带对 seq 且不再补发 close。

诊断命令 `prompt-info`（回报 `focused / foreground / composing / boxType / ticks`）与
`prompt-type` 就是为这组断言加的，也是下次「打不进字」时第一个该看的东西。

## 第十八轮：提问框仍打不进字 + 翻译又没答案（已完成）

上一轮的 `ForceForeground` 在隔离环境里通过了，但**在真实环境里不成立**——我把探针改成了
真实顺序（先开全屏框选层、关掉、再开提问框）后立刻复现：

```
prompt hwnd: 31853298
foreground hwnd: 10356396  is prompt: False  (… / 'dsh-search-out')   ← 焦点在桌宠上
```

三个真凶，逐个钉死：

1. **桌宠自己是可激活窗口，而且一直在抢前台**。`ui.log` 里 `focus prompt: ok=True fg=me`
   出现后 500ms 又变回桌宠——桌宠每 100ms 重绘一次，重绘同时把前台一起带回来。
   修法：桌宠加 **`WS_EX_NOACTIVATE`**（`Prepare($petForm.Handle, $true)`）。它只需要鼠标，
   永远不该拿键盘；加了之后即使桌宠就在屏幕上，提问框也是前台（探针实测 `is prompt: True`）。
   并验证了**真实鼠标点击仍然有效**（DPI 感知的 `SetCursorPos` + `mouse_event`
   → `WindowFromPoint` 命中桌宠 → `flow: capture` 正常启动，Esc 取消干净）。
2. **焦点维持逻辑自己吃掉字符**。`Focus-Prompt` 里有 `SelectAll()`，重试一次就重新全选，
   下一个字符替换整行：`abc` 变 `bc`。已去掉，只留 `Focus()`。
3. **`SetForegroundWindow` 单独不可靠**。`ForceForeground` 现在叠加三招：
   `keybd_event(VK_MENU)` 轻敲解锁 → `AttachThreadInput` → `SwitchToThisWindow`；
   并加了 250ms 的焦点维持（连续 8 次正常才收手，最多 24 次），每次都会写
   `focus prompt: ok/fg/me` 到 `ui.log`，以后再出问题一行就够定位。

翻译这边，用户说「又无法返回答案」，`boot.log` 给出了两个层面的事实：

```
flow: image support = no (example-text-only/example-flash) -> ocr text
flow: ocr 3 chars
answer: 13 chars, finish=stop, reasoning=101
```

即：**模型是纯文本**，只能靠 OCR；而这个区域 OCR 只抠出 3 个字，模型没有内容可译。
用 `scripts/ocr-lab.ps1` 把用户那两张真实裁剪图跑了三组预处理（原图 / 反色 / 灰度阈值），
结果都是 `现么用` 或空——Windows OCR 在这个深色 UI 上确实读不出来，不是放大倍率的问题。

所以按用户最初的选择（截图代替文字）来处理：给他换一条**能收图**的路由。为此：

1. 新增个人配置文件 `~/.dsh/search-out/config.json`（优先于 bundle 配置，不用改 profile）。
2. 启动时打一行 `route check: provider/model image=... efforts=...`，
   不用框选就能确认路由能力。
3. 逐个探测候选（`describeRoute`）：
   - `example-text-only/example-free` → `image=no`
   - `example-vision/example-std` → `image=yes efforts=["high"]`，但**实测 100s 还没出结果**（旗舰思考模型）
   - `example-vision/example-vl` → `image=yes efforts=["low","high","max"]`，选 low **1.8s** 出结果
4. 最终配置：`{"provider":"example-vision","model":"example-vl"}`。端到端实测：

```
flow: image support = yes (example-vision/example-vl) -> screenshot
flow: cropped 220x125 (scale 1x)
flow: ocr skipped (screenshot only)
flow: model call (translate, image)
answer: 7 chars, finish=stop, reasoning=0
flow: done in 1.8s
结果窗: example-vision / example-vl · 截图直送 · 1.8s
```

回归：`SMOKE OK` / `PLUGIN OK` / `VISION OK` / `SCALE OK` / `PROMPT TYPING OK`（带真实顺序）。

## 第十七轮：提问框里打不进字（已完成）

用户报「提问选项有无法在消息框中输入问题的 bug」。以前 `e2e-ask.ps1` 用的是
`prompt-submit` 测试钩子（宿主直接填字），所以这条链路**从来没被真实键盘验证过**。

先做了个能客观判定的探针 `scripts/e2e-prompt-typing.ps1`：开真框、查
`GetForegroundWindow()` 是不是这个框、再往 EDIT 控件发 `WM_CHAR` 看回显。第一次跑就定位了：

```
prompt hwnd: 14811810
foreground hwnd: 4392342  is prompt: False     ← 焦点还在桌宠上
```

窗口画出来了，但**前台窗口仍是桌宠**，键盘输入全打在桌宠身上（桌宠不处理按键），
所以看起来就是「框在那里，但字打不进去」。

两个原因，都修了：

1. **`Show()` + `Activate()` 对这个进程无效**。Windows 的「用户没点这里」规则会直接拒绝
   后台进程的 `SetForegroundWindow`，而本进程的主窗口是 `WS_EX_TOOLWINDOW` 的桌宠，
   不算激活来源。新增 `DshSoLayer.ForceForeground()`：按文档做法
   `AttachThreadInput` 到目标线程 + 前台线程的输入队列，再 `SetForegroundWindow`。
   提问框与框选层都改用它；提问框另外用一次性 120ms 定时器做第二次抢焦点（桌宠在定时重绘，
   偶尔会赢第一秒），然后 `Focus()` + `SelectAll()` 把光标放进输入框。
2. **置顶看门狗每 2 秒偷一次焦点**。`Assert-TopMost` 原来是
   `TopMost = false → true`，对**正在输入的窗口**做这件事等于主动放弃激活。
   现在只有分层绘制的桌宠走这条 toggle 路径（它确实需要，见第十二轮），
   其余窗口只在样式缺失时设置一次，平时用 `SetWindowPos(SWP_NOACTIVATE)` 维持置顶。

验证（真窗口 + 真窗口句柄，不是看代码）：

```
prompt hwnd: 12584756
foreground hwnd: 12584756  is prompt: True
edit hwnd: 15797212
typed text: 'abc'
submitted: 'abc'

PROMPT TYPING OK
```

回归：`SMOKE OK` / `PLUGIN OK` / `VISION OK` / `SCALE OK`，
`verify-topmost.ps1` 仍输出 `pet is ABOVE the other window`（改完看门狗没把桌宠弄丢）。

## 第十六轮：修「无法返回翻译结果」（已完成）

用户报「无法返回翻译结果」。先看证据，不猜：

```json
{"cmd":"result","title":"翻译结果","text":"（模型没有返回内容）",
 "meta":"example-text-only / example-flash · OCR 文本 · OCR zh-Hans-CN · 6.2s"}
```

结果窗其实弹了，只是里面只有那句占位符。`boot.log` 同一时刻是
`done in 6.2s, 10 chars` —— 10 个字正是占位符长度，说明**模型返回了空字符串**。

再查到底为什么空。三处真凶：

1. **finish 字段读错**。协议里 finish 块是 `{ type:'finish', reason:{kind} }`，
   而旧代码读 `chunk.finish`，于是永远拿到 `null` → 所有「截断」诊断全丢，
   连 `max-tokens` 都识别不出来。这是本轮最关键的 bug。
2. **思考过程吃掉 token 预算**。路由 `example-text-only/example-flash` 的
   `efforts=[]`（没有可调的思考档位），旧上限 `maxTokens: 900`。
   `finish=max-tokens` + 空 text = 正是当时的症状。现在上限 3000（问答 2000），
   一旦空答案且 finish=max-tokens 就**自动放大 4 倍重试一次**（日志
   `empty answer: finish=max-tokens … retrying with maxTokens=4000`）。
3. **空答案不可诊断**。`（模型没有返回内容）` 改成
   `（模型没有返回文字：finish=stop，思考过程 812 字没有产出答案…。chunks: text-delta:0 finish:1）`，
   以后这类报告不必再问「到底怎么了」。

顺带确认的另一件事（很重要）：**这个路由根本不吃图**。

```
route example-text-only/example-flash: image=["text"] efforts=[] defaultEffort=null defaultMaxTokens=null
```

`inputModalities` 明确只有 `text`，DSH 在派发前会把图片替换成占位字符串，所以
「截图直送」在这个路由上必然回退 OCR。要真发图，得换多模态路由（`dsh-connect-example-vision`
目录里 `supportsImages: true` 的那些），或者在插件 config 里写死 `provider`/`model`。

能力探测也随之改成三态（`yes` / `no` / `unknown`）：没声明 `inputModalities` 的适配器
记作 `unknown`，照样先试截图（失败再由 OCR 重试兜底），不再一律当成不支持。

新增/改动的自测：`test/vision.mjs` 30 项，含「空答案 + max-tokens → 重试后拿到真答案」
与「空答案会解释自己」。

## 第十五轮：输入通道改成「截图优先」，OCR 只做回退（已完成）

用户把「小框选总识不全」的根因定到 OCR 上，问能不能干脆把图直接发过去，然后拍板：
**选截图代替文字**。这一轮就是把默认输入通道从「OCR 文本」翻成「截图」。

改动（都在 JS 层，`ui.ps1` 一行没动）：

| 文件 | 改动 |
| --- | --- |
| `lib/model.js` | 新增 `routeAcceptsImages(ctx, route)` + `resetImageCapability()`：按 `provider/model` 缓存 `inputModalities`；`translate`/`ask` 收 `preferImage`，`text` 可以是空串；模型不接受图片时抛 `IMAGE_UNSUPPORTED`（不再静默把「请翻译这张截图」配着空附件发出去） |
| `lib/index.js` | 新增 `ocr` 配置（`auto`/`image`/`ocr`）与 `/searchout ocr <模式>` 运行时切换；能力探测提到截图之前；OCR 只在回退时跑；图片路径失败自动 OCR 重试一次（按剩余预算计时）；`status` 增加 `ocr=` 与 `input=`；新增启动行 `build 0.2.0` 用于判定「真的重载了」 |
| `lib/capture.js` | `cropSelection(..., { upscale: false })`：图片路径按 1x 裁，OCR 路径才放大。给多模态模型放大只增加图片 token，不增加识别率 |
| `test/vision.mjs` | 新增 27 项：能力探测缓存（命中/不缓存失败）、截图直送的 prompt 形状与 image block 顺序、文字回退、`IMAGE_UNSUPPORTED`、无附件存储降级 |
| `test/plugin.mjs` | 增加 `input=ocr` 断言 + `/searchout ocr image|auto` 运行时切换 |

为什么不是「多传一张图」：OCR 现在**根本不跑**，一次请求里只有一份载荷（截图）。
只有旧版「小选区才附带图片」的分支才是图文并送，那条路已经删掉。

为什么图片路径不放大：`scaleForRect` 的 2–3x 是为 OCR 的笔画高度服务的；模型看的是
像素关系，放大后 token 变多、识别率不变。回退到 OCR 时才重新按放大倍率裁一张
（日志 `re-cropped for ocr`）。

验证：

```
node test/vision.mjs   → VISION OK (27)
node test/plugin.mjs   → PLUGIN OK（真壳子 + 真截图；假 LLM 是 text-only，因此走 OCR 回退）
node test/smoke.mjs    → SMOKE OK (14)
node test/scale.mjs    → SCALE OK
```

线上重载（不用重启 DSH）：`plugin_manager set_plugin include:search-out false → true`，
`boot.log` 立刻出现

```
13:21:03 [10892] apply start
13:21:03 [10892] build 0.2.0 - input channel auto (screenshot first)
13:21:04 [10892] shell ready
```

桌宠窗口 `192x192 @ 2368,1396` 重新拉起，只有一个实例。
真实模型的路由能力探测结果在第一次框选后写进 `boot.log`：`flow: route accepts images = true (…)`，
脚注会显示 `截图直送` 且不再带 `OCR …` 段。

## 第十四轮：把桌宠放大（已完成）

`petSize` 默认从 **128 → 192**（物理像素，1.5 倍）。这个值同时决定窗口尺寸和精灵绘制尺寸，
改一处即可。

顺带修了两个随之暴露的问题：

1. **放大后会被屏幕边缘切掉**：保存的位置是按旧尺寸记的，
   `2400 + 192 = 2592` 超出一块 2560 宽的屏幕，右侧被裁掉 32px。
   修法：位置钳制放进壳子（`ui.ps1` 里用 `$virtual` 这个真实的物理桌面边界），
   JS 侧不再重复实现——它猜不到真实屏幕尺寸。
2. **`position.json` 带 BOM 会导致坐标回落到默认值**：PowerShell 的
   `Set-Content -Encoding UTF8` 会写 BOM，`JSON.parse` 直接失败，`loadPosition()` 返回 null。
   改用 `[System.IO.File]::WriteAllText(..., UTF8Encoding($false))`。

验证：窗口 `192x192 @ 2368,1330`，`right=2560 / bottom=1522`，完整落在屏内；
截取的 192×192 区域内角色包围盒 `6,4 .. 184,180`，基本铺满；`SMOKE/PLUGIN OK`。

## 第十三轮：换桌宠形象（已完成）

用户提供了一张 1280×1280 的白底二次元图片，要求替换桌宠样子并「裁剪一下」。

新增 `scripts/import-pet.ps1`（不覆盖 `gen-pet.ps1`，两者输出同一路径）：

1. 按 3px 采样、以「接近纯白即背景」找出主体包围盒（实测 39,21 / 1156×1258）；
2. 以 `Zoom` + `FocusX/FocusY` 定一个正方形裁剪窗（头像类 FocusY≈0.30 更好看）；
3. `HighQualityBicubic` 缩到 256×256；
4. **LockBits** 批量把接近纯白的像素 alpha 置 0。

踩到的两个坑：

- **`SetPixel` 之后 `Save` 抛 `GDI+ 一般性错误`**：逐像素写入会让位图处于锁定状态。
  改用 `LockBits` + `Marshal.Copy`，顺带快了两个数量级。
- **运行中覆盖 `pet.png` 也会报同样的错**：壳子用 `Image.FromFile` 打开精灵后
  **一直持有文件锁**。必须先禁用插件（停掉壳子）再写文件。
  这一点写进了 README 的「换成自己的桌宠形象」。

边缘质量调优：最初用 200..255 的亮度斜坡做半透明过渡，`partial` 像素占 14%，
边缘发雾；收紧到 236..255 后降到 5% 左右（`transparent=7325 opaque=7703 partial=1356`），
轮廓明显更干净。

验证：截图取屏幕上的 128×128 实际渲染，角色/文字/心形都在、边缘正常；
`SMOKE OK` / `PLUGIN OK` 全绿。

## 第十二轮：小框选识别不出来（已修，三个叠加原因）

用户反馈「框选范围小的话，无法识别所选内容」。查下来是**三个独立问题叠加**，不是单一 bug。

### 1. 坐标被 DPI 虚拟化，裁错了区域（最严重）

诊断脚本发 `400,300 → 600,400`，日志里变成 `600,450`：

```
sel down client=600,450 screen=600,450     ← 期望 400,300
select-confirm rect={"x":600,"y":450,"w":450,"h":180}   ← 期望 300x120
```

对称的 1.5 倍（144/96）——进程**没有声明 DPI 感知**，Windows 把所有坐标虚拟化了。
更糟的是 DPI 感知代码写在 `EnableVisualStyles()` 之后（第 121 行 vs 第 50 行），
WinForms 早就初始化完了，设置无效。

修法：
- 把 DPI 声明**提到 `EnableVisualStyles()` 之前**（现在第 66 行 vs 第 69 行），
  并用独立的 `DshSoDpiBoot` 类型，避免依赖后面才声明的 helper；
- 在 `ready` 事件里回报 `dpiBoot` 与 `dpiAware`，现在实测 `dpiBoot:true, dpiAware:2560`（物理分辨率）；
- 坐标换算统一走 `$script:selToScreen = { $form.PointToScreen(...) }`，
  同时消除「客户区坐标 + form.Left」这种混合运算。

### 2. 放大策略太保守，而且用错了插值算法

实测 Windows OCR 对真实 UI 小字（9–10.5pt ≈ 12–15px 字高）的识别：

```
9pt  : scale 1 ✗  scale 2 ✗  scale 3 ~
10.5pt: scale 1 ✗  scale 2 ✗  scale 3 ✓
12pt : scale 1 ✗  scale 2 ✓  scale 3 ✗
```

原来的规则只在面积 ≤500×320 时放大 2 倍。而且用的是 `HighQualityBicubic`——
**双三次插值会把细笔画糊成灰边，实测比不放大更差**。

修法：`scaleForRect()` 按面积分档（≤240×160 → 3x，≤500×320 → 2x，其余 1x），
并有 `MAX_CROP_EDGE=2400` 上限；插值改成 `NearestNeighbor`（保持笔画边缘锐利）。

### 3. 小框选 OCR 为空时，翻译直接失败

小字的 OCR 结果经常是空或只有几个乱码字符，而翻译分支当时**只接受文本**，
于是表现为「框了但没结果」。

修法：`translate()` 现在接收 `rect`，当框选面积小（≤520×320）或 OCR 文本不足 8 字符时，
**把裁剪图直接发给多模态模型**，OCR 文本只作为「可能有错、别照抄」的参考。
模型不支持图片时自动降级为纯文本，脚注会标明 `OCR 文本`。

### 验证

```
ready 事件     → dpiBoot:true  dpiAware:2560（物理像素，不再虚拟化）
scale 决策     → 9 个尺寸断言全过（SCALE OK）
小框 150x60    → ocr empty → 仍产出译文（截图直送，2.4s）
SMOKE / PLUGIN → 全绿
```

> 注意：自动化验证用的是 `PostMessage` 合成消息。改用 `PointToScreen` +
> 真正 DPI 感知之后，合成消息的坐标语义与真实鼠标不再一致，
> 所以「用脚本模拟点击」这条验证路径本身失效了——这是测试工具的局限，
> 不是插件的问题。真实交互（人用鼠标拖）走的是同一条 `PointToScreen` 换算，
> 且 `client == screen` 已在日志中验证一致。

## 第十一轮：桌宠不出现在其他软件上层（已修）

用户反馈：关闭/切换软件后，桌宠被盖住，不再浮在最上面。

诊断：读窗口扩展样式，`0x90080` = LAYERED + NOACTIVATE + TOOLWINDOW，
**缺少 `0x8`（WS_EX_TOPMOST）**。虽然创建时设了 `TopMost = true`。

做了一次最小实验，把因果链钉死：

```
A after Show (TopMost=true):      0x10000     ← 连 TOPMOST 都没有
B after SetWindowLong(exstyle):   0x90080     ← Prepare() 抹掉了它
C after SetWindowPos(TOPMOST):    0x90080     ← 返回 True 但样式没变
D after opacity change:           0x90000     ← 分层窗口再改样式
```

结论：**`SetWindowLong(GWL_EXSTYLE)` 会丢弃 WS_EX_TOPMOST**，而分层窗口的
`UpdateLayeredWindow`（每帧重绘都会调用）也会把窗口踢出置顶带；
`SetWindowPos(HWND_TOPMOST)` 的返回值不能作为成功的判据。

修法：

1. 每次 `Update-Pet` 绘制之后立即 `Assert-TopMost`；
2. `Assert-TopMost` 用 `TopMost = false → true` 让 WinForms 重新把窗口插入置顶带
   （单靠 `SetWindowPos` 无效），再补一次 `SetWindowPos`；
3. 加 2 秒的 topmost 看门狗，把桌宠/气泡/结果窗/输入框/框选层/菜单逐个拉回置顶，
   防止全屏程序或 UAC 弹窗把窗口踢出去。

验证不用样式位（它不可靠），改用**真实 z-order**：`scripts/verify-topmost.ps1`
先开一个覆盖窗并让它获得焦点，然后比较两个窗口在 EnumWindows 顺序里的位置。

```
修复前：z-order: pet at #6, overlay at #4  → RESULT: BEHIND
修复后：z-order: pet at #2, overlay at #5  → RESULT: ABOVE
        （连测两次都稳定，点击/框选仍正常）
```

## 第十轮：提问「还没问就返回 / 答非所问 / 思考太久」（已修）

用户反馈三个症状：还没输入就出结果、答非所问、思考时间过长。日志把三个都定位到了：

### 1. 还没问就返回（最严重）

```
14:29:54.114  <- prompt  打开输入框
14:29:57.153  <- result "这是英国国旗"        ← 3 秒后就有答案
14:30:27.682  -> prompt-result "这是哪个国家国旗"  ← 用户 33 秒后才输入
```

`ShellBridge.waitFor()` 会扫描**全部历史事件**去匹配。上一轮的 `prompt-result` 还在数组里，
新请求立刻把它当成自己的答案 —— 于是「秒回」并且回答的是**上一个问题**。

修法：

- `waitFor(..., fromIndex = this.events.length)`：只看调用之后的新事件（根本性修复）。
- 给 `prompt` 请求编号，壳子把 `seq` 回显到 `prompt-result` / `prompt-cancel` / `prompt-close`
  三种事件上，宿主用 `event.seq === seq` 二次校验。

### 2. 答非所问

提示词太宽松（只说「直接回答，简洁准确」），模型会自行扩写或跑到区域外。
重写为硬约束：只能依据这块区域；答案 1–3 句；区域里没有答案就说「这块区域里看不出…」；
区域与问题无关就说「框选区域似乎与问题无关」；禁止编造。`maxTokens` 从 1200 降到 600。

### 3. 思考时间过长

`prepareCall` 之前没传推理强度，模型用自身的默认档（观测到一次 **58.2s**）。
现在用 `configure` 回调取 `modelInfo.reasoning.efforts[0].id`（该路由支持的最低档）。

实测对比：`58.2s → 2.3s / 2.3s`。

另外把「提问中…」改成每秒刷新的秒表气泡（`提问中… 3s`），等待过程不再像卡死。

### 附带修的编码问题

测试脚本用 `Add-Content` 写中文问句时按 ANSI 编码，壳子按 UTF-8 读 → 模型看到乱码并回复
「问题本身出现了乱码」。这是**测试脚本**的错，不是插件。修法：测试脚本改用带重试的
UTF-8 追加（`Send-Cmd`），壳子的命令读取改为严格 UTF-8（`UTF8Encoding($false, $true)`），
并给每条命令的执行加了 try/catch，畸形行不再打断轮询。

验证：`scripts/e2e-ask-rounds.ps1` 连续两轮提问，两轮都必须先等到自己的问句才出答案：

```
ROUND 1  ok: no result before typing
         prompt-result "这是什么？"
         → "这是一个文件上传/选择窗口…" 2.3s
ROUND 2  ok: round 2 waits for its own question
         prompt-result "这块区域说的是什么？"
         → "这是 GitHub「个人账户」的公众形象设置页…" 2.3s
ASK ROUNDS OK
```

## 第九轮：提问分支拿不到答案（已修）

日志里问句明明收到了，但流程静默结束：

```
14:17:49.052  -> prompt-close                        ← 宿主先看到这个
14:17:49.067  -> prompt-result  "这是哪个国家国旗"     ← 真正的答案在它后面
```

`Submit-Prompt` 的顺序是「先 Close-Prompt，再发 prompt-result」，而关闭窗体触发
`FormClosed` → 发出 `prompt-close`；宿主把 `prompt-close` 当成取消，**流程在结果到达前就退出了**。

三处修法：

1. 壳子：`Submit-Prompt` 改为**先发 `prompt-result` 再关闭**；`FormClosed` 只在
   `$script:promptSubmitted` 为假时才发 `prompt-close`（真正的用户取消）。
2. 宿主：`prompt()` 收到 `prompt-close`/`prompt-cancel` 后再等 400ms 看有没有迟到的
   `prompt-result`，避免两个通道的先后错位丢掉答案。
3. 观测：`/searchout` 流程日志现在区分 `model call (ask)` 与 `(translate)`。

验证：新增 `scripts/e2e-ask.ps1`（双击 → 拖框 → 点「提问」→ 测试钩子 `prompt-submit`
直接填问句 → 等答案卡片），真机结果：

```
5) prompt 307x112
7) result 280x119
ASK E2E OK
flow: model call (ask) → done in 3.2s, 102 chars
```

## 第八轮：看不到翻译结果（已修）

日志里出现了成对的 `flow: capture / captured`，然后**没有下一步**，并且连续两次点击会在
40ms 内各起一次流程：

```
14:08:17.488 {"evt":"click"}      → bubble + select(seq 无)
14:08:18.043 {"evt":"click"}      → 又 bubble + select
14:08:18.615 <- {"cmd":"select"}  → 第二个选择器打开，把第一个关掉
14:08:18.615 -> {"evt":"select-cancel"}   ← 这个 cancel 同时结算了两个等待
14:08:20.9  用户拖框 → 14:08:24 confirm → **没有任何接收者**
```

根因：两个并发 `select()` 监听同一串事件；打开第二个选择器会关掉第一个，
`select-cancel` 把两个等待一起结算，用户真正的那次 `select-confirm` 就无人接收，
于是永远不出结果。

修法：

1. `ShellBridge.select()` 给每次请求发 `seq`，`waitFor` 只认 `event.seq === seq`；
   超时主动 cancel 也带上同一个 seq。
2. 壳子把 `seq` 回显在每个 `select-confirm` / `select-cancel` 上（含 Esc、取消按钮、
   FormClosed、宿主 cancel 四种来源）。
3. 宿主侧 `runFlow` 在 `selecting` 期间直接拒绝新流程（日志 `flow refused: a selection is already open`）。

验证：连点两下 → 只出现**一个**选择器，第二次被拒；随后完整手势
`capture → crop → OCR 155 字 → model 2.1s → 结果卡片` → `E2E OK`。

## 第七轮：能变暗但不能拖框（已修）

用户反馈「屏幕可以变暗，但不能拖动鼠标框选」。

先看日志，**拖动其实是成功的**：

```
13:55:23.675 sel down 585,366
13:55:26.894 sel up rect={X=585,Y=366,Width=997,Height=360}
```

说明鼠标消息、阈值、矩形计算全对，问题只在**画不出来**。原因：

```powershell
$srcRect = New-Object System.Drawing.Rectangle $r.X, $r.Y, $r.W, $r.H   # ← Rectangle 没有 W/H
$g.DrawRectangle($pen, $r.X, $r.Y, $r.W, $r.H)
```

`System.Drawing.Rectangle` 只有 `Width`/`Height`；PowerShell 访问不存在的属性**不报错、返回 `$null`**，
于是每次都构造 0×0 的矩形，选区（高亮块 + 青色边框 + 尺寸标签）全部不可见。
用户看到的就是「拖了没反应」。

修法：改取 `$r.Width` / `$r.Height`，小于 1 像素直接跳过，画笔用 try/finally 释放。

验证（像素级，不是看代码）：拖出 400,300→1200,800 后不确认，直接截屏比较选区内外亮度：
`inside 62.7` vs `outside 43.8` → 内侧是未压暗的原图，`SELECTION VISIBLE`。
另加 `scripts/verify-selection-paint.ps1` 固化这项检查。

## 第六轮：`不能对 null 值表达式调用方法`（已修）

截图里的弹窗标题是 `dsh-search-out selector`，正文是
**「不能对 null 值表达式调用方法」** ——这是 PowerShell 的经典错误
（`$null.SomeMethod()`），不是 C# 的 NRE。

根因（实测确认，不是猜测）：**PowerShell 的 .NET 事件处理块不会捕获函数内的局部变量**。
`Show-Selector` / `Show-Result` / `Show-Prompt` 返回后，处理块里的 `$form`、`$img`、
`$submit` 全是 `$null`；只要触发 `$form.Invalidate()`、`& $submit` 就抛这个错。

用 `_tmp` 里的最小复现验证过：

```
property on null => ok, got []            # 属性访问不抛（所以之前更隐蔽）
method on null   => ERR: You cannot call a method on a null-valued expression
handler sees $NULL                        # 函数局部变量在处理块里就是 null
```

修法（三条，全部落地）：

1. **处理块只用 `$sender` 和 `$script:`**：`$script:selState` / `$script:selButtons` /
   `$script:selForm` / `$script:resultForm` / `$script:promptBox` 等；`Invalidate()`
   改用 `$sender.Invalidate()`（`$sender` 就是窗体本身）。
2. **`$submit` 局部 scriptblock → `Submit-Prompt` 函数**（`& $null` 同样抛该错误）。
   顺带发现 `$script:resultAnchor` 从来没赋值过，本身就是一个 null 解引用，已改为从
   `$script:resultForm` 取位置。
3. **全局兜底**：`SetUnhandledExceptionMode(CatchException)`（必须在首次创建窗口之前）+
   `Application.ThreadException` + `AppDomain.UnhandledException`，
   异常只写进 `ui.log`（`UNHANDLED` / `APPDOMAIN` 前缀），**绝不弹模态框**。

> 附带发现：我一度在 `.ps1` 里写了 `/** ... */` ——PowerShell 不支持，会
> `CommandNotFoundException` 直接启动失败。已全部改成 `#`。

验证：屏幕中央那个 457×215 的异常框不再出现；真机 `E2E OK`；
本会话 `ui.log` 里 `UNHANDLED|APPDOMAIN` 计数为 **0**。

## 更早的修复（保留记录）

1. **`select-cancel` 只关窗、不回报事件** → 宿主 Promise 永不结算，`busy` 永远为 true，
   之后每次点击都是「上一个请求还在处理中」。现在：命令会回 `select-cancel`；窗体被别的
   途径关闭（Alt+F4 等）也会回；`select()` 3 分钟超时且超时时主动 cancel；新增
   `/searchout reset`、150 秒 `busy` 看门狗、`flowSeq` 令牌（旧流程不能清掉新流程的状态）。
2. **第二次截图必定失败（GDI+ 一般性错误）**：框选窗体 `Image.FromFile` 打开截图后从不释放，
   文件被锁。现在 `Close-Selector` 会 Dispose 位图，截图改用唯一文件名并自动清理旧图。
3. **框选窗 Paint 用了函数局部变量**（`$dim`/`$img`）→ 函数返回后取到 null，
   抛「值不能为 null」，WinForms 弹出**模态异常框**（就是屏幕上那个 457×215 方块），
   整个桌宠线程被卡死。现在状态全挂 `$script:`，Paint 里判空 + try/catch。

顺带把右键菜单从 `ContextMenuStrip` 换成自绘窗体（原生下拉会另建一个继承标题的顶层窗口）。

## 更早的两个加载期 bug（已修）

1. `ctx.commands` **不能直接访问**——Cordis 对未 `inject` 的服务用代理 getter 拦截，
   会抛 `cannot get property "commands" without inject`。必须 `ctx.get('commands')`。
   它发生在 `ensureShell()` 之前，所以表现是「插件完全没反应、也没有日志」。
2. `commands.register({ input })` 形状变了：`input` 必须是 `{ hint: string }`。
   两处都靠「热重载 + 插件管理接口的 diagnostic」定位，不需要重启 DSH。
   另外加了 `~/.dsh/search-out/boot.log` 里程碑日志，这类问题以后直接看文件。

## 线上定位到的第三个 bug：多壳子吞掉点击（已修）

现象：桌宠画在屏幕上，但左键点了没有任何反应。

日志证据（`%TEMP%\dsh-search-out-25616\ui.log`）：同一份日志里出现三次 `ui exited`，
同一条 `quit` / `bubble` 被重复处理 —— 说明**三个壳子进程**在跑（热重载留下的），
而且它们复用同一个临时目录，所以共用命令与事件文件。可见的那个桌宠是「僵尸」实例，
点击事件发到宿主不监听的那条通道上，于是看起来完全没反应。

修法（`lib/shell.js`）：

1. 每个实例用独立工作目录（`...\dsh-search-out-<hostpid>\shell-<ts>-<rand>\`），旧实例读不到新命令。
2. 每个宿主一个锁文件 `~/.dsh/search-out/shell-<hostpid>.pid`；重载时只杀自己的残留，
   别的宿主（例如测试进程、第二个窗口）不受影响；宿主已死的孤儿锁由下一个宿主清理。
3. 启动超时时先 `stop()` 再抛错，不留半成品窗口。

验证：合成左键（`scripts/click-pet.ps1`）→ 出现 `dsh-search-out selector 1707x1067`
（= 2560×1600 物理分辨率）+ 提示气泡；取消后只剩桌宠。跑 `test/plugin.mjs` 不再影响在用的桌宠。

## 已完成

| 项 | 位置 | 验证方式 |
| --- | --- | --- |
| 桌宠壳（透明/置顶/不进任务栏/逐像素 alpha/3px 点击阈值/拖动/右键菜单/位置记忆） | `assets/win/ui.ps1`、`lib/shell.js` | `node test/smoke.mjs` |
| 框选（冻结截图 + 压暗 + 拖选区 + 翻译/提问/取消三按钮 + Enter/A/Esc） | `assets/win/ui.ps1` | 同上（`select-confirm` 坐标断言） |
| 截图 + 裁剪（小区域自动 2x 放大） | `assets/ps/capture.ps1`、`crop.ps1`、`lib/capture.js` | 同上 |
| OCR（Windows.Media.Ocr，WinRT 投影 + CJK 空格合并；外部命令可替换） | `assets/ps/ocr.ps1`、`lib/ocr.js` | 同上（中英文各一行） |
| 翻译（走 DSH 已配置模型，OpenAI 兼容适配器） | `lib/model.js` | `node test/plugin.mjs`（假 LLM 桩） |
| 图文问答（`inputModalities` 含 image → 送附件；否则 OCR 文本降级） | `lib/model.js` | 同上（降级分支） |
| 提问输入小窗 | `assets/win/ui.ps1`（`prompt` 命令） | 冒烟测试覆盖窗口创建；交互需人工点 |
| 审批提醒（`approval/asked` → 红点闪烁 + 气泡；点击唤前台） | `lib/index.js`、`assets/ps/activate.ps1` | `node test/plugin.mjs` + `/searchout approval` |
| 框选中收到审批 → 只显示气泡不打断 | `lib/index.js`（`selecting` 分支） | 代码路径，人工可验 |
| 安装 | profile `cordis.patch.yml` + `node_modules` 目录联接 | `import('dsh-search-out')` 已在 profile 目录解析成功 |

## 两套自测

```powershell
node test/smoke.mjs    # 14 项：编码 / 截图 / 裁剪 / OCR / 五个窗口 / 框选回传 / 退出
node test/plugin.mjs   # 12 项：真壳子 + 真截图 + 真 OCR + 假 LLM 的完整编排
```

## 重启后要做的三件事

1. 重启 DSH（`dsh-search-out` 在启动时加载；热加载不会插入新的 patch 条目）。
2. `/searchout status` → 应返回 `shell=ready`；右下角出现带放大镜的桌宠。
3. 依次验证：
   - 单击桌宠 → 拖选区 → 「翻译」→ 出现翻译小窗（脚注显示模型与 OCR 引擎）。
   - 双击桌宠 → 拖选区 → 输入框输入问题 → 「问答结果」小窗。
   - `/searchout approval` → 红点闪烁 + 气泡「DSH 需要你授权」→ 点气泡应把 DSH 窗口叫到前台。

## 踩过的坑（别再踩）

1. **PowerShell 5.1 + 无 BOM 的 UTF-8 + 中文注释 = `param()` 绑定异常**。症状是某个参数
   悄悄变成空串（我最初看到 `$Sprite` 为空，其实是 CRLF/BOM 缺失导致解析错位）。
   规矩：`.ps1` 一律 UTF-8 **BOM + CRLF**，用 `node scripts/normalize-ps1.mjs` 规整。
2. **PowerShell 变量名大小写不敏感**：`$script:sprite = $null` 会把参数 `$Sprite` 一起清空。
   脚本里所有局部变量都加了前缀（`$script:petImage` / `$cropW` / `$sourcePath`）。
3. **`UpdateLayeredWindow` 需要 DIB + 预乘 alpha**，用 `Bitmap.GetHbitmap` 会丢 alpha；
   `assets/win/ui.ps1` 里用 `CreateDIBSection` + 逐行拷贝。
4. **WinForms 计时器不持有引用会被 GC**：事件处理器里必须用 `$script:xxx` 拿计时器
   （闭包里的局部变量在 .NET 事件回调中可能为 `$null`，`Stop()` 一抛异常整段逻辑就静默失效）。
5. **WinRT OCR 读不了 DSH 沙箱 ACL 目录**（`0x80070005`）：中间图一律放 `%TEMP%`。
6. **命令通道别用管道 stdio**：某些沙箱禁止子进程管道（`spawn EPERM`），改用两个 JSONL 文件轮询。
7. **`DoubleBuffered` 是 protected 属性**，PowerShell 只能通过反射设置。

## 未做 / 已知差异

- 没有精灵表与动作系统（壳子有 9 行动画）；本插件是静态 PNG + 红点徽标。
- 拖动不夹取屏幕边界（壳子有 `clampDragTarget`）。
- 多显示器：框选铺满虚拟桌面，但桌宠定位在单屏。
- 没做皮肤管理、正则规则映射等复杂配置（按需求刻意不做）。
- Neutralino 后端没有落地：本机无运行时二进制且无外网，故用 WinForms 复刻契约，
  替换点留在 `lib/shell.js` 的 `ShellBridge.start()`。