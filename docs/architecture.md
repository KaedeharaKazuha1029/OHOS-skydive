# 架构说明 · Skydive OHOS（端侧代理 + 内嵌 HDC 操控层）

## 1. 目标与边界

- **端侧运行**：全部逻辑运行在 HarmonyOS 手机上的单个 Stage 应用进程内（ArkTS + native C++），不依赖电脑或另一台设备。
- **操控层用 HDC 调试通道**：应用内嵌 OpenHarmony 官方 HDC 宿主（`developtools_hdc`，Apache-2.0），以 `hdc tconn <本机 IP:端口>` 接入手机自身无线调试守护进程，再通过 `hdc shell` / `hdc file recv` 执行 `uitest`、`uinput`、`snapshot_display`、`hidumper`。
- **手机原生操作 API**：模型动作按 OHOS 触屏逻辑设计（`tap`/`double_tap`/`long_press`/`swipe`/`press_key`/`input_text`），不照搬 Windows 的鼠标按键、滚轮、修饰键点击与快捷键组合。
- **不打断的操作循环**：去掉丢弃决策、等待窗口稳定、新帧围栏否决、重复/停滞拦截、启动暂扣、重规划上限；每轮直接截屏→决策→执行→回执。
- **操作过程可见**：系统画中画（PiP）小窗实时显示当前步骤/动作/回执；`DATA_TRANSFER` 长时任务保活后台执行。

## 2. 总体数据流

```
┌──────────────────────────── HarmonyOS 应用进程 (com.skydive.ohos) ────────────────────────────┐
│  pages/Index.ets (UI / 自动分辨率 / 后台保活 / PiP)                                            │
│      ▼                                                                                       │
│  agent/AgentLoop.ets  ◄── FlashClient.ets (Network Kit requestInStream → api.deepseek.com)    │
│      │  Decision / 手机动作 Cmd（模型空间坐标）                                                 │
│      ▼                                                                                       │
│  control/OhosDevice.ets  ──► ImageTools (Image Kit 解码/缩放/JPEG)                             │
│      │  截屏 / 手机动作执行 / 焦点                                                            │
│      ▼                                                                                       │
│  control/HdcSession.ets ──► libskydive_hdc.so (NAPI)                                         │
│                                 │ 官方 HDC host：TCP 回环控制端口 127.0.0.1:18710            │
│                                 │ HdcClient → HdcServer → 设备会话（RSA-PSS 认证/通道）        │
│                                 ▼                                                            │
│                        hdc tconn 本机无线调试端点                                             │
└─────────────────────────────────────┬────────────────────────────────────────────────────────┘
                                      ▼ TCP（本机）
                          手机 hdcd（系统守护进程，无线调试）
                                      ▲ hdc shell / file recv
                    ┌─────────────────┼──────────────────────┐
                    ▼                 ▼                      ▼
            snapshot_display     uitest uiInput ...      uinput -T/-K/-M ...
            uitest screenCap     uitest --version        uinput -?
            hidumper -s WindowManagerService ...
```

## 3. 内嵌 HDC 宿主（native）

`entry/src/main/cpp/CMakeLists.txt` 把官方 `developtools_hdc` 的 `src/common` 与 `src/host` 编译为 `libskydive_hdc.so`（arm64-v8a，OHOS NDK clang，`HDC_HOST` + `HARMONY_PROJECT` + `HOST_OHOS` + `HDC_OHOS_EMBED`）。

| 组成 | 说明 |
| --- | --- |
| `app/hdc_embed.cpp` | `Start(homeDir, port)`：设置 `HOME/TMPDIR` 到应用沙箱、`g_isBackgroundServer=true`、`SetIsServerFlag(true)`，启动 `HdcServer(true)` 线程监听回环控制端口；`Exec(connectKey, command)`：官方 `HdcClient` 执行一条 CLI 命令，重定向 stdout/stderr 到 `hdc_exec.out`。对 `file send/file recv/install/sideload` 复刻官方 `AppendCwdWhenTransfer()` 插入 ` remote -cwd "<filesDir>/"`（`__OHOS__` 下 `IsServerTransfer` 依赖 `remote` 标记，缺失会报 `[E005200] Unsupport file command`）。 |
| `app/napi_init.cpp` | NAPI 模块 `skydive_hdc`：`start(homeDir, port)`、`exec(connectKey, command, cb)`（threadsafe function）、`ready()`；字符串转换按 UTF-8 字节长度 +1 分配避免越界。 |
| `app/ohos_auth.cpp` | OHOS CryptoArchitectureKit 实现 RSA-3072 密钥、PEM/SPKI 公钥、`RSA|PSS|SHA512|MGF1_SHA512` 签名 + Base64，替代 OpenSSL。 |
| `third_party/hdc` | 官方源码（commit `fb114f4e`），补丁见 `native-patches/hdc-ohos-embed.patch`：屏蔽 OpenSSL 头、Base64 改 OHOS 实现、补 UV 常量、`HDC_OHOS_EMBED` 下跳过系统 UDS、新增 `ohos_compat.h`/`ohos_base64.cpp`；未链接 OpenSSL 认证与 `host/main.cpp`。 |
| 桩与 securec | `libusb_stub`/`lz4_stub` 仅保证链接；`securec` 提供 `*_s` 安全函数。 |

## 4. 控制层（ArkTS）

