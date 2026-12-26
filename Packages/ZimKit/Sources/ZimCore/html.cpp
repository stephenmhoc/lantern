// SPDX-License-Identifier: GPL-3.0-or-later
#include "html.hpp"

#include <algorithm>
#include <cstring>
#include <unordered_map>
#include <unordered_set>

namespace zimkit {

namespace {

void appendUtf8(std::string& out, uint32_t cp) {
    if (cp == 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) cp = 0xFFFD;
    if (cp < 0x80) out += char(cp);
    else if (cp < 0x800) { out += char(0xC0 | (cp >> 6)); out += char(0x80 | (cp & 0x3F)); }
    else if (cp < 0x10000) { out += char(0xE0 | (cp >> 12)); out += char(0x80 | ((cp >> 6) & 0x3F)); out += char(0x80 | (cp & 0x3F)); }
    else { out += char(0xF0 | (cp >> 18)); out += char(0x80 | ((cp >> 12) & 0x3F)); out += char(0x80 | ((cp >> 6) & 0x3F)); out += char(0x80 | (cp & 0x3F)); }
}

const std::unordered_map<std::string, uint32_t>& entities() {
    static const std::unordered_map<std::string, uint32_t> m = {
        {"amp", '&'}, {"lt", '<'}, {"gt", '>'}, {"quot", '"'}, {"apos", '\''}, {"nbsp", 0xA0},
        {"ndash", 0x2013}, {"mdash", 0x2014}, {"hellip", 0x2026}, {"laquo", 0xAB}, {"raquo", 0xBB},
        {"lsquo", 0x2018}, {"rsquo", 0x2019}, {"ldquo", 0x201C}, {"rdquo", 0x201D}, {"sbquo", 0x201A},
        {"bdquo", 0x201E}, {"times", 0xD7}, {"divide", 0xF7}, {"deg", 0xB0}, {"plusmn", 0xB1},
        {"micro", 0xB5}, {"middot", 0xB7}, {"bull", 0x2022}, {"copy", 0xA9}, {"reg", 0xAE},
        {"trade", 0x2122}, {"euro", 0x20AC}, {"pound", 0xA3}, {"cent", 0xA2}, {"yen", 0xA5},
        {"sect", 0xA7}, {"para", 0xB6}, {"frac12", 0xBD}, {"frac14", 0xBC}, {"frac34", 0xBE},
        {"sup1", 0xB9}, {"sup2", 0xB2}, {"sup3", 0xB3}, {"minus", 0x2212}, {"rarr", 0x2192},
        {"larr", 0x2190}, {"harr", 0x2194}, {"uarr", 0x2191}, {"darr", 0x2193}, {"rArr", 0x21D2},
        {"le", 0x2264}, {"ge", 0x2265}, {"ne", 0x2260}, {"asymp", 0x2248}, {"infin", 0x221E},
        {"prime", 0x2032}, {"Prime", 0x2033}, {"shy", 0xAD}, {"zwj", 0x200D}, {"zwnj", 0x200C},
        {"thinsp", 0x2009}, {"ensp", 0x2002}, {"emsp", 0x2003}, {"iexcl", 0xA1}, {"iquest", 0xBF},
        {"alpha", 0x3B1}, {"beta", 0x3B2}, {"gamma", 0x3B3}, {"delta", 0x3B4}, {"mu", 0x3BC},
        {"pi", 0x3C0}, {"sigma", 0x3C3}, {"omega", 0x3C9}, {"Delta", 0x394}, {"Omega", 0x3A9},
        {"eacute", 0xE9}, {"egrave", 0xE8}, {"aacute", 0xE1}, {"agrave", 0xE0}, {"oacute", 0xF3},
        {"uacute", 0xFA}, {"iacute", 0xED}, {"ntilde", 0xF1}, {"ouml", 0xF6}, {"uuml", 0xFC},
        {"auml", 0xE4}, {"ccedil", 0xE7}, {"szlig", 0xDF}, {"Eacute", 0xC9},
    };
    return m;
}

const std::unordered_set<std::string> kVoid = {"area", "base", "br", "col", "embed", "hr", "img", "input",
                                               "link", "meta", "param", "source", "track", "wbr"};
// Elements whose whole content is dropped.
const std::unordered_set<std::string> kDropTags = {
    "script", "style", "noscript", "svg", "math", "figure", "figcaption", "button", "form",
    "select", "textarea", "nav", "header", "footer", "aside", "template", "iframe", "object", "video",
    "audio", "canvas", "map", "dialog", "head", "title"};
// Class tokens whose element is dropped: Wikipedia (mwoffliner), MDN, Stack Overflow (sotoki), Kiwix.
const std::unordered_set<std::string> kDropClasses = {
    // Wikipedia, MDWiki, WikiMed
    "infobox", "navbox", "navbox-inner", "navbox-styles", "vertical-navbox", "metadata", "ambox",
    "mbox-small", "sidebar", "reflist", "references", "refbegin", "mw-references-wrap", "reference",
    "mw-editsection", "noprint", "thumb", "gallery", "mw-empty-elt", "toc", "shortdescription",
    "navigation-not-searchable", "portalbox", "mw-cite-backlink", "printfooter", "catlinks",
    "mw-jump-link", "sistersitebox", "side-box", "mw-kartographer-maplink", "authority-control",
    // MDN
    "baseline-indicator", "article-footer", "reference-toc", "layout__right-sidebar",
    "layout__left-sidebar", "breadcrumbs-container", "language-menu", "interactive", "copy-icon",
    "visually-hidden", "hidden", "bc-table", "bc-legend", "prev-next", "on-github", "example-header",
    "language-name",
    // Stack Overflow
    "post-taglist", "post-signature", "user-info", "comments", "js-post-comments-component",
    "s-topbar", "left-sidebar", "post-menu", "js-post-menu",
    "bounty-indicator-tab", "s-notice", "question-hyperlink", "js-share-link",
    // Kiwix
    "kiwix-topbar", "kiwix-topbar-fill",
};
const std::unordered_set<std::string> kDropIds = {
    "left-sidebar", "sidebar", "answers-header", "footer", "siteSub", "contentSub", "jump-to-nav",
    "mw-navigation", "catlinks", "toc", "post-form", "question-header"};
// Elements that start and end a line.
const std::unordered_set<std::string> kBlock = {
    "p", "div", "section", "article", "main", "blockquote", "ul", "ol", "dl", "dd", "dt", "table",
    "tbody", "thead", "tfoot", "details", "summary", "center", "address", "hr", "h1", "h5", "h6"};

std::string attr(const std::string& tag, const char* name) {
    // tag is the inside of <...>: name attr="v" attr='v' attr=v
    size_t n = strlen(name);
    size_t i = 0;
    while ((i = tag.find(name, i)) != std::string::npos) {
        bool startOk = i > 0 && (tag[i - 1] == ' ' || tag[i - 1] == '\t' || tag[i - 1] == '\n' || tag[i - 1] == '\r');
        size_t j = i + n;
        if (!startOk || j >= tag.size() || (tag[j] != '=' && tag[j] != ' ')) { i = j; continue; }
        while (j < tag.size() && tag[j] == ' ') j++;
        if (j >= tag.size() || tag[j] != '=') { i = j; continue; }
        j++;
        while (j < tag.size() && tag[j] == ' ') j++;
        if (j >= tag.size()) return "";
        char q = tag[j];
        if (q == '"' || q == '\'') {
            size_t e = tag.find(q, j + 1);
            return tag.substr(j + 1, (e == std::string::npos ? tag.size() : e) - j - 1);
        }
        size_t e = j;
        while (e < tag.size() && tag[e] != ' ' && tag[e] != '>' && tag[e] != '/') e++;
        return tag.substr(j, e - j);
    }
    return "";
}

bool hasBoolAttr(const std::string& tag, const char* name) {
    // Attribute names only: quoted values are skipped.
    size_t n = strlen(name);
    char quote = 0;
    for (size_t i = 0; i < tag.size(); i++) {
        char c = tag[i];
        if (quote) { if (c == quote) quote = 0; continue; }
        if (c == '"' || c == '\'') { quote = c; continue; }
        if (i > 0 && (tag[i - 1] == ' ' || tag[i - 1] == '\t' || tag[i - 1] == '\n') && tag.compare(i, n, name) == 0) {
            size_t j = i + n;
            if (j == tag.size() || tag[j] == ' ' || tag[j] == '=' || tag[j] == '/') return true;
        }
    }
    return false;
}

bool hasClass(const std::string& classes, const char* token) {
    size_t n = strlen(token), i = 0;
    while ((i = classes.find(token, i)) != std::string::npos) {
        bool a = i == 0 || classes[i - 1] == ' ';
        bool b = i + n == classes.size() || classes[i + n] == ' ';
        if (a && b) return true;
        i += n;
    }
    return false;
}

bool anyDropClass(const std::string& classes) {
    size_t i = 0;
    while (i < classes.size()) {
        while (i < classes.size() && classes[i] == ' ') i++;
        size_t e = i;
        while (e < classes.size() && classes[e] != ' ') e++;
        if (e > i && kDropClasses.count(classes.substr(i, e - i))) return true;
        i = e;
    }
    return false;
}

std::string lowerAscii(std::string s) {
    for (auto& c : s) if (c >= 'A' && c <= 'Z') c = char(c - 'A' + 'a');
    return s;
}

// Collects text with HTML's whitespace rules: runs of spaces collapse, blocks start new lines.
struct Writer {
    std::string out;
    bool newline = false; // a line break is owed before the next text
    bool space = false;   // a space is owed before the next text
    std::string prefix;   // written at the start of the next line ("- ", "## ")

