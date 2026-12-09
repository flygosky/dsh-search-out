# dsh-search-out

一个挂在桌面上的「屏幕搜索助手」：框选屏幕上任意一块区域，就能**就地翻译**或**图文提问**，
结果出现在桌宠旁边的轻量小窗里，不跳回 DSH 对话界面、也不覆盖屏幕原文。
当 DSH 需要你授权时，桌宠会亮起气泡提醒，点一下就把 DSH 窗口叫回前台。

- 平台：Windows 10/11（依赖 PowerShell 5.1 + WinForms + `Windows.Media.Ocr`）
- 依赖：**零** npm 依赖；模型调用复用 DSH 里已配置的模型（不需要另配 key）
- 形态：独立 DSH 插件，不是 `dsh-pet-indesktop` 的分支，也不改动 DSH 核心源码

## 三个功能

| 功能 | 触发 | 结果落在哪 |
| --- | --- | --- |
| 一、框选 → 翻译 | **左键单击**桌宠（拖动不会误触发） | 桌宠旁的「翻译结果」小窗 |
| 二、框选 → 输入问题 → 图文问答 | **双击**桌宠，或右键菜单「截图提问」 | 同一个小窗，标题为「问答结果」 |
| 三、DSH 请求授权时提醒 | 自动（监听 `approval/asked`） | 桌宠徽标闪烁 + 气泡「DSH 需要你授权」；点气泡/桌宠把 DSH 叫到前台 |

框选交互是微信式两步：屏幕先冻结成一张图并压暗，按住拖出选区，松开后选区保持并浮出
三个按钮——`翻译 (Enter)` / `提问 (A)` / `取消 (Esc)`。

## 修复清单（0.2.1 → 0.2.4）

上报故障都已定位到具体代码行并修掉，回归锁在 `test/protocol.mjs` 与 `test/scale.mjs`：

| 上报现象 | 根因 | 修法 |
| --- | --- | --- |
| **0.2.4** 小框选仍然「认不出图片」 | 两处：① 长边下限 384px 定得太低，204px 的选区只放大到 2x，实测 4x 才是峰值；② `crop.ps1` 里「nearest 优于 bicubic」的旧结论是在 **24pt** 大字上测的，对 8–11pt 真实界面字号完全反了 | 下限提到 **768px**（`scripts/ab-filter.mjs` 实测：221px 宽的 9pt 单行在 4x 达到 78% 峰值）；两条通道统一 **bicubic**（实测 nearest 46.8% vs bicubic 71.8%），并把测量数据写进 `crop.ps1` 注释防止再被改回去 |
| **0.2.4** 「via fallback route」日志每次都在打，误导排查 | `usedRoute === route` 是**引用比较**，而 `routeCandidates()` 返回的是新对象，永远不相等 | 改用 `provider/model` 字符串比较，并在日志里带上「实际用了哪条、本来想要哪条」 |
| **0.2.4** 桌宠被拖到屏幕左边缘时结果窗可能整个开在屏外 | 结果窗只钳制了右/下边界，**没有左边界钳制**（提问框有） | 补左边界钳制，与提问框对齐 |
| **0.2.4** 「认不出来」无法判断是图的问题还是模型的问题 | 日志按设计只记字符数、不记屏幕内容 | 新增 `/searchout debug on`：保存实际发出的裁剪图到 `~/.dsh/search-out/debug/`（留最近 20 张）+ 把问题/OCR/回答前 200 字写进日志 |
| **0.2.3** 小框选被当成缩略图发出去 | 0.2.2 改截图直送时 `upscale: !useImage` 在图片通道下恒为 `false`，而 `false` 当时等于「强制 1x」，把放大逻辑一起关掉了 | 新增 `scaleForImage()`：长边不足下限才放大；`crop.ps1` 倍数钳位 4→8；图片通道失败一律先降级到文字通道再考虑换路由 |
| **0.2.2** 框选区域应该直接当图片发，却先被 OCR 转成文字 | 默认通道是 `ocr: 'auto'`，探测到当前路由纯文本就**主动降级**到 OCR；而本机 DSH 默认模型正是纯文本的 `example-text-only/example-flash` | 默认改为 `ocr: 'image'`；纯文本路由不再降级，而是从 harness 模型目录里挑一个能吃图的路由并用 `prepareCall` 逐个复核后改走它。OCR 只剩「全目录无视觉模型」和「图片调用失败」两种触发，且都会在结果窗里写明 |
| 框选翻译后拿不到结果 | 替换已打开的框选窗时，旧窗 `FormClosed` 用**全局** `$script:selSeq`（已被新请求覆盖）发 `select-cancel`，新请求被当成取消；随后的 `select-confirm` 无人接收 | seq 存进窗口自己的 `Tag`，替换时把旧窗标记为已结算；`select-too-small` 不再重发 `select`，沿用同一 seq 让用户直接重画 |
| 同上（模型侧） | 主路由 429 限流后只在同一路线上重试一次，失败就只闪 5 秒气泡 | 路由 × 通道双层回退（`fallbackRoutes` + DSH 默认模型），错误分类后落「翻译失败」结果小窗，写清原因与下一步 |
| 提问框打几个字母就打不动 | 2 秒 topmost 看门狗调 `Assert-TopMost $petForm -Toggle`，而托管 `Form.TopMost` setter 的 `SetWindowPos` **不带 `SWP_NOACTIVATE`**，每 2 秒抢走光标；焦点守护 6 秒后放弃，之后再没人抢回来 | 新增 `DshSoLayer.ReTopMost()`，两跳都带 `SWP_NOACTIVATE`；提问框打开期间桌宠完全不做 Z 序往返；焦点守护改成常驻，只做零注入的光标修复 |
| 提问框打不出中文 | 焦点守护每 250ms 调一次 `ForceForeground`，其中包含合成 ALT 敲击，会打断输入法组合；Enter 在候选窗打开时也被当成提交 | 新增 `DshSoPromptBox`（跟踪 `WM_IME_STARTCOMPOSITION`/`ENDCOMPOSITION`，组合期间不上抛按键）；已经拿到前台就绝不再注入 ALT；用户一敲字就永久停止抢前台 |
| 结果小窗只露出一小截 | 高度按 `\n` 行数算，长单行译文被压进 96px 最小值 | 用 `MeasureString` 量换行后的真实高度，并按屏幕高度封顶 |

