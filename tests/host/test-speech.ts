/**
 * Unit tests for SkydiveSpeechExtractor: model replies (text1 ink, label,
 * text deltas) are surfaced for PiP, while typing/coordinates stay private.
 */
import { SkydiveSpeechExtractor, extractSpeechFromCommand } from './HostSpeechText';

function assert(cond: boolean, label: string): void {
  if (!cond) {
    throw new Error(`FAIL: ${label}`);
  }
  console.log(`PASS: ${label}`);
}

function main(): void {
  assert(extractSpeechFromCommand({ type: 'computer.ink', tool: 'text1', text: '已完成' }) === '已完成',
    'computer.ink text1 提取为回复');
  assert(extractSpeechFromCommand({ type: 'text1', points: [[10, 20]], text: '@label 点击这里' }) === '点击这里',
    'text1 提取并去掉 @label 前缀');
  assert(extractSpeechFromCommand({ type: 'computer.text', text: '秘密输入内容' }) === '',
    'computer.text（输入到应用）不被当成模型说话');
  assert(extractSpeechFromCommand({ type: 'computer.click', x: 1, y: 2 }) === '',
    'click 坐标不产生说话文本');
  assert(extractSpeechFromCommand({ type: 'computer.confirm', title: '要发送消息吗？' }) === '请确认：要发送消息吗？',
    'confirm 标题显示为请确认提示');

  const ex = new SkydiveSpeechExtractor();
  const delta1 = ex.feed(JSON.stringify({ type: 'computer.commands', batch_seq: 1, updates: [
    { op: 'delta', command_id: 'c1', field: 'text', append: '我正在' }
  ] }));
  const delta2 = ex.feed(JSON.stringify({ type: 'computer.commands', batch_seq: 2, updates: [
    { op: 'delta', command_id: 'c1', field: 'text', append: '打开微信' }
  ] }));
  const ready = ex.feed(JSON.stringify({ type: 'computer.commands', batch_seq: 3, updates: [
    { op: 'ready', command_id: 'c1', command: { type: 'computer.ink', tool: 'text1', text: '我正在打开微信' } }
  ] }));
  assert(delta1 === '我正在' && delta2 === '打开微信' && ready === '',
    '流式 delta 实时输出，ready 不重复已流式显示的文本');

  const label = ex.feed(JSON.stringify({ type: 'computer.label.updated', title: '已进入聊天页' }));
  assert(label === '已进入聊天页', 'label.updated 作为模型状态文本');
  assert(ex.feed('not json') === '', '非法 JSON 安全忽略');
}

main();
