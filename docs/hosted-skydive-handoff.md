# 托管 Skydive OHOS 适配交接（原生 WebRTC 里程碑）

记录时间：2027-01-01。对应里程碑：原生 WebRTC 传输接通并在真机完成托管会话调用。本文只描述 `ohos/` 的 ArkTS 主应用。

## 1. 当前状态

- **中转站模式已切换到原生 WebRTC 与原生屏幕流**：运行依赖 `@ohos/webrtc@1.0.5`（ohpm 官方仓，Apache-2.0，arm64 `libohos_webrtc.so`）。
- 已移除中转站运行路径上的隐藏 ArkWeb WebView、`rawfile/relay_webrtc.html` 和定时 HDC 截图→JPEG/Base64→canvas 推帧泵。
- **真机已验证端到端调用**：设备 `192.168.1.20:41049`（nova 12 Ultra，HarmonyOS 7 / API 26，arm64）上使用项目原有自动签名 profile（含 `USE_FLOAT_BALL` ACL，**不声明 `CAPTURE_SCREEN`**）安装运行；成功完成录屏授权、H.264 视频与 Opus 音频出站编码、WebRTC PeerConnection 连接、DCEP DataChannel open、收到服务端 `session.created` / `input.accepted` / `computer.commands`、映射为手机触屏动作执行并回执；用户实测确认跑通。

## 2. 当前数据流

```text
Index.ets（backendMode = relay）
  └─ RelaySession.start
       └─ RelayTransport（单例门面，实现 HostTransport）
            └─ RelayNative（基于 @ohos/webrtc）
                 ├─ PeerConnectionFactory（设为默认工厂）+ MediaDevices.getDisplayMedia(720×1634)
                 │    └─ 系统录屏授权弹窗 → OH_AVScreenCapture 原生屏幕采集 → 硬件 H.264 编码
                 ├─ createAudioSource / createAudioTrack（正常启用的 Opus 音轨）
                 ├─ createPeerConnection(STUN) + addTrack(video/audio) + createDataChannel('', {ordered:true})
                 ├─ createOffer → setLocalDescription → 等 ICE gathering 完成 → POST /v1/skydive/hosted/sessions
                 ├─ 收到 201 transport.sdp → setRemoteDescription
                 └─ DataChannel onopen → 'transport.open'；onmessage → HostBridge.handleEvent
                      └─ HostCommandMapper（帧坐标 → 手机物理像素）→ RelayExecutor → OhosDevice.executePhysical → 回执 → RunReport 轨迹
```

## 3. 关键实现与踩坑记录（重要不变量）

1. **不要声明 `ohos.permission.CAPTURE_SCREEN`**：它是 `system_core` 级权限，属于 `screenshot.captureScreen` 类能力，不在 DevEco 自动签名支持列表里（IDE 本地 `aclPermissionsInfo.json` 仅 59 个权限），声明后普通自动签名 profile 无法安装（`9568289 grant request permissions failed`）。`getDisplayMedia`/`OH_AVScreenCapture` 录屏走的是系统录屏确认弹窗，第三方应用不需要也不能声明它。官方 `@ohos/webrtc` 的 `har_hap` 示例同样未声明该权限。
2. **Offer 里 `session.computer.timing.client_action_freshness` 必须为 `true`**：7maoo 托管端会校验该字段，设为 `false` 会返回 `invalid_session Invalid value for session.computer.timing.client_action_freshness` 并在 `dc open` 后立即关闭连接。`client_action_freshness: true` 也是当前托管合同要求，不能为了绕过声明而改 false。
3. **必须传真实启用的音轨**：托管端 SDP 需要 `opus/48000/2` 且 Answer 选择 `sendrecv`；客户端若用 `enabled=false` 的音频轨会不出 RTP 且触发原生音频采集等待，导致会话异常断开。当前 `RelayNative` 创建正常启用的 `createAudioTrack`。
4. **不要在录屏授权前把应用退到后台**：`executeRun` 对 `relay` 模式跳过任务开始前的 `moveAbilityToBackground()`，等采集已开始 / 会话就绪后再切后台，否则系统录屏授权弹窗在前台逻辑上不可见。
5. **坐标必须兼容对象格式**：服务端下发坐标不仅有数字，还会发 `{relative: n}`、`{absolute: n}` 及 `dx/dy`（与 `client/src/cursor.rs` 一致）。旧 `HostCommandMapper.target` 只认数字，导致所有点击都落在初始光标 `(612, 1388)`，表现为“连上了但没操作”。现已支持数字/`absolute`/`relative`/`dx/dy`，非法坐标判 unsupported。`RelayExecutor` 走 `OhosDevice.executePhysical` 直接使用物理像素，不经过 `physX/physY` 二次缩放（本地 DeepSeek 循环仍走 `OhosDevice.execute` 模型坐标）。
6. **DataChannel 未 open 前的消息不丢**：`HostBridge` 的 outbox 在收到 `transport.open` 且 `transport.send` 返回 true 后按序冲刷。`input.accepted` 只代表送达不代表执行；只执行 `ready` 命令并按 `command_id` 去重。
7. **回执与确认**：设备失败/不支持/未实现 ink/未批准 confirm 回 `failed`（带 `code`），不再谎报 succeeded。回执时间戳使用 `systemDateTime.getUptime(STARTUP, true)` 计算会话内单调微秒。停止直接关闭 DataChannel/PeerConnection，不依赖 `computer.hangup`。

