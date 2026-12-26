/*
 * Skydive OHOS: host-side HDC authentication backed by the OHOS
 * CryptoArchitectureKit (no OpenSSL in the public NDK).
 *
 * Wire behaviour mirrors the official developtools_hdc host (auth.cpp):
 *   - 3072-bit RSA key pair, stored under $HOME/.harmony/hdckey(.pub)
 *   - handshake public key info: "<hostname>\f<SubjectPublicKeyInfo PEM>"
 *   - signature: RSA-PSS, SHA-512, MGF1-SHA512, salt length = digest length,
 *     Base64 without line breaks.
 */
#include "auth.h"
#include "ohos_compat.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

#include "CryptoArchitectureKit/crypto_asym_key.h"
#include "CryptoArchitectureKit/crypto_common.h"
#include "CryptoArchitectureKit/crypto_signature.h"

#include "uv.h"

namespace HdcAuth {
namespace {

const char kAlgoKey[] = "RSA3072";
const char kAlgoSign[] = "RSA|PSS|SHA512|MGF1_SHA512";

std::string HomeDir()
{
    char buf[1024] = { 0 };
    size_t size = sizeof(buf);
    if (uv_os_homedir(buf, &size) == 0 && buf[0] != '\0') {
        return std::string(buf);
    }
    const char *env = getenv("HOME");
    return env != nullptr ? std::string(env) : std::string("/data/storage/el2/base/files");
}

void EnsureDir(const std::string &path)
{
    struct stat st;
    if (stat(path.c_str(), &st) == 0) {
        return;
    }
    mkdir(path.c_str(), 0700);
}

std::string KeyDir()
{
    std::string dir = HomeDir() + "/.harmony";
    EnsureDir(HomeDir());
    EnsureDir(dir);
    return dir;
}

bool ReadFile(const std::string &path, std::string &out)
{
    std::ifstream in(path, std::ios::in | std::ios::binary);
    if (!in.is_open()) {
        return false;
    }
    std::ostringstream ss;
    ss << in.rdbuf();
    out = ss.str();
    return !out.empty();
}

bool WriteFile(const std::string &path, const std::string &data, mode_t mode)
{
    umask(027);
    std::ofstream out(path, std::ios::out | std::ios::binary | std::ios::trunc);
    if (!out.is_open()) {
        return false;
    }
    out.write(data.data(), static_cast<std::streamsize>(data.size()));
    out.flush();
    bool ok = out.good();
    out.close();
    chmod(path.c_str(), mode);
    return ok;
}

std::string BlobToString(const Crypto_DataBlob &blob)
{
    if (blob.data == nullptr || blob.len == 0) {
        return std::string();
    }
    return std::string(reinterpret_cast<const char *>(blob.data), blob.len);
}

// Generates a fresh RSA-3072 pair and stores private PKCS#8 PEM + public SPKI PEM.
bool GenerateAndStore(const std::string &privPath, const std::string &pubPath)
{
    OH_CryptoAsymKeyGenerator *gen = nullptr;
    OH_CryptoKeyPair *pair = nullptr;
    bool ok = false;
    do {
        if (OH_CryptoAsymKeyGenerator_Create(kAlgoKey, &gen) != CRYPTO_SUCCESS || gen == nullptr) {
            break;
        }
        if (OH_CryptoAsymKeyGenerator_Generate(gen, &pair) != CRYPTO_SUCCESS || pair == nullptr) {
            break;
        }
        OH_CryptoPubKey *pub = OH_CryptoKeyPair_GetPubKey(pair);
        OH_CryptoPrivKey *priv = OH_CryptoKeyPair_GetPrivKey(pair);
        if (pub == nullptr || priv == nullptr) {
            break;
        }
        Crypto_DataBlob pubBlob = { nullptr, 0 };
        Crypto_DataBlob privBlob = { nullptr, 0 };
        bool encoded = OH_CryptoPubKey_Encode(pub, CRYPTO_PEM, "X509", &pubBlob) == CRYPTO_SUCCESS &&
                       OH_CryptoPrivKey_Encode(priv, CRYPTO_PEM, "PKCS8", nullptr, &privBlob) == CRYPTO_SUCCESS;
        if (encoded) {
            std::string pubPem = BlobToString(pubBlob);
            std::string privPem = BlobToString(privBlob);
            if (!pubPem.empty() && !privPem.empty() && WriteFile(pubPath, pubPem, 0640) &&
                WriteFile(privPath, privPem, 0600)) {
                ok = true;
            }
        }
        if (pubBlob.data != nullptr) {
            OH_Crypto_FreeDataBlob(&pubBlob);
        }
        if (privBlob.data != nullptr) {
            OH_Crypto_FreeDataBlob(&privBlob);
        }
    } while (false);
    if (pair != nullptr) {
        OH_CryptoKeyPair_Destroy(pair);
    }
    if (gen != nullptr) {
        OH_CryptoAsymKeyGenerator_Destroy(gen);
    }
    return ok;
}

bool HostName(std::string &hostname)
{
    char buf[256] = { 0 };
    size_t size = sizeof(buf);
    if (uv_os_gethostname(buf, &size) != 0 || buf[0] == '\0') {
        return false;
    }
    hostname = std::string(buf);
    return true;
}

bool LoadPrivateKeyPem(const std::string &pem, OH_CryptoAsymKeyGenerator **genOut, OH_CryptoKeyPair **pairOut)
{
    OH_CryptoAsymKeyGenerator *gen = nullptr;
    OH_CryptoKeyPair *pair = nullptr;
    if (OH_CryptoAsymKeyGenerator_Create(kAlgoKey, &gen) != CRYPTO_SUCCESS || gen == nullptr) {
        return false;
    }
    Crypto_DataBlob privBlob = {
        reinterpret_cast<uint8_t *>(const_cast<char *>(pem.data())),
        pem.size(),
    };
    if (OH_CryptoAsymKeyGenerator_Convert(gen, CRYPTO_PEM, nullptr, &privBlob, &pair) != CRYPTO_SUCCESS ||
        pair == nullptr) {
        OH_CryptoAsymKeyGenerator_Destroy(gen);
        return false;
    }
    *genOut = gen;
    *pairOut = pair;
    return true;
}

}  // namespace

bool KeylistIncrement(list<void *> *listKey, uint8_t &authKeyIndex, void **out)
{
    if (listKey == nullptr || listKey->empty() || out == nullptr) {
        return false;
    }
    authKeyIndex = static_cast<uint8_t>((authKeyIndex + 1) % listKey->size());
    auto it = listKey->begin();
    std::advance(it, authKeyIndex);
    *out = *it;
    return true;
}

void FreeKey(bool publicOrPrivate, list<void *> *listKey)
{
    (void)publicOrPrivate;
    if (listKey != nullptr) {
        listKey->clear();
    }
}

bool GenerateKey(const char *file)
{
    if (file == nullptr || file[0] == '\0') {
        return false;
    }
    std::string priv = file;
    std::string pub = priv + ".pub";
    return GenerateAndStore(priv, pub);
}

bool GetPublicKeyinfo(string &pubkey_info)
{
    std::string privPath = KeyDir() + "/hdckey";
    std::string pubPath = privPath + ".pub";
    std::string pubPem;
    if (!ReadFile(pubPath, pubPem)) {
        if (!GenerateAndStore(privPath, pubPath) || !ReadFile(pubPath, pubPem)) {
            return false;
        }
    }
    std::string hostname;
    if (!HostName(hostname)) {
        return false;
    }
    pubkey_info = hostname;
    pubkey_info.append("\f");
    pubkey_info.append(pubPem);
    return true;
}

bool RsaSignAndBase64(string &buf, Hdc::AuthVerifyType type)
{
    if (type != Hdc::AuthVerifyType::RSA_3072_SHA512) {
        return false;
    }
    std::string privPath = KeyDir() + "/hdckey";
    std::string privPem;
    if (!ReadFile(privPath, privPem)) {
        return false;
    }
    OH_CryptoAsymKeyGenerator *gen = nullptr;
    OH_CryptoKeyPair *pair = nullptr;
    if (!LoadPrivateKeyPem(privPem, &gen, &pair)) {
        return false;
    }
    OH_CryptoSign *sign = nullptr;
    bool ok = false;
    do {
        if (OH_CryptoSign_Create(kAlgoSign, &sign) != CRYPTO_SUCCESS || sign == nullptr) {
            break;
        }
        OH_CryptoPrivKey *priv = OH_CryptoKeyPair_GetPrivKey(pair);
        if (priv == nullptr || OH_CryptoSign_Init(sign, priv) != CRYPTO_SUCCESS) {
            break;
        }
        Crypto_DataBlob in = {
            reinterpret_cast<uint8_t *>(const_cast<char *>(buf.data())),
            buf.size(),
        };
        Crypto_DataBlob sig = { nullptr, 0 };
        if (OH_CryptoSign_Final(sign, &in, &sig) != CRYPTO_SUCCESS || sig.data == nullptr || sig.len == 0) {
            if (sig.data != nullptr) {
                OH_Crypto_FreeDataBlob(&sig);
            }
            break;
        }
        std::string encoded;
        encoded.resize(((sig.len + 2) / 3) * 4 + 1);
        int len = Hdc::OhosCompat::Base64Encode(sig.data, static_cast<int>(sig.len),
                                                reinterpret_cast<uint8_t *>(encoded.data()));
        OH_Crypto_FreeDataBlob(&sig);
        if (len > 0) {
            encoded.resize(static_cast<size_t>(len));
            buf = encoded;
            ok = true;
        }
    } while (false);
    if (sign != nullptr) {
        OH_CryptoSign_Destroy(sign);
    }
    OH_CryptoKeyPair_Destroy(pair);
    OH_CryptoAsymKeyGenerator_Destroy(gen);
    return ok;
}

int RsaPrikeyDecryptPsk(const unsigned char *in, int inLen, unsigned char *out, int outBufSize)
{
    (void)in;
    (void)inLen;
    (void)out;
    (void)outBufSize;
    return 0;
}

int AuthSign(void *rsa, const unsigned char *token, size_t tokenSize, void *sig)
{
    (void)rsa;
    (void)token;
    (void)tokenSize;
    (void)sig;
    return 0;
}

int GetPublicKeyFileBuf(unsigned char *data, size_t len)
{
    (void)data;
    (void)len;
    return 0;
}

bool AuthVerify(uint8_t *token, uint8_t *sig, int siglen)
{
    (void)token;
    (void)sig;
    (void)siglen;
    return false;
}

bool PostUIConfirm(string publicKey)
{
    (void)publicKey;
    return false;
}

}  // namespace HdcAuth
