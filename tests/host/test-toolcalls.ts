/**
 * 验证托管服务端 computer.* 命令流能否模拟出 ohos 原生 toolcall JSON。
 * 运行：node --experimental-strip-types ohos-adapter/test-toolcalls.ts
 */

import { ToolCallTranslator, TOOLCALL_SUPPORT } from './ToolCallTranslator';

function assert(cond: boolean, label: string): void {
  if (!cond) {
    throw new Error(`FAIL: ${label}`);
  }
  console.log(`PASS: ${label}`);
}

function isOhosAction(json: string, width: number, height: number): boolean {
  const obj = JSON.parse(json) as Record<string, Object>;
  const action = obj['action'];
  if (typeof action !== 'string') {
    return false;
  }
  const allowed = ['tap', 'double_tap', 'long_press', 'swipe', 'press_key', 'input_text',
    'inspect', 'ui_tree', 'web_search', 'web_fetch', 'progress', 'wait', 'ask', 'finish'];
  if (!allowed.includes(action)) {
    return false;
  }
  const fields: Record<string, string[]> = {
    'tap': ['action', 'x', 'y'],
    'double_tap': ['action', 'x', 'y'],
    'long_press': ['action', 'x', 'y'],
    'swipe': ['action', 'from_x', 'from_y', 'to_x', 'to_y', 'duration_ms'],
    'press_key': ['action', 'key'],
    'input_text': ['action', 'text'],
    'progress': ['action', 'step', 'note'],
    'wait': ['action'],
    'ask': ['action', 'text'],
    'finish': ['action', 'text']
  };
  const keys = Object.keys(obj);
  const expected = fields[action];
  if (expected === undefined || keys.length !== expected.length) {
    return false;
  }
  for (const k of expected) {
    if (!keys.includes(k)) {
      return false;
    }
  }
  if ('x' in obj) {
    const x = obj['x'] as number;
    const y = obj['y'] as number;
    if (!Number.isInteger(x) || !Number.isInteger(y) || x < 0 || y < 0 || x >= width || y >= height) {
      return false;
    }
  }
  return true;
}

