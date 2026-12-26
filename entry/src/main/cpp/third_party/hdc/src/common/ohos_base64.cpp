#include "ohos_compat.h"

namespace Hdc {
namespace OhosCompat {
namespace {
const char kB64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

int DecodeChar(uint8_t c)
{
    if (c >= 'A' && c <= 'Z') {
        return c - 'A';
    }
    if (c >= 'a' && c <= 'z') {
        return c - 'a' + 26;
    }
    if (c >= '0' && c <= '9') {
        return c - '0' + 52;
    }
    if (c == '+') {
        return 62;
    }
    if (c == '/') {
        return 63;
    }
    return -1;
}
}  // namespace

// Mirrors EVP_EncodeBlock: standard alphabet, padded, no line breaks, NUL terminated.
int Base64Encode(const uint8_t *input, int length, uint8_t *out)
{
    if (out == nullptr || length < 0 || (input == nullptr && length > 0)) {
        return -1;
    }
    int pos = 0;
    int i = 0;
    while (i + 3 <= length) {
        uint32_t v = (static_cast<uint32_t>(input[i]) << 16) |
                     (static_cast<uint32_t>(input[i + 1]) << 8) | input[i + 2];
        out[pos++] = static_cast<uint8_t>(kB64[(v >> 18) & 63]);
        out[pos++] = static_cast<uint8_t>(kB64[(v >> 12) & 63]);
        out[pos++] = static_cast<uint8_t>(kB64[(v >> 6) & 63]);
        out[pos++] = static_cast<uint8_t>(kB64[v & 63]);
        i += 3;
    }
    int rest = length - i;
    if (rest == 1) {
        uint32_t v = static_cast<uint32_t>(input[i]) << 16;
        out[pos++] = static_cast<uint8_t>(kB64[(v >> 18) & 63]);
        out[pos++] = static_cast<uint8_t>(kB64[(v >> 12) & 63]);
        out[pos++] = '=';
        out[pos++] = '=';
    } else if (rest == 2) {
        uint32_t v = (static_cast<uint32_t>(input[i]) << 16) |
                     (static_cast<uint32_t>(input[i + 1]) << 8);
        out[pos++] = static_cast<uint8_t>(kB64[(v >> 18) & 63]);
        out[pos++] = static_cast<uint8_t>(kB64[(v >> 12) & 63]);
        out[pos++] = static_cast<uint8_t>(kB64[(v >> 6) & 63]);
        out[pos++] = '=';
    }
    out[pos] = 0;
    return pos;
}

// Mirrors EVP_DecodeBlock for NUL free, padded input: returns decoded bytes
// (including padding bytes) or -1 when the input length is not a multiple of 4.
int Base64Decode(uint8_t *out, const uint8_t *input, int length)
{
    if (out == nullptr || input == nullptr || length < 0 || (length % 4) != 0) {
        return -1;
    }
    int pos = 0;
    for (int i = 0; i < length; i += 4) {
        int a = DecodeChar(input[i]);
        int b = DecodeChar(input[i + 1]);
        int c = input[i + 2] == '=' ? 0 : DecodeChar(input[i + 2]);
        int d = input[i + 3] == '=' ? 0 : DecodeChar(input[i + 3]);
        if (a < 0 || b < 0 || c < 0 || d < 0) {
            return -1;
        }
        uint32_t v = (static_cast<uint32_t>(a) << 18) | (static_cast<uint32_t>(b) << 12) |
                     (static_cast<uint32_t>(c) << 6) | static_cast<uint32_t>(d);
        out[pos++] = static_cast<uint8_t>((v >> 16) & 0xff);
        out[pos++] = static_cast<uint8_t>((v >> 8) & 0xff);
        out[pos++] = static_cast<uint8_t>(v & 0xff);
    }
    return pos;
}
}  // namespace OhosCompat
}  // namespace Hdc
