// ZimKit: a small JSON value, parser and writer (requests in, answers out). Objects keep their
// keys in insertion order, so answers read the way they're documented.
// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <cstdint>
#include <map>
#include <memory>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace zimkit {

class Json {
public:
    enum class Type { Null, Bool, Number, String, Array, Object };
    using Array = std::vector<Json>;
    using Object = std::vector<std::pair<std::string, Json>>;

    Json() = default;
    Json(std::nullptr_t) {}
    Json(bool b) : type_(Type::Bool), bool_(b) {}
    Json(int n) : type_(Type::Number), num_(n) {}
    Json(long n) : type_(Type::Number), num_(double(n)) {}
    Json(long long n) : type_(Type::Number), num_(double(n)) {}
    Json(unsigned n) : type_(Type::Number), num_(n) {}
    Json(unsigned long n) : type_(Type::Number), num_(double(n)) {}
    Json(unsigned long long n) : type_(Type::Number), num_(double(n)) {}
    Json(double n) : type_(Type::Number), num_(n) {}
    Json(const char* s) : type_(Type::String), str_(s) {}
    Json(std::string s) : type_(Type::String), str_(std::move(s)) {}
    Json(Array a) : type_(Type::Array), arr_(std::make_shared<Array>(std::move(a))) {}
    Json(Object o) : type_(Type::Object), obj_(std::make_shared<Object>(std::move(o))) {}

    static Json object() { return Json(Object{}); }
    static Json array() { return Json(Array{}); }

    Type type() const { return type_; }
    bool isNull() const { return type_ == Type::Null; }
    bool isString() const { return type_ == Type::String; }
    bool isNumber() const { return type_ == Type::Number; }
    bool isObject() const { return type_ == Type::Object; }
    bool isArray() const { return type_ == Type::Array; }

    const std::string& str() const { return str_; }
    double num() const { return num_; }
    bool boolean() const { return bool_; }
    const Array& arr() const { static const Array empty; return arr_ ? *arr_ : empty; }
    const Object& obj() const { static const Object empty; return obj_ ? *obj_ : empty; }

    // Object access: a missing key (or a non-object) gives null.
    const Json& operator[](const std::string& key) const;
    Json& set(const std::string& key, Json value); // appends or replaces; returns *this
    Json& push(Json value);                         // arrays

    std::string dump() const; // compact, one line, valid UTF-8 (bad bytes become U+FFFD)
    static Json parse(const std::string& text); // throws std::runtime_error

private:
    Type type_ = Type::Null;
    bool bool_ = false;
    double num_ = 0;
    std::string str_;
    std::shared_ptr<Array> arr_;
    std::shared_ptr<Object> obj_;
    void dumpTo(std::string& out) const;
};

void appendJsonString(std::string& out, const std::string& s);

} // namespace zimkit
