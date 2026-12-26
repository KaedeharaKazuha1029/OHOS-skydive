#include <cstdio>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

#include "napi/native_api.h"
#include "hdc_embed.h"

namespace {

std::string NapiToString(napi_env env, napi_value value)
{
    size_t len = 0;
    napi_get_value_string_utf8(env, value, nullptr, 0, &len);
    std::string out(len + 1, '\0');
    size_t copied = 0;
    if (len > 0) {
        napi_get_value_string_utf8(env, value, out.data(), len + 1, &copied);
    }
    out.resize(copied);
    return out;
}

napi_value Start(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = { nullptr, nullptr };
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string home = argc > 0 ? NapiToString(env, args[0]) : std::string();
    int32_t port = 18710;
    if (argc > 1) {
        napi_get_value_int32(env, args[1], &port);
    }
    int rc = SkydiveHdc::Start(home.c_str(), port);
    napi_value result;
    napi_create_int32(env, rc, &result);
    return result;
}

napi_value Ready(napi_env env, napi_callback_info info)
{
    (void)info;
    napi_value result;
    napi_get_boolean(env, SkydiveHdc::Ready(), &result);
    return result;
}

struct ExecContext {
    napi_threadsafe_function tsfn;
};

void ExecCallback(napi_env env, napi_value jsCb, void *context, void *data)
{
    ExecContext *ctx = static_cast<ExecContext *>(context);
    auto *result = static_cast<std::pair<int, std::string> *>(data);
    if (env == nullptr || result == nullptr) {
        delete result;
        return;
    }
    napi_value args[2];
    napi_create_int32(env, result->first, &args[0]);
    napi_create_string_utf8(env, result->second.c_str(), result->second.size(), &args[1]);
    napi_value undefined;
    napi_get_undefined(env, &undefined);
    napi_call_function(env, undefined, jsCb, 2, args, nullptr);
    delete result;
    if (ctx != nullptr) {
        delete ctx;
    }
}

napi_value Exec(napi_env env, napi_callback_info info)
{
    size_t argc = 3;
    napi_value args[3] = { nullptr, nullptr, nullptr };
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 3) {
        napi_throw_error(env, nullptr, "exec requires (connectKey, command, callback)");
        return nullptr;
    }
    std::string key = NapiToString(env, args[0]);
    std::string command = NapiToString(env, args[1]);
    napi_value resourceName;
    napi_create_string_utf8(env, "SkydiveHdcExec", NAPI_AUTO_LENGTH, &resourceName);
    napi_threadsafe_function tsfn = nullptr;
    ExecContext *ctx = new ExecContext();
    ctx->tsfn = nullptr;
    napi_status st = napi_create_threadsafe_function(env, args[2], nullptr, resourceName, 0, 1, nullptr,
                                                     nullptr, nullptr, ExecCallback, &tsfn);
    if (st != napi_ok) {
        delete ctx;
        napi_throw_error(env, nullptr, "failed to create threadsafe function");
        return nullptr;
    }
    ctx->tsfn = tsfn;
    std::thread worker([tsfn, key, command]() {
        auto *result = new std::pair<int, std::string>(0, std::string());
        result->first = SkydiveHdc::Exec(key.c_str(), command.c_str(), result->second);
        napi_call_threadsafe_function(tsfn, result, napi_tsfn_blocking);
        napi_release_threadsafe_function(tsfn, napi_tsfn_release);
    });
    worker.detach();
    napi_value undefined;
    napi_get_undefined(env, &undefined);
    return undefined;
}

/*
 * Best-effort auto-detection of the phone's own wireless-debugging port.
 * Reads /proc/net/tcp(6) and collects LISTEN sockets bound to 0.0.0.0 / ::,
 * which is where hdcd's tconn listener appears. Returns a comma separated
 * list of ports (empty string when nothing is readable or found).
 */
std::string WirelessListenPorts()
{
    const char *paths[] = { "/proc/net/tcp", "/proc/net/tcp6" };
    std::vector<unsigned int> ports;
    for (const char *path : paths) {
        FILE *fp = fopen(path, "r");
        if (fp == nullptr) {
            continue;
        }
        char line[512];
        if (fgets(line, sizeof(line), fp) == nullptr) {
            fclose(fp);
            continue;
        }
        while (fgets(line, sizeof(line), fp) != nullptr) {
            char local[128] = { 0 };
            unsigned int state = 0;
            if (sscanf(line, " %*d: %127s %*s %x", local, &state) != 2 || state != 0x0A) {
                continue;
            }
            char *colon = strrchr(local, ':');
            if (colon == nullptr) {
                continue;
            }
            *colon = '\0';
            bool wildcard = (strcmp(local, "00000000") == 0 ||
                             strcmp(local, "00000000000000000000000000000000") == 0);
            if (!wildcard) {
                continue;
            }
            unsigned int port = 0;
            if (sscanf(colon + 1, "%x", &port) != 1 || port == 0 || port > 65535) {
                continue;
            }
            bool seen = false;
            for (unsigned int existing : ports) {
                if (existing == port) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                ports.push_back(port);
            }
        }
        fclose(fp);
    }
    std::string out;
    for (size_t i = 0; i < ports.size(); i++) {
        if (i > 0) {
            out += ",";
        }
        out += std::to_string(ports[i]);
    }
    return out;
}

napi_value WirelessPort(napi_env env, napi_callback_info info)
{
    (void)info;
    std::string ports = WirelessListenPorts();
    napi_value result;
    napi_create_string_utf8(env, ports.c_str(), ports.size(), &result);
    return result;
}

napi_value Init(napi_env env, napi_value exports)
{
    napi_property_descriptor desc[] = {
        { "start", nullptr, Start, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "exec", nullptr, Exec, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "ready", nullptr, Ready, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "wirelessPort", nullptr, WirelessPort, nullptr, nullptr, nullptr, napi_default, nullptr },
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

}  // namespace

EXTERN_C_START
static napi_value ModuleRegister(napi_env env, napi_value exports)
{
    return Init(env, exports);
}
EXTERN_C_END

static napi_module g_hdcModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = ModuleRegister,
    .nm_modname = "skydive_hdc",
    .nm_priv = nullptr,
    .reserved = { 0 },
};

extern "C" __attribute__((constructor)) void RegisterSkydiveHdcModule(void)
{
    napi_module_register(&g_hdcModule);
}