另外顺带修掉的：气泡每次显示重复发两条 `window` 事件、宿主每 70ms 全量重读事件文件
（O(n²)，改成字节偏移增量读 + `StringDecoder`）、事件数组无限增长（改成 512 条有界环）、
`flow failed` 日志里 `split('\\n')` 转义写错导致整段堆栈挤成一行、OCR 只认出 1~3 个字时
自动放大一档重识别、壳子进程退出时未唤醒等待中的 promise（要等满 3 分钟超时）。

## 文件清单

```
dsh-search-out/
  package.json                    新增
  cordis.patch.yml                新增   bundle 挂载声明
  lib/index.js                    新增   插件入口：配置、流程编排、审批监听、/searchout
  lib/shell.js                    新增   桌面壳进程桥（JSONL 文件协议）
  lib/capture.js                  新增   全屏截图 + 选区裁剪
  lib/ocr.js                      新增   OCR 后端选择（系统 OCR / 外部命令）
  lib/model.js                    新增   ctx.llm 翻译与图文问答（截图优先输入 + 能力探测缓存）
  lib/activate.js                 新增   把 DSH 窗口唤到前台
  lib/exec.js  lib/paths.js  lib/tmp.js   新增   PowerShell 调用、路径、临时目录
  assets/win/ui.ps1               新增   桌宠 / 气泡 / 框选层 / 输入窗 / 结果窗（单进程）
  assets/ps/capture.ps1           新增   虚拟桌面截图
  assets/ps/crop.ps1              新增   选区裁剪（小区域自动 2x）
  assets/ps/ocr.ps1               新增   Windows.Media.Ocr（WinRT 投影）
  assets/ps/activate.ps1          新增   窗口枚举 + 置前
  assets/pet/pet.png              新增   由 scripts/gen-pet.ps1 生成
  scripts/gen-pet.ps1             新增   精灵生成器
  scripts/normalize-ps1.mjs       新增   .ps1 编码规整（UTF-8 BOM + CRLF）
  test/smoke.mjs                  新增   无界面自测：截图 / 裁剪 / OCR / 窗口 / 框选回传
  test/plugin.mjs                 新增   宿主接线自测：假 ctx + 假 LLM，跑通三条链路
  test/vision.mjs                 新增   输入通道自测：截图直送 / OCR 回退 / 能力探测缓存
  docs/shell-parity.md            新增   与 dsh-desktop-pet 的逐条对照
  NOTICE  LICENSE                 新增   MIT + 第三方署名

  （壳子原有 ≠ 直接复制：窗口契约来自 dsh-desktop-pet，见 docs/shell-parity.md）

`_ref/` 是 `dsh-desktop-pet` 的本地参考副本（只用于 `docs/shell-parity.md` 里的行号引用，
不参与运行，也不在 npm 打包范围内）。
```

> **关于「壳子」**：任务里点名的 `dsh-desktop-pet` 是 Neutralino 覆盖层，不是 Electron，
> 且本机既没有它的运行时二进制、也没有外网可以下载。因此窗口层用 PowerShell + WinForms
> 复刻了同一套契约（无边框/透明/置顶/不进任务栏/3 物理像素点击阈值/右键菜单最小追加/
> 位置持久化），逐条映射与差异都写在 [`docs/shell-parity.md`](docs/shell-parity.md)。
> 上层流程与壳子解耦，将来换回 Neutralino 只需改 `lib/shell.js` 的进程拉起部分。

## 安装

### 方式 A：本地 link（离线可用，推荐）

把插件目录用目录联接挂进活动 profile 的 `node_modules`（不写 lockfile、不需要网络）：

```powershell
$plugin  = "C:\Users\me\Documents\dsh-search-out"    # 插件绝对路径
$profile = "D:\dsh\profiles\desktop"                 # 活动 profile（DSH 启动时会打印 DSH_PROFILE_DIR）
cmd /c mklink /J "$profile\node_modules\dsh-search-out" "$plugin"
```

