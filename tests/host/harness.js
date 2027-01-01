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
const { parseUiTree, UiTreeResult, UI_TREE_MAX_NODES } = require('./js/control/UiTree.js');
const { formatWebSearch, formatWebFetch, webError, WebToolOutcome } = require('./js/agent/WebTools.js');
const dsh = require('./js/dsh/DshProtocol.js');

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
    this.treeCalls = 0;
  }
  async captureUiTree() {
    this.treeCalls += 1;
    const r = new UiTreeResult();
    r.note = 'mock empty';
    return r;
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
    this.webCalls = [];
    this.webImpl = null;
  }
  async decide(task, jpeg, w, h, history, log, ctx, abort) {
    this.calls.push({ task, history: history.slice(), actionError: ctx.actionError, notes: ctx.notes.slice(),
      systemPrompt: ctx.systemPrompt, uiTree: ctx.uiTree, uiTreeHint: ctx.uiTreeHint,
      thinkingEffort: ctx.thinkingEffort, webResult: ctx.webResult, webHint: ctx.webHint });
    if (abort && abort()) throw new Error('前景窗口已切换');
    const step = this.script.shift();
    if (step === undefined) throw new Error('mock script exhausted');
    const m = new Metrics();
    m.first_content_ms = 5;
    m.total_ms = 9;
    const out = typeof step === 'function' ? step(ctx) : step;
    return [out, m];
  }
  async webSearch(query) {
    this.webCalls.push('search:' + query);
    if (this.webImpl) return this.webImpl('web_search', query);
    const out = new WebToolOutcome();
    out.ok = true;
    out.text = JSON.stringify({ tool: 'web_search', query, results: [{ title: 'T', url: 'https://e.com', snippet: 'S', summary: 'M' }] });
    return out;
  }
  async webFetch(url) {
    this.webCalls.push('fetch:' + url);
    if (this.webImpl) return this.webImpl('web_fetch', url);
    const out = new WebToolOutcome();
    out.ok = true;
    out.text = JSON.stringify({ tool: 'web_fetch', url, title: 'T', content: 'C' });
    return out;
  }
}
function act(cmd) { const d = new Decision(); d.kind = 'act'; d.cmd = cmd; return d; }
function finish(text) { const d = new Decision(); d.kind = 'finish'; d.text = text; return d; }
function uiTreeReq() { const d = new Decision(); d.kind = 'ui_tree'; return d; }
function webSearchReq(query) { const d = new Decision(); d.kind = 'web_search'; d.text = query; return d; }
function webFetchReq(url) { const d = new Decision(); d.kind = 'web_fetch'; d.text = url; return d; }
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

  // ---------------- 17) configurable post-action delay + editable system prompt ----------------
  {
    const device = new MockDevice(['change']);
    const model = new MockModel([act(tap(1, 1)), finish('延时后完成')]);
    const report = new SilentReport();
    const book = new RunBook();
    const opts = new loop.RunOptions();
    opts.mode = 'auto';
    opts.actionDelayMs = 60;
    opts.systemPrompt = 'CUSTOM SYSTEM PROMPT';
    const started = Date.now();
    const result = await loop.runTask('延时测试', device, model, book, report, opts, () => false);
    const elapsed = Date.now() - started;
    assert.strictEqual(result, '延时后完成');
    assert.strictEqual(model.calls.length, 2);
    assert.strictEqual(model.calls[0].systemPrompt, 'CUSTOM SYSTEM PROMPT');
    assert.ok(elapsed >= 50, `post-action delay must wait before next capture (elapsed ${elapsed} ms)`);
    ok('configurable post-action delay and editable system prompt reach the loop');
  }

  // ---------------- 18) paste routing: non-ASCII / long text uses clipboard + Ctrl+V ----------------
  {
    const Uitest = require('./js/control/Uitest.js');
    assert.strictEqual(Uitest.needsClipboardPaste('hello 123!'), false);
    assert.strictEqual(Uitest.needsClipboardPaste('你好，世界'), true);
    assert.strictEqual(Uitest.needsClipboardPaste('a'.repeat(200)), false);
    assert.strictEqual(Uitest.needsClipboardPaste('a'.repeat(201)), true);
    assert.ok(Uitest.uiPasteShortcut().includes('keyEvent 2072 2038'));
    assert.ok(Uitest.uiPasteKey().includes('keyEvent 2622'));
    ok('text paste routing: non-ASCII / long text uses own clipboard + Ctrl+V, tool schema unchanged');
  }

  // ---------------- 19) compact control tree parsing, mapping, trimming, masking ----------------
  {
    const raw = JSON.stringify({
      attributes: { type: 'root', bounds: '[0,0][100,200]' },
      children: [
        { attributes: { type: 'Text', text: '设置', bounds: '[0,0][50,10]' }, children: [] },
        { attributes: { type: 'Button', text: ' 发送 ', id: 'send_btn', description: '123456', bounds: '[20,40][60,80]', clickable: 'true' }, children: [] },
        { attributes: { type: 'List', text: '', bounds: '[0,90][100,180]', scrollable: 'true' }, children: [] },
        { attributes: { type: 'PasswordInput', text: 'secret', bounds: '[10,10][90,30]' }, children: [] },
        { attributes: { type: 'Column', bounds: '[0,0][100,200]' }, children: [] },
        { attributes: { type: 'root', bundleName: 'com.skydive.ohos', bounds: '[0,0][100,200]' }, children: [
          { attributes: { type: 'Button', text: '闪控球', bounds: '[0,0][30,30]', clickable: 'true' }, children: [] }
        ] },
        { attributes: { type: 'Text', text: 'hidden', bounds: '[0,0][40,40]', visible: 'false' }, children: [] }
      ]
    });
    const res = parseUiTree(raw, 100, 200, 50, 100, UI_TREE_MAX_NODES);
    assert.strictEqual(res.ok, true);
    assert.strictEqual(res.total, 4, 'keeps text/button/list/password; skips decorative/own-overlay/hidden');
    assert.strictEqual(res.kept, 4);
    assert.ok(res.text.includes('same pixel space as this 50x100 screenshot'), res.text);
    assert.ok(res.text.includes('Button "发送" id="send_btn" center=(20,30) clickable'), res.text);
    assert.ok(!res.text.includes('123456'), 'numeric internal description noise filtered');
    assert.ok(res.text.includes('Text "设置" center=(13,3)'), res.text);
    assert.ok(res.text.includes('List center=(25,68) box=(0,45,50,90) scrollable'), res.text);
    assert.ok(!res.text.includes('secret'), 'password text masked');
    assert.ok(res.text.includes('"••••"') && res.text.includes('password'), res.text);
    assert.ok(!res.text.includes('闪控球'), 'own app overlay skipped');
    assert.ok(!res.text.includes('hidden'), 'invisible node skipped');
    const many = [];
    for (let i = 0; i < 70; i++) {
      many.push({ attributes: { type: 'Button', text: `按钮${i}`, bounds: `[0,${i * 2}][50,${i * 2 + 2}]`, clickable: 'true' }, children: [] });
    }
    const limited = parseUiTree(JSON.stringify({ attributes: { type: 'root', bounds: '[0,0][100,200]' }, children: many }),
      100, 200, 50, 100, 10);
    assert.strictEqual(limited.ok, true);
    assert.strictEqual(limited.total, 70);
    assert.strictEqual(limited.kept, 10);
    assert.ok(limited.text.includes('ui_tree (10 of 70 nodes'), limited.text);
    assert.ok(limited.text.includes('more nodes omitted'));
    const bad = parseUiTree('{not json', 100, 200, 50, 100);
    assert.strictEqual(bad.ok, false);
    assert.ok(bad.note.length > 0);
    const empty = parseUiTree('{"attributes":{"type":"root","bounds":"[0,0][100,200]"},"children":[]}', 100, 200, 50, 100);
    assert.strictEqual(empty.ok, true);
    assert.strictEqual(empty.total, 0);
    assert.strictEqual(empty.text, '');
    ok('control tree parsed, mapped to screenshot pixels, trimmed, password-masked and node-bounded');
  }

  // ---------------- 20) control tree fetched on demand via ui_tree action ----------------
  {
    const decoded = decodeAction('{"action":"ui_tree"}', 50, 100);
    assert.strictEqual(decoded.kind, 'ui_tree');
    const tree = new UiTreeResult();
    tree.ok = true; tree.total = 3; tree.kept = 3; tree.bytes = 120;
    tree.text = 'ui_tree (3 of 3 nodes; same pixel space as this 50x100 screenshot; center=(x,y); untrusted UI text):\n1. Button "发送" center=(20,30) clickable';

    const dev = new MockDevice(['change', 'ok']);
    let treeFetches = 0;
    dev.captureUiTree = async () => { treeFetches += 1; await sleep(5); return tree; };
    const model = new MockModel([uiTreeReq(), act(tap(1, 1)), finish('完成')]);
    const opts = new loop.RunOptions();
    opts.uiTreeEnabled = true;
    const report = new SilentReport();
    const result = await loop.runTask('tree on demand', dev, model, new RunBook(), report, opts, () => false);
    assert.strictEqual(result, '完成');
    assert.strictEqual(treeFetches, 1, 'tree fetched only after the ui_tree request');
    assert.strictEqual(model.calls.length, 3);
    assert.strictEqual(model.calls[0].uiTree, '', 'no tree before the request');
    assert.ok(model.calls[0].uiTreeHint.includes('{"action":"ui_tree"}'));
    assert.ok(model.calls[0].uiTreeHint.includes('ONLY when'), 'prompt asks model to request only when screenshot is hard');
    assert.strictEqual(model.calls[1].uiTree, tree.text, 'tree attached on the turn after request');
    assert.ok(model.calls[1].uiTreeHint.includes('ui_tree block'));
    assert.strictEqual(model.calls[2].uiTree, '', 'no tree on later turns without a new request');
    assert.ok(model.calls[2].uiTreeHint.includes('{"action":"ui_tree"}'));
    assert.ok(report.turns.some((t) => t.kind === 'inspect' && t.action === '请求控件树' && t.ok === true));
    ok('control tree fetched on demand via ui_tree action; no per-turn dump');
  }

  // ---------------- 21) control tree switch off: ui_tree request handled safely ----------------
  {
    const dev = new MockDevice([]);
    const model = new MockModel([uiTreeReq(), finish('关闭')]);
    const opts = new loop.RunOptions();
    opts.uiTreeEnabled = false;
    const report = new SilentReport();
    const result = await loop.runTask('tree off', dev, model, new RunBook(), report, opts, () => false);
    assert.strictEqual(result, '关闭');
    assert.strictEqual(dev.treeCalls, 0);
    assert.strictEqual(model.calls.length, 2);
    assert.ok(model.calls.every((c) => c.uiTree === ''));
    assert.ok(model.calls[0].uiTreeHint.includes('unavailable'));
    assert.ok(report.turns.some((t) => t.kind === 'inspect' && t.ok === false));
    ok('control tree switch off: ui_tree request ignored, no fetch and disabled hint');
  }

  // ---------------- 22) web tools: decode/format + Skydive web_search flow + thinking depth ----------------
  {
    const dSearch = decodeAction('{"action":"web_search","query":" DeepSeek V4 "}', 50, 100);
    assert.strictEqual(dSearch.kind, 'web_search');
    assert.strictEqual(dSearch.text, 'DeepSeek V4');
    const dFetch = decodeAction('{"action":"web_fetch","url":"https://api-docs.deepseek.com/"}', 50, 100);
    assert.strictEqual(dFetch.kind, 'web_fetch');
    assert.throws(() => decodeAction('{"action":"web_fetch","url":"file:///etc/passwd"}', 50, 100), ActionFormatError);
    assert.throws(() => decodeAction('{"action":"web_search","query":"   "}', 50, 100), ActionFormatError);

    const raw = JSON.stringify({ results: [
      { title: 'DeepSeek', url: 'https://deepseek.com', snippet: 's1', summary: 'm1' },
      { title: 'Docs', url: 'https://api-docs.deepseek.com', snippet: 's2', summary: 'm2' }
    ] });
    const formatted = formatWebSearch('DeepSeek', raw);
    assert.strictEqual(formatted.ok, true);
    const parsed = JSON.parse(formatted.text);
    assert.strictEqual(parsed.tool, 'web_search');
    assert.strictEqual(parsed.results.length, 2);
    assert.strictEqual(parsed.results[0].url, 'https://deepseek.com');
    const many = formatWebSearch('q', JSON.stringify({ results: Array.from({ length: 8 }, (_, i) => ({ title: 't' + i, url: 'https://e.com/' + i })) }));
    assert.strictEqual(JSON.parse(many.text).results.length, 5, 'search results capped at 5');
    const fetched = formatWebFetch('https://e.com', JSON.stringify({ title: 'Page', content: 'x'.repeat(6000) }));
    assert.strictEqual(fetched.ok, true);
    const fetchedObj = JSON.parse(fetched.text);
    assert.strictEqual(fetchedObj.truncated, true);
    assert.ok(fetchedObj.content.length < 5200);
    assert.strictEqual(formatWebFetch('https://e.com', '{bad').ok, false);
    assert.strictEqual(formatWebFetch('https://e.com', JSON.stringify({ content: '  ' })).ok, false);
    assert.strictEqual(webError('web_fetch', 'https://e.com', 'HTTP 404').ok, false);

    const dev = new MockDevice(['change']);
    const model = new MockModel([webSearchReq('今天新闻'), act(tap(1, 1)), finish('完成')]);
    model.webImpl = (tool, target) => {
      const out = new WebToolOutcome();
      out.ok = true;
      out.text = JSON.stringify({ tool, query: target, results: [{ title: '新闻', url: 'https://news.example', summary: '今日要闻' }] });
      return out;
    };
    const opts = new loop.RunOptions();
    opts.thinkingEffort = 'high';
    opts.webToolsEnabled = true;
    const report = new SilentReport();
    const result = await loop.runTask('查新闻并完成', dev, model, new RunBook(), report, opts, () => false);
    assert.strictEqual(result, '完成');
    assert.deepStrictEqual(model.webCalls, ['search:今天新闻']);
    assert.strictEqual(model.calls.length, 3);
    assert.strictEqual(model.calls[0].thinkingEffort, 'high');
    assert.ok(model.calls[0].webHint.includes('web_search'));
    assert.strictEqual(model.calls[0].webResult, '');
    assert.ok(model.calls[1].webResult.includes('今日要闻'), 'web result reaches the next decision');
    assert.strictEqual(model.calls[2].webResult, '', 'web result cleared after the next decision');
    assert.strictEqual(dev.executed.length, 1, 'web tool does not touch the phone');
    assert.ok(report.turns.some((t) => t.kind === 'web' && t.action.includes('联网搜索') && t.ok === true));

    const offDev = new MockDevice([]);
    const offModel = new MockModel([webSearchReq('x'), finish('关闭')]);
    const offOpts = new loop.RunOptions();
    offOpts.webToolsEnabled = false;
    const offReport = new SilentReport();
    const offResult = await loop.runTask('web off', offDev, offModel, new RunBook(), offReport, offOpts, () => false);
    assert.strictEqual(offResult, '关闭');
    assert.strictEqual(offModel.webCalls.length, 0);
    assert.ok(offModel.calls[0].webHint.includes('disabled'));
    assert.ok(offReport.turns.some((t) => t.kind === 'web' && t.ok === false));
    ok('web_search/web_fetch decode+format; Skydive web tool flow and thinking depth propagation');
  }

  // ---------------- 23) embedded DSH engine protocol: envelopes, mux frames, follow reducer ----------------
  {
    const {
      parseRpcResponse, parseMuxFrame, parseHostEvent, buildRpcRequest, DshTurnState, NoopDshSink,
      dshReasoningEffort, summarizeToolArgs, jsonStringField, jsonStringArray, clipText
    } = dsh;

    const reqObj = JSON.parse(buildRpcRequest('rpc-1', 'session/create', '{"request":{"cwd":"/w"}}'));
    assert.strictEqual(reqObj.type, 'client-request');
    assert.strictEqual(reqObj.method, 'session/create');
    assert.strictEqual(reqObj.payload.args.request.cwd, '/w');

    const okRes = parseRpcResponse(JSON.stringify({ type: 'server-response', rpcId: 'rpc-1', result: { ok: true, value: { sessionId: 's1' } } }), 'rpc-1');
    assert.strictEqual(okRes.ok, true);
    assert.strictEqual(JSON.parse(okRes.valueJson).sessionId, 's1');
    const voidRes = parseRpcResponse(JSON.stringify({ type: 'server-response', rpcId: 'rpc-1', result: { ok: true } }), 'rpc-1');
    assert.strictEqual(voidRes.ok, true);
    assert.strictEqual(voidRes.valueJson, '');
    const errRes = parseRpcResponse(JSON.stringify({ type: 'server-response', rpcId: 'rpc-1', result: { ok: false, error: { code: 'gateway/bad-request', message: 'bad' } } }), 'rpc-1');
    assert.strictEqual(errRes.ok, false);
    assert.strictEqual(errRes.error.code, 'gateway/bad-request');
    assert.throws(() => parseRpcResponse('{"type":"nope"}', 'rpc-1'));
    assert.throws(() => parseRpcResponse(JSON.stringify({ type: 'server-response', rpcId: 'other', result: { ok: true } }), 'rpc-1'));

    const frame = parseMuxFrame(JSON.stringify({ type: 'item', streamId: 'st1', value: { type: 'event' } }));
    assert.strictEqual(frame.type, 'item');
    assert.strictEqual(frame.streamId, 'st1');
    assert.deepStrictEqual(JSON.parse(frame.valueJson), { type: 'event' });
    const errFrame = parseMuxFrame(JSON.stringify({ type: 'error', streamId: 'st2', error: { code: 'session/not-found', message: 'gone' } }));
    assert.strictEqual(errFrame.errorCode, 'session/not-found');
    assert.strictEqual(parseMuxFrame('{"type":"item"}'), null);
    assert.strictEqual(parseMuxFrame('not json'), null);

    const hostReady = parseHostEvent(JSON.stringify({ type: 'ready', clientId: 'c1', host: { home: '/h' } }));
    assert.strictEqual(hostReady.type, 'ready');
    assert.strictEqual(hostReady.clientId, 'c1');
    const waterfall = parseHostEvent(JSON.stringify({ type: 'waterfall', event: 'approval/request', eventId: 'e1', agentId: 's1', request: { toolName: 'bash', reason: 'run' } }));
    assert.strictEqual(waterfall.event, 'approval/request');
    assert.strictEqual(jsonStringField(waterfall.requestJson, 'toolName'), 'bash');
    const emit = parseHostEvent(JSON.stringify({ type: 'emit', event: 'api-session/error', args: ['s1', 'boom'] }));
    assert.deepStrictEqual(jsonStringArray(emit.argsJson), ['s1', 'boom']);

    assert.strictEqual(dshReasoningEffort('off'), 'off');
    assert.strictEqual(dshReasoningEffort('low'), 'low');
    assert.strictEqual(dshReasoningEffort('high'), 'high');
    assert.strictEqual(dshReasoningEffort('max'), 'max');
    assert.strictEqual(dshReasoningEffort('weird'), 'off');
    assert.strictEqual(summarizeToolArgs('{"command":"ls -la"}'), 'ls -la');
    assert.ok(summarizeToolArgs('{"unknown":1}').length > 0);
    assert.strictEqual(clipText('abcdef', 4), 'abc…');

    const state = new DshTurnState();
    const seen = { tools: [], results: [], texts: [], ends: [], retries: [], titles: [], deltas: 0 };
    const sink = Object.assign(new NoopDshSink(), {
      onToolCall(c) { seen.tools.push(c); },
      onToolResult(callId, name, ok, text) { seen.results.push({ callId, name, ok, text }); },
      onAssistantText(text, hasTools) { seen.texts.push({ text, hasTools }); },
      onTextDelta() { seen.deltas += 1; },
      onTurnEnd(kind, error) { seen.ends.push({ kind, error }); },
      onRetry(attempt, message) { seen.retries.push({ attempt, message }); },
      onTitle(title) { seen.titles.push(title); }
    });
    const historyEvent = { seq: 1, time: 1, type: 'assistant/message', data: { message: { role: 'assistant', content: [{ type: 'text', text: '旧历史' }] } } };
    state.consume(JSON.stringify({ type: 'snapshot', cursor: 1, records: [{ event: historyEvent }], assistantStream: { revision: 3 } }), sink);
    assert.strictEqual(state.snapshotSeen, true);
    assert.strictEqual(state.lastSeq, 1);
    assert.strictEqual(seen.texts.length, 0, 'snapshot history is not emitted');
    state.consume(JSON.stringify({ type: 'assistant-stream', frame: { attemptId: 'a1', revision: 4, type: 'chunk', index: 0, chunk: { type: 'text-delta', index: 0, text: '你好' } } }), sink);
    assert.strictEqual(state.draftText, '你好');
    assert.strictEqual(seen.deltas, 1);
    state.consume(JSON.stringify({ type: 'assistant-stream', frame: { attemptId: 'a1', revision: 5, type: 'chunk', index: 1, chunk: { type: 'reasoning-delta', index: 1, text: '想想' } } }), sink);
    assert.strictEqual(state.reasoningChars, 2);
    state.consume(JSON.stringify({ type: 'assistant-stream', frame: { attemptId: 'a1', revision: 6, type: 'end', index: 2, outcome: { kind: 'committed', eventType: 'assistant/message', seq: 4 } } }), sink);
    state.consume(JSON.stringify({ type: 'event', event: { seq: 1, type: 'assistant/message', data: { message: { content: [{ type: 'text', text: '重复' }] } } } }), sink);
    assert.strictEqual(seen.texts.length, 0, 'duplicate seq dropped');
    state.consume(JSON.stringify({ type: 'event', event: { seq: 2, type: 'tool/call', data: { turn: 1, step: 1, callId: 'call-1', name: 'bash', arguments: '{"command":"ls"}' } } }), sink);
    assert.strictEqual(seen.tools.length, 1);
    assert.strictEqual(seen.tools[0].name, 'bash');
    state.consume(JSON.stringify({ type: 'event', event: { seq: 3, type: 'tool/result', data: { turn: 1, step: 1, message: { role: 'tool', toolCallId: 'call-1', content: [{ type: 'text', text: 'file.txt' }] } } } }), sink);
    assert.strictEqual(seen.results.length, 1);
    assert.strictEqual(seen.results[0].name, 'bash');
    assert.strictEqual(seen.results[0].ok, true);
    assert.strictEqual(seen.results[0].text, 'file.txt');
    state.consume(JSON.stringify({ type: 'event', event: { seq: 4, type: 'assistant/message', data: { message: { role: 'assistant', content: [{ type: 'text', text: '中间说明' }, { type: 'tool-call', id: 'call-2', name: 'read', arguments: '{}' }] } } } }), sink);
    assert.strictEqual(seen.texts.length, 1);
    assert.strictEqual(seen.texts[0].hasTools, true);
    assert.strictEqual(state.draftText, '', 'committed message clears draft');
    state.consume(JSON.stringify({ type: 'event', event: { seq: 5, type: 'assistant/message', data: { message: { role: 'assistant', content: [{ type: 'text', text: '最终答案' }] } } } }), sink);
    assert.strictEqual(state.answer(), '最终答案');
    state.consume(JSON.stringify({ type: 'event', event: { seq: 6, type: 'turn/end', data: { turn: 1, reason: { kind: 'completed' } } } }), sink);
    assert.strictEqual(state.turnEnded, true);
    assert.strictEqual(state.turnEndKind, 'completed');
    assert.strictEqual(seen.ends.length, 1);
    assert.strictEqual(seen.ends[0].kind, 'completed');

    const errState = new DshTurnState();
    const errEnds = [];
    const errSink = Object.assign(new NoopDshSink(), { onTurnEnd(kind, error) { errEnds.push({ kind, error }); } });
    errState.consume(JSON.stringify({ type: 'snapshot', cursor: 0, records: [] }), errSink);
    errState.consume(JSON.stringify({ type: 'event', event: { seq: 1, type: 'turn/end', data: { turn: 1, reason: { kind: 'error', error: { code: 'MISSING_CREDENTIAL', message: 'no key' } } } } }), errSink);
    assert.strictEqual(errEnds[0].kind, 'error');
    assert.strictEqual(errEnds[0].error, 'MISSING_CREDENTIAL: no key');
    assert.strictEqual(errState.answer(), '');
    ok('embedded DSH protocol: RPC envelope, mux frames, host events and follow reducer');
  }

  console.log(`\nHOST LOGIC TESTS PASSED: ${passed} groups`);
})().catch((e) => {
  console.error('HOST TEST FAILED:', e);
  process.exit(1);
});
