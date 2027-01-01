# 鸿蒙官方技术文档依据

本工程只依据华为 HarmonyOS 开发者官网与 OpenHarmony 官方组织仓库（`gitee.com/openharmony/*`，官方文档与源码主仓；华为文档站为前端渲染，纯抓取只能得到导航壳，因此 CLI/源码级细节以官方仓库原文核对）。以下列出实际查阅的官方资料与据此落地的实现要点。

## 1. HDC 调试命令

- 官方文档：`https://gitee.com/openharmony/docs/blob/master/zh-cn/application-dev/dfx/hdc.md`
- 官方源码：`https://gitee.com/openharmony/developtools_hdc`（Apache-2.0，本工程 vendored 于 commit `fb114f4e`）
- 文件传输参数依据：官方 `src/host/main.cpp::AppendCwdWhenTransfer()` 对 `file send/file recv/install/sideload` 在命令词后追加 ` remote -cwd "<cwd>/"`；`src/host/server_for_client.cpp::IsServerTransfer()` 在 `__OHOS__` 下要求参数含 `remote` 标记，否则返回 `[E005200] Unsupport file command`。内嵌 `Exec` 已复刻该后缀（实测 `file recv` 输出 `FileTransfer finish`，截图文件成功回传应用沙箱）。

依据要点：
- `hdc list targets [-v]` 返回 `[Empty]` 或 `connect-key … Unauthorized/Offline/Connected`；`-t <connect-key>` 指定目标；`hdc tconn IP:port` 连接无线调试（返回 `Connect OK.`；重复连接返回 `[Info]Target is connected, repeat operation.`）。
- `hdc shell [-b bundlename] command` 在设备侧执行单次命令；`hdc file recv [-a|-sync|-cwd …] DEST SOURCE` 参数顺序为「远端 → 本地」，成功输出 `FileTransfer finish, Size:…, File count = 1, …`。
- 错误码：`E000002` 设备未授权（需在设备弹窗确认）、`E000010` 设备侧鉴权失败、`E000004` 通信通道建立中、`E002106` 与 daemon 通信失败等；文档提醒程序交互应基于标准错误码而非错误文本（端侧实现中同时对 `[Fail]` 前缀与 `Connect OK` 等稳定标记做判断）。
- 默认服务器控制端口 8710，可用环境变量 `OHOS_HDC_SERVER_PORT` 调整；`UDS_PATH=/data/hdc/hdc_debug/hdc_server` 是系统路径，应用沙箱内不可用（因此内嵌宿主改用回环 TCP 控制端口 `127.0.0.1:18710`）。

宿主侧源码依据（`developtools_hdc`）：
- `src/host/server.cpp` `HandServerAuth/AUTH_PUBLICKEY|AUTH_SIGNATURE` 与 `src/common/auth.cpp` `GetPublicKeyinfo/RsaSignAndBase64`：握手回传 `hostname + "\f" + PEM 公钥`；对 daemon token 做 `RSA-PSS / SHA-512 / MGF1-SHA512 / saltlen=digest` 签名并 Base64。
- `src/host/server_for_client.cpp`、`src/host/client.cpp`：CLI 与服务端的回环 TCP 控制通道（`HdcServerForClient` + `HdcClient`），内嵌实现即复用这两条路径。
- `src/host/server.cpp` `HdcServer::Initial(listenString)`、`WorkerPendding()`：内嵌宿主线程的启动方式。

## 2. UiTest 命令行能力（uitest）

- 官方文档：`https://gitee.com/openharmony/docs/blob/master/zh-cn/application-dev/application-test/uitest-guidelines.md`（UiTest 命令行能力章节）
- 官方源码：`https://gitee.com/openharmony/testfwk_arkxtest`（`uitest/input/ui_input.cpp`、`uitest/server/server_main.cpp`、`uitest/core/ui_action.cpp`）