### 4.1 HdcSession
- `init(filesDir, port)` 调 native `start`。
- `getLocalIpv4()`：NetworkKit 读取本机非回环 IPv4（优先 wlan/wifi），UI 自动回填。
- `connect(endpoint)`：IPv4:端口校验 → 本机网卡校验 → `rawExec('', 'tconn ip:port', 60000)`（等待用户点系统信任弹窗）→ 输出含 `Connect OK` / `Target is connected` 视为成功。
- `shell(remote)` → `hdc -t <endpoint> shell <cmd>`（`shell ` 之后内容原样交给设备 `sh -c`，不额外包引号）；`fileRecv(remote, local)` → `file recv <remote> <local>`。
- ArkTS Promise 队列串行化 + 超时；native 互斥锁保证 stdout 捕获不并发污染。

### 4.2 截屏与观察
`OhosDevice.capture()`：
1. 一条 shell 命令：`rm -f <历史临时截图>; snapshot_display -f /data/local/tmp/skydive_cap_<tag>_<n>.jpeg; hidumper -s WindowManagerService -a '-a'`。
2. 回传：优先 `hdc file recv`（`FileTransfer finish` 且本地非空）；失败用 `hdc shell "base64 <remote>"` → `decodeBase64()` 写本地；然后 `ImageTools.decodeScreenshot`（Image Kit `createImageSource` → 物理尺寸 → `createPixelMap(desiredSize=模型尺寸, RGBA_8888)` → 实际尺寸校验 → `readPixelsToBuffer` → RGB24 → `packToData(jpeg, 80)`）。
3. 模型尺寸：短边固定 720，偶数对齐（实测 1224×2776 → 720×1634）；屏幕物理分辨率由 `display.getDefaultDisplaySync()` 自动获取并展示。
4. 焦点解析：`Focus window: <WinId>` 严格 `startsWith`，窗口表匹配 `tokens[3]==focusId` 且 `tokens[1]/[2]` 为数字；锁屏标记 `lock`。
5. `snapshot_display` 失败回退 `uitest screenCap -p /data/local/tmp/xxx.png`（`ScreenCap saved to ...`），同样双回传与解码。
6. 本地截图解码后即删；远端路径在下次捕获开始与任务结束时清理。
7. 控件树观察（手动开关 `AppSettings.uiTreeEnabled` / `RunOptions.uiTreeEnabled`，默认开启；**按需获取**）：真机实测 `uitest dumpLayout -p` 单次 1207 ms、输出 104060 字节、`file recv` 55 ms，远超 50 ms 目标，因此默认每轮不拉取；仅当模型返回 `{"action":"ui_tree"}` 时，下一轮截屏后 `OhosDevice.captureUiTree(pic)` 执行 `rm -f <remote>; uitest dumpLayout -p /data/local/tmp/skydive_tree_<tag>.json`，用同套 `tryPull`（`file recv` → base64 兜底）拉回并用 `util.TextDecoder` 读取；`parseUiTree(raw, deviceW, deviceH, modelW, modelH, 48)`（`control/UiTree.ets`，纯逻辑）遍历 `{attributes, children}` 树，跳过不可见节点、无文本/id/交互且非滚动的装饰节点、`bundleName == com.skydive.ohos` 的本应用浮层窗口，按 `type|text|desc|bounds` 去重，过滤纯数字的 `description`/`accessibilityId` 内部 id 噪声；`bounds`（物理像素 `[x1,y1][x2,y2]`）与中心点按 `round(坐标 × 模型尺寸 / 物理尺寸)` 映射到本次模型截图像素空间；密码类节点（`password`/`privacySensitive`/类型含 password/secure）文本脱敏为 `••••`；有意义节点按可点击/可编辑/可滚动/有文字/id/焦点等优先级保留前 48 个（按原 DFS 顺序重新编号），序列化为编号行（`N. Type "text" [desc="..."] [id="..."] center=(x,y) [box=(x1,y1,x2,y2) 仅 scrollable] [clickable/long-clickable/scrollable/editable/checked/selected/focused/disabled/password]`），总长上限 6000 字符；任何失败以 `note` 返回、不抛出。AgentLoop 记录 `[控件树] 第 N 步（按需）X/Y 节点 · 字节 · 耗时 ms（shell/拉取/解析）`（只记数量与耗时，不记文本）。`zoom` 轮次不附带（局部放大图坐标不同）；关闭开关时忽略 `ui_tree` 请求、不拉取不附加树与提示。

### 4.3 手机动作执行（uitest 与 uinput 双通道）

- `tap` → `uitest uiInput click` / `uinput -T -c`
- `double_tap` → `doubleClick` / `uinput -T -c x y -i 120 -c x y`
- `long_press` → `longClick` / `uinput -T -d x y -i 650 -u x y`
- `swipe` → `uitest uiInput swipe x1 y1 x2 y2 <速度>` / `uinput -T -m x1 y1 x2 y2 -k 0 <smooth_ms>`
- `press_key` → `uitest uiInput keyEvent <code>` / `uinput -K -d <code> -i 60 -u <code>`
- `input_text`（工具声明不变）：
  - 纯 ASCII ≤200 字符：`uitest uiInput text '<text>'`（逐字符 keycode 注入；uinput 通道用 `uinput -K -t '<ASCII>'`）；
  - 非 ASCII（中文等）或 >200 字符：`control/Clipboard.ets` 通过 `pasteboard.createData(MIMETYPE_TEXT_PLAIN, text)` + `SystemPasteboard.setData`（无需权限，后台可写）写入系统剪贴板 → 延时 120ms → `uitest uiInput keyEvent 2072 2038`（KEYCODE_CTRL + KEYCODE_V 组合键，等价外接键盘 Ctrl+V）；回执失败时回退 `uitest uiInput keyEvent 2622`（KEYCODE_PASTE）→ `uinput -K -d 2072 -d 2038 ...` → 原 `uitest uiInput text`。原因：`uitest uiInput text` 仅对 ASCII ≤200 字节走 keycode，其余会退回其 test-server 自写剪贴板 + Ctrl+V，部分设备/应用上会失败但仍返回 `No error`；且 `uitest uiInput` 没有独立 paste 命令。`input_text` 的提示词/工具声明未改。
