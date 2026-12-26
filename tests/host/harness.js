'use strict';
// Host-side logic verification for the on-device phone agent loop.
const assert = require('assert');
const { runSelfTest } = require('./js/util/SelfTest.js');
const loop = require('./js/agent/AgentLoop.js');
const { RunBook, QuestionError, StoppedError } = require('./js/agent/RunBook.js');
const { ActionFormatError, decodeAction } = require('./js/agent/Actions.js');
const { Decision, Cmd, Metrics, Receipt } = require('./js/model/Types.js');
const { RgbImage } = require('./js/agent/Image.js');
const { Picture } = require('./js/agent/Fence.js');

let passed = 0;
function ok(name) {
  passed += 1;
  console.log('PASS ' + name);
}

// ---------------- 1) pure self tests ----------------
const failures = runSelfTest();
if (failures.length > 0) {
  console.error('SELFTEST FAILURES:', failures);
  process.exit(1);
}
ok('self test (keys/phone-actions/zoom/parse/base64/flow-free)');

// ---------------- helpers ----------------
function sleep(ms) { return new Promise((r) => setTimeout(r, ms)); }
function makeImg(v, w, h) {
  return RgbImage.solid(w || 64, h || 64, v, v, v);
}
class MockDevice {
  constructor(outcomes) {
    this.outcomes = outcomes.slice();
    this.executed = [];
    this.screen = 10;
  }
  snapshot(started) {
    const p = new Picture(makeImg(this.screen), started || Date.now());
    p.focus = 1;
    p.focusLabel = 'app0';
    p.deviceW = 64;
    p.deviceH = 64;
    p.jpeg = new Uint8Array([9, 8, 7]);
    return p;
  }
  async capture() {
    return this.snapshot(Date.now());
  }
  async captureFresh(after) {
    if (Date.now() <= after) await sleep(after - Date.now() + 2);
    return this.snapshot(Date.now());
  }
  async foreground() { return [1, 0]; }
  async execute(cmd, pic, id) {
    this.executed.push(cmd.type + ':' + (cmd.x || 0) + ',' + (cmd.y || 0));
    const outcome = this.outcomes.length > 0 ? this.outcomes.shift() : 'ok';
    const r = new Receipt();
    r.command_id = id;
    if (outcome === 'fail') {
      r.status = 'failed';
      r.code = 'execution_failed';
      r.detail = 'uitest 执行失败';
      return r;
    }
    r.status = 'succeeded';
    if (outcome === 'change') this.screen += 40;
    return r;
  }
}
class MockModel {
  constructor(script) {
    this.script = script.slice();
    this.calls = [];
  }
  async decide(task, jpeg, w, h, history, log, ctx, abort) {
    this.calls.push({ task, history: history.slice(), actionError: ctx.actionError, notes: ctx.notes.slice() });
    if (abort && abort()) throw new Error('前景窗口已切换');
    const step = this.script.shift();
    if (step === undefined) throw new Error('mock script exhausted');
    const m = new Metrics();
    m.first_content_ms = 5;
    m.total_ms = 9;
    const out = typeof step === 'function' ? step(ctx) : step;
    return [out, m];
  }
}
function act(cmd) { const d = new Decision(); d.kind = 'act'; d.cmd = cmd; return d; }
function finish(text) { const d = new Decision(); d.kind = 'finish'; d.text = text; return d; }
function tap(x, y) {
  const c = new Cmd(); c.type = 'tap'; c.x = x; c.y = y; return c;
}
function swipe(x, y, toX, toY) {
  const c = new Cmd(); c.type = 'swipe'; c.x = x; c.y = y; c.toX = toX; c.toY = toY; c.durationMs = 300; return c;
}
class SilentReport {
  constructor() { this.turns = []; }
  status() {} debug() {} timing() {} action() {}
  turn(step) { this.turns.push(step); }
}
async function runScenario(script, outcomes, mode, cancelBefore) {
  const device = new MockDevice(outcomes || []);
  const model = new MockModel(script);
  const report = new SilentReport();
  const book = new RunBook();
  const opts = new loop.RunOptions();
  opts.mode = mode || 'auto';
  let cancelled = cancelBefore || false;
  return { device, model, book, opts, promise: loop.runTask('test task', device, model, book, report, opts, () => cancelled) };
}

