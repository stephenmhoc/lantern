// SPDX-License-Identifier: GPL-3.0-or-later
#include "zimkit/json.hpp"

#include <cmath>
#include <cstdio>

namespace zimkit {

const Json& Json::operator[](const std::string& key) const {
    static const Json null;
    if (!obj_) return null;
    for (auto& kv : *obj_)
        if (kv.first == key) return kv.second;
    return null;
}

Json& Json::set(const std::string& key, Json value) {
    if (type_ != Type::Object) { *this = object(); }
    if (obj_.use_count() > 1) obj_ = std::make_shared<Object>(*obj_);
    for (auto& kv : *obj_)
        if (kv.first == key) { kv.second = std::move(value); return *this; }
    obj_->emplace_back(key, std::move(value));
    return *this;
}

Json& Json::push(Json value) {
    if (type_ != Type::Array) { *this = array(); }
    if (arr_.use_count() > 1) arr_ = std::make_shared<Array>(*arr_);
    arr_->push_back(std::move(value));
    return *this;
}

static void appendUtf8(std::string& out, uint32_t cp) {
    if (cp < 0x80) out += char(cp);
    else if (cp < 0x800) { out += char(0xC0 | (cp >> 6)); out += char(0x80 | (cp & 0x3F)); }
    else if (cp < 0x10000) { out += char(0xE0 | (cp >> 12)); out += char(0x80 | ((cp >> 6) & 0x3F)); out += char(0x80 | (cp & 0x3F)); }
    else { out += char(0xF0 | (cp >> 18)); out += char(0x80 | ((cp >> 12) & 0x3F)); out += char(0x80 | ((cp >> 6) & 0x3F)); out += char(0x80 | (cp & 0x3F)); }
}

void appendJsonString(std::string& out, const std::string& s) {
    out += '"';
    const auto* p = reinterpret_cast<const unsigned char*>(s.data());
    size_t n = s.size(), i = 0;
    while (i < n) {
        unsigned char c = p[i];
        if (c < 0x80) {
            switch (c) {
                case '"': out += "\\\""; break;
                case '\\': out += "\\\\"; break;
                case '\n': out += "\\n"; break;
                case '\r': out += "\\r"; break;
                case '\t': out += "\\t"; break;
                default:
                    if (c < 0x20 || c == 0x7F) { char b[8]; snprintf(b, sizeof b, "\\u%04x", c); out += b; }
                    else out += char(c);
            }
            i++;
            continue;
        }
        // Validate one UTF-8 sequence; anything malformed becomes U+FFFD.
        int len = c >= 0xF0 && c <= 0xF4 ? 4 : c >= 0xE0 ? 3 : c >= 0xC2 && c <= 0xDF ? 2 : 0;
        bool ok = len > 0 && i + len <= n;
        uint32_t cp = 0;
        if (ok) {
            cp = c & (0xFF >> (len + 1));
            for (int k = 1; k < len; k++) {
                if ((p[i + k] & 0xC0) != 0x80) { ok = false; break; }
                cp = (cp << 6) | (p[i + k] & 0x3F);
            }
            if (ok && ((len == 3 && (cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF))) || (len == 4 && (cp < 0x10000 || cp > 0x10FFFF))))
                ok = false;
        }
        if (!ok) { out += "\xEF\xBF\xBD"; i++; continue; }
        if (cp == 0x2028) out += "\\u2028";
        else if (cp == 0x2029) out += "\\u2029";
        else out.append(s, i, len);
        i += len;
    }
    out += '"';
}

void Json::dumpTo(std::string& out) const {
    switch (type_) {
        case Type::Null: out += "null"; break;
        case Type::Bool: out += bool_ ? "true" : "false"; break;
        case Type::Number: {
            if (!std::isfinite(num_)) { out += "null"; break; }
            char b[32];
            if (num_ == std::floor(num_) && std::fabs(num_) < 9.007199254740992e15) snprintf(b, sizeof b, "%lld", (long long)num_);
            else snprintf(b, sizeof b, "%.17g", num_);
            out += b;
            break;
        }
        case Type::String: appendJsonString(out, str_); break;
        case Type::Array: {
            out += '[';
            bool first = true;
            for (auto& v : arr()) { if (!first) out += ','; first = false; v.dumpTo(out); }
            out += ']';
            break;
        }
        case Type::Object: {
            out += '{';
            bool first = true;
            for (auto& kv : obj()) {
                if (!first) out += ',';
                first = false;
                appendJsonString(out, kv.first);
                out += ':';
                kv.second.dumpTo(out);
            }
            out += '}';
            break;
        }
    }
}