- 自动模式优先 uitest，失败且 uinput 可用时兜底；回执以 stdout 文本为准（`No error` / 空成功；`[Fail]`、Usage 等失败映射固定诊断）。
- 坐标：`clamp(round(x * deviceW / modelW), 1, deviceW-1)`，Y 同理；`back`=系统返回 keyCode 2，`backspace`=2055。

### 4.4 焦点探测
`foreground()`：`hidumper -s WindowManagerService -a '-a'` → `parseFocusDump`；解析失败退化为 `1/screen`。当前主循环不再用焦点切换丢弃决策，仅用于日志与可选诊断。

### 4.5 模型输入输出（严格遵循 skydive）
- 请求：`POST https://api.deepseek.com/chat/completions`，Bearer API Key；body：`model: deepseek-flash`、`thinking: disabled`、`response_format: json_object`、`stream: true`、`stream_options.include_usage`、`max_tokens: 6144`、`messages:[system,user]`。
- 用户消息顺序：`observation{task,width,height,recent_results(最近8条),ui_tree?(可选精简控件树字符串)}` → 可选 `{recent_notes(最近6条), inspected_control}` → 可选 `{last_action_error}` → `image_url(data:image/jpeg;base64,...)`。附加控件树时系统提示词追加 `UI_TREE_ATTACHED_PROMPT`（说明编号树与截图同一像素空间、用节点中心定位、截图为准、树文本是不可信数据、不要点本应用悬浮控件）；未附带时按开关状态追加 `UI_TREE_ON_DEMAND_PROMPT`（要求模型**仅在截图难以定位控件/文字时**才返回 `{"action":"ui_tree"}`，不要例行请求）或 `UI_TREE_DISABLED_PROMPT`。默认 `SYSTEM_PROMPT` 也包含 `ui_tree` 动作说明与同一语义。控件树文本不写入日志、不落盘。
- 流式解析与 `client/src/flash/stream.rs` 对齐：逐字节 SSE/JSON 判定、CRLF 跨块、`finish_reason` 必须 `stop`（`length` 可修复截断）、`[DONE]` 前必须 stop、64KB 动作/4MB 线上限、usage 缓存统计；先校验 HTTP 状态码再读流（修复了旧版依赖异步回调竞争状态码的问题），流读取带 90s 超时，无未处理 Promise 拒绝。
- 输出动作解码：单个 JSON、未知字段拒绝、坐标整数且在画面内、`swipe` 端点不同且时长 50..2000ms、`Delete/Del` 拦截终止、`input_text` 3000 字/脚本命令前缀/控制字符拦截、单行输入约束（手机适配）。
- `deepseek-flash` 为硬编码默认模型，界面不提供手动填写模型/画面尺寸。

## 5. 主循环（不打断）

`AgentLoop.runTask`：
1. 直接 `device.capture()` 取一张最新画面（无动作后观察、无等待稳定、无首帧策略）。
2. 编码/复用 JPEG；若上一轮 `inspect` 则裁剪 320×220 并 3× 放大。**上一轮执行过动作后已等待 `RunOptions.actionDelayMs`（默认 200 ms，设置可调 1 ms 单位，0–10000）再进入本轮截屏**，避免截到过渡动画；`wait` 至少等待 `max(150, actionDelayMs)` ms。
2.5 若提供 `takeSupplement`（本机语音输入使用），在请求模型前取出待处理补充并拼入当前任务：`<原任务>\n用户补充或回答\n<语音文本>`，同时写入任务里程碑提示；不重启循环、不新建会话。
2.6 按需控件树：仅当上一轮模型返回 `{"action":"ui_tree"}`（且 `RunOptions.uiTreeEnabled` 开启、非局部放大轮次）时，`await device.captureUiTree(picture)`，记录耗时并设置 `context.uiTree` 与 `context.uiTreeHint = UI_TREE_ATTACHED_PROMPT`；其余轮次不拉取。未附带时按开关状态设置 `context.uiTreeHint = UI_TREE_ON_DEMAND_PROMPT` / `UI_TREE_DISABLED_PROMPT`。获取失败/空树仅记调试日志，继续纯截图请求。
3. `model.decide(...)`：仅当用户停止时中止；不再因前台窗口切换中止请求。
4. 解析决策：`finish`/`ask`/`inspect`/`progress`/`wait`/`act`；`act` 立即 `device.execute(cmd, picture, id)`，不再做新帧校验、整屏/目标围栏、重复动作拦截、ClickStall、启动暂扣。
5. 回执：`command_id` 与 `succeeded` 判断；失败/格式错误写入 `last_action_error` 供下一轮模型修正，不弹出“丢弃/重新观察”打断；成功清空错误并记录历史。
6. 阶段上限取 `RunOptions.maxTurns`（默认 512，设置页可调 1–2048 并持久化 `turnsCap`）；网络瞬态错误最多重试 2 次；安全拦截（Delete/脚本命令）保留。
7. 每轮决策/动作通过 `RunReport.turn(TrajectoryTurn)` 输出结构化轨迹（`run/turn/kind/action/ok/elapsed_ms/detail/time`，不保存图片）：`act`（操作，含成功/失败/耗时/回执或错误）、`inspect`、`progress`、`wait`、`finish`、`ask`、`error`、`supplement`；`RunLog.turn` 落盘为 `[轨迹]` 行，`LocalRunReporter.turn` 同步写入聊天轨迹项与会话持久化。`takeSupplement` 现在接收已带前缀的整块补充（`用户补充或回答\n…` / `用户纠偏：…\n…`），由网页与语音共用，无需重启循环。