然后在 profile 的 `cordis.patch.yml` 末尾追加：

```yaml
- insert:
    - id: search-out
      name: dsh-search-out
```

重启 DSH。启动日志里应出现 `search-out` 加载信息，桌宠出现在右下角。

### 方式 B：标准插件安装（需要能访问 npm/pnpm）

```powershell
dsh plugin --profile desktop add link:C:\path\to\dsh-search-out
```

`package.json` 里已声明 `dsh.bundle.patch`，安装后 profile 会自动叠上这条 insert。

### 卸载

删掉 `cordis.patch.yml` 里那条 insert，再删掉 `node_modules\dsh-search-out` 联接即可；
插件不会在工作区或 profile 里留下其它状态（只有 `~/.dsh/search-out/position.json` 记录桌宠位置）。

## 配置

`cordis.patch.yml` 的 `config` 段可以覆盖，全部有默认值：

| 键 | 默认 | 说明 |
| --- | --- | --- |
| `enabled` | `true` | 关掉就完全不启动壳子 |
| `petSize` | `192` | 桌宠显示尺寸（物理像素） |
| `x` / `y` | 记忆值 / `1200,700` | 首次位置；之后拖动会写回 `~/.dsh/search-out/position.json` |
| `ocr` | `image` | 输入通道：`image` **框选区域直接作为图片发送**（默认）/ `auto` 同 `image` / `ocr` 只发 OCR 文字、从不发图 |
| `preferVisionRoute` | `true` | 当前模型不支持图片时，自动从 harness 模型目录里挑一个能吃图的路由来发截图。设 `false` 表示绝不换模型（此时纯文本模型只能退回 OCR） |
| `provider` / `model` | DSH 默认模型 | 不填就走 `agentDefaultModel.currentSelection()` |
| `matchTitles` | `DeepSeek Harness,DeepSeek,dsh,DSH` | 唤前台时按窗口标题包含匹配 |
| `webUrl` | `http://127.0.0.1:<webServer.port>` | 找不到窗口时退化为打开它 |
| `autoSelect` | `null` | **测试钩子**：给 `{x,y,w,h,mode}` 就跳过鼠标框选 |
| `fallbackRoutes` | `[]` | 备用路由，`"provider/model"` 数组或逗号分隔字符串。主路由被限流/上游故障/连不上时按顺序自动改用它 |
| `fallbackToDefault` | `true` | 把 DSH 当前默认模型追加为最后一个备用路由（`provider`/`model` 写死时尤其有用） |
| `modelTimeoutMs` | `120000` | 单次流程的模型总预算；超时会落一个「翻译失败」小窗而不是只闪一个气泡 |
| `selectTimeoutMs` | `180000` | 框选窗口最长等待时间，超时按取消处理并释放 busy |

环境变量：

- `DSH_SEARCH_OUT_OCR_CMD`：外部 OCR 命令（见下）。
- `DSH_SEARCH_OUT_PROVIDER` / `DSH_SEARCH_OUT_MODEL`：等价于配置项。
- `DSH_SEARCH_OUT_LOG`：改写 `boot.log` 路径（测试用，避免污染真实日志）。

### 输入通道：框选区域直接当图片发（默认）

**默认行为就是截图直送**：框选出来的那块像素原样作为 image 附件发给模型，不经过 OCR。

OCR 只在两种情况下才会跑：

1. 当前路由（以及模型目录里所有路由）都不支持图片输入；
2. 图片调用中途失败，降级重试。

这两种情况都不是静默的——结果小窗的正文顶部会写明降级原因，脚注显示 `OCR 文本（降级）`。

**当前模型是纯文本怎么办？** 插件会去问 harness 自己的模型目录（`llm.listProviders()` +
`llm.listModels()`，和 GUI 里模型选择器同一个数据源），按下面顺序挑一个能吃图的路由，
并用 `prepareCall` 逐个复核适配器**实际**能力（目录声明是建议性的，可能不一致）：

1. 你在 `fallbackRoutes` 里列出的、或 DSH 默认模型；
2. 与当前路由同 provider 的其他模型（凭据/代理/额度通常跟着 provider 走）；
3. 目录里第一个支持图片的模型。

启动时 `boot.log` 就会把结论写出来，不用等框选：

```
route check: example-text-only/example-flash image=no efforts=[] defaultEffort=null ocr=image
catalog scan: 30 models, 14 accept images
vision fallback: example-text-only/example-flash cannot take images -> screenshots will go to example-official/example-flash
```

`/searchout models` 列出目录里全部模型并标出哪些支持图片，`/searchout model <provider>/<model>`
可以钉死某一条。不想让插件自动换模型就设 `"preferVisionRoute": false`——代价是纯文本路由
只能退回 OCR。

**为什么不让 OCR 当主通道**：Windows OCR 需要约 20px 字高，而 9~11pt 的界面文字只有
12~15px，小框选经常只认出一两个错字，模型再忠实地把错字「翻译」成 `搜索未知` 这种东西——
用户的感受就是「框选了却没有翻译结果」。像素永远比转写准确。

