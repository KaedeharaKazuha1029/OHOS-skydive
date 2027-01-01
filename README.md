# Skydive OHOS · 端侧鸿蒙智能操作（HarmonyOS 7 / API 26）

[![License: MITNC-1.1](https://img.shields.io/badge/License-MITNC--1.1-red.svg)](LICENSE)

把 `client/`（skydive-flash）的“看屏 → DeepSeek Flash 决策 → 执行 → 回执 → 再截屏”逻辑搬到 **手机端 HarmonyOS 应用** 内运行，全程脱离电脑。

- **内嵌 HDC 宿主**：应用内嵌 OpenHarmony 官方 `developtools_hdc`（`libskydive_hdc.so`），连接手机自己的无线调试端点，在本机通过 HDC 执行截屏与输入注入。
- **手机原生操作 API**：动作类型按 OHOS 手机触屏逻辑定义（`tap` / `double_tap` / `long_press` / `swipe` / `press_key` / `input_text`），不再照搬 Windows 的鼠标按键、滚轮、修饰键点击、快捷键组合。
- **不打断的操作循环**：每轮立即截屏 → 模型决策 → 校验 → 立即执行 → 回执反馈；去掉丢弃决策（切窗/画面变化丢弃、重新观察）、等待窗口稳定/观察策略、新帧围栏否决、重复点击/点击停滞拦截、启动暂扣与 3 次重规划打断。
- **界面（侧边栏 + 主聊天 + 会话）**：参考 `mobile.html` 的布局，默认把侧边栏折叠成左侧一条窄栏（展开/新建会话/设置），可展开查看**会话列表**并点「＋ 开始新会话」；无线调试地址、API Key、输入通道、局域网服务与运行日志收进左下角「设置」。主区域为聊天式会话：用户消息气泡、Agent 执行轨迹（状态与每步动作）和最终回复；输入框下方是「开启闪控球」「开启画中画语音」「发送」「停止」按钮。
- **操作过程可见**：任务运行时挂 **系统画中画（PiP）** 小窗（请求系统**小窗尺寸** `defaultWindowSizeType=1` 并使用紧凑布局）实时显示当前**行动轨迹**（当前步骤 + 最近动作 ✓/✗），任务结束后显示**最终输出**约 12 秒再自动关闭（`util/PipOverlay.ets`），同时申请长时任务并退到后台执行；点击画中画或通知可回到应用停止任务。
- **局域网服务（电脑与手机共用同一对话）**：保留 HTTPS 48231、自签名证书、同源 `mobile.html`、`/api/state`、`/api/command`、`request_id` 去重、Host/Origin/私网校验协议；`LanHub` 改为代理手机端共享会话（`SessionBridge`）：网页与 app 看到并编辑**同一条当前对话**，网页 `append/correct` 在任务运行中直接作为下一轮补充/纠偏并入同一循环（不暂停、不取消、不切换控制方），完成后再次发送则在同一会话上下文继续；历史对话可查看完整消息与**按轮次折叠的行动轨迹**，点「打开对话」直接无缝切换（不再「载入并暂停」）；未来可接入语音或小艺开放平台（已支持 Want 参数触发）。
- **完整行动轨迹**：每轮模型决策/工具调用生成结构化 `TrajectoryTurn`（轮次、类型、动作、成功/失败、耗时、详情、时间），写入运行日志 `[轨迹]` 行（落盘，不保存图片/截图）并随会话持久化到 `sessions.json`；app 聊天轨迹卡默认折叠（显示总轮数与最新一轮，点击展开全部）并在 PiP 显示最近几条；网页每条消息/历史记录内的轨迹按**每一轮一个可折叠 `<details>`** 渲染（默认折叠、摘要显示轮次+动作+成功/失败+耗时，点击展开详情）。
- **精简控件树观察（手动开关 · 按需获取）**：真机实测 `uitest dumpLayout` 单次约 1.2 s（输出 104 KB，另加 `file recv` 55 ms），远超 50 ms 目标，因此**不再每轮附带**：仅当模型判断“只看截图难以定位控件或文字”时返回 `{"action":"ui_tree"}`，下一轮截屏后才 `dumpLayout` 并附带精简编号树（类型、可见文字、中心坐标与标志，≤48 节点、≤6000 字符；坐标映射到模型截图像素空间、密码类文本脱敏、纯数字内部 id 噪声过滤、跳过不可见/装饰/本应用浮层节点）。设置页提供手动开关（默认开启=按需获取，可关闭）；日志记录每次获取耗时。树文本作为不可信 UI 数据，截图始终为准；参考 ChatGPT macOS CUA 与 skydive/Freefall 的“编号树 + 截图”设计。
- **两套后端模式（本机 DeepSeek / 中转站 Skydive）**：输入框上方与设置页可切换。**本机 DeepSeek** 即原有的 Skydive 截屏→DeepSeek Flash→HDC 执行循环（`Skydive`）与内嵌 dsh-Go 后台引擎（`DSH`）；**中转站 Skydive** 接入 7maoo 托管实时会话（`https://api.7maoo.com`，断连即停），已切换为 **`@ohos/webrtc@1.0.5` 原生 WebRTC + `getDisplayMedia` 原生屏幕采集 + H.264/Opus 编码 + 原生 DCEP DataChannel**（不再使用 ArkWeb canvas 或 HDC 截图泵），接收 `computer.*` 命令并映射为手机触屏动作执行、回执与轨迹，**已在真机跑通端到端调用**。无需声明受限的 `CAPTURE_SCREEN`（走系统录屏弹窗授权），Offer 中 `client_action_freshness` 须保持 `true`。实现与踩坑记录见 [`docs/hosted-skydive-handoff.md`](docs/hosted-skydive-handoff.md)。
- **思考深度与联网工具（Skydive 模式）**：设置页可选思考深度（关/低/高/最大 → `thinking: disabled` 或 `reasoning_effort: low/high/max`，开启思考时 `max_tokens 8192`）与联网工具开关（默认开）；模型可返回 `{"action":"web_search","query":"…"}` / `{"action":"web_fetch","url":"https://…"}`，应用调用 DeepSeek Search / Fetch REST API 并把结果作为下一轮 `observation.web_result` 回灌（不操作手机，网页内容作为不可信数据）。
- **DSH 模式（随包内嵌 dsh-Go 引擎）**：输入框上方可切换 `Skydive / DSH`。DSH 模式把 **dsh-Go 的引擎与运行时直接打进本 HAP**（`libnode.so`、`libdsh_host.so`、`libdsh_flock.so`、`libdsh_require_builtin.so`、`libdsh_image_codec.so`、`libsqlite3.so` 与 `rawfile/dsh-runtime/runtime.zip`，约 157 MB 运行时资产），首次使用解压校验到应用沙箱后由 `libdsh_host.so` 在进程内启动 Node + DSH web（仅回环随机端口 + 启动 token 鉴权），不依赖外部 dsh-Go 应用、不截图也不操作手机；应用通过 `/api/session/create`、`/api/session/selectModel`（沿用思考深度）、`/api/session/prompt`（补充用 `steer` 注入）与 `/api/remote.mux` 的 `session/follow` 流驱动后台任务，把工具调用/结果/回复写入 Skydive 行动轨迹与 PiP，最终文本回到聊天界面；`$events` 的审批请求自动允许一次、提问请求自动拒绝并提示模型自行决策；引擎会话 ID 按聊天会话持久化，同一对话续写保留上下文。DSH 引擎内含 bash/文件工具与内置 web_search/web_fetch（使用同一个 DeepSeek API Key，启动时写入引擎凭证存储）。
- **语音输入（闪控球 + 画中画两种入口）**：离线中文语音识别（CoreSpeechKit 短语音）+ AudioCapturer 16 kHz 采集；点一次开始、再点一次结束，识别结果回填任务框并**自动发送**；入口先变绿标注「发送成功」约 3 秒，随后变浅蓝标注「执行中」；执行中再次语音输入只作为**插队**并入当前运行会话任务（下一轮生效），不会新开任务或会话。

## 界面与自动化设置

| 项目 | 实现 |
| --- | --- |
| API Key | 「设置」里仅保留一个 **普通输入框**（`InputType.Normal`，支持长按复制/粘贴），保存在应用沙箱 Preferences |
| 屏幕分辨率 | 通过系统 `display.getDefaultDisplaySync()` 自动获取并展示，连接后以实际截图尺寸校准；模型画面短边固定 720 px（skydive 约定），**无需手动填写** |
| 无线调试端点 | 通过 NetworkKit 自动读取本机 IPv4；原生 NAPI 读取 `/proc/net/tcp(6)` 中绑定 `0.0.0.0`/`::` 的 LISTEN 端口（`hdcd` 无线调试监听）以**自动获取完整 `IP:端口`** 并在启动时自动尝试连接；若系统不暴露 `/proc` 则退回仅自动填 IPv4，可在设置中手动补全端口或点「自动获取」重试（端口无公开系统 API） |
| 会话与上下文 | 每次「开始新会话」新建独立上下文（清空输入框与任务上下文）；同一会话内再次手动/语音发送会以 `用户补充或回答` 追加到会话任务上下文（运行中则作为插队注入当前循环），会话与消息持久化到 `files/sessions.json`，侧边栏可回看；新会话不会复用旧上下文 |
| 系统提示词 | 明确要求：遇到仅为了让当前任务继续的常规确认/权限弹窗（允许/始终允许/仅使用期间允许/确定/继续/同意/我知道了/好、隐私或更新提示、是否继续/是否打开/是否安装）时**自动点击确认/允许按钮，无需询问用户**；**外发消息默认自动允许**（聊天回复、短信、邮件、通知、分享已准备的消息等属于任务内容时直接发送，不再用 `ask` 请求发消息许可；仅收件人/内容确实含糊时询问含糊点）；仍对删除、覆写、公开发布、支付、泄露机密等不可逆动作保留 `ask` |
| 模型 | 默认 `deepseek-flash`、非思考模式、SSE 流式、`json_object`、`max_tokens 6144`、`include_usage`；请求体/消息顺序/流式校验/动作解码严格沿用 `client/src/flash*.rs` |
| 思考深度 | **设置页 4 档**（`AppSettings.thinkingEffort`，偏好键 `thinkingEffort`，默认 `off`）：关=关闭思考；低/高/最大 → `thinking:{type:'enabled'}` + `reasoning_effort: low/high/max`，`max_tokens` 提升到 8192。Skydive 模式用于 DeepSeek Flash 请求；DSH 模式作为 `session/selectModel.reasoningEffort` 传给内嵌引擎 |
| 联网工具 | **设置页开关**（`AppSettings.webToolsEnabled`，偏好键 `webToolsEnabled`，默认开）：开启时 Skydive 模式可调用 `web_search` / `web_fetch`（DeepSeek `/v1/tools/search`、`/v1/tools/fetch`，结果裁剪后下一轮回灌）；关闭时动作被安全拒绝并提示不可用。DSH 模式使用引擎内置 web 工具 |
| DSH 模式 | **设置页/输入框上方模式切换**（`AppSettings.agentMode`，偏好键 `agentMode`，默认 `skydive`；`SessionRecord.mode` 持久化）。DSH 模式不要求 HDC 连接、不截图不操作手机；首次运行解压随包 `dsh-runtime/runtime.zip`（约 1 分钟，显示进度），之后同一进程复用已启动引擎；任务日志/轨迹包含 `DSH · 工具名`、`结果 · 工具名`、`DSH 回复`、`自动批准` 等轮次；引擎会话 ID 保存在 `SessionRecord.dshSessionId` |
| 阶段轮数 | **默认 512 轮**（`AppSettings.maxTurns`，偏好键 `turnsCap`；旧版强制 64 的值已忽略迁移）；设置页提供 `-16` / 数字输入 / `+16` 调整（范围 1–2048），保存或直接发送任务时生效并持久化 |
| 执行延时 | **默认 200 ms**（`AppSettings.actionDelayMs`，偏好键 `actionDelayMs`，设置页 `-100` / 数字输入 / `+100`，单位 1 ms，范围 0–10000），每次点击/滑动/按键执行完成后先等待该时长再截下一张图，避免截到过渡动画；`wait` 动作至少等待 `max(150, 该值)` ms |
| 控件树 | **手动开关 · 按需获取**（`AppSettings.uiTreeEnabled`，偏好键 `uiTreeEnabled`，默认开启；设置页显示「按需获取 / 已关闭」）。默认每轮不 dump；仅模型返回 `{"action":"ui_tree"}` 时下一轮附带精简树并记录 `[控件树] 第 N 步（按需）X/Y 节点 · 字节数 · 耗时 N ms（shell / 拉取 / 解析）`。真机实测 dumpLayout 约 1207 ms + 拉取 55 ms，因此不采用每轮附带；提示词要求仅在截图难以定位控件/文字时才请求。`inspect` 局部放大轮不附带树；获取失败静默回退纯截图 |
| 系统提示词 | 设置页提供**可编辑文本框**（`AppSettings.systemPrompt`，偏好键 `systemPrompt`），默认载入 `agent/Prompt.ets` 的 `SYSTEM_PROMPT`（已加入过渡/加载画面不要连续按 Back 的约束），可一键「恢复默认」；`GUIDE_PROMPT`（preview）与局部放大提示仍按需追加 |
| 截屏 | `snapshot_display -f /data/local/tmp/xxx.jpeg` + `hdc file recv`（内嵌宿主自动补官方 `remote -cwd` 参数）；`base64` shell 回传与 `uitest screenCap`（PNG）兜底；自动清理临时文件 |
| 输入通道 | uitest 优先、uinput 兜底，可切换「自动 / uitest / uinput」；`uitest` 与 `uinput` 两套指令与回执解析均保留。文本输入不改变 `input_text` 工具声明：非 ASCII（中文）或 >200 字符改用应用 `@kit.BasicServicesKit` 的 `pasteboard` 自写系统剪贴板，再经 HDC 注入 `Ctrl+V`（KEYCODE_CTRL 2072 + KEYCODE_V 2038），回执异常时回退 `KEYCODE_PASTE`(2622) / `uinput` Ctrl+V / 原 `uitest uiInput text`；纯 ASCII 短文本仍走逐字符注入，避免额外剪贴板副作用。日志会输出 `文本粘贴 · 剪贴板+Ctrl+V` 等调试行 |
| 后台与可见性 | 同时申请 `dataTransfer` + `location` 长时任务（`backgroundModes: ["dataTransfer","location","audioRecording"]`）：实际使用 **粗定位**（运行时申请 `ohos.permission.APPROXIMATELY_LOCATION`，持续定位上报 + 定时单次定位）并持续运行 **模拟下载**（`http.requestInStream` 循环下载丢弃，保持真实网络流量），每 3 分钟 `updateBackgroundRunning` 刷新进度；定位不可用时自动退回 `dataTransfer` + 模拟下载；聆听语音期间临时追加 `audioRecording` 模式。启动系统画中画小窗（`VIDEO_PLAY`，小窗预设、行动轨迹 + 最终输出）实时显示操作过程；自动最小化主界面到后台 |
| 语音输入 | 闪控球（`@kit.ArkUI` `floatingBall`，需 `ohos.permission.USE_FLOAT_BALL`，由本项目 DevEco 自动签名 profile 的 ACL 授予）与画中画语音窗（`PiPWindow` `VIDEO_CALL` 模板 + 麦克风控件）两种入口；离线 `zh-CN` 短语音识别；点一次开始（红色）、再点一次结束并自动发送（绿色「发送成功」约 3 秒 → 浅蓝色「执行中」）；执行中再次点按仅插队到当前任务，不新开会话 |
| 局域网服务 | 手机开放 `https://<本机私网IPv4>:48231/`（每次开启生成 RSA2048 自签名证书并显示 SHA-256 指纹）；复用 skydive-flash 的 `mobile.html` 与 `mobile-api.md` 协议（文案改为手机执行）；仅私网/回环来源、Host 必须等于监听 authority、Origin 必须同源；请求体上限 64 KiB；`request_id` 8..96 字节且最近 256 个去重 |

## 目录结构

```
ohos/
├─ AppScope/                         应用级配置与资源
├─ build-profile.json5               API 26 工程配置与签名配置
├─ entry/
│  ├─ build-profile.json5            externalNativeOptions（CMake，arm64-v8a）+ resOptions
│  ├─ libs/arm64-v8a/                内嵌 dsh-Go 原生库（libdsh_host/libnode/libdsh_flock/libdsh_require_builtin/libdsh_image_codec/libsqlite3，不入库，由 scripts/prepare-dsh-runtime.sh 恢复）
│  └─ src/main/
│     ├─ module.json5                权限 INTERNET / GET_NETWORK_INFO / KEEP_BACKGROUND_RUNNING / APPROXIMATELY_LOCATION / MICROPHONE / USE_FLOAT_BALL；extractNativeLibs/compressNativeLibs=true、libIsolation=false；backgroundModes dataTransfer + location + audioRecording；singleton
│     ├─ resources/rawfile/mobile.html  复用的 skydive-flash 局域网前端（仅把文案调整为手机执行）
│     ├─ resources/rawfile/dsh-runtime/runtime.zip  随包 dsh-Go 单归档运行时（75 MB，不入库，由 prepare 脚本恢复）
│     ├─ ets/
│     │  ├─ entryability/EntryAbility.ets  读取 Want 参数（skydive_lan / skydive_seconds / skydive_endpoint）
│     │  ├─ pages/Index.ets          UI：侧边栏（折叠/会话/新建会话/设置）+ 主聊天（消息/轨迹/最终回复/输入框与语音按钮）；会话持久化、局域网历史同步、PiP 轨迹、自动地址检测、自检、后台保活
│     │  ├─ net/
│     │  │  ├─ HttpWire.ets          纯 HTTP/1.1 解析/响应、UTF-8（严格校验）、私网/Host/Origin gate、响应安全头
│     │  │  ├─ LanHub.ets            任务状态机（phase/task_id/actions/history/notes，start/append/correct/pause/resume/stop/note/restore）
│     │  │  ├─ SelfSignedCert.ets    CryptoArchitectureKit 生成 RSA2048 密钥 + X.509 自签名证书（SAN=本机 IP）与 SHA-256 指纹
│     │  │  └─ LanServer.ets         TLSSocketServer 监听私网 IPv4:48231，/、/api/state、/api/command，request_id 去重
│     │  ├─ model/Types.ets          手机动作 Cmd / Decision / Receipt
│     │  ├─ agent/
│     │  │  ├─ Prompt.ets            HarmonyOS 触屏版系统提示词（手机动作 JSON 契约 + ui_tree / web 工具引导）
│     │  │  ├─ Actions.ets           手机动作解析校验（tap/double_tap/long_press/swipe/press_key/input_text…）
│     │  │  ├─ Keys.ets              keyCode 映射（back=系统返回 2，backspace=2055）
│     │  │  ├─ FlashStream.ets       SSE/JSON 流式解析（stream.rs 逐项对齐）
│     │  │  ├─ FlashClient.ets       DeepSeek 流式客户端（requestInStream + webSearch/webFetch）
│     │  │  ├─ WebTools.ets          DeepSeek Search/Fetch 结果裁剪与格式化（纯逻辑）
│     │  │  ├─ Image.ets / Zoom.ets  RGB 图像、采样、局部放大
│     │  │  ├─ Fence.ets             Picture 帧数据（不再用于丢弃/围栏否决）
│     │  │  ├─ RunBook.ets           历史/里程碑/错误反馈（无重放、卡点、暂扣、重规划上限）
│     │  │  ├─ AgentLoop.ets         不打断的截屏→决策→执行→回执循环（含语音插队补充注入）
│     │  │  └─ DshLoop.ets           DSH 模式：内嵌引擎会话/提示/跟随事件流→轨迹与最终回复
│     │  ├─ dsh/
│     │  │  ├─ DshEngine.ets         首次解压校验 runtime.zip、动态加载 libdsh_host.so 启动/轮询内嵌引擎
│     │  │  ├─ DshClient.ets         回环 HTTP 登录/RPC 信封 + /api/remote.mux WebSocket 多路流
│     │  │  ├─ DshProtocol.ets       RPC/mux/$events/follow 帧解析与回合状态归并（纯逻辑，宿主机可测）
│     │  │  ├─ RuntimeCore.ets       运行时清单校验/安装器/日志（移植自 dsh-Go）
│     │  │  ├─ RuntimeZip.ets        runtime.zip 索引解析
│     │  │  ├─ OhosRuntimeArchive.ets  从 rawfile 流式解压成员并校验长度/CRC
│     │  │  ├─ OhosRuntimeStorage.ets  应用沙箱文件存储与落盘
│     │  │  └─ RuntimePaths.ets      guest/dshHome/workspace/outputs/linux 目录布局
│     │  ├─ control/
│     │  │  ├─ HdcSession.ets        内嵌 HDC 会话（tconn/shell/fileRecv/本机 IPv4）
│     │  │  ├─ HdcText.ets           端点校验、shell 引号、Base64 解码
│     │  │  ├─ Uitest.ets            uitest uiInput 指令构造与回执解析（含 dumpLayout 命令）
│     │  │  ├─ UiTree.ets            dumpLayout JSON 解析/裁剪/坐标映射/脱敏/序列化（纯逻辑）
│     │  │  ├─ Uinput.ets            uinput -T/-K/-M 指令与回执解析
│     │  │  ├─ Focus.ets             hidumper 焦点窗口解析
│     │  │  ├─ ImageTools.ets        Image Kit 解码/缩放/JPEG
│     │  │  └─ OhosDevice.ets        截屏、坐标映射、手机动作执行与回执
│     │  ├─ voice/
│     │  │  ├─ SpeechInput.ets       离线语音识别（短语音段落自动续接/累积，仅再次点按结束）
│     │  │  ├─ FlashBall.ets         闪控球入口（颜色/标题随监听/发送成功/执行中变化）
│     │  │  └─ VoicePip.ets          画中画语音入口（VIDEO_CALL 麦克风控件 + 边框状态）
│     │  └─ util/                    SettingsStore / RunLog / SelfTest / PipOverlay / BackgroundKeeper（长时任务 + 粗定位 + 模拟下载 + 聆听录音模式）
│     └─ cpp/
│        ├─ CMakeLists.txt           构建 libskydive_hdc.so
│        ├─ app/                     NAPI 桥、内嵌 HDC 入口（含 remote -cwd）、OHOS 加密认证
│        └─ third_party/             官方 hdc（源码）+ securec + libusb/lz4 桩
├─ docs/                             架构、官方文档依据、真机验收清单
├─ native-patches/                   对官方 HDC 源码的最小补丁记录
├─ scripts/                          build.ps1（构建/可选安装）、host-logic-test.sh、prepare-dsh-runtime.sh（从 dsh-Go HAP 提取内嵌运行时资产）
└─ tests/host/                       Node 宿主机逻辑测试（23 组）
```

## 构建与测试

```powershell
cd ohos
# 首次：从 dsh-Go 的已签名 HAP 提取内嵌运行时资产（约 157 MB，不入库）
bash scripts/prepare-dsh-runtime.sh <path-to-dsh-go-signed.hap>
.\scripts\build.ps1
# 安装到无线调试目标：
.\scripts\build.ps1 -Install -Target <手机IP>:<无线调试端口>
```

> 仓库不包含任何签名证书、profile 或密码（`build-profile.json5` 已加入 `.gitignore`，本地签名配置不会提交）。首次克隆后请先复制模板 `build-profile.example.json5` 为 `build-profile.json5`，再用 DevEco Studio 打开工程，通过 `Project Structure → Signing Configs` 使用你自己的华为账号自动签名；未配置签名时 `build.ps1` 只产出未签名 HAP。

宿主机逻辑测试（无需手机）：

```bash
bash scripts/host-logic-test.sh
```

覆盖：按键映射、手机动作校验与拒绝 Windows 动作、坐标/时长边界、Delete 拦截、脚本/控制字符拦截、
Base64 解码、端点/引号、回执解析、放大映射、模型尺寸、焦点解析，简化后的不打断 loop（成功、失败反馈、
格式错误反馈、重复动作照常执行、swipe、wait、取消、preview、瞬态重试、协作式暂停、语音插队补充注入），以及局域网 Hub 状态机
（start/append/correct/pause/resume/stop/note/restore、409 错误、历史/笔记/回执）、HTTP 传输层/访问校验规则、局域网历史对外部/语音会话的镜像同步、可配置动作延时与可编辑系统提示词传递、文本粘贴路由（非 ASCII/长文本走自建剪贴板+Ctrl+V，纯 ASCII 短文本走 keycode），以及控件树（dumpLayout JSON 裁剪/坐标映射/脱敏/数字 id 过滤/节点上限、按需 `ui_tree` 请求后下一轮附带且默认不 dump、关闭开关时忽略请求且不拉取）、web_search/web_fetch 解码与结果格式化、Skydive 联网流程与思考深度传递、内嵌 DSH 协议（RPC 信封、mux 帧、`$events` 宿主事件、`session/follow` 快照/增量事件/流式文本归并与 turn/end 处理）。

## 手机动作 → 设备指令映射

| 模型动作（JSON） | uitest（自动优先） | uinput（兜底/强制） |
| --- | --- | --- |
| `{"action":"tap","x":x,"y":y}` | `uitest uiInput click x y` | `uinput -T -c x y` |
| `{"action":"double_tap","x":x,"y":y}` | `uitest uiInput doubleClick x y` | `uinput -T -c x y -i 120 -c x y` |
| `{"action":"long_press","x":x,"y":y}` | `uitest uiInput longClick x y` | `uinput -T -d x y -i 650 -u x y` |
| `{"action":"swipe","from_x":..,"from_y":..,"to_x":..,"to_y":..,"duration_ms":..}` | `uitest uiInput swipe x1 y1 x2 y2 <速度>` | `uinput -T -m x1 y1 x2 y2 -k 0 <ms>` |
| `{"action":"press_key","key":"back"}` | `uitest uiInput keyEvent <keyCode>` | `uinput -K -d <keyCode> -i 60 -u <keyCode>` |
| `{"action":"input_text","text":"..."}` | 纯 ASCII ≤200 字符：`uitest uiInput text '<文字>'`（逐字符按键注入）；**非 ASCII 或长文本：应用内经 Pasteboard API 写入系统剪贴板 + `uitest uiInput keyEvent 2072 2038`（Ctrl+V），回执失败时依次回退 PASTE 键 2622 / `uinput` Ctrl+V 组合** | `uinput -K -t '<ASCII>'`（仅 ASCII ≤2000）；非 ASCII 在 uinput 通道下也走上述剪贴板粘贴路径 |
| `{"action":"ui_tree"}` | 本地处理：请求下一轮附带精简控件树（仅开关开启时有效；提示词要求只在截图难以定位控件/文字时使用） | 同左 |
| `inspect` / `progress` / `wait` / `ask` / `finish` | 本地处理（局部放大 / 记录 / 稍后重截屏 / 提问 / 结束） | 同左 |

坐标：截屏缩放到短边 720 px 的模型空间（实测 1224×2776 → 720×1634），执行前按 `round(模型坐标 × 物理边长 / 模型边长)` 映射并夹取到 `[1, 边长-1]`。

## 不打断的操作循环（当前行为）

- 每轮：直接截取一张最新屏幕 → 请求 DeepSeek Flash → 校验单个手机动作 JSON → **立即执行** → 回执记入历史并反馈给下一轮模型。
- **没有**切窗/推理期取消、画面变化丢弃、等待画面稳定/观察预算、新帧围栏校验、重复点击/点击停滞拦截、启动暂扣、3 次重规划上限。
- 动作格式错误或执行失败只作为 `last_action_error` 反馈给下一步模型，不打断任务；安全策略（Delete/Del、脚本/命令前缀拦截）保留。
- 只有：用户点「停止」、模型 `ask`/`finish`、真实致命错误（如网络持续失败）或达到设置的行动轮次上限（默认 512 轮，可调 1–2048）才停止。

## 局域网服务（电脑输入 · 手机执行）

界面第 4 张卡片「开启局域网服务」在手机 Wi-Fi 私网 IPv4 上监听 `https://<ip>:48231/`，显示访问地址与本次证书的 SHA-256 指纹。协议与流程沿用 skydive-flash 的 `client/docs/mobile-api.md` / `client/src/desktop/lan.rs`，方向反转为电脑下发、手机执行：

- 电脑浏览器打开 `https://<手机IP>:48231/`（首次信任自签名证书并核对手机显示的指纹）；页面即 `entry/src/main/resources/rawfile/mobile.html`（复用上游 `client/src/desktop/mobile.html`，仅把界面文案从“电脑/桌面”调整为“手机”执行语义）；网页同源调用 `GET /api/state`、`POST /api/command`。
- 支持动作：`start` / `append` / `correct` / `pause` / `resume` / `stop` / `note` / `restore` / `clear_ink`；`approve` / `deny` / `codex` / `cancel_codex` 在手机端按业务错误返回 409（不提供官方确认与后台协助）；`engine` 仅 `start` 可选且仅支持 `flash`，`start` 自动去掉移动端页面附加的 `/desktop ` 前缀，`/codex ` 前缀拒绝。
- 访问校验与桌面版一致：仅私网/回环 IPv4 来源；`Host` 必须等于 `<ip>:48231`；`Origin`（若有）必须为 `https://<ip>:48231`；所有响应带 `Cache-Control: no-store`、CSP、`nosniff`、`no-referrer`；请求体 ≤ 64 KiB；`Content-Type` 必须为 `application/json`（否则 415）；非 UTF-8 请求体 400；`request_id` 8..96 字节，最近 256 个全局去重（重复 409「此消息已提交」）；错误码 400/403/404/405/409/413/415/503。
- 统一会话协议（`SessionBridge`）：`LanHub` 不再维护独立的 LAN 任务状态机，而是把每条命令路由到手机端共享会话控制器，`GET /api/state` 直接由当前会话实时生成：`revision`（随状态/轨迹/操作推进递增）、`phase`（由当前会话/运行状态映射为 Idle/Running/Paused/Waiting/Stopping/Completed/Failed）、`mode=Desktop`、`task`（会话累积指令，含 `用户补充或回答` / `用户纠偏：…` 分段）、`status`（当前步骤或最终结果/问题）、`engine=flash`、`skydive_available=false`、`skydive_confirm=null`、`task_id`（会话 `hubId`，同一对话追加消息保持不变）、`delegated_job=null`、`actions[{label,ok,elapsed_ms}]`（当前运行轨迹中的操作，最多 64 兼容字段）、`desktop_preview=null`、`timing`（最近一次模型计时）、`history`（最多 12 条会话，最新在前，含 `state` 中文状态、`result`、`notes` 与 `messages[]` 完整消息及 `turns[]` 轨迹）、`notes`（最多 64）、`codex=[]`、`messages[]`（当前会话全部消息：user / agent trace / result / info / error，trace 带 `turns[]` 完整轨迹）。
- 执行语义：网页和 app 共用同一当前会话。`start` 新建会话并开始任务（去 `/desktop `、拒 `/codex `）；`append`/`correct` 若任务正在执行（Running/Paused）则**直接加入补充队列**，在下一轮以 `用户补充或回答` / `用户纠偏：以下要求取代与之冲突的旧目标` 并入当前任务提示（不取消、不暂停、不重启循环，也不切换控制方）；若当前空闲/已完成/等待回复/失败，则在同一会话上下文继续（追加消息并启动下一回合）。`pause`/`resume` 控制同一运行在轮次/动作边界协作暂停（app 与网页状态同步）；`stop` 取消当前运行并标记会话已停止；`restore` 语义改为**无缝打开历史会话**（切换 `activeSessionId`，不进入 Paused、不新建 `task_id`，可直接继续发消息）；`note` 写入当前会话任务笔记；`approve`/`deny`/`codex`/`cancel_codex` 仍按 409 拒绝；未连接 HDC 或未填 API Key 时返回 409 说明。
- 网页渲染（`rawfile/mobile.html`）：当前对话与历史记录都基于 `messages[]` 渲染（用户气泡 / Skydive 轨迹卡 / 结果回复）；每个 trace 消息的 `turns[]` 逐轮渲染为默认折叠的 `<details>`（摘要显示 `第 N 轮 · 类型 · 动作 · 成功/失败 · 耗时`，展开显示第几次执行/时间/详情），展开状态在轮询刷新间保持；侧边栏「最近任务」点击或历史卡片「打开对话」都调用 `restore` 无缝打开该对话，页面直接进入可继续输入的对话视图，帮助文案同步更新。
- 自动化 / 后续语音或小艺接入触发：`hdc shell aa start -a EntryAbility -b com.skydive.ohos --pb skydive_lan true --pi skydive_seconds 300 --ps skydive_endpoint 192.168.1.20:41049`（冷启动自动连接 HDC、开启局域网服务并在指定秒数后关闭；`onNewWant` 也会识别 `skydive_lan`）；另保留 `files/run_lan` 文件触发。
- 仅限可信局域网测试：任何能访问该地址的设备都能查看/继续当前对话并操作手机；关闭服务不影响已经在执行的任务。

## 语音输入（闪控球 / 画中画，再点一次结束并自动发送）

界面第 3 张卡片提供两种语音入口（可同时开启，共用同一语音会话）：**闪控球**（系统悬浮球，`voice/FlashBall.ets`）与**画中画语音窗**（`voice/VoicePip.ets`，`VIDEO_CALL` 模板 + 系统麦克风控件）。

- **操作流程**：点入口一次开始聆听（入口红色，标注「正在聆听」）；再点一次结束 → 识别文本回填「任务」输入框 → **自动发送并启动任务**。发送成功后入口/状态按钮**先变绿约 3 秒并标注「发送成功」**，随后变成**浅蓝色并标注「执行中」**（同步显示当前步骤）；画中画自定义 UI 的边框、胶囊标签与闪控球颜色/标题保持一致。
- **执行中插队**：任务处于「执行中」时再次点入口输入，结束后**只插队到当前任务**（绿色「插队成功」约 3 秒后回到浅蓝「执行中」），不会新开任务或会话；会话中同时追加一条「语音插队」消息并更新会话任务上下文，聊天区与 PiP 轨迹都会显示。实现上 `runTask` 新增可选 `takeSupplement` 回调，每轮截屏后、请求模型前取出待处理补充，把 `用户补充或回答\n<文本>` 追加到当前任务提示并写入任务笔记；循环不重启、历史不丢。若语音输入在局域网任务执行中触发，则仅回填任务框（局域网任务由电脑侧 `append`/`correct` 管理）。
- **会话上下文与历史**：会话列表与消息（含结构化行动轨迹 `turns`）持久化到 `files/sessions.json`（最多 30 个会话、每会话 200 条消息）。同一会话里完成后再次发送会以 `用户补充或回答` 追加到该会话任务上下文并携带上次结果摘要/笔记继续；侧边栏「＋ 开始新会话」创建全新上下文。开启局域网服务时无需额外镜像：`SessionBridge.snapshotState()` 每次直接由当前会话与历史会话生成 `/api/state`（含 `messages[]` 与轨迹），网页看到的当前对话、可用指令和历史记录与 app 完全一致。
- **仅再次点按才结束**：鸿蒙离线短语音引擎在静音 VAD 后会自动结束当前段落（`isLast`/`onComplete`）。`SpeechInput` 因此会累积已识别段落并在约 80 ms 后透明开启新段落继续识别（单段 50 秒自动轮换，规避 60 秒上限），期间入口保持「正在聆听」并持续回填累积文本；只有用户再次点按（或识别出错）才真正结束并回调最终文本。识别出错时会保留已识别文本。
- **自动发送失败**：若未连接本机无线调试、未填写 API Key 或任务为空，则提示「发送失败：原因」，识别内容保留在任务框，不丢失。
- **与任务画中画的关系**：系统同一时间只允许一个画中画窗口。开启画中画语音入口时，任务开始后**保留语音画中画**作为入口与进度显示（`执行中 · 点麦克风可语音插队`），不再另开任务预览画中画；未开启画中画语音时仍使用 `PipOverlay` 任务预览画中画。闪控球可同时在后台悬浮显示颜色/步骤。
- **权限与签名**：`module.json5` 声明 `ohos.permission.MICROPHONE`（user_grant，首次使用弹窗授权）与 `ohos.permission.USE_FLOAT_BALL`（system_grant / system_basic，**必须由本项目自己的 DevEco Studio 自动签名 profile 的 `allowed-acls` 授予**，不能复用其他项目/应用的签名）；`backgroundModes` 增加 `audioRecording`，聆听期间通过 `BackgroundKeeper.setAudioRecording(true)` 临时追加该模式，结束后移除并回到 `dataTransfer`(+`location`)。重新签名或卸载重装后，本地保存的 API Key/端点/权限授权需要重新填写或授予。

## 操作过程可见方案（可选方案说明）

已实现：**系统画中画（PiP）小窗**（`util/PipOverlay.ets` + 页面内隐藏 1×1 `XComponent` 表面）。任务期间 PiP 小窗悬浮在其他应用上方，采用系统**小窗预设**（`defaultWindowSizeType: 1`）与紧凑布局以尽量少占屏幕，实时显示当前步骤与最近动作轨迹（✓/✗ + 耗时）；任务结束/停止/等待回复/出错后显示最终输出约 12 秒再自动关闭。主界面自动退到后台，由长时任务保活。

> 关于「截屏瞬间隐藏画中画」：HarmonyOS 基于安全考虑**禁止应用在后台调用 `startPiP()` 重新拉起画中画**（错误码 1300013），因此无法在每轮截屏前 `stopPiP()` 再恢复；当前改为小窗尺寸 + 紧凑内容减少遮挡（系统支持把 PiP 拖到屏幕边缘自动隐藏）。（开启画中画语音入口时任务期间保留的是语音画中画，其自定义 UI 同样在小窗内显示执行中状态/最近动作与最终输出。）

后台保活增强（`util/BackgroundKeeper.ets`，DataTransfer 低速/未更新进度与 Location 未实际使用都会被系统挂起，因此两种业务都真实运行）：

- **组合长时任务**：`startBackgroundRunning(ctx, ['dataTransfer', 'location'], wantAgent)`。首次开启时通过 `abilityAccessCtrl.requestPermissionsFromUser` 申请 `ohos.permission.APPROXIMATELY_LOCATION`（模糊定位，弹窗授权）；未授权、系统定位开关关闭或组合申请被拒时自动退回 `['dataTransfer']`。
- **粗定位**：`geoLocationManager.on('locationChange', { interval: 3, locationScenario: DAILY_LIFE_SERVICE }, cb)` 持续订阅模糊定位，并每 20 秒调用一次 `getCurrentLocation()`；定位回调只记录首次精度日志，不保存/上报位置。
- **模拟下载**：保活期间循环 `http.requestInStream` 下载 `https://speed.cloudflare.com/__down?bytes=65536`（失败自动轮换 W3C 测试 PDF、华为云镜像，失败退避 8 秒），收到数据即丢弃；每轮完成后间隔 2 秒再来，使 dataTransfer 长时任务持续有真实网络流量，避免低速挂起。
- **进度刷新与取证**：每 3 分钟调用 `updateBackgroundRunning(ctx, modes)` 刷新 DATA_TRANSFER 进度；监听 `continuousTaskCancel` / `continuousTaskSuspend`，把系统取消/挂起原因写入运行日志。
- 首次启用会弹出模糊定位权限请求，请点「允许」；定位模式还需系统「位置信息」开关打开。

其他可选方案与限制：
1. **实况窗（Live View Kit / 系统实况窗）**：最贴近“挂一个实况窗”，可显示状态栏胶囊与通知/锁屏卡片；但需在 AGC 为应用申请对应场景的实况窗权益（`isLiveViewEnabled`/`startLiveView` 会校验权益，未开通返回 1003500005），且本地通知的 `LIVE_VIEW` 类型只允许系统代理创建。
2. **全局悬浮窗（`window.createWindow(TYPE_FLOAT)` / 闪控窗 `floatView`）**：系统级悬浮窗，但需要 `SYSTEM_FLOAT_WINDOW` 或 `FLOAT_VIEW`（system_basic 且需 ACL/AGC 审批/场景白名单），普通签名应用无法使用。
3. **普通通知/横幅**：可发布并更新通知，但仅在通知栏/下拉面板可见，不能在其他应用上方持续显示。
4. **系统小窗/分屏**：可由用户手动把本应用挂成小窗，但会遮挡截屏内容且无法自动进入。

如后续能提供实况窗权益或将应用升级为具备 ACL 的系统级签名，可在现有 `PipOverlay` 接口上替换为实况窗/悬浮窗实现。

## 已知限制

- 语音识别仅支持离线 `zh-CN` 短语音模型（`recognizerMode: short`），每段 60 秒上限由 `SpeechInput` 在 50 秒自动轮换段落规避；识别文本为单行中文（英文/数字之间自动补空格）。
- 闪控球依赖 `ohos.permission.USE_FLOAT_BALL`（ACL）且系统闪控球开关可用；画中画语音与任务预览画中画互斥（只保留语音入口）；语音聆听期间其他应用占用麦克风可能导致采集失败并结束本次聆听。
- 任务执行中语音插队以轮次为粒度：补充文本在下一轮模型请求时生效；若任务恰在此时结束，补充内容会保留在会话上下文并记录日志而不会自动续跑。
- 无线调试端口自动获取依赖应用能读取 `/proc/net/tcp(6)`（读取失败时自动退回仅填 IPv4，需要手动补端口）；主聊天内手动「发送」在任务执行中禁用，执行中仅支持语音插队。新会话/切换会话在任务执行中禁止。
- 画中画小窗依赖系统「设置 → 系统 → 多窗 → 画中画」开启；若不可用会记录“画中画预览不可用”并退化为后台保活通知。
- 后台保活依赖系统长时任务：需授予模糊定位权限且打开系统位置开关才能同时使用 location 模式；模拟下载每轮 64 KiB 会消耗少量网络流量与电量；用户从最近任务划掉应用或移除长时任务通知会结束后台执行。
- 当前调试签名未声明 `ohos.permission.LOCATION_IN_BACKGROUND`（该权限需用户在系统设置中单独授予）；若后台定位更新被系统限制，仍会保留 dataTransfer + 模拟下载。
- 手机无线调试端口无公开系统 API，需手动补全；首次连接需在系统弹窗点“信任/始终信任”。
- 执行期间请保持屏幕解锁常亮（建议临时延长自动锁屏时间），锁屏后自动化无法解锁继续。
- 文本输入按手机单行约束拒绝换行/制表符/控制字符（可修复错误），其余长度（3000 字）、脚本/命令前缀拦截与 skydive `guard::check_input` 一致。
- **链路延迟基线（真机 1224×2776 实测）**：`snapshot_display` 全分辨率约 790 ms/帧（JPEG 134 KB），指定 `-w 720 -h 1634` 约 640 ms/帧（59 KB）；`file recv` 约 55 ms；`uitest dumpLayout` 约 1207 ms（104 KB）。每步还包含模型首字与决策耗时（`AgentLoop` 通过 `[计时]` 落盘），因此单步端到端通常在秒级；后续优化方向为直接用 `snapshot_display -w 720 -h 1634` 减少截屏与编码开销、截图与模型请求流水线化。
- DSH 模式：首次使用需解压校验约 75 MB 的 `runtime.zip`（约 1 分钟，期间请保持应用在前台或后台保活生效）；一个应用进程只能启动一次 Node 引擎（引擎异常退出后需重开应用）；引擎只监听 `127.0.0.1` 随机端口并强制启动 token 鉴权，不对外暴露；引擎内置 `mcp__phone__*` 手机工具在 Skydive 内未接通原生手机桥，AGENTS.md 已指示模型不要调用；DSH 模式暂不支持暂停（可停止），补充以 `steer` 注入当前回合；`thinkingEffort` 通过 `session/selectModel.reasoningEffort` 传递（引擎不支持时退回默认思考深度）。
- 内嵌 dsh-Go 运行时资产（原生库与 `runtime.zip`）**不纳入 git**，需用 `scripts/prepare-dsh-runtime.sh` 从 dsh-Go 的已签名 HAP 恢复；因此构建出的 HAP 约 110 MB（安装后解压约 190 MB+ 运行时文件）。dsh-Go 主体以 **AGPL-3.0** 发布，若对外分发内嵌了其运行时的 HAP，请自行评估并履行 AGPL-3.0 的源码提供等义务（见 `THIRD-PARTY-NOTICES.md`）。

## 许可与来源

本项目原创代码与文档以 **MIT + No Capture License (MITNC-1.1)** 发布（source-available，非 OSI 开源；`NC` 指 No Capture —— 禁止以抓取公开知识后封锁公众研究/只对少数人开放前沿能力的方式使用，普通个人与商业使用、修改、分发、转售均不受限）。完整条款见根目录 [`LICENSE`](LICENSE)，版权人 `Copyright (c) 2026 KaedeharaKazuha1029`。

第三方组件保留各自原有许可，详见 [`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md)：

- `entry/src/main/cpp/third_party/hdc`：OpenHarmony `developtools_hdc`（Apache-2.0，commit `fb114f4e`），补丁见 `native-patches/hdc-ohos-embed.patch`，许可文件见该目录 `LICENSE`。
- `entry/src/main/cpp/third_party/securec`：OpenHarmony `third_party_bounds_checking_function`（MulanPSL-2.0），许可文件见该目录 `LICENSE`。
- Agent loop 与提示词结构、局域网网页 `mobile.html` 参考/移植自上游 skydive-flash 及其基础 Freefall v0.13.1（MIT，Copyright (c) 2026 Ivan Malison）。
- **内嵌 DSH 引擎**：`entry/libs/arm64-v8a/` 下的 `libdsh_host.so`、`libnode.so`、`libdsh_flock.so`、`libdsh_require_builtin.so`、`libdsh_image_codec.so`、`libsqlite3.so` 与 `entry/src/main/resources/rawfile/dsh-runtime/runtime.zip` 来自 **dsh-Go**（https://github.com/ccch1mneyyy/dsh-Go，HarmonyOS 版 v2.3.0，AGPL-3.0）；`entry/src/main/ets/dsh/RuntimeCore.ets`、`RuntimeZip.ets`、`OhosRuntimeArchive.ets`、`OhosRuntimeStorage.ets`、`RuntimePaths.ets` 移植/裁剪自 dsh-Go 的 `app/ohos/entry/src/main/ets/runtime/`（AGPL-3.0）。上述资产不在本仓库内分发，由 `scripts/prepare-dsh-runtime.sh` 从 dsh-Go 的 HAP 恢复；如对外分发含这些文件的 HAP，需遵守 AGPL-3.0。
- 鸿蒙官方文档依据见 [`docs/harmonyos-official-references.md`](docs/harmonyos-official-references.md)。