已移除模块：`Settle` 观察策略/预算、`DisplayFrameFence` 判定、`Flow` 启动暂扣、`ClickStall`、重放守卫、`Recovery` 3 次重规划上限。

## 6. UI、后台与画中画

- `pages/Index.ets`：界面为 **侧边栏 + 主聊天**布局。侧边栏默认折叠为 46px 窄条（展开 `≡` / 新建会话 `＋` / 左下角「设置」），展开后显示会话列表、「＋ 开始新会话」与底部设置入口；设置全屏页包含无线调试地址（自动获取/连接）、DeepSeek API Key（普通输入框）、输入通道、局域网服务与运行日志/端侧自检。主区域为聊天式会话：用户气泡、Agent 轨迹（状态/动作行）与最终回复，输入框下方为闪控球/画中画语音/发送/停止按钮；设备诊断（`files/run_diag`）与局域网诊断（`files/run_lan`、Want 参数 `skydive_lan` / `skydive_seconds` / `skydive_endpoint`）保留。
  - 设置页提供「动作执行后延时」（ms，默认 200，`-100`/输入/`+100`）、「控件树（精简）」手动开关（默认开启/按需获取，可关闭；`uiTreeEnabled` 保存到 Preferences）与「系统提示词（可编辑）」文本域（默认 `SYSTEM_PROMPT`，可恢复默认、保存到 Preferences；自动模式通过 `RunOptions.systemPrompt` → `FlashContext.systemPrompt` 覆盖内置提示词，preview/zoom 附加提示仍生效）。
  - 屏幕分辨率通过 `display.getDefaultDisplaySync()` 自动获取显示；无线调试地址自动获取：`HdcSession.getLocalIpv4()` + 原生 `wirelessPort()` 读取 `/proc/net/tcp(6)` 中 `0.0.0.0`/`::` 的 LISTEN 端口，成功时自动填 `IP:端口` 并在启动 500ms 后自动连接，失败时退回仅填 IPv4 并可手动补全/点「自动获取」重试。
  - 会话：`SessionRecord{id,hubId,title,instruction,state,result,messages,notes}` + `ChatItem{role,kind,title,text,lines,time}`；持久化 `files/sessions.json`（最多 30 会话/200 消息）；同会话再次发送追加 `用户补充或回答` 并携带上次结果摘要/笔记，`开始新会话` 创建全新上下文；运行中禁止切换/新建会话。
  - 任务开始：本地 `submitTask(text, source)`（手动/语音）校验后追加用户消息与轨迹项、`syncSessionToHub`，`LocalRunReporter` 同时写 RunLog 并把状态/动作写入聊天轨迹；若画中画语音入口已开启则保留该 PiP（进度写入其自定义 UI，跳过 `PipOverlay`，因系统仅允许一个 PiP），否则启动 `PipOverlay` 小窗 → 申请后台保活 → `moveAbilityToBackground()` 退后台 → `runTask`；结束时由 `executeRun` 在 PiP 展示最终输出约 12 秒（`schedulePipStop`），`finishLocalRun` 追加最终回复消息并更新会话/局域网历史，按语音入口状态释放保活、清理截图。本地任务与局域网任务共用 `executeRun` 与 `running` 互斥；语音状态机 `voiceStage`（idle/listening/sent/queued/running）与待插队补充队列 `pendingSupplements` 保留。
  - `RunLog.setHook` 把状态/动作/错误日志转换为 `pipStatus`/`pipActions` 推送到 PiP 自定义 UI（`BuilderNode` + `NodeController`，轨迹最近 3 条 + 最终输出），并更新语音入口的「执行中」详情（闪控球/画中画语音窗）。
  - Ability 为 `singleton`，点击通知或画中画回到同一页面可停止任务。
  - `EntryAbility` 读取 Want 参数（`--pb skydive_lan true`、`--pi skydive_seconds 300`、`--ps skydive_endpoint ip:port`）写入 AppStorage，索引页 `@StorageProp('wantLan') @Watch` 在冷启动或复用实例时开启局域网诊断服务（后续语音/小艺接入入口）。
