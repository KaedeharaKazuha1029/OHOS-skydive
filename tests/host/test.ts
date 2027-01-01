/**
 * 本地模拟测试：不依赖 WebRTC 与真机，验证 7maoo 托管协议 → ohos 触屏动作的完整链路。
 * 运行：bash scripts/host-logic-test.sh（或编译后 node js/host/test.js）
 */

import { buildHostOfferBody, checkOfferSdp } from './HostProfile';
import { HostBridge } from './HostBridge';
import type { DeviceExecutor, HostReceipt, HostTransport, TrajectoryStep } from './HostBridge';
import { HostCommandMapper } from './HostCommandMapper';
import type { Cmd } from './HostCommandMapper';

function assert(cond: boolean, label: string): void {
  if (!cond) {
    throw new Error(`FAIL: ${label}`);
  }
  console.log(`PASS: ${label}`);
}

class MockTransport implements HostTransport {
  sent: string[] = [];
  closed: boolean = false;
  open: boolean = true;
  send(raw: string): boolean {
    if (!this.open) return false;
    this.sent.push(raw);
    return true;
  }
  close(): void {
    this.closed = true;
    this.open = false;
  }
}

class MockDevice implements DeviceExecutor {
  cmds: Cmd[] = [];
  ids: string[] = [];
  failNext: boolean = false;
  afterStart: ((id: string) => void) | null = null;
  async execute(cmd: Cmd, id: string): Promise<HostReceipt> {
    this.cmds.push(cmd);
    this.ids.push(id);
    if (this.afterStart !== null) {
      this.afterStart(id);
    }
    if (this.failNext) {
      this.failNext = false;
      return { status: 'failed', detail: '设备执行失败', code: 'execution_failed' };
    }
    return { status: 'succeeded', detail: 'No error' };
  }
}

class MockSink {
  steps: TrajectoryStep[] = [];
  turn(step: TrajectoryStep): void {
    this.steps.push(step);
  }
}

const GOOD_SDP =
  'v=0\r\n' +
  'm=video 9 UDP/TLS/RTP/SAVPF 98\r\n' +
  'a=rtpmap:98 H264/90000\r\n' +
  'a=fmtp:98 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42001f\r\n' +
  'm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n' +
  'a=rtpmap:111 opus/48000/2\r\n' +
  'm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n' +
  'a=candidate:1 1 udp 1686052607 111.221.228.93 50000 typ srflx\r\n';