**小框选会自动放大**：视觉编码器按固定 patch 切图，`64x20` 这种选区整块落进一个 patch，
文字在重采样里就变成噪点。所以截图通道有一条下限——长边不足 **768px** 就放大到够为止
（最多 8 倍），长边已够的选区保持 1x，不多花一个 image token：

| 框选尺寸 | 实际发给模型 | 倍数 |
| --- | --- | --- |
| 959×114 | 959×114 | 1x（宽而扁的单行选区**不**放大） |
| 580×73 | 1160×146 | 2x |
| 351×313 | 1053×939 | 3x |
| 204×97 | 816×388 | 4x |
| 120×28 | 840×196 | 7x |
| 64×20 | 512×160 | 8x（步数上限） |

只看**长边**是刻意的：一条 959×114 的单行选区字高已经够读，若按短边判定会被无谓放大一倍。

放大倍数不是拍脑袋定的，`node scripts/ab-filter.mjs` 会用 8/9/11pt 的真实 UI 字号渲染样张、
把每个「倍数 × 滤镜」组合跑一遍 Windows OCR 并打分。221px 宽的 9pt 单行在 **4x 达到 78% 峰值**，
768px 下限正好把它送到 4x。
**重采样滤镜统一用 bicubic（实测结论，别再改回 nearest）**：同一套 A/B 里，
nearest 的平均相似度只有 **46.8%**，bicubic 是 **71.8%**；逐倍数看 `2x 60/72`、`4x 56/74`、
`6x 27/71`、`8x 36/71`。最近邻会把 12px 的拉丁字形放大成色块，引擎直接读成汉字
（`芒 引 禰 「`）。`crop.ps1` 里原来那条「bicubic 更差」的注释是在 **24pt** 大字上测的，
对真实界面字号不成立，已用新测量数据替换。

`boot.log` 的 `flow: cropped 816x388 from 204x97 (scale 4x, bicubic, screenshot path)`
一行就能看到实际发出去的尺寸；结果窗脚注也会显示 `截图直送 816x388`。

**图片被拒也不会两手空空**：图片通道一旦失败（模型不收图、服务商嫌尺寸小返回 400、
附件库拒绝），一定先在同一路线上降级到 OCR 文本通道再考虑换路由，不会直接失败。
降级时结果正文顶部会写明原因，脚注显示 `OCR 文本（降级）`。

### 排查「模型认不出小框选」：`/searchout debug on`

日志默认只记尺寸与字符数、**不记屏幕内容**（隐私考虑），所以「认不出来」在过去无法从外部判断
是图不够清楚还是模型能力不足。打开调试抓取后：

```
/searchout debug on
```

- 每次框选把**实际发出的裁剪图**存到 `~/.dsh/search-out/debug/`（保留最近 20 张）——直接打开看就知道模型收到了什么；
- `boot.log` 追加问题原文、OCR 文本、模型回答前 200 字、实际路由与通道。

排查完 `/searchout debug off`。会落盘屏幕内容，所以默认关闭、且只在本次会话内生效。

### 备用路由（限流不再等于「没有结果」）

主路由返回 429 / `quota_exceeded` / 5xx / 网络错误时，流程不再直接失败，而是按
`routeCandidates` 顺序换下一条路由重试，同一条路由上还会先试截图通道、再降级到 OCR 文本通道：

```json
{
  "ocr": "image",
  "fallbackRoutes": ["example-vision/example-vl", "example-official/example-flash"]
}
```

`/searchout routes` 列出当前实际的尝试顺序并标注每条能不能看图，`/searchout status` 里的
`fallback=` 同理。所有路由都失败时，会在**结果小窗**里写清楚是哪一类错误（限流 / 上游 /
网络 / 不收图 / 超时）和下一步该做什么，而不是只闪一个 5 秒气泡。

### 个人配置文件（覆盖 bundle 配置）

`~/.dsh/search-out/config.json`，在插件加载时读取，**优先级最高**（profile 由应用独占管理、
改不动 bundle 时用这个）：

```json
{ "ocr": "image", "preferVisionRoute": true, "fallbackToDefault": true }
```

启动后在 `boot.log` 里能看到它有没有生效、以及这条路由到底能不能收图：

```
user config: {"provider":"example-vision","model":"example-vl"}
route check: example-vision/example-vl image=yes efforts=["low","high","max"] defaultEffort="high" ocr=auto
```

`image=yes` 才会真正「截图直送」；`image=no` 说明该模型声明为纯文本（DSH 会把图片换成占位
字符串），此时一定回退 OCR。`example-text-only/example-flash` 就是 `image=["text"]`。
想恢复跟随 DSH 默认模型：删掉这个文件，或 `/searchout model default`。

## OCR 就绪条件（仅回退时用到）

OCR 现在是**回退通道**：默认流程不跑它，只有模型不接受图片时才会调用。
默认后端是 **Windows 自带 OCR**（`Windows.Media.Ocr`），零下载、零模型。