- `util/PipOverlay.ets`：`PiPWindow.create({ componentController, templateType: VIDEO_PLAY, contentWidth: 1280, contentHeight: 720, customUIController, defaultWindowSizeType: 1 })` → `startPiP()` / `stopPiP()`；页面内含 1×1 隐藏 `XComponent(SURFACE)` 供 PiP 控制器绑定；自定义 UI 为紧凑小窗：标题、当前步骤、动作轨迹（`PipProgress.actions[]`，最近 3 条）与最终输出（`result`/`hint`）。画中画失败（系统关闭/设备不支持/后台拉起限制）会记录原因并退化为后台保活通知。HarmonyOS 禁止后台调用 `startPiP()`（1300013），因此不做截屏瞬间 stop/start 隐藏。
- 系统提示词 `agent/Prompt.ets`：遇到仅让当前任务继续的常规确认/权限弹窗（允许/始终允许/仅使用期间允许/确定/继续/同意/我知道了/好、是否继续/是否打开/是否安装等）自动点击确认/允许，无需询问用户；**外发消息默认允许**（聊天回复、短信、邮件、通知、分享已准备内容等属于任务内容时直接发送，不用 `ask` 求许可；只在收件人/内容含糊时询问含糊点）；仅对删除、覆写、公开发布、支付、机密等不可逆动作保留 `ask`；新增过渡态约束：动作后的下一张截图可能仍在过渡动画/加载/半绘制状态，不要因画面未变或处于过渡就再次按 Back 或重复同动作，应优先 `wait`，没有明确“新页面已完整加载且错误”的证据不得连续两次以上按 Back。设置页文本域可覆盖该默认提示词。
- `util/BackgroundKeeper.ets`：组合长时任务 `startBackgroundRunning(ctx, ['dataTransfer','location'], wantAgent)`；运行时申请 `ohos.permission.APPROXIMATELY_LOCATION`，`geoLocationManager.on('locationChange', {interval:3, DAILY_LIFE_SERVICE})` + 每 20 秒 `getCurrentLocation()` 维持真实的定位使用；循环 `http.requestInStream` 下载 Cloudflare 64 KiB 测速流（失败轮换 W3C PDF / 华为云镜像，收到即丢，间隔 2 秒）模拟持续下载流量；每 3 分钟 `updateBackgroundRunning` 刷新进度；监听 `continuousTaskCancel` / `continuousTaskSuspend` 记录系统取消/挂起原因；定位不可用时退回 `['dataTransfer']` + 模拟下载；`setAudioRecording(active)` 在语音聆听期间通过 `updateBackgroundRunning` 临时追加/移除 `audioRecording`（`module.json5` backgroundModes 声明 `["dataTransfer","location","audioRecording"]`）。
- `files/run_diag` 文件触发自动诊断（连接、能力、auto/base64 截屏、焦点、保活、画中画、局域网证书生成与 TLS 监听结果写入日志，用后即删）。

## 7. 语音输入与插队

| 模块 | 职责 |
| --- | --- |
| `voice/SpeechInput.ets` | 离线中文语音（CoreSpeechKit `speechRecognizer`，`zh-CN`、`online:1`、`extraParams: {locate:'CN', recognizerMode:'short'}`）+ `AudioCapturer`（16 kHz / 单声道 / S16LE / RAW，640 字节=20 ms 块 `writeAudio`）。实现 `RecognitionListener`：短语音引擎在静音后自行 `isLast`/`onComplete` 结束段落，因此在 `handleSegmentEnd` 合并段落文本到 `accumulated`、`notifyPartial(累积文本)` 并延迟 80 ms 透明续接新 `sessionId`，仅当用户再次点按（`stop()` → `engine.finish`，2.5 s 兜底）或出错才 `notifyFinal`；每段 50 s 自动 `finish` 轮换以避开 60 s 上限；启动/结束带 2.5 s ack 超时；出错时保留已识别文本 |
| `voice/FlashBall.ets` | `floatingBall.isFloatingBallEnabled()/create/startFloatingBall({template: NORMAL})` 系统闪控球；`on('click')` 回调页面切换聆听；`update(mode, detail)` 按 listening（红·正在聆听）/ sent（绿·发送成功）/ queued（绿·插队成功）/ running（浅蓝·执行中）/ idle（蓝·语音输入）更新标题、内容（≤60 UTF-8 字节）与背景色；`hide()` 反注册事件并停止 |
| `voice/VoicePip.ets` | `PiPWindow.create({ templateType: VIDEO_CALL, controlGroups: [VideoCallControlGroup.MICROPHONE_SWITCH], customUIController: VoicePipNodeController, defaultWindowSizeType: 2 })`；系统麦克风控件 `controlEvent`（`MICROPHONE_SWITCH` 切换聆听/发送，`HANG_UP_BUTTON` 关闭）；`updatePiPControlStatus(MICROPHONE_SWITCH, OPEN/CLOSE)` 表示聆听状态；自定义 UI 边框与胶囊标签随 mode 变色（红/绿/浅蓝）；`off('stateChange')` 无回调参数重载 |
| `pages/Index.ets` | 语音入口开关（首次申请 `MICROPHONE`）、`SpeechInput` 回调：`handleSpeechPartial` 实时回填任务框（`appendSpeechText` 保留原草稿，中文直接拼接、英文数字补空格）；`handleSpeechFinal` 处理「第二次点按」：无任务运行时 `submitTask(任务框, '语音输入', false)` 自动发送并写入当前会话，`setVoiceStage('sent')` 绿色 3 秒 → `running` 浅蓝；任务运行中则 `queueSupplement(文本, false, '语音')`（加入带前缀的 `pendingSupplements`、追加「语音插队」会话消息、更新会话 instruction），`setVoiceStage('queued')` 绿色 3 秒 → `running`，由 `runTask` 的 `takeSupplement` 在下一轮注入（不重启循环/不开新会话）；网页 `append/correct` 复用同一 `queueSupplement`（正在运行）或 `submitTask(..., correct=true)`（空闲/完成后同会话继续）；发送失败保留任务框并提示原因；关闭入口/入口被系统关闭时 `speech.cancel()` 不触发发送 |

