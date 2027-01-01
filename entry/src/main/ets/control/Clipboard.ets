/**
 * System clipboard writer used by the agent's own text-paste path.
 *
 * Writing plain text to the system pasteboard needs no permission (only
 * reading requires READ_PASTEBOARD), and it works while the app is in the
 * background so the next HDC-injected Ctrl+V / PASTE key can paste into the
 * currently focused text field of any app.
 */
import { pasteboard } from '@kit.BasicServicesKit';

export async function setClipboardText(text: string): Promise<void> {
  const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
  const board = pasteboard.getSystemPasteboard();
  await board.setData(data);
}
