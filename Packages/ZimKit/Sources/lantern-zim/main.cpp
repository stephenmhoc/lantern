// lantern-zim: the Mac library's helper. ZimKit over newline-delimited JSON-RPC 2.0 on stdio, for
// the bridge (Bridge/mcp.go), which runs it as a child. The protocol is in
// Packages/ZimKit/README.md.
//
//   lantern-zim [--folder <path>]     serve on stdin/stdout, logs on stderr
//   lantern-zim --version
//
// Requests run on 8 workers and are answered in any order, by id. It exits as soon as stdin closes.
// SPDX-License-Identifier: GPL-3.0-or-later
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <functional>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <unistd.h>
#include <vector>

#include <zimkit/json.hpp>
#include <zimkit/library.hpp>

using zimkit::Json;

namespace {

constexpr int kProtocol = 1;
constexpr int kWorkers = 8;

std::mutex outMu;
std::atomic<int> busy{0};

void logLine(const std::string& s) {
    std::string line = "lantern-zim: " + s + "\n";
    (void)!write(2, line.data(), line.size());
}

void send(const Json& msg) {
    std::string line = msg.dump();
    line += '\n';
    std::lock_guard<std::mutex> l(outMu);
    const char* p = line.data();
    size_t left = line.size();
    while (left > 0) {
        ssize_t n = write(1, p, left);
        if (n < 0) {
            if (errno == EINTR) continue;
            _exit(0); // the bridge is gone
        }
        p += n;
        left -= size_t(n);
    }
}

void reply(const Json& id, const Json& result) {
    Json m = Json::object();
    m.set("jsonrpc", "2.0").set("id", id).set("result", result);
    send(m);
}

void replyError(const Json& id, int code, const std::string& reason, const std::string& message) {
    Json m = Json::object();
    m.set("jsonrpc", "2.0").set("id", id).set("error", zimkit::errorObject(code, reason, message));
    send(m);
}

// A small pool: requests are queued and run in order of arrival on whichever worker is free.
class Pool {
public:
    explicit Pool(int n) {
        for (int i = 0; i < n; i++) threads_.emplace_back([this] { run(); });
        for (auto& t : threads_) t.detach();
    }
    void post(std::string key, std::function<void()> f) {
        std::lock_guard<std::mutex> l(mu_);
        queue_.push_back({std::move(key), std::move(f)});
        cv_.notify_one();
    }
    // A queued request that was cancelled is dropped (a running one can't be stopped).
    void cancel(const std::string& key) {
        std::lock_guard<std::mutex> l(mu_);
        for (auto it = queue_.begin(); it != queue_.end(); ++it)
            if (it->first == key) { queue_.erase(it); return; }
    }

private:
    void run() {
        while (true) {
            std::pair<std::string, std::function<void()>> job;
            {
                std::unique_lock<std::mutex> l(mu_);
                cv_.wait(l, [this] { return !queue_.empty(); });
                job = std::move(queue_.front());
                queue_.pop_front();
            }
            job.second();
        }
    }
    std::mutex mu_;
    std::condition_variable cv_;
    std::deque<std::pair<std::string, std::function<void()>>> queue_;
    std::vector<std::thread> threads_;
};

void handle(zimkit::Library& library, Pool& pool, const std::string& line) {
    Json msg;
    try {
        msg = Json::parse(line);
    } catch (std::exception& e) {
        replyError(Json(), -32700, "parse_error", e.what());
        return;
    }
    if (!msg.isObject()) { replyError(Json(), -32600, "bad_request", "A request should be an object."); return; }
    const Json& id = msg["id"];
    const Json& methodJ = msg["method"];
    bool isRequest = !id.isNull();
    if (!methodJ.isString()) {
        if (isRequest && !msg["result"].isNull()) return; // an answer to nothing we asked
        if (isRequest) replyError(id, -32600, "bad_request", "A request needs a method.");
        return;
    }
    std::string method = methodJ.str();
    Json params = msg["params"];

    if (!isRequest) {
        if (method == "notifications/cancelled") {
            const Json& rid = params["requestId"];
            if (!rid.isNull()) pool.cancel(rid.dump());
        }
        return; // notifications/initialized and the rest need nothing
    }
    if (method == "initialize") {
        Json info = Json::object();
        info.set("name", "lantern-zim").set("version", zimkit::Library::version());
        Json r = Json::object();
        r.set("protocolVersion", "2025-06-18").set("serverInfo", info).set("capabilities", Json::object())
            .set("protocol", kProtocol).set("libzim", zimkit::Library::libzimVersion());
        reply(id, r);
        return;
    }
    if (method == "ping") { reply(id, Json::object()); return; }
    if (method == "health") {
        Json h = library.health();
        h.set("busy", busy.load());
        reply(id, h);
        return;
    }

    pool.post(id.dump(), [&library, id, method, params] {
        busy++;
        auto t0 = std::chrono::steady_clock::now();
        try {
            reply(id, zimkit::call(library, method, params));
        } catch (zimkit::Error& e) {
            if (e.code == zimkit::kInternal) logLine(method + " failed: " + e.what());
            replyError(id, e.code, e.reason, e.what());
        } catch (std::bad_alloc&) {
            logLine(method + " ran out of memory");
            replyError(id, zimkit::kInternal, "internal", "The library ran out of memory.");
        } catch (std::exception& e) {
            logLine(method + " failed: " + e.what());
            replyError(id, zimkit::kInternal, "internal", std::string("The library failed: ") + e.what());
        } catch (...) {
            logLine(method + " failed");
            replyError(id, zimkit::kInternal, "internal", "The library failed.");
        }
        double s = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
        if (s > 2) logLine(method + " took " + std::to_string(s) + " s");
        busy--;
    });
}

} // namespace

int main(int argc, char** argv) {
    signal(SIGPIPE, SIG_IGN);
    std::string folder;
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        if (a == "--version") {
            printf("lantern-zim %s (libzim %s, protocol %d)\n", zimkit::Library::version(), zimkit::Library::libzimVersion(), kProtocol);
            return 0;
        }
        if (a == "--folder" && i + 1 < argc) { folder = argv[++i]; continue; }
        fprintf(stderr, "usage: lantern-zim [--folder <path>] | --version\n");
        return 2;
    }

    // Leaked on purpose: the process ends with _exit while workers may still hold it.
    auto* library = new zimkit::Library();
    auto* pool = new Pool(kWorkers);
    if (!folder.empty()) {
        try {
            Json lib = library->open(folder, 60);
            logLine("opened " + folder + ": " + std::to_string(lib["sources"].arr().size()) + " archives");
        } catch (std::exception& e) {
            logLine(std::string("couldn't open the folder: ") + e.what());
        }
    }

    // stdin, line by line, on this thread. When it closes, the bridge is gone (or done): exit now,
    // whatever is running (nothing is written anywhere, so there's nothing to finish).
    std::string buf;
    char chunk[65536];
    while (true) {
        ssize_t n = read(0, chunk, sizeof chunk);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) _exit(0);
        buf.append(chunk, size_t(n));
        size_t start = 0, nl;
        while ((nl = buf.find('\n', start)) != std::string::npos) {
            std::string line = buf.substr(start, nl - start);
            start = nl + 1;
            if (!line.empty() && line.back() == '\r') line.pop_back();
            if (line.find_first_not_of(" \t") == std::string::npos) continue;
            handle(*library, *pool, line);
        }
        buf.erase(0, start);
        if (buf.size() > (16u << 20)) { // a 16 MB line is no request of ours
            replyError(Json(), -32700, "parse_error", "The request was too long.");
            buf.clear();
        }
    }
}
