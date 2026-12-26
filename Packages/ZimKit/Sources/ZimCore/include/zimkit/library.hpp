// ZimKit: a folder of ZIM archives, searched and read as one library. The protocol it answers is
// in Packages/ZimKit/README.md; every method returns that JSON.
// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <memory>
#include <stdexcept>
#include <string>

#include "json.hpp"

namespace zimkit {

// A failure with the protocol's code and reason (see the plan's error table).
struct Error : std::runtime_error {
    int code;
    std::string reason;
    Error(int code, std::string reason, const std::string& message)
        : std::runtime_error(message), code(code), reason(std::move(reason)) {}
    ~Error() override; // out of line: one type_info for the whole program
};

enum ErrorCode {
    kBadParams = -32602,
    kNoMethod = -32601,
    kFolderMissing = -32001,
    kNoAccess = -32002,
    kNotOpen = -32003,
    kNotFound = -32004,
    kNotText = -32005,
    kInternal = -32010,
};

// Every method is safe to call from any thread at any time, concurrently. They throw Error, or
// whatever libzim throws (the C API turns both into an error object).
class Library {
public:
    Library();
    ~Library();
    Library(const Library&) = delete;
    Library& operator=(const Library&) = delete;

    Json open(const std::string& folder, int settleSeconds = 60);
    Json sources() const;
    // `source`: only in the archive with this id (all of them when empty).
    Json search(const std::string& query, int limit = 5, int excerpt = 500, const std::string& source = "") const;
    Json passages(const std::string& query, const std::string& question, int length = 4000) const;
    Json read(const std::string& id, const std::string* section, int length = 8000) const;
    Json health() const;

    static const char* version();       // ZimKit's ("1.0.0")
    static const char* libzimVersion(); // the libzim it was built with

private:
    Json searchOnce(const std::string& query, int limit, int excerpt, const std::string& source) const;
    Json passagesOnce(const std::string& query, const std::string& question, int length) const;
    Json readOnce(const std::string& id, const std::string* section, int length) const;
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

} // namespace zimkit

namespace zimkit {

// The protocol's library methods by name (open, sources, search, read, health), params as JSON.
// Throws Error (bad_params for a missing or wrong parameter, no_method for an unknown name).
Json call(Library& library, const std::string& method, const Json& params);

// An error object as the protocol writes it: {"code", "message", "data": {"reason"}}.
Json errorObject(int code, const std::string& reason, const std::string& message);

} // namespace zimkit
