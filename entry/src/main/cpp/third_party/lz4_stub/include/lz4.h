/* Minimal lz4 API surface for the embedded HDC host. Compression (-z) is not
 * used by the app, so the stub keeps transfer.cpp linkable and reports failure. */
#ifndef HDC_OHOS_LZ4_STUB_H
#define HDC_OHOS_LZ4_STUB_H
#ifdef __cplusplus
extern "C" {
#endif
static inline int LZ4_compressBound(int inputSize) { return inputSize + (inputSize / 255) + 16; }
static inline int LZ4_compress_default(const char *src, char *dst, int srcSize, int dstCapacity)
{
    (void)src; (void)dst; (void)srcSize; (void)dstCapacity;
    return 0;
}
static inline int LZ4_decompress_safe(const char *src, char *dst, int compressedSize, int dstCapacity)
{
    (void)src; (void)dst; (void)compressedSize; (void)dstCapacity;
    return -1;
}
#ifdef __cplusplus
}
#endif
#endif