    void block() { newline = true; space = false; }
    void startLine(const std::string& p) { block(); prefix = p; }
    void flush() {
        if (newline) {
            while (!out.empty() && out.back() == ' ') out.pop_back();
            if (!out.empty() && out.back() != '\n') out += '\n';
            newline = false;
            space = false;
            out += prefix;
            prefix.clear();
        } else if (space) {
            if (!out.empty() && out.back() != '\n' && out.back() != ' ') out += ' ';
            space = false;
        }
    }
    void text(const std::string& t) {
        for (size_t i = 0; i < t.size(); i++) {
            unsigned char c = t[i];
            // No-break space (U+00A0) counts as a space for collapsing.
            if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f') { space = true; continue; }
            if (c == 0xC2 && i + 1 < t.size() && (unsigned char)t[i + 1] == 0xA0) { space = true; i++; continue; }
            if (c == 0xC2 && i + 1 < t.size() && (unsigned char)t[i + 1] == 0xAD) { i++; continue; } // soft hyphen
            flush();
            out += char(c);
        }
    }
    void raw(const std::string& t) { // <pre>: lines kept
        flush();
        for (char c : t) out += c == '\r' ? '\n' : c;
    }
    std::string finish() {
        while (!out.empty() && (out.back() == ' ' || out.back() == '\n')) out.pop_back();
        size_t s = 0;
        while (s < out.size() && (out[s] == ' ' || out[s] == '\n')) s++;
        std::string r = out.substr(s);
        // Lines that are only a list mark or heading mark are noise.
        std::string clean;
        size_t i = 0;
        while (i <= r.size()) {
            size_t e = r.find('\n', i);
            if (e == std::string::npos) e = r.size();
            std::string line = r.substr(i, e - i);
            std::string t = line;
            while (!t.empty() && t.back() == ' ') t.pop_back();
            if (!(t == "-" || t == "##" || t == "###" || t == "####" || t == "|")) {
                if (!clean.empty()) clean += '\n';
                clean += t;
            }
            i = e + 1;
        }
        // Collapse 3+ newlines (from empty dropped lines) to one blank line.
        std::string o;
        int nl = 0;
        for (char c : clean) {
            if (c == '\n') { if (++nl <= 2) o += c; } else { nl = 0; o += c; }
        }
        return o;
    }
};

struct Open {
    std::string name;
    bool drop = false;     // this element started a dropped region
    bool main = false;     // this element is the main region
    bool answer = false;   // a Stack Overflow answer
    bool pre = false;
    bool code = false;
    bool heading = false;  // h2 that starts a section
};

} // namespace

std::string decodeEntities(const std::string& s) {
    if (s.find('&') == std::string::npos) return s;
    std::string o;
    o.reserve(s.size());
    for (size_t i = 0; i < s.size(); i++) {
        if (s[i] != '&') { o += s[i]; continue; }
        size_t e = s.find(';', i + 1);
        if (e == std::string::npos || e - i > 12) { o += s[i]; continue; }
        std::string ent = s.substr(i + 1, e - i - 1);
        if (!ent.empty() && ent[0] == '#') {
            uint32_t cp = 0;
            bool ok = ent.size() > 1;
            try {
                if (ent.size() > 1 && (ent[1] == 'x' || ent[1] == 'X')) cp = uint32_t(std::stoul(ent.substr(2), nullptr, 16));
                else cp = uint32_t(std::stoul(ent.substr(1)));
            } catch (...) { ok = false; }
            if (ok) { appendUtf8(o, cp); i = e; continue; }
        } else {
            auto it = entities().find(ent);
            if (it != entities().end()) { appendUtf8(o, it->second); i = e; continue; }
        }
        o += s[i];
    }
    return o;
}

namespace {
// Where the tag at `i` closes: past any ">" inside a quoted attribute (alt="x > 0"). A quote left
// open would swallow the page, so then it's the first ">" after all.
size_t tagEnd(const std::string& html, size_t i) {
    size_t plain = html.find('>', i);
    char quote = 0;
    for (size_t k = i + 1, stop = std::min(html.size(), i + 8192); k < stop; k++) {
        char c = html[k];
        if (quote) { if (c == quote) quote = 0; }
        else if ((c == '"' || c == '\'') && html[k - 1] == '=') quote = c;
        else if (c == '>') return k;
    }
    return plain;
}

// What a <sup> reads as in plain text: 10⁹, m², 1st, 2^(n+1). Nothing for a footnote's mark.
std::string superscript(const std::string& inner) {
    std::string t;
    for (size_t i = 0; i < inner.size(); i++) {
        if (inner[i] == '<') {
            size_t e = inner.find('>', i);
            if (e == std::string::npos) break;
            i = e;
        } else t += inner[i];
    }
    t = decodeEntities(t);
    size_t a = t.find_first_not_of(" \n\t"), b = t.find_last_not_of(" \n\t");
    if (a == std::string::npos) return "";
    t = t.substr(a, b - a + 1);
    if (t[0] == '[') return "";
    static const std::unordered_set<std::string> plain = {"st", "nd", "rd", "th", "TM", "SM"};
    if (plain.count(t)) return t;
    static const std::unordered_map<std::string, std::string> raised = {
        {"0", "⁰"}, {"1", "¹"}, {"2", "²"}, {"3", "³"}, {"4", "⁴"}, {"5", "⁵"}, {"6", "⁶"}, {"7", "⁷"}, {"8", "⁸"},
        {"9", "⁹"}, {"+", "⁺"}, {"-", "⁻"}, {"−", "⁻"}, {"–", "⁻"}, {"n", "ⁿ"}};
    std::string up;
    for (size_t i = 0; i < t.size();) {
        size_t len = (t[i] & 0x80) == 0 ? 1 : (t[i] & 0xE0) == 0xC0 ? 2 : (t[i] & 0xF0) == 0xE0 ? 3 : 4;
        auto it = raised.find(t.substr(i, len));
        if (it == raised.end()) return t.size() > 1 ? "^(" + t + ")" : "^" + t;
        up += it->second;
        i += len;
    }
    return up;
}

std::vector<Section> parse(const std::string& html, bool useMain) {
    std::vector<Section> parts{{"", ""}};
    try {
        // A main region, if the page has one: everything outside it is site furniture.
        bool hasMain = useMain && (html.find("<main") != std::string::npos || html.find("role=\"main\"") != std::string::npos);
        std::vector<Open> stack;
        int dropDepth = -1;  // stack size at which the current drop started
        int mainDepth = -1;  // stack size at which main started; -2 once main has closed
        int answerDepth = -1;
        int answers = 0;
        bool inBody = html.find("<body") == std::string::npos; // fragments have no body
        int preDepth = 0;
        int codeDepth = 0;
        Writer w;
        std::string headingText;
        bool inHeading = false;
        std::vector<std::string> cellCount; // per table row: whether a cell was written

        auto emitting = [&] { return dropDepth < 0 && inBody && (!hasMain || mainDepth >= 0); };
        auto closeSection = [&] { parts.back().text = w.finish(); w = Writer(); };

        size_t i = 0, n = html.size();
        while (i < n) {
            char c = html[i];
            if (c != '<') {
                size_t e = html.find('<', i);
                if (e == std::string::npos) e = n;
                if (emitting()) {
                    std::string t = decodeEntities(html.substr(i, e - i));
                    // Stack Overflow's code blocks are escaped twice ("-&amp;gt;").
                    if ((preDepth > 0 || codeDepth > 0) && t.find('&') != std::string::npos) t = decodeEntities(t);
                    if (inHeading) headingText += t;
                    else if (preDepth > 0) w.raw(t);
                    else w.text(t);
                }
                i = e;
                continue;
            }
            // Comments, doctype, CDATA.
            if (html.compare(i, 4, "<!--") == 0) {
                size_t e = html.find("-->", i + 4);
                i = e == std::string::npos ? n : e + 3;
                continue;
            }
            if (i + 1 < n && (html[i + 1] == '!' || html[i + 1] == '?')) {
                size_t e = html.find('>', i);
                i = e == std::string::npos ? n : e + 1;
                continue;
            }
            size_t lt = i;
            size_t e = tagEnd(html, i);
            if (e == std::string::npos) break;
            std::string tag = html.substr(i + 1, e - i - 1);
            i = e + 1;
            bool close = !tag.empty() && tag[0] == '/';
            if (close) tag.erase(0, 1);
            size_t k = 0;
            while (k < tag.size() && (isalnum((unsigned char)tag[k]) || tag[k] == '-')) k++;
            std::string name = lowerAscii(tag.substr(0, k));
            if (name.empty()) {
                if (emitting() && !inHeading) w.text("<"); // a stray "<" in text
                i = lt + 1;
                continue;
            }
            bool selfClose = !tag.empty() && tag.back() == '/';

            if (!close) {
                if (name == "body") { inBody = true; continue; }
                if (name == "script" || name == "style") {
                    // Raw text: skip to its end tag.
                    std::string end = "</" + name;
                    size_t f = i;
                    while (true) {
                        f = html.find("</", f);
                        if (f == std::string::npos) { f = n; break; }
                        if (lowerAscii(html.substr(f, end.size())) == end) break;
                        f += 2;
                    }
                    size_t g = html.find('>', f);
                    i = g == std::string::npos ? n : g + 1;
                    continue;
                }
                bool isVoid = kVoid.count(name) || selfClose;
                if (name == "sup" && !isVoid && emitting()) {
                    // Read whole: an exponent changes what a number means, a footnote's mark is noise.
                    size_t f = html.find("</sup>", i);
                    if (f != std::string::npos && f - i < 2000) {
                        std::string cls = attr(tag, "class");
                        std::string t = anyDropClass(cls) ? "" : superscript(html.substr(i, f - i));
                        if (inHeading) headingText += t;
                        else if (preDepth > 0) w.raw(t);
                        else if (!t.empty()) w.text(t);
                        i = f + 6;
                        continue;
                    }
                }
                if (emitting()) {
                    if (name == "br") w.block();
                    else if (name == "hr") w.block();
                    else if (name == "img") {
                        // An inline image's alt text is often a formula or symbol worth keeping.
                        std::string alt = decodeEntities(attr(tag, "alt"));
                        std::string cls = attr(tag, "class");
                        if (!alt.empty() && hasClass(cls, "mwe-math-fallback-image-inline")) w.text(" " + alt + " ");
                    }
                }
                if (isVoid) continue;

                Open o;
                o.name = name;
                std::string cls = attr(tag, "class");
                std::string id = attr(tag, "id");
                if (hasMain && mainDepth == -1 && (name == "main" || attr(tag, "role") == "main")) {
                    o.main = true;
                    mainDepth = int(stack.size());
                }
                if (dropDepth < 0) {
                    bool drop = kDropTags.count(name) || anyDropClass(cls) || kDropIds.count(id) ||
                                attr(tag, "role") == "navigation" || attr(tag, "aria-hidden") == "true" ||
                                hasBoolAttr(tag, "hidden");
                    std::string style = attr(tag, "style");
                    if (style.find("display:none") != std::string::npos || style.find("display: none") != std::string::npos) drop = true;
                    // Stack Overflow: an answer's vote count goes into its section's heading.
                    if (hasClass(cls, "js-vote-count")) {
                        std::string v = attr(tag, "data-value");
                        if (answerDepth >= 0 && !v.empty() && parts.back().heading.find(" vote") == std::string::npos)
                            parts.back().heading += " (" + v + (v == "1" ? " vote)" : " votes)");
                        drop = true;
                    }
                    if (drop) { o.drop = true; dropDepth = int(stack.size()); }
                }
                stack.push_back(o);
                if (!emitting()) continue;

                // Stack Overflow answers are sections.
                if (name == "div" && hasClass(cls, "answer") && answerDepth < 0) {
                    stack.back().answer = true;
                    answerDepth = int(stack.size()) - 1;
                    answers++;
                    closeSection();
                    std::string h = hasClass(cls, "accepted-answer") ? "Accepted answer" : "Answer " + std::to_string(answers);
                    parts.push_back({h, ""});
                    continue;
                }
                if (name == "h2" && answerDepth < 0) {
                    stack.back().heading = true;
                    inHeading = true;
                    headingText.clear();
                    continue;
                }
                if (name == "h2" || name == "h3") { w.startLine("### "); continue; }
                if (name == "h4") { w.startLine("#### "); continue; }
                if (name == "li") { w.startLine("- "); continue; }
                if (name == "pre") { w.block(); stack.back().pre = true; preDepth++; continue; }
                if (name == "code") { stack.back().code = true; codeDepth++; continue; }
                if (name == "tr") { w.block(); cellCount.push_back(""); continue; }
                if (name == "td" || name == "th") {
                    if (!cellCount.empty()) {
                        if (!cellCount.back().empty()) w.text(" | ");
                        cellCount.back() = "x";
                    }
                    continue;
                }
                if (kBlock.count(name)) w.block();
                continue;
            }

            // A close tag: pop to the nearest open element of that name (tolerates missing ends).
            int at = -1;
            for (int s = int(stack.size()) - 1; s >= 0 && s >= int(stack.size()) - 64; s--)
                if (stack[s].name == name) { at = s; break; }
            if (at < 0) continue;
            bool wasEmitting = emitting();
            while (int(stack.size()) > at) {
                Open o = stack.back();
                stack.pop_back();
                int depth = int(stack.size());
                if (o.pre) preDepth = std::max(0, preDepth - 1);
                if (o.code) codeDepth = std::max(0, codeDepth - 1);
                if (o.heading && inHeading) {
                    inHeading = false;
                    std::string h;
                    { Writer hw; hw.text(headingText); h = hw.finish(); }
                    closeSection();
                    parts.push_back({h, ""});
                }
                if (o.name == "tr" && !cellCount.empty()) cellCount.pop_back();
                if (o.answer && depth == answerDepth) answerDepth = -1;
                if (depth == dropDepth) dropDepth = -1;
                if (o.main && depth == mainDepth) mainDepth = -2;
                if (wasEmitting && (kBlock.count(o.name) || o.name == "li" || o.name == "pre" || o.name == "h3" || o.name == "h4" || o.name == "tr"))
                    w.block();
            }
        }
        if (inHeading) { closeSection(); parts.push_back({headingText, ""}); }
        closeSection();
    } catch (...) {
        // Whatever was read stays; a malformed page never fails the read.
    }
    // Sections with no heading text after the opening are merged into the one before.
    std::vector<Section> out;
    for (auto& p : parts) {
        if (!out.empty() && p.heading.empty()) {
            if (!p.text.empty()) out.back().text += (out.back().text.empty() ? "" : "\n") + p.text;
            continue;
        }
        out.push_back(p);
    }
    return out;
}
} // namespace

std::vector<Section> htmlToSections(const std::string& html) {
    auto parts = parse(html, true);
    bool empty = std::all_of(parts.begin(), parts.end(), [](const Section& s) { return s.text.empty(); });
    // A page whose "main" never opened (it was only named in a script, say): read it whole.
    if (empty) return parse(html, false);
    return parts;
}

std::string fragmentToText(const std::string& html) {
    std::string t;
    bool tag = false;
    for (char c : html) {
        if (c == '<') tag = true;
        else if (c == '>') { tag = false; t += ' '; }
        else if (!tag) t += c;
    }
    Writer w;
    w.text(decodeEntities(t));
    std::string r = w.finish();
    // Xapian marks elisions with "..."; drop a leading one.
    while (r.rfind("...", 0) == 0) r.erase(0, 3);
    while (!r.empty() && r[0] == ' ') r.erase(0, 1);
    return r;
}

size_t scalarCount(const std::string& s) {
    size_t n = 0;
    for (unsigned char c : s) if ((c & 0xC0) != 0x80) n++;
    return n;
}

std::string cutAtWord(const std::string& s, size_t max, bool* wasCut) {
    if (wasCut) *wasCut = false;
    // Byte offset of the max-th scalar.
    size_t count = 0, i = 0;
    for (; i < s.size(); i++) {
        if (((unsigned char)s[i] & 0xC0) != 0x80) {
            if (count == max) break;
            count++;
        }
    }
    if (i >= s.size()) return s;
    if (wasCut) *wasCut = true;
    size_t cut = i;
    // Back off to whitespace if it's within the last 15%.
    size_t floor = i - std::min(i, size_t(max * 0.15) + 1);
    for (size_t j = i; j > floor; j--) {
        if (s[j - 1] == ' ' || s[j - 1] == '\n') { cut = j - 1; break; }
    }
    std::string r = s.substr(0, cut);
    while (!r.empty() && (r.back() == ' ' || r.back() == '\n' || r.back() == ',' || r.back() == ';' || r.back() == ':')) r.pop_back();
    return r;
}

std::string foldForMatch(const std::string& s) {
    std::string o;
    bool sp = false;
    for (size_t i = 0; i < s.size(); i++) {
        unsigned char c = s[i];
        if (c >= 'A' && c <= 'Z') c = c - 'A' + 'a';
        if (c >= 0x80) {
            // Latin-1 supplement letters (2-byte, lead C3): fold case of À–Þ to à–þ.
            if (c == 0xC3 && i + 1 < s.size()) {
                unsigned char d = s[i + 1];
                if (d >= 0x80 && d <= 0x9E && d != 0x97) d += 0x20;
                if (sp && !o.empty()) o += ' ';
                sp = false;
                o += char(c);
                o += char(d);
                i++;
                continue;
            }
            if (sp && !o.empty()) o += ' ';
            sp = false;
            o += char(c);
            continue;
        }
        if (isalnum(c)) {
            if (sp && !o.empty()) o += ' ';
            sp = false;
            o += char(c);
        } else sp = true;
    }
    return o;
}

} // namespace zimkit