依据要点：
- `uitest --version` 输出工具版本；`uitest help` / `uitest uiInput help` 输出用法。
- `uitest screenCap -p <savePath>`：PNG 截图，路径只支持 `/data/local/tmp/` 下；成功输出 `ScreenCap saved to <path>`，失败 `ScreenCap failed: …`；`-d <displayId>` 多屏（API 20+）。
- `uitest dumpLayout -p <path>`：控件树 JSON（端侧暂未用于决策，仅暴露构造器）。
- `uitest uiInput` 子命令与约束（源码确认）：`click / doubleClick / longClick <x> <y>`（`argc` 必须为 5，`x,y > 0`，否则输出 `Please confirm that the coordinate values are correct.`）；`swipe / drag <from_x> <from_y> <to_x> <to_y> [velocity 200..40000，默认 600]`（越界会打印 warning 并用默认速度；`drag` 在 Decompose 时额外带 `longClickHoldMs` 按压阶段）；`fling <…> [velocity] [stepLength]`；`dircFling <0..3> [velocity] [stepLength]`；`inputText <x> <y> <text>`（先点击 x,y 并延时 500 ms 再注入文本）；`text <text>`（API 18+，在当前焦点处输入，参数个数必须为 4）；`keyEvent <keyCode...>`（`Back/Home/Power` 单词仅支持单键；数字 keyID 最多 3 个，组合键修饰键在前，如 `keyEvent 2072 2038` 为 Ctrl+V、`2047 2038` 为 Shift+V）。
- 关键回执特性：`UiActionInput` 各分支在驱动失败时仍可能返回 `EXIT_SUCCESS`，并通过 `std::cout << exception_.message_` 输出消息；成功时输出 `No error`。因此端侧 `parseUiInputReceipt` 以文本判定成功/失败，而不是退出码。
- 输入坐标单位为物理屏幕像素（px）。

## 3. uinput

- 官方文档：`https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/uinput`（2026-09-20 修订）
- 依据要点（全部命令与范围取自该页）：
  - 触摸 `-T`：`-c <dx> <dy> [click interval]` 单击；`-d <dx> <dy>` 按下、`-u <dx> <dy>` 抬起；`-i <time>` 设置事件间隔（如 `uinput -T -d 100 100 -i 650 -u 100 100` 长按）；`-m <dx1> <dy1> <dx2> <dy2> [-k keep time] [smooth time]` 移动滑动（最多三指）；`-g <dx1> <dy1> <dx2> <dy2> [press time] [total time]` 拖拽。
  - 键盘 `-K`：`-d <keyCode>`、`-u <keyCode>`、`-l <keyCode> [3000..15000]`、`-r`、`-i <time>`、`-t <text>`（仅 ASCII，最大 2000 字符，不可与其他命令组合）。组合键通过一次调用内多次 `-d`/`-u`（如 `uinput -K -d 2072 -d 2017 -i 60 -u 2017 -u 2072`）实现；双指/多指滑动 `-m` 的位置参数为 `[-k keep time] [smooth time]`，端侧显式写 `-k 0 <smooth>` 避免歧义。
  - 鼠标 `-M`：`-m <dx> <dy>`、`-c <buttonId>`、`-s <number>` 滚轮、`-g` 拖拽、`-b` 双击、`-i` 间隔；`enable_key_status <0|1> [duration]`（API 22+）。
  - 坐标单位同为物理 px；帮助 `uinput -?`。
- 实现映射见 `README.md` 表格；`Uinput.ets` 中长按、双击、滑动、拖拽、组合键均为上述命令的组合。

## 4. 截屏（snapshot_display）

- 官方文档：DevEco Studio 截屏 `https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/ide-screenshot`
- 依据要点：`hdc shell snapshot_display -f /data/local/tmp/0.jpeg`（`-f` 指定设备侧存储路径，不指定会显示默认路径），再用 `hdc file recv /data/local/tmp/0.jpeg` 取回到本地。端侧用 `.jpeg` 后缀获得 JPEG，经 `file recv` 拉回应用沙箱；`file recv` 不可用时用设备 `/bin/base64`（`usage: base64 [-di] [-w COLUMNS] [FILE...]`，默认每 76 列换行）回传并由端侧解码；仍不可用时回退 `uitest screenCap -p /data/local/tmp/xxx.png`。实测设备 `uitest screenCap` 输出 `ScreenCap saved to <path>`。

