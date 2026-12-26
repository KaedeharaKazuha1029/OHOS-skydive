/*
 * Skydive OHOS embedded-HDC compatibility layer.
 *
 * The app links the official OpenHarmony HDC host sources (Apache-2.0) to talk
 * to the phone's own hdcd over the local wireless-debugging TCP endpoint.
 * OpenSSL is not part of the public OHOS NDK, so the handful of OpenSSL
 * primitives the host needs (Base64, RSA-3072 key generation, PEM export and
 * RSA-PSS-SHA512 signing) are re-implemented on top of the OHOS
 * CryptoArchitectureKit (libohcrypto). Everything else stays verbatim.
 */
#ifndef HDC_OHOS_COMPAT_H
#define HDC_OHOS_COMPAT_H

#include <cstdint>
#include <cstddef>

namespace Hdc {
namespace OhosCompat {
int Base64Encode(const uint8_t *input, int length, uint8_t *out);
int Base64Decode(uint8_t *out, const uint8_t *input, int length);
}  // namespace OhosCompat
}  // namespace Hdc

#endif
