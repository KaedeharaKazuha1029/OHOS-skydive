class FlashContext {
  constructor() {
    this.preview = false;
    this.zoom = null;
    this.notes = [];
    this.actionError = null;
    this.systemPrompt = '';
    this.uiTree = '';
    this.uiTreeHint = '';
    this.thinkingEffort = 'off';
    this.webResult = '';
    this.webHint = '';
  }
}
class FlashClient {}
exports.FlashContext = FlashContext;
exports.FlashClient = FlashClient;