## 5. 键值表（@ohos.multimodalInput.keyCode）

- 官方 API 参考：`https://gitee.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-input-kit/js-apis-keycode.md`
- 依据要点：`KEYCODE_HOME=1`、`KEYCODE_BACK=2`（系统返回键，端侧 `back` 映射到 2）、`KEYCODE_POWER=18`、`KEYCODE_VOLUME_UP=16`、`VOLUME_DOWN=17`、数字 `0-9 = 2000+digit`、方向 `UP=2012/DOWN=2013/LEFT=2014/RIGHT=2015/CENTER=2016`、字母 `A=2017 … Z=2042`、`ALT_LEFT=2045/RIGHT=2046`、`SHIFT_LEFT=2047/RIGHT=2048`、`TAB=2049`、`SPACE=2050`、`ENTER=2054`、`DEL=2055`（退格 Backspace，端侧 `backspace` 映射到 2055）、`ESCAPE=2070`、`FORWARD_DEL=2071`（正向 Delete）、`CTRL_LEFT=2072/RIGHT=2073`、`META_LEFT=2076/RIGHT=2077`、`F1..F12=2090..2101`。`agent/Keys.ets` 按此表实现并保留 Delete/Del 策略拦截。

## 6. 能力探测辅助命令

- `hidumper`（`https://gitee.com/openharmony/docs/blob/master/zh-cn/application-dev/dfx/hidumper.md`）：`hidumper -s WindowManagerService -a '-a'` 输出窗口表（`WindowName DisplayId Pid WinId Type Mode Flag ZOrd Orientation [x y w h] ...`）与 `Focus window: <WinId>`，其后还有 `All Focus window:`、`Total window num:` 行；`Control/Focus.ets` 严格以 `startsWith('Focus window:')` 解析（实测行示例：`ohos0 0 57567 1719 1 1 0 -1 0 [ 0 0 1224 2776 ] ...`、`Focus window: 1704`），解析失败退化为整屏比对。
- `aa` 工具（`https://gitee.com/openharmony/docs/blob/master/zh-cn/application-dev/tools/aa-tool.md`）：`aa start -a <AbilityName> -b <BundleName>`、`aa force-stop <BundleName>`；`build.ps1 -Install` 安装后用它启动应用。`power-shell wakeup` 用于尝试点亮屏幕（失败不阻断）。

## 7. 端侧应用开发 API（HarmonyOS 7 / API 26，DevEco Studio 26 SDK）