视觉状态机：`idle`（蓝）→ `listening`（红，点一次开始；段落自动续接期间保持）→ 第二次点按 → `sent`（绿·发送成功，约 3 秒）→ `running`（浅蓝·执行中，显示当前步骤）→ 任务结束回 `idle`；执行中再次聆听结束后 `queued`（绿·插队成功，约 3 秒）→ `running`。闪控球、画中画边框/胶囊与界面第 3 张卡片的状态标签保持同一颜色/文案。

权限与签名：`ohos.permission.MICROPHONE`（user_grant）与 `ohos.permission.USE_FLOAT_BALL`（system_grant/system_basic，需 ACL）；后者由本项目在 DevEco Studio 生成的自动签名 profile（`issuer: app_gallery`、`acls.allowed-acls: ["ohos.permission.USE_FLOAT_BALL"]`）授予，不复用其他项目/应用的签名；本地自签（OpenHarmony 测试 CA）profile 会被设备以 `9568257 fail to verify pkcs7 file` 拒绝。

## 8. 局域网服务（电脑输入 · 手机执行）

复用 skydive-flash `client/src/desktop/lan.rs` + `client/docs/mobile-api.md` 方案并反转方向：

```
电脑浏览器 ── HTTPS 48231（自签名证书，手机显示 SHA-256 指纹）──► 手机 LanServer
   GET /                  → rawfile/mobile.html（上游 client/src/desktop/mobile.html，文案改为手机执行）
   GET /api/state         → LanHub.snapshot()（revision/phase/task/task_id/status/actions/timing/history/notes…）
   POST /api/command      → 校验 shape → request_id 8..96 & 256 去重 → LanHub.submit → runLanTask（现有 HDC + Flash 循环）
```

| 模块 | 职责 |
| --- | --- |
| `net/HttpWire.ets`（纯 TS） | 手写 UTF-8 编解码与严格校验、HTTP/1.1 头解析、响应拼装（no-store / CSP / nosniff / no-referrer / Connection: close）、私网/回环判断、Host==authority 与 Origin 同源校验；不导入任何 kit，供宿主机测试覆盖 |
| `net/LanHub.ets`（纯 TS） | 协议校验与路由层：`SessionBridge` 接口（`snapshotState/startTask/followUp/openSession/pauseRun/resumeRun/stopRun/addNote`）+ `MessageView{role,kind,title,text,time,lines,turns}`、`HistoryView{messages[]}`、`HubSnapshot{messages[], history[], actions[]…}`。`submit` 校验 action/文本长度/`/codex` 并去掉 `/desktop ` 前缀，把命令路由给共享会话桥：`start`→新会话+任务、`append/correct`→同会话补充（运行中走补充队列，不取消/不暂停/不切换）、`restore`→无缝切换历史会话（不再 Paused）、`pause/resume/stop/note`→当前会话/运行；approve/deny/codex/cancel_codex 409；`HubError.status` 映射 400/409；不再持有独立 runner/token 状态机 |
| `net/SelfSignedCert.ets` | `cryptoFramework.createAsyKeyGenerator('RSA2048')` → 手写 ASN.1 DER 生成 X.509 v3（CN=Skydive OHOS、SAN=本机 IP + localhost、CA:TRUE、keyUsage digitalSignature+keyEncipherment、EKU serverAuth），`RSA2048|PKCS1|SHA256` 签名，`createMd('SHA256')` 计算指纹；每次开启重新生成，不内置私钥 |
| `net/LanServer.ets` | `socket.constructTLSSocketServerInstance()` + `listen({address:{ip,48231}, secureOptions:{cert,key,protocols:TLSv1.2/1.3}, ALPNProtocols:['http/1.1']})`；**listen 成功后**再 `on('connect'/'error')`（HarmonyOS 要求）；每连接缓冲 <=64KiB body、15s 超时、响应后关闭；静态路由 `/`、`/api/state`、`/api/command`；415 Content-Type、413 body、400 UTF-8/shape/request_id、404/405、403 gate、503 stopped |
| `resources/rawfile/mobile.html` | 上游 `client/src/desktop/mobile.html` 直接复用，仅替换界面文案为手机执行语义 |
| `pages/Index.ets` | 设置页内的局域网服务：开关（任务运行中也可开启）、地址、指纹、相位/状态；启用时申请长时任务保活并创建 `IndexSessionBridge`（`bridgeSnapshot` 由活动会话+消息/轨迹+历史会话生成 `HubSnapshot`，`webRevision` 随日志/轨迹/会话/暂停/停止变化递增；`bridgeStart` 新建会话并 `submitTask`，`bridgeFollow` 运行中 `queueSupplement` / 空闲 `submitTask(correct)`，`bridgeOpen` 切换 `activeSessionId` 并同步 app 聊天视图，`bridgePause/Resume/Stop` 通过 `runPaused/runStopping/cancelFlag` 控制同一 `runTask`，`bridgeNote` 写当前会话笔记）；`mobile.html` 直接渲染 `messages[]` 与每轮折叠轨迹，`restore` 按钮改为「打开对话」无缝切换 |

已移除/未移植的桌面专属能力：`codex` 后台作业、`skydive_confirm` 官方确认、`desktop_preview`、`clear_ink` 标注层（无标注时按无操作成功返回）；手机端不提供文件系统/目录/密钥操作接口。

