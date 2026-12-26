/**
 * On-device self checks for the pure phone action/parser logic (no device I/O,
 * no network).
 */
import { Cmd } from '../model/Types';
import { ActionFormatError, decodeAction, describe } from '../agent/Actions';
import { RgbImage, modelSize } from '../agent/Image';
import { resolveKey, isBlockedKeyName, KEYCODE_CTRL_LEFT, KEYCODE_SHIFT_LEFT } from '../agent/Keys';
import { Zoom } from '../agent/Zoom';
import { parseFocusDump } from '../control/Focus';
import { decodeBase64, parseEndpoint, shQuote, shellArgument } from '../control/HdcText';
import { parseUiInputReceipt } from '../control/Uitest';
import { parseUinputReceipt, isUinputTextSupported, uiTouchSwipe, uiKeyChord } from '../control/Uinput';

function expect(cond: boolean, message: string, failures: string[]): void {
  if (!cond) {
    failures.push(message);
  }
}

function expectBlocked(content: string, w: number, h: number, failures: string[], label: string): void {
  try {
    decodeAction(content, w, h);
    failures.push(`${label}: expected blocked error`);
  } catch (e) {
    const msg = (e as Error).message;
    if (!(e instanceof Error) || !msg.includes('已拦截 Delete')) {
      failures.push(`${label}: expected Delete policy error, got ${msg}`);
    }
  }
}

function expectFormatError(content: string, w: number, h: number, failures: string[], label: string): void {
  try {
    decodeAction(content, w, h);
    failures.push(`${label}: expected format error`);
  } catch (e) {
    if (!(e instanceof ActionFormatError)) {
      failures.push(`${label}: expected ActionFormatError, got ${(e as Error).message}`);
    }
  }
}