- 需要系统里有中文识别包：*设置 → 时间和语言 → 语言 → 中文(简体) → 语言选项 →
  可选语言功能 → 光学字符识别*。没装的话中文字符识别不出来，英文仍可。
- 本机实测可用引擎：`zh-Hans-CN`。
- 识别结果会把 CJK 字间空格合并（系统 OCR 对中文是逐字输出的，`世 界 你 好` → `世界你好`）。

需要更强的离线模型（PP-OCRv6 / RapidOCR 等）时，用外部命令接入，无需改代码：

```powershell
$env:DSH_SEARCH_OUT_OCR_CMD = '"C:\tools\ppocr\ocr.exe" --lang ch'
```

约定：命令收到**一个参数**（图片路径），把文本打到 stdout 即成功。

## 输入通道：截图优先

框选出来的那块像素**直接送到模型**，默认不跑 OCR。原因很实在：Windows OCR 在 9–11pt
的界面小字上几乎认不准（放大多少倍都一样糊），而多模态模型看像素本来就比 OCR 读小字
更准，还省掉一次 OCR 子进程往返（大约 0.5–1 秒）。

- 判断依据是 `ctx.llm.prepareCall()` 返回的 `inputModalities`：含 `image` 就走截图，
  图片通过 `ctx.attachments.saveImages()` 落成 durable 附件再进消息。
- 探测结果按 `provider/model` **缓存**，只在第一次框选时问一次；探测失败（比如临时没有
  key）**不缓存**，下次照样重试。
- 模型不支持图片时才跑 OCR，脚注显示 `OCR 文本` 而不是 `截图直送`。
- 截图这条路万一失败（能力探测和实际路由不一致、附件存储拒绝 PNG），会**自动用 OCR
  重试一次**，重试用剩下的时间预算，不会把等待翻倍。
- 想固定走某条路：`/searchout ocr image`（只发截图）/ `/searchout ocr ocr`（只发文字）/
  `/searchout ocr auto`（回到默认）。当前用的是哪条，看 `/searchout status` 的 `input=`。

## 审批提醒的行为

- 宿主侧监听 `session/event` 的 `approval/asked` / `approval/decided`（`ctx.on(..., {global:true})`），
  不轮询、不暴力抢焦点。
- 事件到达：桌宠切成 `alert` 状态（右上角红色「!」闪烁 550ms）+ 气泡「DSH 需要你授权」。
- 点击气泡或桌宠本体：枚举顶层窗口按标题匹配并 `SetForegroundWindow`（带
  `AttachThreadInput` 补偿前台锁）；找不到窗口时退化为打开 `webUrl`。
- **DSH 窗口最小化时**：Windows 会先 `ShowWindow(SW_RESTORE)` 还原再置前；如果 DSH 只有
  浏览器标签页（无独立窗口），就会走「打开 URL」的降级路径，可能在浏览器里新开一个标签页。
- **正在框选时**：审批只显示气泡（追加「框选完成后处理」），不改桌宠状态、不抢焦点、不打断选区。

## 最小验证步骤

### 1. 无界面自测（不需要 DSH）

```powershell
cd dsh-search-out
node test/smoke.mjs        # 截图 → 裁剪 → OCR → 桌宠/气泡/结果/框选窗口 → 框选坐标回传
```

期望最后一行是 `SMOKE OK`，共 14 项检查。

### 2. 宿主接线自测（假 ctx + 假 LLM）

```powershell
node test/plugin.mjs       # 启动真壳子 + 真截图 + 真 OCR，模型用桩替换
```

期望最后一行是 `PLUGIN OK`。

### 2b. 输入通道自测（不开窗口）

```powershell
node test/vision.mjs       # 截图直送 / OCR 回退 / IMAGE_UNSUPPORTED / 能力探测缓存
```

期望最后一行是 `VISION OK`，共 27 项检查。

### 2c. 窗口协议回归（真壳子，不用动鼠标）

```powershell
node test/protocol.mjs     # 请求 id 归属 + 输入框焦点/IME 子类 + 替换窗口不误发取消
```

期望最后一行是 `PROTOCOL OK`。这一组是 0.2.1 两个真实故障的回归锁：

- `replacing the selector emits no cancel` —— 旧实现里，替换一个已打开的框选窗会用
  **新**请求的 seq 发一条 `select-cancel`，宿主把新请求当成「用户取消」，之后用户点
  「翻译」产生的 confirm 没有任何人在等，表现就是**框选之后永远等不到翻译结果**。
- `the caret survives the topmost watchdog` —— 旧实现里 2 秒看门狗用托管
  `Form.TopMost` setter 重刷桌宠层级，而该 setter 调用 `SetWindowPos` **不带
  `SWP_NOACTIVATE`**，每 2 秒把光标从提问框里抢走；焦点守护再以 250ms 频率注入
  合成 ALT 键去抢回来，ALT 会打断输入法组合，表现就是**打几个字母就打不动、中文完全打不出来**。

一次性跑全套：`npm run test:all`。

### 3. 壳子行为自测（合成手势，不用动鼠标）

