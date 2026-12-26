#!/usr/bin/env bash
# Runs the host-side logic verification for the on-device agent loop.
# It transpiles the pure TypeScript-compatible .ets modules with the
# TypeScript compiler bundled in DevEco Studio 26, replaces the HarmonyOS-kit
# modules (NetworkKit / ImageKit) with tiny stubs and runs tests/host/harness.js
# under Node. Usage: bash scripts/host-logic-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TOOLS="${DEVECO_TOOLS:-/d/DevEcoStudio26/tools}"
NODE="${NODE:-$TOOLS/node/node.exe}"
TSC_WIN="${TSC_WIN:-D:/DevEcoStudio26/tools/hvigor/hvigor/node_modules/typescript/lib/tsc.js}"
ETS="$ROOT/entry/src/main/ets"
WORK="$ROOT/.hosttest"

if [ ! -x "$NODE" ]; then
  echo "node not found: $NODE (set DEVECO_TOOLS or NODE)" >&2
  exit 1
fi

rm -rf "$WORK"
mkdir -p "$WORK/src/model" "$WORK/src/agent" "$WORK/src/control" "$WORK/src/util" "$WORK/src/net"
for f in model/Types agent/Keys agent/Actions agent/Image agent/Zoom agent/Fence agent/RunBook \
  agent/Prompt agent/FlashStream agent/FlashClient agent/AgentLoop \
  control/HdcText control/Focus control/Uitest control/Uinput control/ImageTools control/OhosDevice \
  util/SelfTest net/HttpWire net/LanHub; do
  cp "$ETS/$f.ets" "$WORK/src/$f.ts"
done

cd "$WORK"
"$NODE" "$TSC_WIN" --target ES2020 --module commonjs --moduleResolution node --skipLibCheck \
  --outDir js --rootDir src \
  src/model/Types.ts src/agent/Keys.ts src/agent/Actions.ts src/agent/Image.ts src/agent/Zoom.ts \
  src/agent/Fence.ts src/agent/RunBook.ts src/agent/Prompt.ts \
  src/agent/FlashStream.ts src/agent/FlashClient.ts src/agent/AgentLoop.ts \
  src/control/HdcText.ts src/control/Focus.ts src/control/Uitest.ts src/control/Uinput.ts \
  src/control/ImageTools.ts src/control/OhosDevice.ts src/util/SelfTest.ts \
  src/net/HttpWire.ts src/net/LanHub.ts \
  > tsc.log 2>&1 || true

# Stub the two modules that need HarmonyOS kits at runtime.
cp "$ROOT/tests/host/stubs/FlashClient.js" js/agent/FlashClient.js
cp "$ROOT/tests/host/stubs/ImageTools.js" js/control/ImageTools.js
cp "$ROOT/tests/host/harness.js" harness.js

"$NODE" harness.js
