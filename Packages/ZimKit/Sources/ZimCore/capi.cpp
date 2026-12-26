// SPDX-License-Identifier: GPL-3.0-or-later
#include "zimkit.h"

#include <cstdlib>
#include <cstring>
#include <new>

#include "zimkit/library.hpp"

struct zk_library {
    zimkit::Library library;
};

namespace zimkit {

Json errorObject(int code, const std::string& reason, const std::string& message) {
    Json data = Json::object();
    data.set("reason", reason);
    Json e = Json::object();
    e.set("code", code).set("message", message).set("data", data);
    return e;
}

namespace {

int intParam(const Json& params, const char* key, int fallback) {
    const Json& v = params[key];
    if (v.isNull()) return fallback;
    if (!v.isNumber()) throw Error(kBadParams, "bad_params", std::string("“") + key + "” should be a number.");
    double d = v.num();
    if (d > 1e9) return 1000000000;
    if (d < -1e9) return -1000000000;
    return int(d);
}

std::string stringParam(const Json& params, const char* key, bool required) {
    const Json& v = params[key];
    if (v.isNull()) {
        if (required) throw Error(kBadParams, "bad_params", std::string("“") + key + "” is missing.");
        return "";
    }
    if (!v.isString()) throw Error(kBadParams, "bad_params", std::string("“") + key + "” should be a string.");
    return v.str();
}

} // namespace

Json call(Library& library, const std::string& method, const Json& params) {
    if (!params.isNull() && !params.isObject()) throw Error(kBadParams, "bad_params", "params should be an object.");
    if (method == "open") return library.open(stringParam(params, "folder", true), intParam(params, "settle", 60));
    if (method == "sources") return library.sources();
    if (method == "search")
        return library.search(stringParam(params, "query", true), intParam(params, "limit", 5), intParam(params, "excerpt", 500), stringParam(params, "source", false));
    if (method == "passages") return library.passages(stringParam(params, "query", true), stringParam(params, "question", false), intParam(params, "length", 4000));
    if (method == "read") {
        int length = intParam(params, "length", intParam(params, "max", 8000));
        const Json& sec = params["section"];
        if (!sec.isNull() && !sec.isString()) throw Error(kBadParams, "bad_params", "“section” should be a string.");
        std::string section = sec.isString() ? sec.str() : "";
        bool hasSection = sec.isString() && section.find_first_not_of(" \t\n") != std::string::npos;
        return library.read(stringParam(params, "id", true), hasSection ? &section : nullptr, length);
    }
    if (method == "health") return library.health();
    throw Error(kNoMethod, "no_method", "There's no method “" + method + "”.");
}

} // namespace zimkit

namespace {

char* dup(const std::string& s) {
    char* p = static_cast<char*>(malloc(s.size() + 1));
    if (!p) return nullptr;
    memcpy(p, s.data(), s.size());
    p[s.size()] = 0;
    return p;
}

template <typename F>
char* guarded(const zk_library* l, F&& f) {
    using namespace zimkit;
    if (!l) return dup("{\"error\":{\"code\":-32602,\"message\":\"No library was given.\",\"data\":{\"reason\":\"bad_params\"}}}");
    try {
        return dup(f().dump());
    } catch (Error& e) {
        Json j = Json::object();
        j.set("error", errorObject(e.code, e.reason, e.what()));
        return dup(j.dump());
    } catch (std::bad_alloc&) {
        return dup("{\"error\":{\"code\":-32010,\"message\":\"Out of memory.\",\"data\":{\"reason\":\"internal\"}}}");
    } catch (std::exception& e) {
        Json j = Json::object();
        j.set("error", errorObject(kInternal, "internal", std::string("The library failed: ") + e.what()));
        return dup(j.dump());
    } catch (...) {
        return dup("{\"error\":{\"code\":-32010,\"message\":\"The library failed.\",\"data\":{\"reason\":\"internal\"}}}");
    }
}

const char* orEmpty(const char* s) { return s ? s : ""; }

} // namespace

extern "C" {

zk_library* zk_library_new(void) {
    try { return new zk_library(); } catch (...) { return nullptr; }
}

void zk_library_free(zk_library* library) {
    try { delete library; } catch (...) {}
}

char* zk_open(zk_library* l, const char* folder, int settle) {
    return guarded(l, [&] { return l->library.open(orEmpty(folder), settle < 0 ? 0 : settle); });
}

char* zk_sources(zk_library* l) {
    return guarded(l, [&] { return l->library.sources(); });
}

char* zk_search(zk_library* l, const char* query, int limit, int excerpt) {
    return guarded(l, [&] { return l->library.search(orEmpty(query), limit ? limit : 5, excerpt ? excerpt : 500); });
}

char* zk_passages(zk_library* l, const char* query, const char* question, int length) {
    return guarded(l, [&] { return l->library.passages(orEmpty(query), orEmpty(question), length ? length : 4000); });
}

char* zk_read(zk_library* l, const char* id, const char* section, int length) {
    return guarded(l, [&] {
        std::string s = orEmpty(section);
        bool has = section && s.find_first_not_of(" \t\n") != std::string::npos;
        return l->library.read(orEmpty(id), has ? &s : nullptr, length ? length : 8000);
    });
}

char* zk_health(zk_library* l) {
    return guarded(l, [&] { return l->library.health(); });
}

char* zk_call(zk_library* l, const char* method, const char* params) {
    return guarded(l, [&] {
        zimkit::Json p = params && *params ? zimkit::Json::parse(params) : zimkit::Json();
        return zimkit::call(l->library, orEmpty(method), p);
    });
}

void zk_string_free(char* s) { free(s); }

const char* zk_version(void) { return zimkit::Library::version(); }
const char* zk_libzim_version(void) { return zimkit::Library::libzimVersion(); }

} // extern "C"