(async () => {
  // ---------------- 2) happy path ----------------
  {
    const s = await runScenario([act(tap(10, 10)), finish('完成')], ['change']);
    const result = await s.promise;
    assert.strictEqual(result, '完成');
    assert.strictEqual(s.device.executed.length, 1);
    assert.strictEqual(s.device.executed[0], 'tap:10,10');
    assert.strictEqual(s.model.calls.length, 2);
    assert.ok(s.model.calls[1].history.join(' ').includes('Input delivered'));
    ok('happy path: capture -> decide -> tap -> receipt -> finish');
  }

  // ---------------- 3) failed receipt -> feedback -> continue ----------------
  {
    const s = await runScenario([act(tap(10, 10)), finish('已修复')], ['fail']);
    const result = await s.promise;
    assert.strictEqual(result, '已修复');
    assert.strictEqual(s.device.executed.length, 1);
    assert.strictEqual(s.model.calls.length, 2);
    const err = s.model.calls[1].actionError;
    assert.ok(err && err.code === 'execution_failed' && err.detail === 'uitest 执行失败' && err.partial === true,
      'second decision must receive last_action_error');
    assert.ok(!JSON.stringify(err).includes('private'));
    ok('failed receipt -> feedback(last_action_error) -> repaired without interruption');
  }

  // ---------------- 4) invalid action format -> feedback -> continue ----------------
  {
    const bad = () => { throw new ActionFormatError('字段缺失或格式不匹配', 'tap'); };
    const s = await runScenario([bad, finish('格式修复')], []);
    const result = await s.promise;
    assert.strictEqual(result, '格式修复');
    assert.strictEqual(s.device.executed.length, 0);
    assert.strictEqual(s.model.calls.length, 2);
    assert.ok(s.model.calls[1].actionError && s.model.calls[1].actionError.code === 'invalid_action');
    ok('invalid action -> invalid_action feedback -> re-observed');
  }

  // ---------------- 5) repeated identical taps are not withheld ----------------
  {
    const s = await runScenario([act(tap(10, 10)), act(tap(10, 10)), act(tap(10, 10)), finish('完成')],
      ['ok', 'ok', 'ok']);
    const result = await s.promise;
    assert.strictEqual(result, '完成');
    assert.strictEqual(s.device.executed.length, 3, 'every model tap must execute immediately');
    assert.strictEqual(s.model.calls.length, 4);
    ok('repeated identical taps execute every turn (no withholding/stall/discard)');
  }

  // ---------------- 6) swipe executes with phone gesture ----------------
  {
    const s = await runScenario([act(swipe(10, 50, 10, 20)), finish('完成')], ['change']);
    const result = await s.promise;
    assert.strictEqual(result, '完成');
    assert.strictEqual(s.device.executed[0], 'swipe:10,50');
    ok('swipe phone gesture executed');
  }

  // ---------------- 7) wait -> immediate re-observe ----------------
  {
    const w = new Decision(); w.kind = 'wait';
    const s = await runScenario([w, finish('等待后完成')], []);
    const result = await s.promise;
    assert.strictEqual(result, '等待后完成');
    assert.strictEqual(s.device.executed.length, 0);
    ok('wait re-observes without input');
  }

  // ---------------- 8) cancel before start ----------------
  {
    const s = await runScenario([finish('never')], [], 'auto', true);
    let stopped = false;
    try { await s.promise; } catch (e) { stopped = e instanceof StoppedError; }
    assert.ok(stopped, 'cancelled loop throws StoppedError');
    ok('cancellation before first observation stops cleanly');
  }

  // ---------------- 9) preview mode returns suggestion ----------------
  {
    const s = await runScenario([act(tap(5, 6))], [], 'preview');
    let asked = null;
    try { await s.promise; } catch (e) { if (e instanceof QuestionError) asked = e.message; }
    assert.ok(asked && asked.includes('建议下一步'), 'preview returns suggestion');
    assert.strictEqual(s.device.executed.length, 0);
    ok('preview mode suggests next action without input');
  }

  // ---------------- 10) transient network failure retried ----------------
  {
    const flaky = () => { throw new Error('网络请求失败：timeout'); };
    const s = await runScenario([flaky, finish('重试成功')], []);
    const result = await s.promise;
    assert.strictEqual(result, '重试成功');
    assert.strictEqual(s.model.calls.length, 2);
    ok('transient request failure retried and recovered');
  }

  // ---------------- 11) phone-action validation sanity ----------------
  {
    const d = decodeAction('{"action":"tap","x":30,"y":30}', 720, 1634);
    assert.strictEqual(d.kind, 'act');
    let rejected = false;
    try { decodeAction('{"action":"click","x":30,"y":30}', 720, 1634); } catch (e) { rejected = e instanceof ActionFormatError; }
    assert.ok(rejected, 'windows-style click must be rejected');
    ok('phone action schema rejects windows desktop actions');
  }

  // ---------------- 12) cooperative pause holds between turns ----------------
  {
    const device = new MockDevice([]);
    const model = new MockModel([act(tap(1, 2)), finish('暂停后完成')]);
    const report = new SilentReport();
    const book = new RunBook();
    const opts = new loop.RunOptions();
    opts.mode = 'auto';
    let paused = true;
    const promise = loop.runTask('pause test', device, model, book, report, opts, () => false, () => paused);
    await sleep(80);
    assert.strictEqual(model.calls.length, 0, 'paused loop must not capture or ask the model');
    assert.strictEqual(device.executed.length, 0);
    paused = false;
    const result = await promise;
    assert.strictEqual(result, '暂停后完成');
    assert.strictEqual(device.executed.length, 1);
    ok('cooperative pause holds before a turn and resumes without interruption');
  }

  // ---------------- 13) LAN hub routes commands to the shared session bridge ----------------
  {
    const { LanHub, HubSnapshot, HubError, validateCommandShape } = require('./js/net/LanHub.js');
    class FakeBridge {
      constructor() {
        this.calls = [];
        this.errors = {};
        this.snap = new HubSnapshot();
        this.snap.phase = 'Idle';
        this.snap.engine = 'flash';
        this.snap.mode = 'Desktop';
      }
      snapshotState() { return this.snap; }
      startTask(text) { this.calls.push(['start', text]); return this.errors.start || ''; }
      followUp(text, correct) { this.calls.push(['follow', text, correct]); return this.errors.follow || ''; }
      openSession(id) { this.calls.push(['open', id]); return this.errors.open || ''; }
      pauseRun() { this.calls.push(['pause']); return this.errors.pause || ''; }
      resumeRun() { this.calls.push(['resume']); return this.errors.resume || ''; }
      stopRun() { this.calls.push(['stop']); return this.errors.stop || ''; }
      addNote(text) { this.calls.push(['note', text]); return this.errors.note || ''; }
    }
    const bridge = new FakeBridge();
    let changes = 0;
    const hub = new LanHub(bridge, new SilentReport(), () => { changes++; });
    const snap = hub.snapshot();
    assert.strictEqual(snap, bridge.snap);
    assert.strictEqual(snap.phase, 'Idle');
    assert.strictEqual(snap.engine, 'flash');
    assert.strictEqual(snap.mode, 'Desktop');
    assert.strictEqual(snap.skydive_available, false);
    assert.strictEqual(snap.skydive_confirm, null);
    assert.deepStrictEqual(snap.notes, []);
    assert.deepStrictEqual(snap.actions, []);
    assert.deepStrictEqual(snap.history, []);
    assert.deepStrictEqual(snap.codex, []);

    for (const [action, engine, expected] of [
      ['bogus', null, 400], ['pause', 'flash', 400], ['start', 'skydive', 400], ['start', 'gpt', 400]
    ]) {
      let err = null;
      try { validateCommandShape(action, engine); } catch (e) { err = e; }
      assert.ok(err instanceof HubError && err.status === expected, `${action}/${engine} -> ${expected}`);
    }

    // start strips the /desktop prefix and delegates to the shared session bridge
    hub.submit('start', '/desktop 打开设置', '', null);
    assert.deepStrictEqual(bridge.calls[0], ['start', '打开设置']);
    hub.submit('start', '新任务', '', null);
    assert.deepStrictEqual(bridge.calls[1], ['start', '新任务']);

    // append/correct go to the SAME conversation (no pause, no owner switch)
    hub.submit('append', '顺便打开蓝牙', '', null);
    assert.deepStrictEqual(bridge.calls[2], ['follow', '顺便打开蓝牙', false]);
    hub.submit('correct', '改为打开时钟', '', null);
    assert.deepStrictEqual(bridge.calls[3], ['follow', '改为打开时钟', true]);

    // open history entry seamlessly
    hub.submit('restore', '', 'local-1', null);
    assert.deepStrictEqual(bridge.calls[4], ['open', 'local-1']);

    hub.submit('pause', '', '', null);
    hub.submit('resume', '', '', null);
    hub.submit('stop', '', '', null);
    assert.deepStrictEqual(bridge.calls.slice(5), [['pause'], ['resume'], ['stop']]);

    hub.submit('note', '重点关注亮度', '', null);
    assert.deepStrictEqual(bridge.calls[8], ['note', '重点关注亮度']);
    assert.ok(changes >= 9, 'each accepted command notifies onChange');

    // bridge business errors become 409
    bridge.errors.follow = '当前任务执行中，请稍候';
    let busy = null;
    try { hub.submit('append', '再来一条', '', null); } catch (e) { busy = e; }
    assert.ok(busy instanceof HubError && busy.status === 409 && busy.message.includes('当前任务执行中'));
    bridge.errors.follow = '';
    let missing = null;
    try { hub.submit('restore', '', '   ', null); } catch (e) { missing = e; }
    assert.ok(missing instanceof HubError && missing.status === 409);

    // phone does not provide Codex / official confirm; input validation
    for (const [action, text] of [['codex', 'x'], ['approve', ''], ['cancel_codex', '']]) {
      let err = null;
      try { hub.submit(action, text, 'id', null); } catch (e) { err = e; }
      assert.ok(err instanceof HubError && err.status === 409, action + ' rejected');
    }
    let codexTask = null;
    try { hub.submit('start', '/codex 打开记事本', '', null); } catch (e) { codexTask = e; }
    assert.ok(codexTask instanceof HubError && codexTask.message.includes('后台协助'));
    let emptyTask = null;
    try { hub.submit('start', '   ', '', null); } catch (e) { emptyTask = e; }
    assert.ok(emptyTask instanceof HubError && emptyTask.status === 409);
    let longTask = null;
    try { hub.submit('start', 'x'.repeat(6001), '', null); } catch (e) { longTask = e; }
    assert.ok(longTask instanceof HubError && longTask.status === 409);
    hub.submit('clear_ink', '', '', null);
    ok('LAN hub routes commands to the shared session bridge (start/append/correct/pause/resume/stop/open/note)');
  }

  // ---------------- 14) HTTP wire + private/host/origin gate ----------------
  {
    const wire = require('./js/net/HttpWire.js');
    assert.strictEqual(wire.utf8Length('ab任务'), 8);
    assert.strictEqual(wire.utf8Decode(wire.utf8Encode('中文😀abc')), '中文😀abc');
    assert.strictEqual(wire.charCount('中文😀abc'), 6);
    assert.strictEqual(wire.isValidUtf8(wire.utf8Encode('中文😀abc')), true);
    // GBK bytes (as some Windows shells send) must be rejected and must not swallow following ASCII
    const gbk = new Uint8Array([0xb2, 0xb9, 0xb3, 0xe4, 0x22, 0x7d]);
    assert.strictEqual(wire.isValidUtf8(gbk), false);
    const decodedGbk = wire.utf8Decode(gbk);
    assert.ok(decodedGbk.endsWith('"}'), 'invalid UTF-8 keeps following ASCII intact');
    assert.ok(decodedGbk.includes('\ufffd'), 'invalid bytes become replacement characters');
    const raw = 'POST /api/command HTTP/1.1\r\nHost: 192.168.1.5:48231\r\n' +
      'Content-Type: application/json\r\nContent-Length: 2\r\n\r\n{}';
    const bytes = wire.utf8Encode(raw);
    const headEnd = wire.findHeaderEnd(bytes);
    assert.ok(headEnd > 0);
    assert.strictEqual(bytes.length - headEnd, 2);
    const head = wire.parseHttpHead(wire.utf8Decode(bytes.subarray(0, headEnd - 4)));
    assert.strictEqual(head.method, 'POST');
    assert.strictEqual(head.target, '/api/command');
    assert.strictEqual(head.headers.get('host'), '192.168.1.5:48231');
    assert.ok(wire.gateAllows(head, '192.168.1.9', '192.168.1.5:48231'));
    assert.ok(wire.gateAllows(head, '::ffff:192.168.1.9', '192.168.1.5:48231'));
    assert.ok(!wire.gateAllows(head, '8.8.8.8', '192.168.1.5:48231'));
    assert.ok(!wire.gateAllows(head, '192.168.1.9', '192.168.1.5:48232'));
    head.headers.set('origin', 'https://192.168.1.5:48231');
    assert.ok(wire.gateAllows(head, '127.0.0.1', '192.168.1.5:48231'));
    head.headers.set('origin', 'https://evil.example');
    assert.ok(!wire.gateAllows(head, '192.168.1.9', '192.168.1.5:48231'));
    const respText = wire.utf8Decode(wire.buildResponse(200, 'application/json; charset=utf-8', wire.okResponse()));
    assert.ok(respText.startsWith('HTTP/1.1 200 OK\r\n'));
    assert.ok(respText.includes('Content-Security-Policy: default-src'));
    assert.ok(respText.includes('Cache-Control: no-store'));
    assert.ok(respText.includes('Referrer-Policy: no-referrer'));
    assert.ok(respText.includes('X-Content-Type-Options: nosniff'));
    assert.ok(respText.includes('Content-Length: 11'));
    assert.ok(respText.endsWith('\r\n\r\n{"ok":true}'));
    assert.strictEqual(JSON.parse(wire.utf8Decode(wire.errorResponse(409, '此消息已提交'))).error, '此消息已提交');
    let badHead = false;
    try { wire.parseHttpHead('GET / HTTP/1.1\r\nNoColonHere\r\n\r\n'); } catch (e) { badHead = true; }
    assert.ok(badHead, 'malformed header rejected');
    ok('HTTP wire + private/host/origin gate match lan.rs rules');
  }

  // ---------------- 15) voice interjection supplements the running task ----------------
  {
    const device = new MockDevice(['change']);
    let pending = '';
    const model = new MockModel([() => {
      pending = '把亮度调到最高';
      return act(tap(10, 10));
    }, finish('插队后完成')]);
    const report = new SilentReport();
    const book = new RunBook();
    const opts = new loop.RunOptions();
    opts.mode = 'auto';
    const promise = loop.runTask('打开设置', device, model, book, report, opts, () => false, undefined,
      () => {
        const value = pending;
        pending = '';
        return value.length > 0 ? `用户补充或回答\n${value}` : '';
      });
    const result = await promise;
    assert.strictEqual(result, '插队后完成');
    assert.strictEqual(model.calls.length, 2);
    assert.ok(!model.calls[0].task.includes('把亮度调到最高'));
    assert.ok(model.calls[1].task.includes('打开设置'));
    assert.ok(model.calls[1].task.includes('用户补充或回答\n把亮度调到最高'));
    assert.strictEqual(device.executed.length, 1, 'running loop continues without restart');
    assert.ok(report.turns.some((t) => t.kind === 'supplement' && t.detail === '用户补充或回答\n把亮度调到最高'));
    assert.ok(report.turns.some((t) => t.kind === 'act' && t.action.includes('点击') && t.ok === true));
    assert.ok(report.turns.some((t) => t.kind === 'finish' && t.detail === '插队后完成'));
    ok('voice interjection + full trajectory turns (supplement/act/finish) without new session');
  }

  // ---------------- 16) LAN snapshot exposes shared conversation + full trajectory ----------------
  {
    const { LanHub, HubSnapshot, MessageView, HistoryView } = require('./js/net/LanHub.js');
    const { TrajectoryTurn } = require('./js/agent/RunBook.js');
    const snap = new HubSnapshot();
    snap.revision = 7;
    snap.phase = 'Running';
    snap.task = '打开设置\n用户补充或回答\n把亮度调到最高';
    snap.status = '执行中 · 点击 (10, 10)';
    snap.task_id = 'local-1';
    const trace = new MessageView();
    trace.id = 2;
    trace.role = 'agent';
    trace.kind = 'trace';
    trace.title = '执行中';
    const t1 = new TrajectoryTurn();
    t1.run = 1;
    t1.turn = 1;
    t1.kind = 'act';
    t1.action = '点击 (10, 10)';
    t1.ok = true;
    t1.elapsed_ms = 42;
    const t2 = new TrajectoryTurn();
    t2.run = 1;
    t2.turn = 2;
    t2.kind = 'supplement';
    t2.action = '用户追加要求';
    t2.detail = '用户补充或回答\n把亮度调到最高';
    trace.turns.push(t1, t2);
    snap.messages.push(trace);
    const entry = new HistoryView();
    entry.id = 'local-1';
    entry.text = snap.task;
    entry.state = '执行中';
    entry.messages.push(trace);
    snap.history.push(entry);
    const bridge = {
      snapshotState() { return snap; },
      startTask() { return ''; }, followUp() { return ''; }, openSession() { return ''; },
      pauseRun() { return ''; }, resumeRun() { return ''; }, stopRun() { return ''; }, addNote() { return ''; }
    };
    const hub = new LanHub(bridge, new SilentReport(), () => {});
    const got = hub.snapshot();
    assert.strictEqual(got.revision, 7);
    assert.strictEqual(got.phase, 'Running');
    assert.strictEqual(got.messages.length, 1);
    assert.strictEqual(got.messages[0].turns.length, 2);
    assert.strictEqual(got.messages[0].turns[1].kind, 'supplement');
    assert.strictEqual(got.messages[0].turns[1].detail, '用户补充或回答\n把亮度调到最高');
    assert.strictEqual(got.history[0].messages[0].turns[0].action, '点击 (10, 10)');
    const copy = got.history[0].copy();
    copy.messages[0].turns[0].action = 'changed';
    assert.strictEqual(got.history[0].messages[0].turns[0].action, '点击 (10, 10)', 'copy is deep for turns');
    ok('LAN snapshot exposes shared conversation messages and full folded trajectory');
  }

  console.log(`\nHOST LOGIC TESTS PASSED: ${passed} groups`);
})().catch((e) => {
  console.error('HOST TEST FAILED:', e);
  process.exit(1);
});