```powershell
powershell -File scripts/click-pet.ps1             # 给桌宠发一次合成左键
powershell -File scripts/verify-selection-paint.ps1  # 拖框后截屏，像素比对选区是否真的画出来了
powershell -File scripts/e2e-select.ps1            # 点击 → 拖框 → 翻译 → 等结果卡片（打印 E2E OK）
powershell -File scripts/e2e-ask.ps1               # 双击 → 拖框 → 提问 → 填问句 → 等答案卡片
powershell -File scripts/e2e-prompt-typing.ps1     # 提问框能否真正接收键盘输入（前台 + WM_CHAR 回显）
powershell -File scripts/e2e-ask-rounds.ps1        # 连续两轮提问，断言不会复用上一轮答案
powershell -File scripts/verify-topmost.ps1       # 开一个覆盖窗，用真实 z-order 验证桌宠是否在最上层
```

`verify-selection-paint.ps1` 会输出 `SELECTION VISIBLE` 或 `SELECTION NOT VISIBLE`，
这是唯一能证明「拖框看得见」的客观检查。

### 4. 在 DSH 里手动验证三条链路

```
/searchout status      # shell=ready busy=false alert=none ocr=auto input=image
/searchout ocr auto    # 输入通道：auto（截图优先）/ image / ocr
/searchout settings    # 设置概览小窗（模型、输入通道、上次走的是哪条路）
/searchout selftest    # 真跑一次模型翻译（不需要框选），弹出「模型自检」小窗
/searchout pet         # 拉起桌宠（若已关闭）
```

1. **框选翻译**：左键单击桌宠 → 屏幕压暗 → 拖出一块有文字的选区 → 点「翻译」→
   稍等出现「翻译结果」小窗（可拖动、可关闭）。拖动桌宠本身不会触发框选。
2. **截图提问**：双击桌宠 → 拖选区 → 弹出输入框 → 输入问题回车 → 「问答结果」小窗。
   脚注显示 `截图直送` 表示模型直接看了图；显示 `OCR 文本` 表示走了降级。
3. **审批提醒**：`/searchout approval`（等价于伪造一次 `approval/asked`）→ 桌宠出现红点闪烁
   与气泡「DSH 需要你授权」→ 点气泡或桌宠 → DSH 窗口被叫到前台。
   `/searchout approval-done` 清除。

## 排错

**出现了「不能对 null 值表达式调用方法」的弹窗**：这是 PowerShell 的典型错误。本插件已修，
并且加了兜底——所有未处理异常只写日志、不再弹模态框。如果仍看到弹窗，说明跑的是旧代码：
重新挂载插件（关掉再打开 `search-out`）即可。

写 `.ps1` 时三条硬规矩（本项目踩过）：

- **`.NET` 事件处理块不能依赖函数内的局部变量**。`Show-*` 函数返回后，
  处理块里的 `$form` / `$img` / `$submit` 都是 `$null`，一调用方法就抛这个错。
  只用 `$sender`（就是控件本身）和 `$script:` 作用域状态。
- **`.ps1` 里不能写 `/** */`**，PowerShell 不认，会 `CommandNotFoundException` 启动失败。用 `#`。
- **`System.Drawing.Rectangle` 只有 `Width`/`Height`**。写 `$r.W` 不报错、返回 `$null`，
  画出来是 0×0——选区会「拖了看不见」。这类静默的空值在 PowerShell 里最坑。

**结果窗显示「（模型没有返回文字：finish=…）」**：模型把 token 预算花在隐藏的思考过程上了
（`finish=max-tokens`，思考用完了配额，正文一个字没剩）。0.2.0 起会自动把上限放大 4 倍重试一次，
并把原因写进结果窗和 `boot.log`。要看具体原因，看这两行：

```
route example-text-only/example-flash: image=["text"] efforts=[] ... # 这个路由不吃图、也没有 effort 可降
answer: 0 chars, finish=max-tokens, reasoning=812, chunks=...     # 答案为空，思考吃了 812 字
```

第一行的 `image=["text"]` 表示该模型**不接受图片**，所以「截图直送」在它身上会自动回退成 OCR 文本
（脚注显示 `OCR 文本`）。想要真正的截图直送，得换一个多模态模型（example-vision 提供方的
`supportsImages: true` 模型即可），或者显式指定：在插件 config 里写 `provider` / `model`。

**提问框里打不进字**：窗口画出来但**前台窗口不是它**，按键全给了别的窗口。根因有两层，都修了：
一是桌宠自己是可激活窗口（还每 100ms 重绘一次），抢走并持续占着前台——现在桌宠带
`WS_EX_NOACTIVATE`，它只收鼠标、永不吃焦点；二是焦点维持逻辑里带了 `SelectAll()`，
每次重试都把已输入的字重新选中，下一键就整行替换（"abc" 变 "bc"），已去掉。
另外 `SetForegroundWindow` 对后台进程会被 Windows 拒绝，改用 ALT 轻敲 + `AttachThreadInput`
+ `SwitchToThisWindow` 的组合。判定方法（客观，不看代码）：

```powershell
powershell -File scripts/e2e-prompt-typing.ps1   # 期望最后一行 PROMPT TYPING OK
```

