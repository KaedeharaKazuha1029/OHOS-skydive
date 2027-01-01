# Third-Party Notices

The project is released under the **MIT + No Capture License (MITNC-1.1)** (see [`LICENSE`](LICENSE)).
That license applies only to original work owned by the project copyright holder. The following
third-party components and derived works remain under their own licenses; their notices and license
texts are retained here and in the referenced directories.

## 1. OpenHarmony `developtools_hdc` (Apache-2.0)

- Location: `entry/src/main/cpp/third_party/hdc/`
- Upstream: OpenHarmony `developtools_hdc` (commit `fb114f4e`)
- License: Apache License 2.0 — full text in `entry/src/main/cpp/third_party/hdc/LICENSE`
- Local modifications: see `native-patches/hdc-ohos-embed.patch`

## 2. OpenHarmony `third_party_bounds_checking_function` / securec (MulanPSL-2.0)

- Location: `entry/src/main/cpp/third_party/securec/`
- Upstream: OpenHarmony `third_party_bounds_checking_function`
- License: Mulan Permissive Software License, Version 2 — full text in `entry/src/main/cpp/third_party/securec/LICENSE`

## 3. Freefall / skydive-flash (MIT)

- The agent loop design, prompt structure, DeepSeek Flash streaming protocol, and the LAN web page
  `entry/src/main/resources/rawfile/mobile.html` are adapted from skydive-flash, which is based on
  Freefall v0.13.1 (https://github.com/colonelpanic8/freefall).
- License: MIT

```
MIT License

Copyright (c) 2026 Ivan Malison

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## 4. dsh-Go embedded runtime (AGPL-3.0)

- Upstream: dsh-Go (https://github.com/ccch1mneyyy/dsh-Go), HarmonyOS build v2.3.0.
- License: GNU Affero General Public License v3.0 (AGPL-3.0) — see the upstream `LICENSE`.
- Embedded assets (NOT stored in this repository; restored locally by `scripts/prepare-dsh-runtime.sh <dsh-go-signed.hap>`):
  - `entry/libs/arm64-v8a/libdsh_host.so`, `libnode.so`, `libdsh_flock.so`, `libdsh_require_builtin.so`, `libdsh_image_codec.so`, `libsqlite3.so`
  - `entry/src/main/resources/rawfile/dsh-runtime/runtime.zip` (the single-file DSH runtime archive, including Node and `@deepseek-ai/dsh*` packages and their third-party notices)
- Derived ArkTS sources in this repository (adapted/trimmed from dsh-Go `app/ohos/entry/src/main/ets/runtime/`):
  `entry/src/main/ets/dsh/RuntimeCore.ets`, `RuntimeZip.ets`, `OhosRuntimeArchive.ets`, `OhosRuntimeStorage.ets`, `RuntimePaths.ets`, and the native type declaration `entry/src/main/cpp/types/libdsh_host/`.
- If you distribute a HAP that embeds these files, the AGPL-3.0 obligations apply to that distribution; the project's own MITNC-1.1 license does not override them.

## 5. Minimal stubs

- `entry/src/main/cpp/third_party/libusb_stub/` and `entry/src/main/cpp/third_party/lz4_stub/`
  are minimal build-time stub headers written for this project so the embedded HDC host can compile
  without bundling full libusb/lz4 libraries; they contain no third-party implementation code.
