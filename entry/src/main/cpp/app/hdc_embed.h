// In-app HDC host bridge for Skydive OHOS.
#ifndef SKYDIVE_HDC_EMBED_H
#define SKYDIVE_HDC_EMBED_H

#include <string>

namespace SkydiveHdc {

// Starts the official OpenHarmony HDC host server (TCP control channel on
// 127.0.0.1:<port>, loopback only) with its state under `homeDir`. Returns 0
// on success. Safe to call repeatedly; the first successful call wins.
int Start(const char *homeDir, int port);

// Runs one HDC CLI command in-process (for example connectKey="192.168.1.5:41049",
// command="shell \"uitest --version\""). Returns the captured stdout+stderr.
// Serialized: only one command executes at a time.
int Exec(const char *connectKey, const char *command, std::string &output);

// True once the embedded server is listening.
bool Ready();

}  // namespace SkydiveHdc

#endif