它打印 `foreground hwnd … is prompt: True` 才算真的能打字；脚本会先走一遍
「打开框选层 → 关闭 → 打开提问框」的真实顺序（只在提问框上出问题的是这个顺序）。

**翻译结果只有一句话「未识别到可翻译的文字」/ 看起来没答案**：先看 `boot.log` 的
`route check` 与 `flow: image support`：

- `route check: … image=no` → 当前模型不吃图，走的是 OCR。OCR 在深色界面小字上经常只抠出
  两三个字，模型自然无内容可译。换成 `image=yes` 的多模态模型即可（见上文个人配置文件）。
- `flow: ocr 3 chars` → 就是这种情况：框对了，但 OCR 只认出 3 个字。
- `route check: … image=yes` + `model call (translate, image)` → 截图已直送，问题就在模型输出，
  看同一时刻的 `answer: … chars, finish=…`。

**框选拖出来了但没出结果**：看 `~/.dsh/search-out/boot.log` 的分步日志：

```
flow: capture → captured → crop rect=… → cropped … → route accepts images = true → model call (translate|ask, image) → done in Xs
```

- 停在 `model call`：模型慢或超时（默认 120 秒 `modelTimeoutMs`，超时会弹错误气泡）。
- 停在 `captured`：框选没有回报（选择器被关掉了）。连点两下曾经会起两个并发流程，
  导致真正的确认无人接收；现在每次框选都有序号、且框选期间拒绝新流程。
- **提问分支**：问句输入后流程直接结束，曾经是「提交」先关窗、`prompt-close` 抢在
  `prompt-result` 前面被当成取消。现在提交先发结果再关窗，宿主还会多等 400ms 兜底。
- **还没输入就出答案**：曾经是 `waitFor()` 扫描历史事件，把上一轮的答案当成这一轮的。
  现在只匹配调用之后的事件，并用 `seq` 双重校验。若再遇到，直接跑
  `scripts/e2e-ask-rounds.ps1`，它会断言两轮都必须先等到自己的问句。
- **答非所问**：提示词已限制为「只能依据框选区域、1–3 句、没有就直说看不出来」，
  输出上限 600 tokens。若仍跑题，通常是框到的区域本身与问题无关。
- **等待太久**：已把推理强度设为该模型支持的最低档（曾观测到 58 秒，现约 2–3 秒）；
  气泡显示秒表。仍慢可调大 `modelTimeoutMs`，或换更快的模型。

**选区拖不出来**：先看 `ui.log` 里有没有 `sel down` / `sel up` 成对出现。
- 有：消息正常，问题在绘制（历史上就是 `$r.W` 那个 bug）。
- 没有：鼠标消息没进窗口，通常是壳子实例重复（见上一条）。

## 已知限制

- 每个宿主写自己的锁文件 `~/.dsh/search-out/shell-<hostpid>.pid`，记录它拉起的壳进程；
- 重载时只杀**自己**的残留；宿主已死的孤儿锁也会被下一个宿主清理；
- 每次壳子实例用独立工作目录，旧实例再也读不到新命令；
- 启动超时会杀掉半成品窗口，不会留下无主的桌宠。

手动恢复：`/searchout hide` 再 `/searchout pet`（会先清残留），或删掉锁文件后重载插件。

**插件加载失败在界面上没有提示**，看这两个地方：

- `~/.dsh/search-out/boot.log`：每个里程碑（`apply start` / `shell starting` / `shell ready` /
  `selftest ok` / 失败原因）。没有这个文件 = 插件压根没被加载（检查 profile 的 `cordis.patch.yml`）。
- 运行中的插件状态：DSH 插件管理接口里 `include:search-out` 的 `fiberPhase` 必须是 `active`；
  `failed` 后面的 `diagnostic` 就是真实原因。
- 壳子自身日志：`%TEMP%\dsh-search-out-<pid>\shell-*\ui.log`。里面有 `UNHANDLED`（捕获的失败堆栈）和
  `sel down` / `sel up`（框选的原始鼠标坐标）。

重装/改代码后不需要重启 DSH：把 `include:search-out` 关掉再打开即可重新挂载。

**桌宠被别的软件盖住**：Win32 的分层窗口有个坑——`SetWindowLong(GWL_EXSTYLE)` 会丢掉
`WS_EX_TOPMOST`，而每帧 `UpdateLayeredWindow` 也会把窗口踢出置顶带，且
`SetWindowPos(HWND_TOPMOST)` 返回 True 时样式位也可能没变。现在每次绘制后都会重新置顶，
外加 2 秒看门狗。验证必须看**真实 z-order** 而不是样式位：

```powershell
powershell -File scripts/verify-topmost.ps1   # 输出 ABOVE / BEHIND
```

全屏游戏、独占全屏视频、UAC 安全桌面在任何置顶策略之外，这几类场景盖住它是系统行为。

**小框选识别不出内容**：这一条踩过三个坑，现在都修了：