function main(): void {
  const W = 720;
  const H = 1634;
  const tr = new ToolCallTranslator({ frameWidth: W, frameHeight: H, inkReplyKind: 'finish' });
  const all: string[] = [];

  const tap = tr.translate({ type: 'computer.click', x: 360, y: 800 }, 'cmd_tap', 1000);
  assert(tap.length === 1 && JSON.parse(tap[0].json)['action'] === 'tap', 'computer.click → tap');
  assert(isOhosAction(tap[0].json, W, H), 'tap 符合 ohos Actions.decodeAction 契约');
  all.push(JSON.parse(tap[0].json)['action'] as string);

  const dbl1 = tr.translate({ type: 'computer.click', x: 360, y: 800 }, 'cmd_d1', 2000);
  const dbl2 = tr.translate({ type: 'computer.click', x: 362, y: 801 }, 'cmd_d2', 2150);
  assert(JSON.parse(dbl1[0].json)['action'] === 'tap' && JSON.parse(dbl2[0].json)['action'] === 'double_tap',
    '300ms 内同点两次 click → tap + double_tap');
  all.push('double_tap');

  tr.translate({ type: 'computer.drag', from: { x: 100, y: 200 } }, 'cmd_lp1', 3000);
  const lp = tr.translate({ type: 'computer.release', x: 100, y: 200 }, 'cmd_lp2', 3400);
  assert(lp.length === 1 && JSON.parse(lp[0].json)['action'] === 'long_press', '无终点 drag + 同点 release → long_press');
  assert(isOhosAction(lp[0].json, W, H), 'long_press 符合 ohos 动作契约');
  all.push('long_press');

  tr.translate({ type: 'computer.hold', button: 'left', x: 200, y: 400 }, 'cmd_h1', 4000);
  const lp2 = tr.translate({ type: 'computer.release' }, 'cmd_h2', 4200);
  assert(lp2.length === 1 && JSON.parse(lp2[0].json)['action'] === 'long_press', 'hold(left)+release → long_press');

  const swipe = tr.translate({ type: 'computer.drag', from: { x: 360, y: 1200 }, to: { x: 360, y: 400 } }, 'cmd_sw', 5000);
  assert(swipe.length === 1 && JSON.parse(swipe[0].json)['action'] === 'swipe', 'drag 有终点 → swipe');
  assert(isOhosAction(swipe[0].json, W, H), 'swipe 符合 ohos 动作契约');
  all.push('swipe');

  const scroll = tr.translate({ type: 'computer.scroll', delta_y: -240 }, 'cmd_sc', 5500);
  assert(scroll.length === 1 && JSON.parse(scroll[0].json)['action'] === 'swipe' &&
    (JSON.parse(scroll[0].json)['to_y'] as number) < (JSON.parse(scroll[0].json)['from_y'] as number),
    'computer.scroll 负 delta_y → 上滑 swipe');

  const key = tr.translate({ type: 'computer.press', key: 'return' }, 'cmd_key', 6000);
  assert(key.length === 1 && JSON.parse(key[0].json)['action'] === 'press_key' &&
    JSON.parse(key[0].json)['key'] === 'enter', 'computer.press return → press_key enter');
  assert(isOhosAction(key[0].json, W, H), 'press_key 符合 ohos 动作契约');
  all.push('press_key');

  const text = tr.translate({ type: 'computer.text', text: '你好' }, 'cmd_txt', 6500);
  assert(text.length === 1 && JSON.parse(text[0].json)['action'] === 'input_text' &&
    JSON.parse(text[0].json)['text'] === '你好', 'computer.text → input_text');
  assert(isOhosAction(text[0].json, W, H), 'input_text 符合 ohos 动作契约');
  all.push('input_text');

  const ask = tr.translate({ type: 'computer.confirm', text: '确认发送？' }, 'cmd_cf', 7000);
  assert(ask.length === 1 && JSON.parse(ask[0].json)['action'] === 'ask', 'computer.confirm → ask（交用户确认）');
  assert(isOhosAction(ask[0].json, W, H), 'ask 符合 ohos 动作契约');
  all.push('ask');

  const finish = tr.translate({ type: 'computer.ink', tool: 'text1', text: '已完成' }, 'cmd_ink', 7500);
  assert(finish.length === 1 && JSON.parse(finish[0].json)['action'] === 'finish' &&
    JSON.parse(finish[0].json)['text'] === '已完成', 'computer.ink text1 → finish（可配置为 progress）');
  assert(isOhosAction(finish[0].json, W, H), 'finish 符合 ohos 动作契约');
  all.push('finish');

  const prog = tr.translate({ type: 'computer.safety.started' }, 'cmd_sf', 8000);
  assert(prog.length === 1 && JSON.parse(prog[0].json)['action'] === 'progress', 'computer.safety.* → progress');
  all.push('progress');

  assert(tr.translate({ type: 'computer.press', key: 'delete' }, 'cmd_bad1', 9000).length === 0, 'Delete 被拦截，不生成 toolcall');
  assert(tr.translate({ type: 'computer.press', key: 'win' }, 'cmd_bad2', 9000).length === 0, 'Win 修饰键被拦截');
  assert(tr.translate({ type: 'computer.text', text: 'powershell: calc' }, 'cmd_bad3', 9000).length === 0, '脚本命令文本被拦截');
  assert(tr.translate({ type: 'computer.click', x: 9999, y: 800 }, 'cmd_bad4', 9000).length === 0, '越界坐标被拦截');
  assert(tr.translate({ type: 'computer.hold', key: 'ctrl' }, 'cmd_bad5', 9000).length === 0, '无坐标 hold 不误触发 long_press');

  const unsupported = ['inspect', 'ui_tree', 'web_search', 'web_fetch', 'wait'];
  for (const name of unsupported) {
    assert(TOOLCALL_SUPPORT[name] !== undefined, `支持表覆盖 ${name}`);
  }
  assert(TOOLCALL_SUPPORT['inspect'].includes('服务端无对应协议'), 'inspect 明确标注为服务端不可调用');

  console.log('\n已模拟生成的 ohos toolcall 类型：' + all.join(' → '));
  console.log('不可由服务端直接调用的 toolcall：inspect / ui_tree / web_search / web_fetch / wait');
}

main();