async function main(): Promise<void> {
  // 1. 工具调用声明
  const body = buildHostOfferBody(GOOD_SDP, { deviceWidth: 1224, deviceHeight: 2776, videoWidth: 720, videoHeight: 1634 });
  assert(body.session.type === 'skydive', 'Offer session.type=skydive');
  assert(body.session.computer?.platform === 'windows', 'platform 声明为 windows（android 被服务端拒绝）');
  assert(body.transport.dcid === 0 && body.transport.type === 'webrtc', 'transport 为 webrtc + dcid=0');
  assert((body.session.context ?? '').includes('HarmonyOS phone by touch'), 'context 声明手机触屏语义');
  assert(body.session.computer?.timing?.client_action_freshness === true,
    '托管服务端要求 client_action_freshness=true（false 被 invalid_session 拒绝）');
  assert(body.session.computer?.drawing === undefined, '默认不声明 drawing（style_profile=original）');
  assert(checkOfferSdp(GOOD_SDP).length === 0, 'H264 + opus + datachannel + srflx 的 Offer 校验通过');
  assert(checkOfferSdp(GOOD_SDP.replace('H264/90000', 'VP8/90000')).length > 0, '仅 VP8 的 Offer 被识别为不合规');
  const inkBody = buildHostOfferBody(GOOD_SDP, { deviceWidth: 1224, deviceHeight: 2776, videoWidth: 720, videoHeight: 1634, declareInk: true });
  assert(inkBody.session.computer?.drawing?.supported.includes('ink') === true, '声明 ink 时携带 drawing.supported');

  // 2. 桥接与命令映射
  const transport = new MockTransport();
  const device = new MockDevice();
  const sink = new MockSink();
  const mapper = new HostCommandMapper({
    frameWidth: 720,
    frameHeight: 1634,
    deviceWidth: 1224,
    deviceHeight: 2776,
    renderInk: false
  });
  let monotonicUs = 1000;
  const bridge = new HostBridge(transport, device, mapper, sink, () => monotonicUs);

  const eventId = bridge.submitTask('请点击中间按钮');
  assert(transport.sent.length === 0 && bridge.pendingOutbound() === 1, '未 open 时任务进入待发队列，不提前宣称已发送');
  bridge.transportOpen();
  const first = JSON.parse(transport.sent[0]) as Record<string, Object>;
  assert(transport.sent.length === 1, 'transportOpen 后待发任务只发送一次');
  bridge.transportOpen();
  assert(transport.sent.length === 1 && bridge.pendingOutbound() === 0, '重复 open 不重发已发送任务');
  assert(first['type'] === 'input.text.append' && first['event_id'] === eventId, '任务提交为 input.text.append');
  assert(first['source'] === 'typed' && typeof first['submission_id'] === 'string', '输入事件含 source 与 submission_id');
  assert((sink.steps[0].detail ?? '').length > 0, '任务入队时记录轨迹');

  monotonicUs = 2_060_000;
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e1',
    type: 'session.created',
    session: { id: 'rtc_u196_mock', computer: { platform: 'windows', capabilities: ['pointer', 'keyboard', 'drawing', 'timing'] } }
  }));
  assert(bridge.sessionId === 'rtc_u196_mock', '解析 session.created');
  assert(Array.isArray(bridge.serverComputer['capabilities']), '保存服务端 computer 声明');
  await bridge.handleEvent(JSON.stringify({ event_id: 'e2', type: 'input.accepted', client_event_id: eventId }));
  assert(bridge.acceptedIds.includes(eventId), '解析 input.accepted');

  // begin + delta + ready：文字增量应归并，只执行 ready
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e3', type: 'computer.commands', batch_seq: 1,
    updates: [{ op: 'begin', command_id: 'cmd_1', command_type: 'computer.click', preview: { type: 'computer.click', x: 360, y: 800 } }]
  }));
  assert(device.cmds.length === 0, 'begin 不执行动作');
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e4', type: 'computer.commands', batch_seq: 2,
    updates: [{ op: 'delta', command_id: 'cmd_1', field: 'text', append: '你好' },
      { op: 'ready', command_id: 'cmd_1', command: { type: 'computer.click', x: 360, y: 800 } }]
  }));
  assert(device.cmds.length === 1 && device.cmds[0].type === 'tap', 'computer.click 映射为 tap');
  assert(device.cmds[0].x === 612 && device.cmds[0].y === 1359, `坐标按视频帧映射到物理像素 (${device.cmds[0].x},${device.cmds[0].y})`);
  assert(device.cmds[0].type === 'tap' && device.ids[0] === 'cmd_1', '物理坐标 Cmd 携带服务端 command_id 交给设备层');

  await bridge.handleEvent(JSON.stringify({
    event_id: 'e5', type: 'computer.commands', batch_seq: 3,
    updates: [{ op: 'ready', command_id: 'cmd_2', command: { type: 'computer.text', text: '你好' } }]
  }));
  assert(device.cmds[1].type === 'input_text' && device.cmds[1].text === '你好', 'computer.text 映射为 input_text');

  await bridge.handleEvent(JSON.stringify({
    event_id: 'e6', type: 'computer.commands', batch_seq: 4,
    updates: [{ op: 'ready', command_id: 'cmd_3', command: { type: 'computer.press', key: 'return' } }]
  }));
  assert(device.cmds[2].type === 'press_key' && device.cmds[2].key === 'enter', 'computer.press return 映射为 enter');

  await bridge.handleEvent(JSON.stringify({
    event_id: 'e7', type: 'computer.commands', batch_seq: 5,
    updates: [{ op: 'ready', command_id: 'cmd_4', command: { type: 'computer.scroll', delta_y: -240 } }]
  }));
  assert(device.cmds[3].type === 'swipe' && device.cmds[3].toY < device.cmds[3].y, 'computer.scroll 负 delta_y 映射为向上滑动');

  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8', type: 'computer.commands', batch_seq: 6,
    updates: [
      { op: 'ready', command_id: 'cmd_5', command: { type: 'computer.press', key: 'win' } },
      { op: 'ready', command_id: 'cmd_6', command: { type: 'computer.press', key: 'delete' } },
      { op: 'ready', command_id: 'cmd_7', command: { type: 'computer.ink', tool: 'pen', points: ['100,200', '120,220'] } },
      { op: 'ready', command_id: 'cmd_1', command: { type: 'computer.click', x: 360, y: 800 } }
    ]
  }));
  assert(device.cmds.length === 4, '修饰键、Delete、图形 ink 与重复 command_id 均不触发设备动作');

  const results = transport.sent.filter(s => JSON.parse(s)['type'] === 'computer.command.results')
    .map(s => JSON.parse(s)['results'] as { command_id: string; status: string; timestamp: number; code?: string }[]);
  const allIds = results.reduce((acc: string[], arr) => acc.concat(arr.map(r => r.command_id)), []);
  assert(allIds.join(',') === 'cmd_1,cmd_2,cmd_3,cmd_4,cmd_5,cmd_6,cmd_7',
    `回执按命令顺序覆盖全部 7 个唯一 command_id（${allIds.join(',')}）`);
  const flat = results.reduce((acc, arr) => acc.concat(arr), [] as { command_id: string; status: string; timestamp: number; code?: string }[]);
  const byId = (id: string) => flat.find(r => r.command_id === id);
  assert(byId('cmd_1')!.status === 'succeeded' && byId('cmd_2')!.status === 'succeeded' &&
    byId('cmd_3')!.status === 'succeeded' && byId('cmd_4')!.status === 'succeeded', '可执行命令回执成功');
  assert(byId('cmd_5')!.status === 'failed' && byId('cmd_5')!.code === 'execution_failed' &&
    byId('cmd_6')!.status === 'failed' && byId('cmd_7')!.status === 'failed', '修饰键、Delete、未实现图形 ink 都回 failed/execution_failed');
  // 文字回复 ink text1 回成功并经 onSpeech 回调
  const spoken: string[] = [];
  bridge.onSpeech = (text: string): void => { spoken.push(text); };
  const countBeforeReply = device.cmds.length;
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e-reply', type: 'computer.commands', batch_seq: 60,
    updates: [{ op: 'ready', command_id: 'cmd_reply_text', command: { type: 'computer.ink', tool: 'text1', points: [[100, 200]], text: '正在帮你打开微信' } }]
  }));
  assert(device.cmds.length === countBeforeReply, 'text1 回复不执行设备触屏动作');
  assert(spoken.includes('正在帮你打开微信'), 'text1 回复文本经 onSpeech 回调给 PiP 显示');
  assert(byId('cmd_1')!.timestamp === 2_060_000 && byId('cmd_2')!.timestamp === 2_060_000 &&
    Number.isInteger(byId('cmd_1')!.timestamp), '回执时间戳使用注入的整数单调微秒');

  // 无效的重复/乱序输入不会产生第二次执行
  const eventCountBefore = transport.sent.length;
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8b', type: 'computer.commands', batch_seq: 7,
    updates: [{ op: 'ready', command_id: 'cmd_1', command: { type: 'computer.click', x: 360, y: 800 } }]
  }));
  assert(device.cmds.length === 4 && transport.sent.length === eventCountBefore, '重复 command_id 不重放也不重复回执');

  // 未在 open 前发出的回执，在传输就绪后才冲刷
  transport.open = false;
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8c', type: 'computer.commands', batch_seq: 8,
    updates: [{ op: 'ready', command_id: 'cmd_8', command: { type: 'computer.click', x: 100, y: 200 } }]
  }));
  const pendingBeforeOpen = bridge.pendingOutbound();
  const sentBeforeOpen = transport.sent.length;
  assert(device.cmds.length === 5 && pendingBeforeOpen === 1 && sentBeforeOpen === eventCountBefore,
    '通道关闭/未就绪时回执进入队列而非丢失');
  transport.open = true;
  bridge.transportOpen();
  assert(bridge.pendingOutbound() === 0 && transport.sent.length === sentBeforeOpen + 1, '通道重新 open 后补发回执');
  assert(JSON.parse(transport.sent[transport.sent.length - 1])['results'][0]['command_id'] === 'cmd_8', '补发的是对应命令回执');

  // 设备失败：保留失败状态，不伪装成功
  device.failNext = true;
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8d', type: 'computer.commands', batch_seq: 9,
    updates: [{ op: 'ready', command_id: 'cmd_fail', command: { type: 'computer.click', x: 10, y: 10 } }]
  }));
  const failResult = (JSON.parse(transport.sent[transport.sent.length - 1])['results'] as { status: string; code?: string }[])[0];
  assert(failResult.status === 'failed' && failResult.code === 'execution_failed', '设备失败回执为 failed/execution_failed');

  // 跨批次拖拽：drag -> move -> release 形成一次 swipe
  const dragStartCount = device.cmds.length;
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8e', type: 'computer.commands', batch_seq: 10,
    updates: [{ op: 'ready', command_id: 'cmd_drag', command: { type: 'computer.drag', from: { x: 100, y: 200 } } }]
  }));
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8f', type: 'computer.commands', batch_seq: 11,
    updates: [{ op: 'ready', command_id: 'cmd_move', command: { type: 'computer.move', x: 300, y: 500 } }]
  }));
  assert(device.cmds.length === dragStartCount + 0, '挂起拖拽与 move 不产生设备动作');
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8g', type: 'computer.commands', batch_seq: 12,
    updates: [{ op: 'ready', command_id: 'cmd_rel', command: { type: 'computer.release' } }]
  }));
  const dragCmd = device.cmds[device.cmds.length - 1];
  assert(device.cmds.length === dragStartCount + 1 && dragCmd.type === 'swipe', '跨批次 release 完成一次 swipe');
  assert(dragCmd.x === Math.round(100 * 1224 / 720) && dragCmd.y === Math.round(200 * 2776 / 1634) &&
    dragCmd.toX === Math.round(300 * 1224 / 720) && dragCmd.toY === Math.round(500 * 2776 / 1634), '拖拽端点均只转换为物理坐标');
  // 拖拽被其他命令中断时，旧手势不得落到之后的命令上
  const interruptStart = device.cmds.length;
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8h', type: 'computer.commands', batch_seq: 13,
    updates: [{ op: 'ready', command_id: 'cmd_drag2', command: { type: 'computer.drag', from: { x: 50, y: 60 } } }]
  }));
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8i', type: 'computer.commands', batch_seq: 14,
    updates: [{ op: 'ready', command_id: 'cmd_tap2', command: { type: 'computer.click', x: 70, y: 80 } }]
  }));
  const interrupted = (JSON.parse(transport.sent[transport.sent.length - 1])['results'] as { status: string; code?: string }[])[0];
  assert(device.cmds.length === interruptStart && interrupted.status === 'failed', '挂起拖拽被 click 中断时不执行也不伪装成功');

  // computer.confirm 不能自动点击；拒绝后同批后续命令整批失败；cancel 后可继续
  const confirmStart = device.cmds.length;
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8j', type: 'computer.commands', batch_seq: 15,
    updates: [
      { op: 'ready', command_id: 'cmd_confirm', command: { type: 'computer.confirm', title: '发送消息？', text: '确认？' } },
      { op: 'ready', command_id: 'cmd_after_confirm', command: { type: 'computer.click', x: 70, y: 80 } }
    ]
  }));
  const confirmResults = (JSON.parse(transport.sent[transport.sent.length - 1])['results'] as { command_id: string; status: string; code?: string }[]);
  assert(device.cmds.length === confirmStart && bridge.waitingConfirmationId === 'cmd_confirm', 'confirm 不触发设备动作并等待用户');
  assert(confirmResults.find(r => r.command_id === 'cmd_confirm')!.status === 'failed' &&
    confirmResults.find(r => r.command_id === 'cmd_after_confirm')!.status === 'failed', '未批准确认及其后同批命令都回 failed');
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8j2', type: 'computer.commands', batch_seq: 15,
    updates: [{ op: 'ready', command_id: 'cmd_later_confirm', command: { type: 'computer.click', x: 70, y: 80 } }]
  }));
  const laterConfirm = (JSON.parse(transport.sent[transport.sent.length - 1])['results'] as { command_id: string; status: string }[])[0];
  assert(device.cmds.length === confirmStart && laterConfirm.status === 'failed', '等待确认期间后续批次的动作也被阻断');
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8k', type: 'computer.commands', batch_seq: 16,
    updates: [{ op: 'ready', command_id: 'cmd_cancel', command: { type: 'computer.confirm.cancel' } }]
  }));
  assert(bridge.waitingConfirmationId === '', 'confirm.cancel 清除待确认状态');
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8l', type: 'computer.commands', batch_seq: 17,
    updates: [{ op: 'ready', command_id: 'cmd_after_cancel', command: { type: 'computer.click', x: 70, y: 80 } }]
  }));
  assert(device.cmds.length === confirmStart + 1, 'confirm.cancel 之后的新命令可继续执行');

  // 对象坐标 {relative} / {absolute} / dx 字段解析（官方桌面模型常用格式）
  const relMapper = new HostCommandMapper({ frameWidth: 720, frameHeight: 1634, deviceWidth: 1224, deviceHeight: 2776 });
  const relMove = relMapper.map({ type: 'computer.move', x: { relative: 100 }, y: { relative: -200 } });
  assert(relMove.kind === 'noop' && relMove.reason === '移动光标到 (460, 617)', `relative 光标对象坐标移动正确 (${relMove.reason})`);
  const absClick = relMapper.map({ type: 'computer.click', x: { absolute: 200 }, y: { absolute: 300 } });
  assert(absClick.kind === 'cmd' && absClick.cmd!.x === Math.round(200 * 1224 / 720) && absClick.cmd!.y === Math.round(300 * 2776 / 1634),
    `absolute 对象坐标点击映射为 (${absClick.cmd!.x},${absClick.cmd!.y})`);
  const badClick = relMapper.map({ type: 'computer.click', x: { bogus: 1 } });
  assert(badClick.kind === 'unsupported', '非法对象坐标不被静默当成光标中心点击');

  // 等待命令与停止：wait 结束前收到 stop 则回 failed
  const waitStart = Date.now();
  await bridge.handleEvent(JSON.stringify({
    event_id: 'e8m', type: 'computer.commands', batch_seq: 18,
    updates: [{ op: 'ready', command_id: 'cmd_wait', command: { type: 'computer.wait', ms: 40 } }]
  }));
  const waitResult = (JSON.parse(transport.sent[transport.sent.length - 1])['results'] as { command_id: string; status: string }[])[0];
  assert(waitResult.command_id === 'cmd_wait' && waitResult.status === 'succeeded' && Date.now() - waitStart >= 30,
    'computer.wait 实际等待并回执成功');

  await bridge.handleEvent(JSON.stringify({
    event_id: 'e9', type: 'error', error: { code: 'invalid_event', message: 'Expected a valid computer-profile event.' }
  }));
  assert(bridge.errors.length === 1, '解析服务端 error 事件');
  assert(sink.steps.length >= 8, `轨迹记录已生成（${sink.steps.length} 条）`);

  bridge.stop();
  assert(transport.closed === true && bridge.stopped === true, '停止时直接关闭传输，不依赖 computer.hangup');

  // 独立桥接实例：等待期间 stop 必须让 wait 回 failed 且后续入站命令不执行
  const stopTransport = new MockTransport();
  const stopDevice = new MockDevice();
  const stopBridge = new HostBridge(stopTransport, stopDevice, new HostCommandMapper({ frameWidth: 720, frameHeight: 1634, deviceWidth: 1224, deviceHeight: 2776 }), new MockSink());
  stopBridge.transportOpen();
  const waiting = stopBridge.handleEvent(JSON.stringify({
    event_id: 'stop-1', type: 'computer.commands', batch_seq: 1,
    updates: [{ op: 'ready', command_id: 'cmd_wait_stop', command: { type: 'computer.wait', ms: 200 } }]
  }));
  await new Promise(r => setTimeout(r, 20));
  const sentBeforeStop = stopTransport.sent.length;
  stopBridge.stop();
  await waiting;
  assert(stopTransport.sent.length === sentBeforeStop, '停止后连接关闭，不再发送等待命令的回执');
  await stopBridge.handleEvent(JSON.stringify({
    event_id: 'stop-2', type: 'computer.commands', batch_seq: 2,
    updates: [{ op: 'ready', command_id: 'cmd_after_stop', command: { type: 'computer.click', x: 1, y: 1 } }]
  }));
  assert(stopDevice.cmds.length === 0 && stopTransport.sent.length === sentBeforeStop, '停止后新到命令不执行也不发送');

  // 停止发生在设备动作执行期间：迟到结果不发回执，后面的同批命令也不再执行
  const lateTransport = new MockTransport();
  const lateDevice = new MockDevice();
  const lateBridge = new HostBridge(lateTransport, lateDevice, new HostCommandMapper({ frameWidth: 720, frameHeight: 1634, deviceWidth: 1224, deviceHeight: 2776 }), new MockSink());
  lateBridge.transportOpen();
  lateDevice.afterStart = (id: string): void => {
    if (id === 'cmd_inflight') lateBridge.stop();
  };
  await lateBridge.handleEvent(JSON.stringify({
    event_id: 'inflight-1', type: 'computer.commands', batch_seq: 1,
    updates: [
      { op: 'ready', command_id: 'cmd_inflight', command: { type: 'computer.click', x: 20, y: 30 } },
      { op: 'ready', command_id: 'cmd_same_batch_after_stop', command: { type: 'computer.click', x: 40, y: 50 } }
    ]
  }));
  assert(lateDevice.cmds.length === 1 && lateTransport.sent.length === 0,
    '执行中停止后丢弃迟到回执并跳过同批后续动作');

  console.log('\n全部模拟断言通过；设备动作序列：' + device.cmds.map(c => c.type).join(' → '));
}

main().catch((e: Error) => {
  console.error(e.message);
  throw e;
});