- **坐标**：进程必须在 `EnableVisualStyles()` **之前**声明 DPI 感知，否则 Windows 会按
  显示缩放虚拟化坐标（150% 时 190 变成 285），裁出来的根本不是你看的那块。
  日志里 `sel down client=… screen=…` 两个数必须相等；`ready` 事件的 `dpiBoot:true`
  表示声明成功。
- **放大**：小选区会按面积自动放大（≤240×160 → 3x，≤500×320 → 2x），
  用最近邻插值保持笔画锐利（双三次会把细笔画糊掉，实测更差）。
- **兜底**：框选的像素现在默认直接发给模型（见上文「输入通道」），OCR 只在模型不接受
  图片时作为回退；此时脚注显示 `OCR 文本`，一眼就能看出走的是回退路径。

若仍不准，先跑 `powershell -File scripts/verify-selection-paint.ps1` 确认选区画对，
再看 `boot.log` 里的 `crop rect` 是否等于你拖的范围。

## 已知限制

- 仅 Windows。macOS/Linux 需要另写窗口后端（`lib/shell.js` 以下的部分是平台无关的）。
- **`.ps1` 必须保持 UTF-8 BOM + CRLF**：Windows PowerShell 5.1 会把无 BOM 文件当 ANSI 读，
  中文注释会导致 `param()` 绑定异常（症状：参数值变成空串）。`npm run normalize` 会自动规整，
  `test/smoke.mjs` 每次也会先跑一遍规整并断言。
- 框选覆盖**整个虚拟桌面**（多显示器一起压暗），截图也是整屏；选区坐标是物理像素，
  与 DPI 无关（进程已设为 per-monitor DPI aware）。
- 选区少于 4×4 像素时视为误触，不会进入识别流程。
- 默认不看 OCR 语言包：走截图时系统语言包装没装都不影响。只有回退到 OCR 时才需要
  中文识别包；纯代码/纯数字区域 OCR 可能为空，此时翻译分支会提示「未识别到可翻译的文字」。
- 桌宠拖动不夹取屏幕边界（与壳子的差异，见 `docs/shell-parity.md` 第 4 节）。
- 不做多皮肤、皮肤市场、正则规则映射等复杂配置——按需求刻意不做。
- 结果文本上限 4000 字，超出显示截断标记。

## 开发

```powershell
node scripts/gen-pet.ps1        # 重新生成内置的桌宠精灵（纯 System.Drawing 画的）
node scripts/import-pet.ps1 -Source <图片路径>   # 用你自己的图当桌宠
node scripts/normalize-ps1.mjs  # .ps1 编码规整（提交前会由 prepack 自动执行）
node test/smoke.mjs             # 壳子/截图/OCR 自测
node test/plugin.mjs            # 宿主接线自测
node test/vision.mjs            # 输入通道自测（截图直送 / OCR 回退）

# 真机验证工具（不需要动鼠标）
powershell -File scripts/list-windows.ps1          # 列出桌宠相关窗口
powershell -File scripts/dump-windows.ps1          # 带 owner/class/exstyle 的详细版
powershell -File scripts/click-pet.ps1             # 给桌宠发一次合成左键
powershell -File scripts/e2e-select.ps1            # 点击 → 拖框 → 翻译 → 等结果卡片
```

`e2e-select.ps1` 走的是和真人完全一致的路径（PostMessage 打到真实窗口），
它会打印选区回传值、按钮是否存在、结果卡片是否出现，最后一行是 `E2E OK`。

## 换成自己的桌宠形象

```powershell
powershell -File scripts/import-pet.ps1 -Source "C:\path\to\your-image.png"
```

脚本会自动：按白色背景找出主体范围 → 裁成正方形 → 缩放到 256×256 →
把接近纯白的背景变成透明 → 覆盖写 `assets/pet/pet.png`。几个可调参数：

| 参数 | 默认 | 作用 |
| --- | --- | --- |
| `-Zoom` | 0.93 | 主体占画面的比例，越大越贴近 |
| `-FocusX` / `-FocusY` | 0.5 / 0.33 | 构图中心（0=左/上，1=右/下）；头像类建议 FocusY≈0.3 |
| `-WhiteCut` | 0.94 | 判定为背景的白阈值，白底图可降到 0.90 |
| `-Size` | 256 | 输出边长，窗口会把精灵缩到 `petSize` 显示 |

**改完必须重启桌宠**：`/searchout hide` 再 `/searchout pet`。图片在壳子启动时被
`Image.FromFile` 打开并保持文件锁，运行中覆盖会报 `GDI+ 一般性错误`。

透明区域在多数看图软件里会显示成白色，那是预览底色——用四角像素的 alpha 判断是否真的透明。

壳子进程支持 `{"cmd":"..."}` 的调试命令（`bubble` / `state` / `select` / `prompt` / `result` /
`pet-move` / `quit`），事件为 `ready` / `boot` / `click` / `doubleclick` / `menu` / `drag` /
`select-confirm` / `select-cancel` / `prompt-result` / `window` / `error`。协议细节见 `lib/shell.js`。

## 许可

MIT，见 [LICENSE](LICENSE)。窗口契约来源与署名见 [NOTICE](NOTICE)。