export function runSelfTest(): string[] {
  const failures: string[] = [];
  // ---- Keys ----
  expect(resolveKey('a')?.code === 2017, 'key a=2017', failures);
  expect(resolveKey('z')?.code === 2042, 'key z=2042', failures);
  expect(resolveKey('0')?.code === 2000, 'key 0=2000', failures);
  expect(resolveKey('9')?.code === 2009, 'key 9=2009', failures);
  expect(resolveKey('return')?.code === 2054, 'key return=2054', failures);
  expect(resolveKey('back')?.code === 2, 'key back=system back 2', failures);
  expect(resolveKey('backspace')?.code === 2055, 'key backspace=2055', failures);
  expect(resolveKey('ctrl')?.code === KEYCODE_CTRL_LEFT, 'key ctrl=2072', failures);
  expect(resolveKey('shift')?.code === KEYCODE_SHIFT_LEFT, 'key shift=2047', failures);
  expect(resolveKey('f12')?.code === 2101, 'key f12=2101', failures);
  expect(isBlockedKeyName('Delete') && isBlockedKeyName('del'), 'delete blocked', failures);

  // ---- Phone actions ----
  try {
    const d = decodeAction('{"action":"tap","x":10,"y":20}', 720, 1634);
    expect(d.kind === 'act' && d.cmd !== null && d.cmd.type === 'tap', 'tap decode', failures);
    const dbl = decodeAction('{"action":"double_tap","x":10,"y":20}', 720, 1634);
    expect(dbl.cmd !== null && dbl.cmd.type === 'double_tap', 'double_tap decode', failures);
    const lp = decodeAction('{"action":"long_press","x":10,"y":20}', 720, 1634);
    expect(lp.cmd !== null && lp.cmd.type === 'long_press', 'long_press decode', failures);
    const sw = decodeAction('{"action":"swipe","from_x":10,"from_y":600,"to_x":10,"to_y":200,"duration_ms":350}', 720, 1634);
    expect(sw.cmd !== null && sw.cmd.type === 'swipe' && sw.cmd.durationMs === 350 && sw.cmd.toY === 200,
      'swipe decode', failures);
    const pk = decodeAction('{"action":"press_key","key":"back"}', 720, 1634);
    expect(pk.cmd !== null && pk.cmd.type === 'press_key' && pk.cmd.key === 'back', 'press_key back decode', failures);
    const tx = decodeAction('{"action":"input_text","text":"hello"}', 720, 1634);
    expect(tx.cmd !== null && tx.cmd.type === 'input_text' && tx.cmd.text === 'hello', 'input_text decode', failures);
    const fin = decodeAction('{"action":"finish","text":"完成"}', 720, 1634);
    expect(fin.kind === 'finish' && fin.text === '完成', 'finish decode', failures);
    const wa = decodeAction('{"action":"wait"}', 720, 1634);
    expect(wa.kind === 'wait', 'wait decode', failures);
    const insp = decodeAction('{"action":"inspect","x":5,"y":6}', 720, 1634);
    expect(insp.kind === 'inspect' && insp.x === 5 && insp.y === 6, 'inspect decode', failures);
    const cmd = decodeAction('{"action":"tap","x":5,"y":6}', 720, 1634).cmd as Cmd;
    expect(describe(cmd) === '点击 (5, 6)', 'tap describe', failures);
  } catch (e) {
    failures.push('phone action decode threw ' + (e as Error).message);
  }
  expectFormatError('{"action":"tap","x":720,"y":20}', 720, 1634, failures, 'tap out of bounds');
  expectFormatError('{"action":"tap","x":10,"y":20,"button":"right"}', 720, 1634, failures, 'tap unknown field');
  expectFormatError('{"action":"click","x":10,"y":20}', 720, 1634, failures, 'windows click rejected');
  expectFormatError('{"action":"scroll","x":10,"y":20,"dy":-120}', 720, 1634, failures, 'windows scroll rejected');
  expectFormatError('{"action":"swipe","from_x":10,"from_y":10,"to_x":10,"to_y":10}', 720, 1634,
    failures, 'swipe same point');
  expectFormatError('{"action":"swipe","from_x":10,"from_y":10,"to_x":10,"to_y":20,"duration_ms":10}', 720, 1634,
    failures, 'swipe duration range');
  expectBlocked('{"action":"press_key","key":"delete"}', 720, 1634, failures, 'delete key');
  expectBlocked('{"action":"press_key","key":"del"}', 720, 1634, failures, 'del key');
  expectFormatError('{"action":"input_text","text":"line1\\nline2"}', 720, 1634, failures, 'text newline');
  expectFormatError('{"action":"input_text","text":"a\\tb"}', 720, 1634, failures, 'text tab');
  expectFormatError('{"action":"input_text","text":"a\\u0001b"}', 720, 1634, failures, 'text control char');
  expectFormatError('not json', 720, 1634, failures, 'not json');

  // ---- Zoom mapping ----
  const zoomImg = RgbImage.solid(720, 1634, 1, 2, 3);
  const zoom = new Zoom(zoomImg, 400, 700);
  const zp = zoom.restorePoint(3 * 160 + 1, 3 * 110 + 2);
  expect(zp !== null && zp.x === 400 && zp.y === 700, 'zoom maps 3x pixel back to origin', failures);
  const zoomCorner = new Zoom(zoomImg, 5, 5);
  const zc = zoomCorner.restorePoint(1, 1);
  expect(zc !== null && zc.x === 0 && zc.y === 0, 'zoom clamps crop to top-left corner', failures);
  expect(zoom.image.width === zoom.width && zoom.image.height === zoom.height, 'zoom image size', failures);

  // ---- model size ----
  const portrait = modelSize(1260, 2720, 720);
  expect(portrait[0] === 720 && portrait[1] === 1554, `portrait model size ${portrait[0]}x${portrait[1]}`, failures);
  const actual = modelSize(1224, 2776, 720);
  expect(actual[0] === 720 && actual[1] === 1634, `actual device model size ${actual[0]}x${actual[1]}`, failures);
  const landscape = modelSize(2720, 1260, 720);
  expect(landscape[0] === 1554 && landscape[1] === 720, `landscape model size ${landscape[0]}x${landscape[1]}`, failures);

  // ---- focus dump parser ----
  const dump = 'WindowName DisplayId Pid WinId Type Mode Flag ZOrd Orientation [ x y w h ]\n' +
    'entry0 0 4321 10 1 1 1 0 0 [ 0 0 1260 2720 ]\n' +
    'SystemUi_StatusBar 0 1274 4 102 1 2 0 0 [ 0 0 1260 100 ]\nFocus window: 10\n';
  const fi = parseFocusDump(dump);
  expect(fi.label === 'entry0' && fi.key !== 1, 'focus dump parse', failures);
  const lockDump = 'ScreenLockWindow 0 1274 2 2110 1 0 4 0 [ 0 0 1260 2720 ]\nFocus window: 2\n';
  expect(parseFocusDump(lockDump).label === 'lock', 'lock screen focus parse', failures);
  const realDump = 'WindowName DisplayId Pid WinId Type Mode Flag ZOrd Orientation [ x y w h ] ' +
    '[ OffsetX OffsetY ] [ ScaleX ScaleY PivotX PivotY ]\n' +
    'ohos0 0 57567 1719 1 1 0 -1 0 [ 0 0 1224 2776 ] [ 0 0 ] [ 1 1 0.5 0.5 ]\n' +
    'settings0 0 36836 1709 1 1 0 -1 0 [ 0 0 1224 2776 ] [ 0 0 ] [ 1 1 0.5 0.5 ]\n' +
    'Focus window: 1709\nAll Focus window: \nDisplayId: 0 WindowId: 1709\nTotal window num: 43\n';
  const realInfo = parseFocusDump(realDump);
  expect(realInfo.label === 'settings0' && realInfo.key !== 1, 'real focus dump parse', failures);

  // ---- endpoint + quoting ----
  const ep = parseEndpoint('192.168.5.20:41049');
  expect(ep.valid && ep.host === '192.168.5.20' && ep.port === 41049, 'parseEndpoint valid', failures);
  expect(!parseEndpoint('192.168.5.20').valid && !parseEndpoint('192.168.5.300:1').valid && !parseEndpoint('host:99').valid,
    'parseEndpoint rejects malformed input', failures);
  expect(shQuote("isn't $5") === "'isn'\\''t $5'", 'shQuote escapes single quotes', failures);
  expect(shellArgument('a"b$c') === '"a\\"b\\$c"', 'shellArgument escapes', failures);

  // ---- base64 decoder ----
  const hello = decodeBase64('aGVsbG8=\n');
  expect(hello.length === 5 && hello[0] === 104 && hello[4] === 111, 'base64 decode hello', failures);
  const wrapped = decodeBase64('SGVsbG8s\r\nIFdvcmxkIQ==\r\n');
  expect(wrapped.length === 13 && wrapped[7] === 87, 'base64 decode wrapped', failures);
  let badBase64 = false;
  try {
    decodeBase64('abc$');
  } catch (e) {
    badBase64 = true;
  }
  expect(badBase64, 'base64 rejects invalid chars', failures);

  // ---- channel parsers ----
  expect(parseUiInputReceipt('No error\n').ok, 'uitest No error', failures);
  expect(parseUiInputReceipt('no error\n').ok, 'uitest lowercase no error', failures);
  expect(!parseUiInputReceipt('Missing parameter. \nUSAGE : ...').ok, 'uitest missing parameter', failures);
  expect(parseUinputReceipt('').ok, 'uinput silent success', failures);
  expect(!parseUinputReceipt('Usage: uinput <option>...').ok, 'uinput usage is failure', failures);
  expect(isUinputTextSupported('Hello,World!') && !isUinputTextSupported('你好') && !isUinputTextSupported('a\nb'), 'uinput ascii text', failures);
  expect(uiTouchSwipe(10, 20, 30, 40, 300) === 'uinput -T -m 10 20 30 40 -k 0 300', 'uinput swipe syntax', failures);
  expect(uiKeyChord([2072, 2017], 60) === 'uinput -K -d 2072 -d 2017 -i 60 -u 2017 -u 2072', 'uinput chord syntax', failures);
  return failures;
}