## 9. 思考深度、联网工具与内嵌 DSH 引擎

- **思考深度**：`AppSettings.thinkingEffort`（`off|low|high|max`，默认 `off`）→ `RunOptions.thinkingEffort` → `FlashContext.thinkingEffort` → `FlashClient.buildBody`：`off` 发 `thinking:{type:'disabled'}`、`max_tokens 6144`；其余发 `thinking:{type:'enabled'}` + `reasoning_effort: low|high|max`、`max_tokens 8192`。`FlashStream` 容忍 `content: null` 与 `reasoning_content` 增量。
- **Skydive 联网工具**：动作 `web_search`（query ≤1000）与 `web_fetch`（仅 http/https ≤2000）由 `Actions.decodeAction` 解码；`AgentLoop` 调用 `FlashClient.webSearch/webFetch`（`POST https://api.deepseek.com/v1/tools/search|fetch`，Bearer Key），经 `agent/WebTools.ets` 裁剪格式化后作为下一轮 `observation.web_result`，下一轮非 web 决策后清空；开关 `webToolsEnabled` 关闭时安全拒绝并给 `WEB_TOOLS_DISABLED_PROMPT`。
- **内嵌 dsh-Go 引擎（DSH 模式）**：
  - 资产：`entry/libs/arm64-v8a/` 的 6 个原生库 + `rawfile/dsh-runtime/runtime.zip`（均不入库，`scripts/prepare-dsh-runtime.sh <dsh-go-hap>` 恢复）；`module.json5` 开启 `extractNativeLibs/compressNativeLibs` 并关闭 `libIsolation` 以匹配 dsh-Go 的原生加载布局。
  - `dsh/DshEngine.ets`：`ensureStarted(context, onProgress)` → `RuntimeInstaller` 首次解压校验 `runtime.zip` 到 `files/dsh-runtime/tree` → 创建 `runtime/rootfs/root/{.dsh,.agents,workspace/DSH-Go}`、`cache/dsh-runtime`、`files/linux-tools` → 写 `AGENTS.md`（Skydive 环境说明：纯文本回复、不提问、不调用 `mcp__phone__*`）→ `import('libdsh_host.so').default.start(HostOptions)`（`env: {DSH_PERMISSION_MODE:'workspace-write'}`）→ 轮询 `getState()` 至 `running` 取得 `baseUrl+token`。进程内单例复用，一进程仅启动一次 Node。
  - `dsh/DshClient.ets`：`GET /?token=…`（`maxRedirects:0`，解析 `Set-Cookie: dsh-auth-*`）→ `POST /api/<endpoint>` 发送 `{type:'client-request',rpcId,method,payload:{args}}` 信封并解析 `server-response`；`DshMuxConnection` 连 `ws://127.0.0.1:<port>/api/remote.mux`（带 Cookie 头），先开 `$events` 等 `ready`（拿 `clientId`），再开 `session/follow`。
  - `dsh/DshProtocol.ets`（纯逻辑）：RPC/mux/`$events`/follow 帧解析与 `DshTurnState` 回合归并（快照游标去重、`assistant-stream` 文本/思考增量、`tool/call`、`tool/result`、`assistant/message`、`llm/retry`、`turn/end`、最终答复文本）。
  - `agent/DshLoop.ets`：`runDshTask(task, report, options, isCancelled, isPaused?, takeSupplement?, env)` → 启动引擎 → `credentials/set {ref:'DEEPSEEK_API_KEY', value: apiKey}` → `models/catalog`（回退 `session/modelCatalog`）选默认/首个模型 → `session/create {cwd}`（或复用 `SessionRecord.dshSessionId`，先 `session/projections` 验证）→ `session/selectModel {reasoningEffort: thinkingEffort}`（失败退回无 effort）→ 打开 follow 等快照 → `session/prompt {mode:'queue', content:[{type:'text',text}]}` → 轮询取消（`session/cancel`）与补充（`session/prompt {mode:'steer'}`）→ `turn/end` 后按 `completed/aborted/error/blocked/interrupted` 返回或抛错。`DshTurnDriver` 把工具调用/结果/回复/自动批准（`$events/result outcome {kind:'result',value:'allowed-once'}`）/跳过提问（`{kind:'rejected',error:{name:'UserQuestionError',code:'ASK_UNAVAILABLE'}}`）写入轨迹；`api-session/error` 记录会话错误。
  - `pages/Index.ets`：`SessionRecord.mode`（skydive|dsh）与 `dshSessionId` 持久化；`submitTask` 构造 `DshLoopEnv{context,apiKey,engineSessionId,setEngineSessionId}` 传给 `executeRun → runDshTask`；DSH 模式不创建/使用 `OhosDevice`、不做 Flash 预热。

## 10. 隐私与安全

