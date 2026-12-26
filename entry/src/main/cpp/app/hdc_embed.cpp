#include "hdc_embed.h"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <fstream>
#include <mutex>
#include <sstream>
#include <string>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>

#include "base.h"
#include "client.h"
#include "server.h"

namespace SkydiveHdc {
namespace {

std::mutex g_startMutex;
std::mutex g_execMutex;
std::atomic<bool> g_ready{ false };
std::string g_listen;   // e.g. "::ffff:127.0.0.1:18710"
std::string g_outPath;  // capture file inside the app sandbox
std::string g_workDir;  // app files dir with trailing '/', passed as transfer cwd
Hdc::HdcServer *g_server = nullptr;

void MakeDirs(const std::string &path)
{
    std::string cur;
    for (size_t i = 0; i < path.size(); ++i) {
        cur.push_back(path[i]);
        if (path[i] == '/' || i + 1 == path.size()) {
            if (!cur.empty() && cur != "/") {
                mkdir(cur.c_str(), 0700);
            }
        }
    }
}

bool StartsWithToken(const std::string &cmd, const std::string &prefix)
{
    if (cmd.size() < prefix.size() || cmd.compare(0, prefix.size(), prefix) != 0) {
        return false;
    }
    return cmd.size() == prefix.size() || cmd[prefix.size()] == ' ';
}

// Official CLI host/main.cpp AppendCwdWhenTransfer(): file send/recv,
// install and sideload must carry " remote -cwd \"<cwd>/\"" right after the
// command word. On __OHOS__ the embedded server checks for the `remote`
// token in HdcServerForClient::IsServerTransfer() and rejects the command
// with "[E005200] Unsupport file command" without it; the cwd is also used
// by HdcFile to resolve relative local paths.
void AppendRemoteCwd(std::string &command)
{
    if (g_workDir.empty()) {
        return;
    }
    if (command.find(" remote ") != std::string::npos ||
        (command.size() >= 7 && command.compare(command.size() - 7, 7, " remote") == 0)) {
        return;
    }
    const char *prefixes[] = { "file send", "file recv", "install", "sideload" };
    std::string matched;
    for (const char *prefix : prefixes) {
        std::string token(prefix);
        if (StartsWithToken(command, token)) {
            matched = token;
            break;
        }
    }
    if (matched.empty()) {
        return;
    }
    std::string suffix = " remote -cwd \"" + g_workDir + "\"";
    command.insert(matched.size(), suffix);
}

}  // namespace

bool Ready()
{
    return g_ready.load();
}

int Start(const char *homeDir, int port)
{
    std::lock_guard<std::mutex> lock(g_startMutex);
    if (g_ready.load()) {
        return 0;
    }
    if (homeDir == nullptr || port <= 0 || port > 65535) {
        return -1;
    }
    std::string home = std::string(homeDir) + "/hdc_home";
    MakeDirs(home + "/.harmony");
    MakeDirs(std::string(homeDir) + "/tmp");
    // libuv resolves HOME/TMPDIR on every call; keep all hdc state (host key,
    // pid file, logs, hdc.out) inside the application sandbox.
    setenv("HOME", home.c_str(), 1);
    setenv("TMPDIR", (std::string(homeDir) + "/tmp").c_str(), 1);
    signal(SIGPIPE, SIG_IGN);

    g_listen = "::ffff:127.0.0.1:" + std::to_string(port);
    g_outPath = std::string(homeDir) + "/hdc_exec.out";
    g_workDir = std::string(homeDir);
    if (g_workDir.empty() || g_workDir[g_workDir.size() - 1] != '/') {
        g_workDir.push_back('/');
    }

    Hdc::Base::UpdateEnvCache();
    Hdc::Base::SetLogLevel(Hdc::LOG_WARN);
    // Match the background server process: WRITE_LOG output must not be mixed
    // into the captured CLI stdout while Exec() redirects it to hdc_exec.out.
    Hdc::Base::g_isBackgroundServer = true;
    Hdc::Base::SetIsServerFlag(true);

    std::mutex waitMutex;
    std::condition_variable waitCv;
    bool started = false;

    std::thread serverThread([&]() {
        Hdc::HdcServer *server = new Hdc::HdcServer(true);
        bool ok = server->Initial(g_listen.c_str());
        {
            std::lock_guard<std::mutex> guard(waitMutex);
            started = ok;
            if (ok) {
                g_server = server;
            }
        }
        waitCv.notify_all();
        if (!ok) {
            delete server;
            return;
        }
        server->WorkerPendding();  // blocks until the process exits
    });
    serverThread.detach();

    {
        std::unique_lock<std::mutex> guard(waitMutex);
        waitCv.wait_for(guard, std::chrono::seconds(5), [&]() { return started || g_ready.load(); });
    }
    if (!started) {
        return -2;
    }
    g_ready.store(true);
    return 0;
}

int Exec(const char *connectKey, const char *command, std::string &output)
{
    output.clear();
    if (!g_ready.load()) {
        output = "embedded hdc server is not running";
        return -1;
    }
    if (command == nullptr || command[0] == '\0') {
        output = "empty hdc command";
        return -2;
    }
    std::lock_guard<std::mutex> lock(g_execMutex);
    fflush(stdout);
    fflush(stderr);

    int savedOut = dup(STDOUT_FILENO);
    int savedErr = dup(STDERR_FILENO);
    int fd = open(g_outPath.c_str(), O_RDWR | O_CREAT | O_TRUNC, 0600);
    if (fd < 0 || savedOut < 0 || savedErr < 0) {
        if (fd >= 0) {
            close(fd);
        }
        if (savedOut >= 0) {
            close(savedOut);
        }
        if (savedErr >= 0) {
            close(savedErr);
        }
        output = "cannot capture hdc output";
        return -3;
    }
    dup2(fd, STDOUT_FILENO);
    dup2(fd, STDERR_FILENO);

    int rc = 0;
    {
        uv_loop_t loop;
        uv_loop_init(&loop);
        Hdc::HdcClient client(false, g_listen, &loop, false);
        std::string key = connectKey != nullptr ? std::string(connectKey) : std::string();
        std::string adjusted = std::string(command);
        AppendRemoteCwd(adjusted);
        if (client.Initial(key) != 0) {
            rc = -4;
        } else {
            client.ExecuteCommand(adjusted);
        }
    }

    fflush(stdout);
    fflush(stderr);
    dup2(savedOut, STDOUT_FILENO);
    dup2(savedErr, STDERR_FILENO);
    close(savedOut);
    close(savedErr);
    close(fd);

    std::ifstream in(g_outPath, std::ios::in | std::ios::binary);
    if (in.is_open()) {
        std::ostringstream ss;
        ss << in.rdbuf();
        output = ss.str();
    }
    return rc;
}

}  // namespace SkydiveHdc