std::string Json::dump() const { std::string s; dumpTo(s); return s; }

namespace {
struct Parser {
    const std::string& s;
    size_t i = 0;
    int depth = 0;
    [[noreturn]] void fail(const char* what) { throw std::runtime_error(std::string("bad JSON: ") + what); }
    void ws() { while (i < s.size() && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r')) i++; }
    bool lit(const char* w) {
        size_t n = strlen(w);
        if (s.compare(i, n, w) == 0) { i += n; return true; }
        return false;
    }
    static size_t strlen(const char* w) { size_t n = 0; while (w[n]) n++; return n; }
    uint32_t hex4() {
        if (i + 4 > s.size()) fail("short \\u escape");
        uint32_t v = 0;
        for (int k = 0; k < 4; k++) {
            char c = s[i++];
            v <<= 4;
            if (c >= '0' && c <= '9') v |= c - '0';
            else if (c >= 'a' && c <= 'f') v |= c - 'a' + 10;
            else if (c >= 'A' && c <= 'F') v |= c - 'A' + 10;
            else fail("bad \\u escape");
        }
        return v;
    }
    std::string string() {
        if (s[i] != '"') fail("expected a string");
        i++;
        std::string out;
        while (true) {
            if (i >= s.size()) fail("unterminated string");
            char c = s[i++];
            if (c == '"') break;
            if (c != '\\') { out += c; continue; }
            if (i >= s.size()) fail("bad escape");
            char e = s[i++];
            switch (e) {
                case '"': out += '"'; break;
                case '\\': out += '\\'; break;
                case '/': out += '/'; break;
                case 'b': out += '\b'; break;
                case 'f': out += '\f'; break;
                case 'n': out += '\n'; break;
                case 'r': out += '\r'; break;
                case 't': out += '\t'; break;
                case 'u': {
                    uint32_t cp = hex4();
                    if (cp >= 0xD800 && cp <= 0xDBFF && i + 6 <= s.size() && s[i] == '\\' && s[i + 1] == 'u') {
                        size_t save = i;
                        i += 2;
                        uint32_t lo = hex4();
                        if (lo >= 0xDC00 && lo <= 0xDFFF) cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                        else { i = save; cp = 0xFFFD; }
                    } else if (cp >= 0xD800 && cp <= 0xDFFF) cp = 0xFFFD;
                    appendUtf8(out, cp);
                    break;
                }
                default: fail("bad escape");
            }
        }
        return out;
    }
    Json value() {
        if (++depth > 64) fail("too deep");
        ws();
        if (i >= s.size()) fail("unexpected end");
        Json v;
        char c = s[i];
        if (c == '{') {
            i++;
            v = Json::object();
            ws();
            if (i < s.size() && s[i] == '}') { i++; }
            else while (true) {
                ws();
                if (i >= s.size()) fail("unexpected end");
                std::string k = string();
                ws();
                if (i >= s.size() || s[i] != ':') fail("expected :");
                i++;
                v.set(k, value());
                ws();
                if (i < s.size() && s[i] == ',') { i++; continue; }
                if (i < s.size() && s[i] == '}') { i++; break; }
                fail("expected , or }");
            }
        } else if (c == '[') {
            i++;
            v = Json::array();
            ws();
            if (i < s.size() && s[i] == ']') { i++; }
            else while (true) {
                v.push(value());
                ws();
                if (i < s.size() && s[i] == ',') { i++; continue; }
                if (i < s.size() && s[i] == ']') { i++; break; }
                fail("expected , or ]");
            }
        } else if (c == '"') {
            v = Json(string());
        } else if (lit("true")) v = Json(true);
        else if (lit("false")) v = Json(false);
        else if (lit("null")) v = Json();
        else if (c == '-' || (c >= '0' && c <= '9')) {
            size_t start = i;
            if (s[i] == '-') i++;
            while (i < s.size() && ((s[i] >= '0' && s[i] <= '9') || s[i] == '.' || s[i] == 'e' || s[i] == 'E' || s[i] == '+' || s[i] == '-')) i++;
            try { v = Json(std::stod(s.substr(start, i - start))); } catch (...) { fail("bad number"); }
        } else fail("unexpected character");
        depth--;
        return v;
    }
};
} // namespace

Json Json::parse(const std::string& text) {
    Parser p{text};
    Json v = p.value();
    p.ws();
    if (p.i != text.size()) throw std::runtime_error("bad JSON: trailing characters");
    return v;
}

} // namespace zimkit