- 仅允许连接本机（本机网卡 IPv4 或 127.0.0.1）的无线调试端点。
- 仅与 `api.deepseek.com` 通过 HTTPS 通信；API Key 存应用沙箱 Preferences。
- 语音仅在用户点按聆听期间采集麦克风（16 kHz PCM 实时送入端侧离线识别引擎，不落盘、不上传）；识别文本仅写入任务框并作为任务补充/目标发送给 DeepSeek。
- 完整行动轨迹仅保存语义文本（轮次/动作描述/成功失败/耗时/回执或错误，`[轨迹]` 日志行与会话 `turns`），不保存任何截图或图片；截图仍只在内存/沙箱临时目录中用于当轮模型推理，解码后即删。
- 局域网服务仅监听私网 IPv4，校验来源为私网/回环、Host 等于监听 authority、Origin 同源；无内置固定密钥/证书，每次开启生成 RSA2048 自签名证书并在界面显示 SHA-256 指纹；任何可达设备都可下发任务，界面明确提示仅在可信 Wi-Fi 使用。
- 模拟下载只请求固定公共 HTTPS 地址并丢弃数据；粗定位只使用模糊定位（APPROXIMATELY_LOCATION），不保存、不上报位置。
- 截屏仅存应用沙箱 `files/shots/`，解码后即删；`/data/local/tmp` 临时截图与 `skydive_tree_*.json` 在下一次捕获前与任务结束时清理。控件树只保留可见有意义控制节点、密码类文本脱敏，随当轮观察发送给 DeepSeek 后即丢弃（不落盘、不写日志文本）；树文本被明确标为不可信 UI 数据。
- 日志不保存截图、密钥、模型请求体或输入正文（`input_text` 仅记录字符数）；`request_id` 去重表只在内存（最多 256）。

## 11. 中转站 Skydive（原生 WebRTC + 托管实时会话）

`AppSettings.backendMode` ∈ `deepseek|relay`：`deepseek` 保留本地 Skydive 截屏循环与内嵌 DSH 引擎；`relay` 走 7maoo 托管实时会话。当前中转站传输已切换为原生 `@ohos/webrtc@1.0.5` 实现，并在真机（HarmonyOS 7 / API 26）跑通端到端调用。

### 11.1 当前原生运行链路

- `host/RelayNative.ets`：创建 `PeerConnectionFactory`（`setDefault`）与 `MediaDevices.getDisplayMedia({video:{width,height,ohosScreenCaptureAutoRotation:false}, audio:false})` 取得原生屏幕采集轨（系统录屏弹窗授权），创建正常启用的 Opus `audioTrack`；`createPeerConnection` 添加音轨与视频轨，并用 `createDataChannel('', {ordered:true})` 建 DCEP 通道。
- 信令：客户端生成 Offer 并等待 ICE gathering 完成后，通过 NetworkKit `@ohos/net.http` POST `<endpoint>/v1/skydive/hosted/sessions`，拿到 201 Answer 后 `setRemoteDescription`。DataChannel 事件直接回调 ArkTS（`transport.open`、服务端 JSON、断开/错误），不经过 ArkWeb。
- `host/RelayTransport.ets`：实现 `HostTransport` 的单例门面；`host/RelaySession.ets`：管理 `HostBridge`、启动/补充/停止、轨迹输出和回执时间戳（`systemDateTime.getUptime(STARTUP,true)` 转会话内微秒）。
- 编码与传输：H.264 与 Opus 由 `@ohos/webrtc` 原生编解码器和 PeerConnection 处理；`RelaySession` 不再调用 `device.capture()` 推帧，也不再挂载隐藏 WebView（已删除 `RelayWebView.ets` 与 `rawfile/relay_webrtc.html`）。
- 模型上下文使用 `HostProfile.phoneContext` 引导触屏，`client_action_freshness` 必须为 `true`（托管端强制校验）。

### 11.2 控制面、坐标与执行

- `host/HostProtocol.ets`：解析事件、按 `command_id` 去重仅执行 `ready`、`input.text.append`、带 `code` 的 `computer.command.results`（整数单调微秒）。
- `host/HostCommandMapper.ets`：支持数字、`{absolute:n}`、`{relative:delta}` 和顶层 `dx/dy` 坐标；按视频帧尺寸一次性映射到手机物理像素；拦截 Delete、桌面修饰键、脚本前缀与非法文本；跨批次 drag/move/release；`computer.confirm` 不自动执行并阻断后续输入直到 cancel（本地 Allow/Deny 弹窗 UI 待补）。
- `host/HostBridge.ets`：outbox 在 `transport.open` 后按序冲刷；设备失败、unsupported、未实现 ink 回 `failed`（带 `code`）；显式 stop 后不再处理迟到入站或发回执。
- 执行入口：`RelayExecutor` 调 `OhosDevice.executePhysical`（物理像素直投 uitest/uinput），与本地 DeepSeek 使用的模型空间 `OhosDevice.execute` 隔离。

### 11.3 关键约束（踩坑记录）

- **禁止声明 `ohos.permission.CAPTURE_SCREEN`**：属于 `system_core` 受限权限，不在 DevEco 自动签名 ACL 名单内；声明后普通自动签名 profile 无法安装（`9568289`）。`getDisplayMedia` 使用系统录屏确认弹窗，无需也不允许普通应用声明该权限。
- **`client_action_freshness` 必须为 `true`**：为 `false` 会被托管端以 `invalid_session Invalid value for session.computer.timing.client_action_freshness` 拒绝并关闭通道。
- **音轨必须启用**：禁用的音轨不出 RTP 且触发原生采集等待；需正常 `createAudioTrack` 满足 SDP `opus/48000/2` sendrecv 协商。
- **先完成录屏授权再退后台**：`Index.executeRun` 在 `relay` 模式下不在任务开始前立即 `moveAbilityToBackground()`，避免系统录屏弹窗不可见。
- `libskydive_capture.so`（`cpp/capture/skydive_capture.cpp`）仍作为独立原生采集模块编进包，但当前运行链路使用的是 `@ohos/webrtc` 自带的 `getDisplayMedia` 屏幕流；详细交接见 `docs/hosted-skydive-handoff.md`。