以下均按本机 SDK（`D:/DevEcoStudio26/sdk/default/openharmony`，API 26，`sdk-pkg.json` displayName `HarmonyOS 26.0.0`）的类型声明核对：
- CryptoArchitectureKit：`CryptoArchitectureKit/crypto_asym_key.h`（`RSA3072` 生成、`OH_CryptoAsymKeyGenerator_Convert`、`OH_CryptoPubKey_Encode` PEM/X509、`OH_CryptoPrivKey_Encode` PEM/PKCS8）、`crypto_signature.h`（`RSA|PSS|SHA512|MGF1_SHA512`，API 20+）、`crypto_common.h`（`Crypto_DataBlob`、`OH_Crypto_FreeDataBlob`）；链接 `libohcrypto.so`。
- Image Kit（`@kit.ImageKit`）：`createImageSource(fd)`、`getImageInfo()`、`createPixelMap({desiredSize, desiredPixelFormat: RGBA_8888})`、`getImageInfo()` 复核实际解码尺寸、`readPixelsToBuffer`、`createImagePacker().packToData(pixelMap, {format:'image/jpeg', quality})`、`createPixelMap(buffer, InitializationOptions)`。
- Network Kit（`@kit.NetworkKit`）：`http.createHttp()`、`requestInStream(url, options): Promise<number>`、事件 `on('headersReceive'|'dataReceive'|'dataEnd')`、`destroy()`；`connection.getAllNets()/getConnectionProperties(netHandle)` 读取 `interfaceName` 与 `linkAddresses[].address.address` 校验本机地址并自动回填本机 IPv4。
- ArkUI：`display.getDefaultDisplaySync()` 自动读取屏幕 `width/height`（px），用于界面展示与截图像素校准；`common.UIAbilityContext.moveAbilityToBackground()` 将应用退到后台执行任务；`PiPWindow.create(config)`（`templateType: VIDEO_PLAY`、`componentController` 绑定页面内 `XComponentType.SURFACE`、`customUIController: NodeController` 叠加自定义 UI、`contentWidth/contentHeight` 设定比例）、`PiPController.startPiP()/stopPiP()` 用于画中画实时展示操作过程；`BuilderNode`/`NodeController`/`wrapBuilder` 用于动态刷新画中画自定义 UI（`wrapBuilder` 为 ArkTS 全局内建，不从 `@kit.ArkUI` 导入）。
- Background Tasks Kit（`@kit.BackgroundTasksKit`）：`backgroundTaskManager.startBackgroundRunning(context, bgModes: string[], wantAgent)`（API 12+ 多类型重载，返回 `ContinuousTaskNotification`）/ `updateBackgroundRunning(context, bgModes)` / `stopBackgroundRunning(context)`；`module.json5` 的 `abilities[]` 需声明 `backgroundModes: ["dataTransfer","location"]`，并声明 `ohos.permission.KEEP_BACKGROUND_RUNNING`（实测未声明 backgroundModes 时返回 `9800005 The bgMode is invalid`；`on('connect')` 之外的监听不影响）。SDK 文档与开发者问答要点：`DATA_TRANSFER` 低速会被 `SYSTEM_SUSPEND_DATA_TRANSFER_LOW_SPEED(4)` 挂起、进度长时间不更新会取消，需通过实际传输与 `updateBackgroundRunning` 更新；`LOCATION` 长时间未使用会被 `SYSTEM_SUSPEND_LOCATION_NOT_USED(8)` 挂起、设备静止过久会被 `SYSTEM_SUSPEND_POSITION_NOT_MOVED(15)` 挂起，需真实订阅定位（`APPROXIMATELY_LOCATION` 即可调用 `geoLocationManager.on('locationChange')`；完整后台定位另需 `LOCATION_IN_BACKGROUND`，本调试签名未声明）。`continuousTaskCancel` / `continuousTaskSuspend` 监听可取得取消/挂起原因码。
- Location Kit（`@kit.LocationKit`）：`geoLocationManager.isLocationEnabled()`、`on('locationChange', ContinuousLocationRequest{interval, locationScenario: UserActivityScenario.DAILY_LIFE_SERVICE}, callback)`、`off('locationChange', callback)`、`getCurrentLocation(): Promise<Location>`；`ohos.permission.APPROXIMATELY_LOCATION` 为 normal/user_grant，可用 `abilityAccessCtrl.requestPermissionsFromUser` 弹窗申请；`ohos.permission.LOCATION_IN_BACKGROUND` 虽为 normal/user_grant 但 `provisionEnable: false`，需用户在系统设置中手动授予。
- Network Kit 服务端（`@kit.NetworkKit` 的 `socket`）：`constructTCPSocketServerInstance()` / `constructTLSSocketServerInstance()`；`TLSSocketServer.listen(TLSConnectOptions{address: NetAddress{address,port,family:1}, secureOptions: TLSSecureOptions{cert,key,protocols:[TLSv12,TLSv13],useRemoteCipherPrefer}, ALPNProtocols:['http/1.1']})`；`TLSSocketServer.on('connect'|'error')` 必须在 `listen()` 成功后注册（d.ts 注明 only after listen is successfully called；实测提前注册收不到 connect 事件，表现为 TLS 握手成功但无 HTTP 响应）；`TLSSocketConnection.on('message'|'close'|'error')`、`send(ArrayBuffer)`、`close()`，`SocketMessageInfo{message: ArrayBuffer, remoteInfo: SocketRemoteInfo}`。
- CryptoArchitectureKit（`@kit.CryptoArchitectureKit`，ArkTS）：`createAsyKeyGenerator('RSA2048'/'RSA2048|PRIMES_2').generateKeyPair()`、`priKey.getEncodedPem('PKCS8')`、`pubKey.getEncodedDer('X509')`、`createSign('RSA2048|PKCS1|SHA256').init(priKey).sign(DataBlob)`、`createMd('SHA256').update(DataBlob).digest()`、`util.Base64Helper().encodeToStringSync(Uint8Array)`；用最小 ASN.1 DER 拼装 X.509 v3（CN=Skydive OHOS、SAN IP+DNS localhost、CA:TRUE、keyUsage、EKU serverAuth），每轮开启现生成证书并由 OpenSSL 验证通过。
- 权限补充：`ohos.permission.APPROXIMATELY_LOCATION`（user_grant，模糊定位，用于后台保活定位模式）；`INTERNET` 同时用于 HTTPS 客户端与 TLS 服务端监听。
- 实况窗/悬浮窗权限核对：`ohos.permission.FLOAT_VIEW`（user_grant，system_basic，API 26，需 ACL/场景白名单）、`ohos.permission.USE_FLOAT_BALL`（system_basic）、`ohos.permission.SYSTEM_FLOAT_WINDOW`（system_basic）；`notificationManager.SlotType.LIVE_VIEW` / `ContentType.NOTIFICATION_CONTENT_LIVE_VIEW` 仅系统应用或系统代理可创建；LiveViewKit `startLiveView` 需要应用申请实况窗权益（未开通报 1003500005）。普通签名应用不可使用，故选用无需额外权限的 PiP 画中画承载操作过程预览。
- ArkData：`preferences.getPreferencesSync/putSync/getSync/flushSync` 保存设置。
- ArkTS 基础库（`@kit.ArkTS`）：`util.TextEncoder.create('utf-8').encodeInto()`、`util.TextDecoder.create('utf-8').decodeToString()`、`util.Base64Helper().encodeToStringSync()`。
- CoreSpeechKit（`@kit.CoreSpeechKit`）：`speechRecognizer.createEngine({ language: 'zh-CN', online: 1, extraParams: { 'locate': 'CN', 'recognizerMode': 'short' } })` 离线短语音引擎（单次 ≤60 秒）；`setListener(RecognitionListener)`；`startListening({ sessionId, audioInfo: { audioType: 'pcm', sampleRate: 16000, soundChannel: 1, sampleBit: 16 } })`；`writeAudio(sessionId, Uint8Array)` 仅接受 640 或 1280 字节；`finish(sessionId)` / `cancel(sessionId)` / `shutdown()`；回调 `onStart` / `onEvent(1=开始说话, 3=说话停止)` / `onResult({ isFinal, isLast, result })` / `onComplete` / `onError`；`canIUse('SystemCapability.AI.SpeechRecognizer')` 探测能力。真机实测短语音引擎在静音后会自动返回 `isLast`/`onComplete` 结束本段，故 `SpeechInput` 累积段落并在 80 ms 后开启新 `sessionId` 透明续接，单段 50 秒主动 `finish` 轮换。
- AudioKit（`@kit.AudioKit`）：`audio.createAudioCapturer({ streamInfo: { samplingRate: SAMPLE_RATE_16000, channels: CHANNEL_1, sampleFormat: SAMPLE_FORMAT_S16LE, encodingType: ENCODING_TYPE_RAW }, capturerInfo: { source: SOURCE_TYPE_MIC, capturerFlags: 0 } })`；`start()`、`read(640, true): Promise<ArrayBuffer>`、`stop()`、`release()`。
- 闪控球（`@kit.ArkUI` `floatingBall`，API 20+）：`isFloatingBallEnabled()`、`create({ context })`、`controller.on('click', cb)`、`on('stateChange', cb)`（STARTED=1 / STOPPED=2）、`onDestroy(cb)`、`startFloatingBall({ template: FloatingBallTemplate.NORMAL, title, content, backgroundColor })`、`updateFloatingBall(...)`（content ≤64 字节，本项目 `utf8Limit` 截断到 60 字节）、`stopFloatingBall()`、`off(...)` / `offDestroy(...)`；需 `ohos.permission.USE_FLOAT_BALL`（system_grant、system_basic），必须由 DevEco Studio 自动签名 profile 的 `acls.allowed-acls` 授予（本项目 profile 由用户在 DevEco 重新生成，包含 `USE_FLOAT_BALL`；未复用其他项目签名）。
- 画中画语音控件（`PiPWindow`）：`templateType: PiPWindow.PiPTemplateType.VIDEO_CALL`、`controlGroups: [PiPWindow.VideoCallControlGroup.MICROPHONE_SWITCH]`；`controller.on('controlEvent', (e: ControlEventParam) => e.controlType === PiPControlType.MICROPHONE_SWITCH / HANG_UP_BUTTON)`；`controller.updatePiPControlStatus(PiPControlType.MICROPHONE_SWITCH, PiPControlStatus.OPEN / CLOSE)`；`on('stateChange', (state: PiPState, reason: string))`、`off('stateChange')`（无 callback 参数重载）；自定义 UI 不可响应点击，交互只能依赖系统控制面板按钮；`VIDEO_PLAY` 模板的 `VideoPlayControlGroup` 只有 `VIDEO_PREVIOUS_NEXT`/`FAST_FORWARD_BACKWARD`，因此语音入口使用 `VIDEO_CALL`。系统同一时间仅支持一个 PiP 窗口，任务运行时若语音 PiP 已开启则保留语音 PiP（跳过 `PipOverlay`）。
- 画中画尺寸与后台限制：`PiPConfiguration.defaultWindowSizeType` 0=沿用上次、1=小窗、2=大窗（API 19+，本项目任务预览与语音 PiP 均用 1）；`PiPController.updateContentSize(width,height)` 只更新内容宽高比；`PiPController.getPiPWindowInfo()/isPiPActive()` 可查询窗口尺寸/活跃状态。安全约束：**应用处于后台时不允许调用 `startPiP()`**（失败返回 1300013 / 1300015，官方论坛与开发指导明确要求退后台前/前台执行 create 与 autoStart 设置），因此无法在后台任务每轮截屏前 `stopPiP()` 再恢复隐藏画中画。
- 原生读取 `/proc/net/tcp(6)`：`libskydive_hdc.so` 新增 NAPI `wirelessPort()`，扫描状态 `0A`（LISTEN）且本地地址为 `00000000` / 全零 IPv6 的端口（设备上即 `hdcd` 无线调试监听端口），用于自动填无线调试地址；若应用沙箱无法读取该文件则返回空串并由界面退回手动端口。
- 后台任务与权限：`module.json5` 权限增加 `ohos.permission.MICROPHONE`（user_grant，`abilityAccessCtrl.requestPermissionsFromUser` 弹窗申请）；`backgroundModes: ["dataTransfer","location","audioRecording"]`，聆听期间通过 `backgroundTaskManager.updateBackgroundRunning(ctx, modes)` 临时追加 `audioRecording`、结束后移除并恢复 `dataTransfer`(+`location`)。
- 签名与 profile 校验：`hap-sign-tool.jar verify-profile -inFile <p7b> -outFile <json>` 可解析 `acls.allowed-acls` 与 `issuer`；本机 DevEco 自动签名 profile 在 `<用户目录>/.ohos/config/default_ohos_*.p7b`（`issuer: app_gallery`）；本地用 SDK OpenHarmony 测试 CA 自签的 profile/HAP 虽然本地校验通过，但设备安装报 `9568257 fail to verify pkcs7 file`。
- 权限：`ohos.permission.INTERNET`、`ohos.permission.GET_NETWORK_INFO`、`ohos.permission.KEEP_BACKGROUND_RUNNING`、`ohos.permission.APPROXIMATELY_LOCATION`、`ohos.permission.MICROPHONE`、`ohos.permission.USE_FLOAT_BALL`（`entry/src/main/module.json5`）。
- 资源：`resources/rawfile/mobile.html` 通过 `resourceManager.getRawFileContentSync('mobile.html')` + `util.TextDecoder.create('utf-8').decodeToString()` 读取并作为局域网首页返回；页面脚本使用原生 `<details>/<summary>` 实现逐轮轨迹默认折叠（无需额外框架），通过同源 `GET /api/state`（1 秒轮询，仅在 `revision` 变化时重绘）与 `POST /api/command` 与手机共享会话交互。
- 文本粘贴链路：`uitest uiInput help` 无独立 paste 子命令；`uitest` 源码 `ui_driver.cpp/InputText` 对非 ASCII（按 UTF-8 字节逐字符）或 >200 字节文本调用 `PutTextToClipboard` + `CombinedKeys(KEYCODE_CTRL, KEYCODE_V)`，失败时仍可能输出 `No error`。自建粘贴用 `@kit.BasicServicesKit` 的 `pasteboard` 写剪贴板（仅 `getData` 需 `ohos.permission.READ_PASTEBOARD`，`setData` 无需权限）；ArkUI `text_input_client.cpp` 将 `KeyComb(KEY_PASTE)` 与 `KeyComb(KEY_V, KEY_CTRL)` 都映射到 `HandleOnPaste`，因此可注入 `uitest uiInput keyEvent 2072 2038`（Ctrl+V）或 `keyEvent 2622`（KEYCODE_PASTE）触发粘贴。
- 控件树（`uitest dumpLayout -p <path>`）：输出 JSON 根节点为 `{ "attributes": {...}, "children": [...] }`（多窗口时为数组），`attributes` 含 `type`、`text`、`id`、`description`、`accessibilityId`、`bounds`（形如 `"[x1,y1][x2,y2]"`，物理像素）、`origBounds`、`clickable`、`longClickable`、`scrollable`、`checkable`、`checked`、`selected`、`focused`、`enabled`、`hostWindowId` 等（字段值多为字符串）；应用经 `hdc file recv`/base64 拉回后由 `control/UiTree.ets` 解析、裁剪（上限 48 节点/6000 字符）、按模型截图尺寸缩放 `bounds` 与中心点、脱敏密码类文本，并跳过不可见/装饰节点与本应用（`com.skydive.ohos`）窗口。来源：OpenHarmony `testfwk_arkxtest` uitest dumpLayout 与设备实测文档（gitee awesome-hdc 示例）。
- 偏好与设置：`preferences` 键 `turnsCap`（默认 512，范围 1–2048）保存行动轮次上限，旧键 `maxTurns` 不再读取以避免旧版强制 64 的残留值；`actionDelayMs`（默认 200，单位 ms，范围 0–10000）保存动作执行后延时；`systemPrompt`（字符串，空则使用内置 `SYSTEM_PROMPT`）保存设置页编辑的系统提示词；`uiTreeEnabled`（布尔，默认 true）保存控件树手动开关（开启时按需获取：仅模型 `ui_tree` 动作触发下一轮 `dumpLayout`）。
- 工程配置：`compatibleSdkVersion/targetSdkVersion: "26.0.0"`（API 26 参数格式由 hvigor 校验，要求 `<major>[.<minor>[.<patch>]]`，不再使用旧版 `"x.y.z(N)"` 写法）。
- 内嵌 dsh-Go 引擎相关（API 26，`@kit.NetworkKit` / `@kit.ArkTS` / `@ohos.*`）：
  - 原生库打包：`entry/libs/arm64-v8a/*.so` 由 hvigor 自动打入 HAP 的 `libs/arm64-v8a/`；`module.json5` 设置 `"compressNativeLibs": true, "extractNativeLibs": true, "libIsolation": false`（与 dsh-Go 一致，`libdsh_host.so` 才能按 `nativeLibraryPath` 解析 `libnode.so` 等依赖）；`entry/build-profile.json5` 的 `buildOption.resOptions.ignoreResourcePattern: [".DS_Store"]` 避免 restool 默认丢弃点文件。
  - 动态 NAPI 模块：`import('libdsh_host.so')` 返回模块对象，默认导出在 `.default`（`entry/src/main/cpp/types/libdsh_host/index.d.ts` 通过 `oh-package.json5` 的 `file:` 依赖提供类型）；`start(HostOptions)` / `getState()` / `drainEvents()` / `stop()`，宿主为单例（一进程仅可启动一次 Node）。
  - 运行时归档解压：`resourceManager.getRawFd('dsh-runtime/runtime.zip')` 取描述符，`fs.read(fd, buffer, {offset, length})` 分块读取，`zlib.createZip()` + `inflateInit2(..., -15)` + `inflate(...)` + `getZStream()` + `inflateEnd({})` 解压 raw deflate 成员，`zlib.createChecksum().crc32(crc, chunk)` 校验 CRC；`@ohos.file.hash` 的 `hash(path, 'sha256')` 校验 SHA-256。
  - 回环 HTTP（`@kit.NetworkKit` 的 `http`）：`createHttp().request(url, { method, header, extraData, expectDataType: STRING, usingCache: false, maxRedirects: 0, connectTimeout, readTimeout })`；`HttpResponse.cookies` 返回服务器 `Set-Cookie` 原文（登录 `GET /?token=…` 返回 303 时直接读取 `dsh-auth-*` Cookie，后续请求手动带 `Cookie` 头）；`resp.destroy()` 释放。
  - 多路 WebSocket（`@kit.NetworkKit` 的 `webSocket`）：`createWebSocket()` → `on('open'|'message'|'close'|'error')` → `connect(wsUrl, { header: { Cookie } })`（`WebSocketRequestOptions.header`）→ `send(string)` / `close()`；单连接上以 JSON 帧 `open/item/end/error/cancel` 复用 `$events` 与 `session/follow` 流。
  - DSH 引擎协议（来自 dsh-Go `packages/dsh_client`）：一元 `POST /api/<endpoint>` 请求体 `{"type":"client-request","rpcId":"<uuid>","method":"<endpoint>","payload":{"args":{…}}}`，响应 `{"type":"server-response","rpcId":"…","result":{"ok":true,"value":…}}`（业务错误 HTTP 200 且 `ok:false`；401/403/404 为传输层拒绝）；登录 `GET /?token=<launch token>` → `303` + `Set-Cookie: dsh-auth-…=v1.…`；`$events` 流首项必须为 `{"type":"ready","clientId":"…","host":{"home":"…"}}`；审批/提问以 `waterfall` 帧到达，需 `$events/result {clientId, eventId, outcome}` 应答（允许一次 `{kind:'result',value:'allowed-once'}`，拒绝 `{kind:'rejected',error:{name,message,code}}`）；会话接口 `session/create {request:{cwd}}`、`session/selectModel {request:{sessionId,provider,model,reasoningEffort}}`、`session/prompt {request:{requestId,sessionId,mode:'queue'|'steer',content:[{type:'text',text}]}}`、`session/cancel {request:{sessionId}}`、`session/follow {request:{address:{kind:'session',sessionId},assistantStream:true,maxMessages,turnWindow}}`；`models/catalog` 返回 `default` 与 `groups`；凭证 `credentials/set {ref:'DEEPSEEK_API_KEY', value}` 写入 `$DSH_HOME/.credentials.yaml`；引擎默认模型 `deepseek-official/deepseek-flash`（`dsh-base/cordis.patch.yml` 的 `agent-default-model`）。

## 8. 第三方组件的官方来源

- `developtools_hdc`：Apache-2.0（`https://gitee.com/openharmony/developtools_hdc/blob/master/LICENSE`）。
- `third_party_bounds_checking_function`（securec）：木兰宽松许可证第 2 版（`https://gitee.com/openharmony/third_party_bounds_checking_function`）。