## 4. 文件索引

| 文件 | 角色 |
|---|---|
| `entry/src/main/ets/host/RelayNative.ets` | 原生 `@ohos/webrtc` 封装：录屏轨道、Opus 音轨、PeerConnection、DCEP DataChannel、HTTP 信令、出站统计 |
| `entry/src/main/ets/host/RelayTransport.ets` | `HostTransport` 门面，转发给共享 `RelayNative` |
| `entry/src/main/ets/host/RelaySession.ets` | 会话生命周期、原生事件分发、轨迹、补充与停止 |
| `entry/src/main/ets/host/HostProfile.ets` | Offer 构造、`checkOfferSdp`、`client_action_freshness: true` |
| `entry/src/main/ets/host/HostProtocol.ets` | 事件解析、ready 去重、`input.text.append`、带 code 的回执 |
| `entry/src/main/ets/host/HostCommandMapper.ets` | 对象/数字坐标解析、帧→物理像素、拖拽/等待/确认/安全过滤 |
| `entry/src/main/ets/host/HostBridge.ets` | 串行事件、outbox、回执、确认阻断与 stop 后不再发送 |
| `entry/src/main/ets/control/OhosDevice.ets` | 新增 `executePhysical` 物理像素入口，原 `execute` 模型坐标入口不变 |
| `entry/src/main/cpp/capture/skydive_capture.cpp` | 独立的 `libskydive_capture.so` NAPI 采集实验模块（当前随包编译，但运行时的视频源用的是 `@ohos/webrtc` 内置屏幕采集，未调用此库） |
| `oh-package.json5` | 依赖 `@ohos/webrtc: 1.0.5` |

## 5. 验证基线与后续待打磨

- 已验证：宿主机逻辑测试（23 组基础 + 协议桥接 + toolcall 转译）全部通过；`build.ps1` 构建与自动签名成功；真机安装、录屏流编码、会话连接、模型命令下发与触屏执行跑通。
- 未在文档中宣称完成的能力（供后续细节迭代核对）：本地真实用户确认弹窗 UI（当前 confirm 仍是阻断+failed 回执，待与用户对齐交互）、`input_video_capture_ntp_ms` 的具体 stale 阈值验证、原生 `libskydive_capture.so` 是否替换 `@ohos/webrtc` 内置采集、服务器侧 ink 叠加显示、实际编码分辨率与帧率精细化（日志可见原生库实际帧率高于请求的静态参数，可做主动降帧/码率调节）。

## 5.1 语音与文字画中画交互（本轮 UI 调整）

- **语音输入只保留闪控球**：已移除“画中画语音”开关、按钮、隐藏 XComponent 和 `voice/VoicePip.ets`。任务运行期间显示的是**纯展示型文字画中画**（`util/PipOverlay.ets`），也可在输入框下方手动开启/关闭。
- **PiP 用来显示 Skydive 说的话**：新增纯逻辑 `host/HostSpeechText.ets`（`SkydiveSpeechExtractor`），从 DataChannel 提取 `computer.ink` 的 `tool=text1`、简写 `text1`、标签、`delta.field='text'` 文字增量（`ready` 与已流式增量去重）和 `computer.confirm` 标题；`computer.text`（输入到应用的文本）绝不当作模型说话。PiP 大字号展示这些回复，同时追加进当前聊天会话；本地 `finish/ask` 也写进 PiP。
- **闪控球执行中标注与流式追加**：检测到模型/会话正在执行（含托管 `relaySession.isRunning()`）时，闪控球与语音徽标保持浅蓝“执行中”。首轮任务仍需第二次点按发送；任务执行中开启 `SpeechInput.setStreamingSupplement(true)`，用户说话停顿约 1.8 秒（或段落自动结束时）会把新累积文字自动作为补充送进当前会话，无需再点第二次。
- **麦克风让渡**：本地 `SpeechInput` 与原生 WebRTC 的 Opus 麦克风轨同时采集会抢麦（日志曾出现录到大量 PCM 但识别 0 字）。开始本地识别时 `RelayNative.setMicPaused(true)` 调用 `pc.setAudioRecording(false)` 并让音轨暂停，结束聆听后恢复。
- **语音识别上限依据**：CoreSpeechKit 官方声明 `writeAudio` 单会话最大音频长度为 **60,000 ms（60 秒）**（超限时抛 `1002200003`），`recognizerMode` 支持 `short` 与 `long`。当前用 `short` 且已有 **50 秒自动 finish 当前段并续接新 session** 机制，用户可一直不点终止说话；单次文本发送长度上限按现有 `input.text` 3000 字符约束控制（流式单段短句远小于该值）。

## 6. 本地重建与测试

```powershell
# 宿主机纯逻辑测试（无需真机）
bash scripts/host-logic-test.sh

# 构建并使用工程 build-profile.json5 中已配置的自动签名
.\scripts\build.ps1

# 安装（保持原签名不变即可）
& '<DEVECO_SDK>\toolchains\hdc.exe' -t <ip:port> install -r entry\build\default\outputs\default\entry-default-signed.hap
```
