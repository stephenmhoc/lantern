// SPDX-License-Identifier: GPL-3.0-or-later
#include "zimkit/library.hpp"

#include <zim/archive.h>
#include <zim/error.h>
#include <zim/item.h>
#include <zim/search.h>
#include <zim/suggestion.h>
#include <zim/zim_config.h>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstring>
#include <dirent.h>
#include <map>
#include <mutex>
#include <set>
#include <sys/stat.h>
#include <vector>

#ifdef __APPLE__
#include <mach/mach.h>
#endif

#include "html.hpp"

namespace zimkit {

namespace {

using Clock = std::chrono::steady_clock;

// libzim's searches and title suggestions aren't safe to run at once, whatever its headers say:
// every query goes through one static ICU Transliterator (zim::removeAccents) and Xapian query
// parsers that share stemmers, and two at once corrupt the heap (seen with 24 concurrent searches).
// So all of them take this lock; reading articles doesn't, and runs in parallel. A search takes
// 5–100 ms, so the queue is short.
std::mutex& searchLock() {
    static std::mutex m;
    return m;
}

long msSince(Clock::time_point t) {
    return long(std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t).count());
}

std::string meta(const zim::Archive& a, const char* key) {
    try { return a.getMetadata(key); } catch (...) { return ""; }
}

// "wikipedia_en_all_maxi_2026-08.zim" → "wikipedia_en_all_maxi": the base name without a trailing
// _YYYY-MM (and an optional letter), for archives with no Name metadata.
std::string idFromFile(const std::string& file) {
    std::string b = file.size() > 4 ? file.substr(0, file.size() - 4) : file;
    size_t u = b.rfind('_');
    if (u != std::string::npos) {
        std::string d = b.substr(u + 1);
        bool date = d.size() >= 7 && isdigit((unsigned char)d[0]) && isdigit((unsigned char)d[3]) && d[4] == '-' && isdigit((unsigned char)d[5]);
        if (date) b = b.substr(0, u);
    }
    return b;
}

struct Source {
    std::string path, file, id, title, description, language, date, error;
    uint64_t bytes = 0;
    int64_t mtime = 0;
    dev_t dev = 0;  // with ino: the same file, not one at the same path on a drive mounted again
    ino_t ino = 0;
    uint64_t pages = 0;
    bool full = false;       // has a full-text index
    bool searched = false;   // the active edition of its id
    bool duplicate = false;  // an older copy
    std::shared_ptr<zim::Archive> archive; // null when unreadable

    // Title suggestions: one SuggestionSearcher per archive, used under searchLock(), kept across
    // reopens (it travels with the Source).
    struct Suggest {
        std::unique_ptr<zim::SuggestionSearcher> searcher;
    };
    std::shared_ptr<Suggest> suggest = std::make_shared<Suggest>();

    // The article titled exactly `q` (as typed, capitalized, or in title case), redirects followed.
    bool exactTitle(const std::string& q, std::string* path, std::string* title) const {
        if (!archive) return false;
        // Capitalised first, as titles are: a lowercase "burn" may be another article's redirect.
        std::string cap = q;
        if (!cap.empty() && cap[0] >= 'a' && cap[0] <= 'z') cap[0] = char(cap[0] - 'a' + 'A');
        std::vector<std::string> forms{cap, q};
        std::string tc = q;
        for (size_t i = 0; i < tc.size(); i++)
            if ((i == 0 || tc[i - 1] == ' ') && tc[i] >= 'a' && tc[i] <= 'z') tc[i] = char(tc[i] - 'a' + 'A');
        forms.push_back(tc);
        for (size_t f = 0; f < forms.size(); f++) {
            if (f > 0 && forms[f] == forms[f - 1]) continue;
            auto found = [&](zim::Item item) {
                if (item.getTitle().find("(disambiguation)") != std::string::npos) return false;
                *path = item.getPath();
                *title = item.getTitle();
                return true;
            };
            try {
                if (found(archive->getEntryByTitle(forms[f]).getItem(true))) return true;
                // Two entries may have the title, the article's own being the one at its path.
                std::string at = forms[f];
                std::replace(at.begin(), at.end(), ' ', '_');
                if (found(archive->getEntryByPath(at).getItem(true))) return true;
            } catch (...) {}
        }
        return false;
    }

    // Up to n title suggestions: (path, title).
    std::vector<std::pair<std::string, std::string>> suggestTitles(const std::string& q, int n) const {
        std::vector<std::pair<std::string, std::string>> out;
        if (!archive) return out;
        std::lock_guard<std::mutex> g(searchLock());
        if (!suggest->searcher) suggest->searcher = std::make_unique<zim::SuggestionSearcher>(*archive);
        auto rs = suggest->searcher->suggest(q).getResults(0, n);
        for (auto it = rs.begin(); it != rs.end(); ++it) out.emplace_back(it->getPath(), it->getTitle());
        return out;
    }

    Json json() const {
        Json j = Json::object();
        j.set("id", id).set("file", file).set("title", title);
        if (archive) {
            j.set("description", description).set("language", language).set("pages", pages);
        }
        j.set("bytes", bytes);
        if (archive) j.set("date", date);
        j.set("mtime", mtime);
        j.set("search", !archive ? "none" : full ? "full" : "titles");
        j.set("searched", searched);
        if (duplicate) j.set("duplicate", true);
        if (!error.empty()) j.set("error", error);
        return j;
    }
};

struct Snapshot {
    std::string folder;
    long ms = 0;
    std::vector<std::shared_ptr<Source>> sources;  // in the protocol's order
    std::vector<std::string> waiting;
    std::vector<std::shared_ptr<Source>> full;     // active, with a full-text index: the Searcher's order
    std::vector<std::shared_ptr<Source>> titles;   // active, titles only
    std::map<std::string, std::shared_ptr<Source>> byId;       // active, by id
    std::map<std::string, std::shared_ptr<Source>> byFoldedId; // active, by lowercased id

    // The merged searcher, made on the first search (opening the indexes is the slow part).
    // Used only under searchLock().
    mutable std::unique_ptr<zim::Searcher> searcher;

    // One archive as a library of its own, with its own searcher, for a search of only that one.
    // Kept, so typing a search opens its index once. Made and found under searchLock().
    mutable std::map<std::string, std::shared_ptr<Snapshot>> alone;

    std::shared_ptr<Snapshot> only(const std::string& id) const {
        auto it = byId.find(id);
        if (it == byId.end()) throw Error(kNotFound, "not_found", "The library has no source “" + id + "”.");
        std::lock_guard<std::mutex> g(searchLock());
        auto& one = alone[id];
        if (!one) {
            one = std::make_shared<Snapshot>();
            for (auto& s : full) if (s == it->second) one->full.push_back(s);
            for (auto& s : titles) if (s == it->second) one->titles.push_back(s);
        }
        return one;
    }

    zim::Searcher* getSearcher() const {
        if (searcher || full.empty()) return searcher.get();
        std::vector<zim::Archive> archives;
        for (auto& s : full) archives.push_back(*s->archive);
        try {
            searcher = std::make_unique<zim::Searcher>(archives);
        } catch (std::exception& e) {
            throw Error(kInternal, "internal", std::string("The library's search index couldn't be opened: ") + e.what());
        }
        return searcher.get();
    }

    Json json() const {
        Json j = Json::object();
        j.set("folder", folder).set("ms", ms);
        Json w = Json::array();
        for (auto& f : waiting) w.push(f);
        j.set("waiting", w);
        Json s = Json::array();
        for (auto& src : sources) s.push(src->json());
        j.set("sources", s);
        return j;
    }
};

std::string lowerAscii(std::string s) {
    for (auto& c : s) if (c >= 'A' && c <= 'Z') c = char(c - 'A' + 'a');
    return s;
}

std::vector<std::string> words(const std::string& s) {
    std::vector<std::string> out;
    std::string f = foldForMatch(s);
    size_t i = 0;
    while (i < f.size()) {
        size_t e = f.find(' ', i);
        if (e == std::string::npos) e = f.size();
        if (e > i) out.push_back(f.substr(i, e - i));
        i = e + 1;
    }
    return out;
}

// The article as sections, from an item; throws not_text for what isn't HTML or text, before
// reading it (a PDF or a video can be hundreds of megabytes), and for text over 20 MB.
std::vector<Section> sectionsOf(const zim::Item& item) {
    std::string mime = item.getMimetype();
    bool html = mime.rfind("text/html", 0) == 0 || mime.rfind("application/xhtml", 0) == 0;
    bool plain = mime.rfind("text/plain", 0) == 0;
    if (!html && !plain)
        throw Error(kNotText, "not_text", "“" + item.getTitle() + "” isn't text that can be read (" + mime + ").");
    if (item.getSize() > 20u << 20)
        throw Error(kNotText, "not_text", "“" + item.getTitle() + "” is too long to read.");
    std::string data = std::string(item.getData());
    if (html) return htmlToSections(data);
    return {{"", data}};
}

// A read that failed because the file under an open archive went away: a drive pulled, or
// mounted again so the archive's descriptor is dead. Then the archive is opened again, once.
bool ioFailure(const std::exception& e) {
    if (dynamic_cast<const Error*>(&e)) return false;
    std::string what = e.what();
    for (int code : {EIO, EBADF, ENXIO, ENODEV, ESTALE})
        if (what.find(strerror(code)) != std::string::npos) return true;
    return false;
}

std::string excerptOf(std::string text, size_t max) {
    bool cut = false;
    std::string r = cutAtWord(text, max, &cut);
    if (cut) r += "…";
    return r;
}

// An excerpt for a search result, from the article's clean text: the paragraph holding the most
// of the query's words (the opening wins ties), then what follows it, on one line.
std::string excerptFor(const std::vector<Section>& parts, const std::vector<std::string>& qwords, size_t max) {
    std::vector<std::string> lines;
    for (auto& p : parts) {
        size_t i = 0;
        while (i < p.text.size()) {
            size_t e = p.text.find('\n', i);
            if (e == std::string::npos) e = p.text.size();
            std::string line = p.text.substr(i, e - i);
            if (!line.empty() && line.rfind("#", 0) != 0) lines.push_back(line);
            i = e + 1;
        }
    }
    if (lines.empty()) return "";
    std::set<std::string> want(qwords.begin(), qwords.end());
    size_t best = 0, bestScore = 0;
    for (size_t i = 0; i < lines.size(); i++) {
        if (scalarCount(lines[i]) < 60 && i + 1 < lines.size()) continue; // captions, list stubs
        std::vector<std::string> lw = words(lines[i]);
        std::set<std::string> have;
        for (auto& w : lw) if (want.count(w)) have.insert(w);
        if (have.size() > bestScore) { bestScore = have.size(); best = i; }
        if (bestScore == want.size()) break;
    }
    // The first substantial line is the opening; it wins unless another line has more of the words.
    size_t opening = 0;
    while (opening + 1 < lines.size() && scalarCount(lines[opening]) < 60) opening++;
    {
        std::vector<std::string> lw = words(lines[opening]);
        std::set<std::string> have;
        for (auto& w : lw) if (want.count(w)) have.insert(w);
        if (have.size() >= bestScore) best = opening;
    }
    std::string t;
    for (size_t i = best; i < lines.size() && scalarCount(t) <= max; i++) {
        if (!t.empty()) t += ' ';
        t += lines[i].rfind("- ", 0) == 0 ? lines[i].substr(2) : lines[i];
    }
    return excerptOf(t, max);
}

// mwoffliner writes section redirects as tiny pages that refresh to "./Frostbite#Treatment".
// Returns the entry they point at (and the fragment), or nothing for any other page.
std::string percentDecoded(const std::string& s) {
    auto hex = [](char c) { return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1; };
    std::string o;
    for (size_t i = 0; i < s.size(); i++) {
        if (s[i] == '%' && i + 2 < s.size() && hex(s[i + 1]) >= 0 && hex(s[i + 2]) >= 0) {
            o += char(hex(s[i + 1]) * 16 + hex(s[i + 2]));
            i += 2;
        } else o += s[i];
    }
    return o;
}

std::unique_ptr<zim::Entry> refreshTarget(const zim::Archive& a, const zim::Item& item, std::string* fragment) {
    try {
        if (item.getSize() > 2048 || item.getMimetype().rfind("text/html", 0) != 0) return nullptr;
        std::string html = std::string(item.getData());
        std::string low = html;
        for (auto& c : low) if (c >= 'A' && c <= 'Z') c = char(c - 'A' + 'a');
        size_t r = low.find("http-equiv=\"refresh\"");
        if (r == std::string::npos) return nullptr;
        // A page with text of its own (Gutenberg's book pages) is an article, not a redirect.
        auto parts = htmlToSections(html);
        size_t textLen = 0;
        for (auto& p : parts) textLen += p.text.size();
        if (textLen > 200) return nullptr;
        size_t u = low.find("url=", r);
        if (u == std::string::npos) return nullptr;
        u += 4;
        char q = html[u] == '\'' || html[u] == '"' ? html[u] : 0;
        if (q) u++;
        size_t e = u;
        while (e < html.size() && html[e] != (q ? q : ' ') && html[e] != '"' && html[e] != '>') e++;
        std::string target = decodeEntities(html.substr(u, e - u));
        size_t hash = target.find('#');
        if (hash != std::string::npos) {
            if (fragment) *fragment = target.substr(hash + 1);
            target = target.substr(0, hash);
        }
        if (target.empty() || target.find("://") != std::string::npos) return nullptr;
        target = percentDecoded(target);
        if (fragment) *fragment = percentDecoded(*fragment);
        // Relative to the page's own folder.
        std::string path = item.getPath();
        size_t slash = path.rfind('/');
        std::string base = slash == std::string::npos ? "" : path.substr(0, slash + 1);
        std::vector<std::string> segs;
        std::string joined = target[0] == '/' ? target.substr(1) : base + target;
        size_t i = 0;
        while (i <= joined.size()) {
            size_t f = joined.find('/', i);
            if (f == std::string::npos) f = joined.size();
            std::string seg = joined.substr(i, f - i);
            if (seg == "..") { if (!segs.empty()) segs.pop_back(); }
            else if (!seg.empty() && seg != ".") segs.push_back(seg);
            i = f + 1;
        }
        std::string resolved;
        for (auto& sg : segs) resolved += (resolved.empty() ? "" : "/") + sg;
        if (resolved.empty() || resolved == path) return nullptr;
        return std::make_unique<zim::Entry>(a.getEntryByPath(resolved));
    } catch (...) {
        return nullptr;
    }
}

} // namespace

struct Library::Impl {
    mutable std::mutex mu;        // guards snap and settle
    std::shared_ptr<const Snapshot> snap;
    int settle = 60;              // the last open's
    std::mutex openMu;            // one open at a time
    Clock::time_point started = Clock::now();

    std::shared_ptr<const Snapshot> current() const {
        std::lock_guard<std::mutex> l(mu);
        if (!snap) throw Error(kNotOpen, "not_open", "The library isn't open yet.");
        return snap;
    }

    void replace(std::shared_ptr<const Snapshot> s) {
        std::lock_guard<std::mutex> l(mu);
        snap = std::move(s);
    }

    // Lists the folder; keep: archives already open with the same file are kept (else every one
    // is opened again). Call with openMu held.
    std::shared_ptr<const Snapshot> open(const std::string& folder, int settleSeconds, bool keep);

    // After an I/O failure on `failed`: the folder opened again with no archive kept, unless
    // another call already did. Throws what open throws (the folder gone: closed, folder_missing).
    void reopen(const std::shared_ptr<const Snapshot>& failed) {
        std::lock_guard<std::mutex> openLock(openMu);
        int s;
        {
            std::lock_guard<std::mutex> l(mu);
            if (snap != failed) return;
            s = settle;
        }
        open(failed->folder, s, false);
    }

    // Runs f; if it fails with an I/O error, opens the library again and runs it once more.
    template <class F> Json withReopen(F&& f) {
        auto before = current();
        try {
            return f();
        } catch (std::exception& e) {
            if (!ioFailure(e)) throw;
            std::exception_ptr first = std::current_exception();
            try { reopen(before); } catch (...) { std::rethrow_exception(first); }
        }
        return f();
    }
};

Error::~Error() = default;

Library::Library() : impl_(std::make_unique<Impl>()) {}
Library::~Library() = default;

const char* Library::version() { return "1.0.0"; }
const char* Library::libzimVersion() { return LIBZIM_VERSION; }

Json Library::open(const std::string& folderIn, int settleSeconds) {
    std::string folder = folderIn;
    while (folder.size() > 1 && folder.back() == '/') folder.pop_back();
    if (folder.empty()) throw Error(kBadParams, "bad_params", "No folder was given.");
    std::lock_guard<std::mutex> openLock(impl_->openMu);
    return impl_->open(folder, settleSeconds, true)->json();
}

std::shared_ptr<const Snapshot> Library::Impl::open(const std::string& folder, int settleSeconds, bool keep) {
    auto t0 = Clock::now();
    // A folder that's gone or refused closes every archive first: a drive pulled leaves their
    // descriptors dead, and the same files on the drive plugged in again must be opened anew.
    auto fail = [&](int code, const char* reason, const std::string& message) {
        replace(nullptr);
        throw Error(code, reason, message);
    };
    struct stat st;
    if (stat(folder.c_str(), &st) != 0) {
        if (errno == EACCES || errno == EPERM) fail(kNoAccess, "no_access", "Lantern isn't allowed to read “" + folder + "”.");
        fail(kFolderMissing, "folder_missing", "“" + folder + "” isn't there.");
    }
    if (!S_ISDIR(st.st_mode)) fail(kFolderMissing, "folder_missing", "“" + folder + "” isn't a folder.");
    DIR* dir = opendir(folder.c_str());
    if (!dir) {
        if (errno == EACCES || errno == EPERM) fail(kNoAccess, "no_access", "Lantern isn't allowed to read “" + folder + "”.");
        fail(kFolderMissing, "folder_missing", "“" + folder + "” can't be listed: " + strerror(errno));
    }
    std::vector<std::string> files;
    errno = 0;
    while (dirent* d = readdir(dir)) {
        std::string name = d->d_name;
        if (name.size() < 5 || name[0] == '.') continue; // hidden and AppleDouble files
        if (lowerAscii(name.substr(name.size() - 4)) != ".zim") continue;
        files.push_back(name);
    }
    int listErr = errno;
    closedir(dir);
    if (listErr == EACCES || listErr == EPERM) fail(kNoAccess, "no_access", "Lantern isn't allowed to read “" + folder + "”.");
    std::sort(files.begin(), files.end());

    std::shared_ptr<const Snapshot> previous;
    {
        std::lock_guard<std::mutex> l(mu);
        previous = snap;
        settle = settleSeconds;
    }
    std::map<std::string, std::shared_ptr<Source>> old;
    if (previous && keep)
        for (auto& s : previous->sources) old[s->path] = s;

    auto next = std::make_shared<Snapshot>();
    next->folder = folder;
    int64_t now = int64_t(time(nullptr));
    std::vector<std::shared_ptr<Source>> all;
    for (auto& name : files) {
        std::string path = folder + "/" + name;
        struct stat fs;
        if (stat(path.c_str(), &fs) != 0 || !S_ISREG(fs.st_mode)) continue;
        int64_t mtime = int64_t(fs.st_mtimespec.tv_sec);
        // Still being copied: changed in the last `settle` seconds. A file dated in the future (a
        // drive written by a Mac with a wrong clock, FAT's times without a zone) has settled.
        int64_t age = now - mtime;
        if (settleSeconds > 0 && age >= 0 && age < settleSeconds) { next->waiting.push_back(name); continue; }
        auto it = old.find(path);
        const Source* was = it == old.end() ? nullptr : it->second.get();
        if (was && was->archive && was->bytes == uint64_t(fs.st_size) && was->mtime == mtime && was->dev == fs.st_dev && was->ino == fs.st_ino) {
            // Kept as it is; only its edition flags are worked out again.
            auto s = std::make_shared<Source>(*it->second);
            s->searched = s->duplicate = false;
            all.push_back(s);
            continue;
        }
        auto s = std::make_shared<Source>();
        s->path = path;
        s->file = name;
        s->bytes = uint64_t(fs.st_size);
        s->mtime = mtime;
        s->dev = fs.st_dev;
        s->ino = fs.st_ino;
        s->id = idFromFile(name);
        s->title = s->id;
        try {
            auto a = std::make_shared<zim::Archive>(path);
            std::string nm = meta(*a, "Name");
            if (!nm.empty()) s->id = nm;
            std::string title = meta(*a, "Title");
            s->title = title.empty() ? s->id : title;
            s->description = meta(*a, "Description");
            s->language = meta(*a, "Language");
            s->date = meta(*a, "Date");
            s->pages = a->getArticleCount();
            s->full = a->hasFulltextIndex();
            s->archive = a;
        } catch (std::exception& e) {
            int err = errno;
            s->error = (err == EACCES || err == EPERM) ? std::string("no_access: Lantern isn't allowed to read this file.") : std::string(e.what());
        } catch (...) {
            s->error = "This file couldn't be opened.";
        }
        all.push_back(s);
    }

    // Editions: one active archive per id, the newest Date; on a tie, the smaller file.
    std::map<std::string, std::shared_ptr<Source>> active;
    for (auto& s : all) {
        if (!s->archive) continue;
        auto& cur = active[s->id];
        if (!cur || s->date > cur->date || (s->date == cur->date && s->bytes < cur->bytes)) cur = s;
    }
    for (auto& s : all) {
        if (!s->archive) continue;
        s->searched = active[s->id] == s;
        s->duplicate = !s->searched;
    }
    // Order: active by pages, fewest first, each older copy after its active edition, unreadable last.
    std::vector<std::shared_ptr<Source>> act;
    for (auto& kv : active) act.push_back(kv.second);
    std::stable_sort(act.begin(), act.end(), [](auto& a, auto& b) { return a->pages != b->pages ? a->pages < b->pages : a->id < b->id; });
    for (auto& a : act) {
        next->sources.push_back(a);
        std::vector<std::shared_ptr<Source>> copies;
        for (auto& s : all) if (s->duplicate && s->id == a->id) copies.push_back(s);
        std::sort(copies.begin(), copies.end(), [](auto& x, auto& y) { return x->date > y->date; });
        for (auto& c : copies) next->sources.push_back(c);
        if (a->full) next->full.push_back(a); else next->titles.push_back(a);
        next->byId[a->id] = a;
        next->byFoldedId[lowerAscii(a->id)] = a;
    }
    for (auto& s : all) if (!s->archive) next->sources.push_back(s);
    next->ms = msSince(t0);

    std::shared_ptr<const Snapshot> done = next;
    replace(done);
    return done;
}

Json Library::sources() const { return impl_->current()->json(); }

Json Library::search(const std::string& query, int limit, int excerpt, const std::string& source) const {
    return impl_->withReopen([&] { return searchOnce(query, limit, excerpt, source); });
}

Json Library::read(const std::string& id, const std::string* section, int length) const {
    return impl_->withReopen([&] { return readOnce(id, section, length); });
}

namespace {

struct Hit {
    std::shared_ptr<Source> src;
    std::string path, title;
    int score = 0;
    bool titleHit = false; // from a titles-only archive
    bool exact = false;    // titled exactly as the query
};

std::string trimmedQuery(const std::string& query) {
    std::string q = query;
    while (!q.empty() && isspace((unsigned char)q.back())) q.pop_back();
    while (!q.empty() && isspace((unsigned char)q.front())) q.erase(0, 1);
    if (q.empty()) throw Error(kBadParams, "bad_params", "The search needs a query.");
    if (scalarCount(q) > 500) throw Error(kBadParams, "bad_params", "The query is too long (500 characters at most).");
    return q;
}

// The articles for a query, best first.
std::vector<Hit> ranked(const Snapshot* snap, const std::string& q) {
    std::string folded = foldForMatch(q);
    std::vector<std::string> qwords = words(q);
    std::vector<Hit> hits;

    // 1. One merged full-text search over every active archive with an index (20 hits).
    std::unique_lock<std::mutex> searching(searchLock());
    if (zim::Searcher* searcher = snap->getSearcher()) {
        zim::Search search = searcher->search(zim::Query(q));
        auto results = search.getResults(0, 20);
        for (auto it = results.begin(); it != results.end(); ++it) {
            int fi = it.getFileIndex();
            if (fi < 0 || size_t(fi) >= snap->full.size()) continue;
            Hit h{snap->full[size_t(fi)], it.getPath(), it.getTitle(), it.getScore()};
            h.exact = foldForMatch(h.title) == folded;
            hits.push_back(h);
        }
    }
    searching.unlock();
    // An article titled exactly as the query ("Tourniquet"; "Moby Dick", a redirect to "Moby-Dick")
    // is a best hit, even when Xapian ranks it low or not at all.
    for (auto& src : snap->full) {
        std::string path, title;
        if (src->exactTitle(q, &path, &title)) {
            Hit h{src, path, title, 100};
            h.exact = true;
            hits.push_back(h);
        }
    }

    // 2. Near-ties go to the smaller archive: buckets of 3 points; within one, exact titles first,
    //    then pages, fewest first.
    std::stable_sort(hits.begin(), hits.end(), [](const Hit& a, const Hit& b) {
        int x = (100 - a.score) / 3, y = (100 - b.score) / 3;
        if (x != y) return x < y;
        if (a.exact != b.exact) return a.exact;
        return a.src->pages < b.src->pages;
    });

    // 3. One per title: the best hit's position, the smallest archive's copy.
    std::vector<Hit> best;
    std::map<std::string, size_t> byTitle;
    for (auto& h : hits) {
        std::string key = foldForMatch(h.title);
        auto it = byTitle.find(key);
        if (it == byTitle.end()) { byTitle[key] = best.size(); best.push_back(h); continue; }
        Hit& kept = best[it->second];
        if (h.src->pages < kept.src->pages) {
            int score = std::max(kept.score, h.score);
            bool exact = kept.exact || h.exact;
            kept = h;
            kept.score = score;
            kept.exact = exact;
        }
    }

    // 4. Titles-only archives: a title holding every word of the query takes position 3; the
    //    others only fill what's left.
    std::vector<Hit> strong, weak;
    for (auto& src : snap->titles) {
        try {
            for (auto& [path, title] : src->suggestTitles(q, 3)) {
                if (byTitle.count(foldForMatch(title))) continue;
                std::vector<std::string> tw = words(title);
                std::set<std::string> tset(tw.begin(), tw.end());
                bool all = !qwords.empty() && std::all_of(qwords.begin(), qwords.end(), [&](auto& w) { return tset.count(w) > 0; });
                (all ? strong : weak).push_back({src, path, title, 0, true, false});
            }
        } catch (std::exception& e) {
            if (ioFailure(e)) throw;
        } catch (...) {}
    }
    std::vector<Hit> candidates = best;
    if (!strong.empty()) candidates.insert(candidates.begin() + long(std::min<size_t>(2, candidates.size())), strong.front());
    for (size_t i = 1; i < strong.size(); i++) candidates.push_back(strong[i]);
    for (auto& w : weak) candidates.push_back(w);
    return candidates;
}

} // namespace

Json Library::searchOnce(const std::string& query, int limit, int excerpt, const std::string& source) const {
    auto t0 = Clock::now();
    std::string q = trimmedQuery(query);
    limit = std::clamp(limit, 1, 20);
    excerpt = std::clamp(excerpt, 50, 2000);
    auto snap = impl_->current();
    std::vector<std::string> qwords = words(q);
    std::shared_ptr<Snapshot> one;
    if (!source.empty()) one = snap->only(source);
    std::vector<Hit> candidates = ranked(one ? one.get() : snap.get(), q);

    // 5. The first `limit`, each read for its excerpt: a section redirect stands for its article
    //    (and is dropped if that article is already in), and the excerpt comes from the clean text.
    Json out = Json::array();
    std::set<std::string> seen;
    for (auto& h : candidates) {
        if (out.arr().size() >= size_t(limit)) break;
        std::string path = h.path, title = h.title, text;
        try {
            zim::Entry entry = h.src->archive->getEntryByPath(h.path);
            zim::Item item = entry.getItem(true);
            if (auto target = refreshTarget(*h.src->archive, item, nullptr)) item = target->getItem(true);
            path = item.getPath();
            title = item.getTitle();
            std::string key = h.src->id + "\n" + path;
            if (seen.count(key) || seen.count("t\n" + foldForMatch(title))) continue;
            seen.insert(key);
            seen.insert("t\n" + foldForMatch(title));
            text = excerptFor(sectionsOf(item), qwords, size_t(excerpt));
        } catch (Error&) {
            continue; // not text (a PDF): nothing a model can read
        } catch (std::exception& e) {
            if (ioFailure(e)) throw; // the archive's file went: opened again, then searched again
            continue;
        } catch (...) {
            continue;
        }
        Json r = Json::object();
        r.set("id", h.src->id + "/" + path)
            .set("title", title)
            .set("source", h.src->title)
            .set("source_id", h.src->id)
            .set("excerpt", text)
            .set("score", h.score);
        out.push(r);
    }
    Json j = Json::object();
    j.set("results", out).set("searched", one ? one->full.size() + one->titles.size() : snap->full.size() + snap->titles.size()).set("ms", msSince(t0));
    return j;
}

namespace {

// A word without its commonest English endings, enough for "burns" to meet "burn" and "treating"
// "treatment". For comparing words here only; Xapian stems its own.
std::string stem(std::string w) {
    static const std::map<std::string, const char*> irregular{
        {"died", "die"}, {"dying", "die"}, {"dead", "die"}, {"death", "die"}, {"deaths", "die"}, {"broke", "break"}, {"broken", "break"},
        {"bitten", "bit"}, {"burnt", "burn"}, {"bled", "bleed"}, {"swollen", "swell"}, {"froze", "freez"}, {"frozen", "freez"},
        {"children", "child"}, {"teeth", "tooth"}, {"feet", "foot"}, {"fell", "fall"}, {"fallen", "fall"}, {"ate", "eat"}, {"eaten", "eat"},
        {"drank", "drink"}, {"drunk", "drink"}, {"drove", "driv"}, {"driven", "driv"}};
    auto known = irregular.find(w);
    if (known != irregular.end()) return known->second;
    for (const char* end : {"ifications", "ification", "ifying", "ifies", "ified", "ify", "ations", "ation", "ating", "ated", "ates", "ate"}) {
        size_t n = strlen(end);
        if (w.size() >= n + 3 && w.compare(w.size() - n, n, end) == 0) { w.resize(w.size() - n); return w; }
    }
    for (const char* end : {"ments", "ment", "ings", "ing", "ies", "ied", "ed", "es", "s", "e", "y"}) {
        size_t n = strlen(end);
        if (w.size() >= n + 3 && w.compare(w.size() - n, n, end) == 0) { w.resize(w.size() - n); break; }
    }
    return w;
}

// Words that carry no subject: left out of a question before it's searched and scored.
bool isFiller(const std::string& w) {
    static const std::set<std::string> filler{
        "a", "an", "and", "are", "as", "at", "be", "best", "by", "can", "could", "did", "do", "does", "for", "from", "get", "give",
        "had", "has", "have", "how", "i", "if", "in", "is", "it", "its", "me", "my", "of", "on", "or", "should", "so", "someone",
        "tell", "that", "the", "their", "them", "there", "they", "this", "to", "was", "we", "were", "what", "when", "where",
        "away", "far", "long", "many", "much", "old", "right", "now", "just", "please", "am", "he", "she", "his", "her", "him", "our", "us",
        "which", "who", "why", "will", "with", "would", "you", "your"};
    return filler.count(w) > 0;
}

// What a question is after, by the headings such sections go under: "How do I treat a burn?" is
// answered under Management. 0 when it doesn't say.
int purpose(const std::vector<std::string>& w) {
    static const std::map<std::string, int> says = [] {
        std::map<std::string, int> m;
        const std::vector<std::vector<const char*>> spoken{
            {}, {"treat", "treatment", "cure", "manage", "management", "aid", "help", "care", "heal", "therapy", "stop", "fix"},
            {"symptom", "sign", "feel", "look", "tell"}, {"cause", "why"}, {"prevent", "prevention", "avoid", "safe", "safety"},
            {"dose", "dosage", "much"}, {"history", "origin", "invent", "invention"}};
        for (size_t i = 1; i < spoken.size(); i++) for (auto* w : spoken[i]) m.insert({stem(w), int(i)});
        return m;
    }();
    for (auto& x : w) {
        auto it = says.find(stem(x));
        if (it != says.end() && it->second) return it->second;
    }
    return 0;
}

// How well a heading fits what's asked: over 1 for the sections it's about, under 1 for the ones
// nobody asks an assistant about without saying so.
double fits(const std::string& heading, int purpose) {
    static const std::vector<std::vector<const char*>> under{
        {}, {"treatment", "management", "first aid", "therapy", "care", "what to do", "emergency"},
        {"signs", "symptoms", "presentation", "characteristics"}, {"cause", "risk factor", "mechanism", "pathophysiology", "explanation"},
        {"prevention", "safety", "precautions", "preparedness", "contraindications", "pregnancy"},
        {"dose", "dosage", "dosing", "how to take", "how much", "administration", "available forms"},
        {"history", "discovery", "invention", "origin", "etymology"}};
    std::string h = foldForMatch(heading);
    if (h.empty()) return 1;
    if (purpose > 0) for (auto* u : under[size_t(purpose)]) if (h.find(u) != std::string::npos) return 1.8;
    if (purpose != 6)
        for (auto* u : {"history", "etymology", "epidemiology", "society and culture", "research", "economics", "legal", "terminology", "in popular culture", "in animals", "other animals", "veterinary"})
            if (h.find(u) != std::string::npos) return 0.35;
    if (purpose == 0) for (auto* u : under[1]) if (h.find(u) != std::string::npos) return 1.25;
    return 1;
}

// Whether a question asks, or only says what happened: "I burned my hand on the stove" wants to
// know what to do about it.
bool onlyTells(const std::vector<std::string>& w) {
    static const std::set<std::string> asking{
        "who", "what", "whats", "when", "where", "why", "how", "which", "is", "are", "was", "were", "do", "does", "did", "can", "could", "should",
        "will", "would", "tell", "explain", "describe", "define", "list", "compare", "difference"};
    static const std::set<std::string> people{"i", "my", "me", "he", "she", "his", "her", "we", "our", "someone", "somebody"};
    bool person = false;
    for (auto& x : w) {
        if (asking.count(x)) return false;
        person = person || people.count(x) > 0;
    }
    return person;
}

// Whether a passage says what to do first, before any hospital.
bool saysWhatToDoFirst(const std::string& text) {
    std::string t = foldForMatch(text);
    for (auto* u : {"first aid", "immediately", "first action", "first step", "early ", "as soon as possible", "at home", "until help", "emergency services"})
        if (t.find(u) != std::string::npos) return true;
    return false;
}

// A title without what a website adds: "Paracetamol for children: medicine for pain and high
// temperature - NHS" is about paracetamol for children.
std::string plainTitle(const std::string& title) {
    size_t end = title.size();
    for (const char* mark : {" - ", " | ", " – ", " — ", ": "}) {
        size_t at = title.find(mark);
        if (at != std::string::npos && at >= 4) end = std::min(end, at);
    }
    return title.substr(0, end);
}

// Sections that hold no text to answer from.
bool isApparatus(const std::string& heading) {
    static const std::set<std::string> names{
        "external links", "see also", "references", "further reading", "notes", "bibliography", "sources", "other websites",
        "related pages", "citations", "footnotes", "notes and references", "gallery"};
    return names.count(foldForMatch(heading)) > 0;
}

// A run of an article's text under one heading, at most about 900 characters.
struct Passage {
    size_t article = 0, order = 0;
    std::string heading, text;
    std::map<std::string, int> terms;
    size_t length = 0;  // in words
};

void addPassages(std::vector<Passage>& out, size_t article, const std::vector<Section>& parts) {
    size_t order = 0;
    for (auto& part : parts) {
        if (isApparatus(part.heading)) continue;
        std::string sub, text;
        auto flush = [&] {
            size_t start = text.find_first_not_of(" \n");
            if (start != std::string::npos && scalarCount(text) >= 12) {
                Passage p;
                p.article = article;
                p.order = order++;
                p.heading = part.heading.empty() ? sub : sub.empty() ? part.heading : part.heading + ": " + sub;
                p.text = text.substr(start);
                for (auto& w : words(p.text)) { p.terms[stem(w)]++; p.length++; }
                out.push_back(std::move(p));
            }
            text.clear();
        };
        size_t i = 0;
        while (i < part.text.size()) {
            size_t e = part.text.find('\n', i);
            if (e == std::string::npos) e = part.text.size();
            std::string line = part.text.substr(i, e - i);
            i = e + 1;
            if (line.empty() || line.rfind("This page is issued from", 0) == 0) continue;
            if (line[0] == '#') {
                flush();
                size_t h = line.find_first_not_of("# ");
                sub = h == std::string::npos ? "" : line.substr(h);
                continue;
            }
            if (!text.empty() && scalarCount(text) + scalarCount(line) > 900) flush();
            // A paragraph longer than that on its own is cut at sentences.
            while (scalarCount(line) > 1100) {
                size_t cut = line.rfind(". ", 900);
                if (cut == std::string::npos || cut < 300) break;
                text += (text.empty() ? "" : "\n") + line.substr(0, cut + 1);
                line = line.substr(cut + 2);
                flush();
            }
            text += (text.empty() ? "" : "\n") + line;
        }
        flush();
    }
}

} // namespace

Json Library::passages(const std::string& query, const std::string& question, int length) const {
    return impl_->withReopen([&] { return passagesOnce(query, question, length); });
}

// The parts of the best articles that answer a question, for a model with little room: whole
// passages from up to three articles, `length` characters together. `query` names the articles, or
// the subject, with commas between alternatives, best first; `question` is what was asked, its first
// line the newest. Same shape as a search's results.
Json Library::passagesOnce(const std::string& query, const std::string& question, int length) const {
    auto t0 = Clock::now();
    std::string q = trimmedQuery(query);
    length = std::clamp(length, 300, 20000);
    auto snap = impl_->current();

    // The subject's words alone find more than a whole question does: every word has to match.
    auto telling = [](const std::string& text) {
        std::vector<std::string> out;
        for (auto& w : words(text)) if (!isFiller(w) && std::find(out.begin(), out.end(), w) == out.end()) out.push_back(w);
        return out;
    };
    auto isNumber = [](const std::string& w) { return !w.empty() && w.find_first_not_of("0123456789") == std::string::npos; };
    std::vector<std::string> wanted;  // the alternatives
    std::string split = q;
    for (const char* versus : {" vs. ", " vs ", " versus "})  // "cold vs flu" is two subjects
        for (size_t at; (at = split.find(versus)) != std::string::npos;) split.replace(at, strlen(versus), ", ");
    for (size_t i = 0; i <= split.size() && wanted.size() < 4;) {
        size_t e = std::min(split.find_first_of(",;\n", i), split.size());
        std::string part = split.substr(i, e - i);
        size_t a = part.find_first_not_of(" \"'"), b = part.find_last_not_of(" \"'.");
        if (a != std::string::npos && b != std::string::npos && b >= a) wanted.push_back(part.substr(a, b - a + 1));
        i = e + 1;
    }
    if (wanted.empty()) wanted.push_back(q);
    std::string asked = question.substr(0, question.find('\n'));
    std::vector<std::string> subject = telling(q), about = telling(asked);
    if (subject.empty()) subject = words(q);
    // "Contractions 5 minutes apart": the numbers are this person's, not an article's.
    if (!question.empty()) about.erase(std::remove_if(about.begin(), about.end(), isNumber), about.end());
    if (about.empty()) about = subject;
    std::vector<std::string> every = subject;
    for (auto& w : telling(question)) if (every.size() < 40 && std::find(every.begin(), every.end(), w) == every.end()) every.push_back(w);

    auto saysWhichPart = [](const std::string& w) { return w == "first" || purpose({w}) != 0; };
    // How much each word says: "moon" more than "distance". From how many pages have it.
    std::map<std::string, double> rarity;
    double pages = 1, rarest = 0.1;
    for (auto& src : snap->full) pages += double(src->pages);
    for (auto& w : every) {
        double found = 0;
        try {
            std::lock_guard<std::mutex> g(searchLock());
            if (zim::Searcher* searcher = snap->getSearcher()) found = double(searcher->search(zim::Query(w)).getEstimatedMatches());
        } catch (...) {}
        double r = std::log(1 + pages / (found + 20));
        // "First aid", "treatment", "symptoms" say which part of an article is wanted, not which
        // article: "burn first aid" is about burns, not First aid kit.
        if (saysWhichPart(w)) r *= 0.4;
        rarity[stem(w)] = std::max(rarity[stem(w)], r);
        rarest = std::max(rarest, r);
    }

    struct Article { std::shared_ptr<Source> src; std::string path, title; std::set<std::string> titleTerms; double prior = 0; };
    std::vector<Article> articles;
    std::vector<Passage> pool;
    std::map<std::string, size_t> seen;  // articles in the pool (or tried), by archive and path
    const size_t none = size_t(-1);
    // Reads an article into the pool. `names`: words of the query it's known by besides its title.
    auto add = [&](const std::shared_ptr<Source>& src, const std::string& path, double prior, const std::vector<std::string>& names) {
        try {
            zim::Item item = src->archive->getEntryByPath(path).getItem(true);
            if (auto target = refreshTarget(*src->archive, item, nullptr)) item = target->getItem(true);
            std::string title = item.getTitle();
            if (title.find("(disambiguation)") != std::string::npos) return;
            // "Broken" is a hundred songs, and nobody's arm.
            for (const char* work : {"album", "song", "film", "band", "novel", "ep", "tv series", "video game"})
                if ((title.find("(" + std::string(work) + ")") != std::string::npos || title.find(" " + std::string(work) + ")") != std::string::npos) && std::find(every.begin(), every.end(), words(work).back()) == every.end()) return;
            std::string key = src->id + "\n" + item.getPath();
            auto known = seen.find(key);
            if (known != seen.end()) {
                if (known->second == none) return;
                for (auto& w : names) articles[known->second].titleTerms.insert(stem(w));
                articles[known->second].prior = std::max(articles[known->second].prior, prior);
                return;
            }
            seen[key] = none;
            size_t before = pool.size();
            addPassages(pool, articles.size(), sectionsOf(item));
            if (pool.size() == before) return;
            seen[key] = articles.size();
            Article a{src, item.getPath(), title, {}, prior};
            for (auto& w : telling(plainTitle(title))) a.titleTerms.insert(stem(w));
            for (auto& w : names) a.titleTerms.insert(stem(w));
            articles.push_back(std::move(a));
        } catch (Error&) {
        } catch (std::exception& e) {
            if (ioFailure(e)) throw;
        } catch (...) {}
    };

    // By name, but as another article's redirect: a travel guide's Hypothermia is its Cold weather.
    auto redirected = [](const std::string& title, const std::string& name) { return foldForMatch(title) == foldForMatch(name) ? 0 : 0.3; };
    // Articles titled as an alternative: what the model asked for by name.
    for (size_t k = 0; k < wanted.size(); k++)
        for (auto& src : snap->sources) {
            std::string path, title;
            if (src->searched && src->archive && src->exactTitle(wanted[k], &path, &title))
                add(src, path, 1.6 - 0.25 * double(k) - redirected(title, wanted[k]), telling(wanted[k]));
        }
    // Articles titled as a phrase of one, longest first: "hypothermia first aid" is about
    // Hypothermia. A word found inside a longer title already matched ("attack", in "heart attack")
    // isn't looked for on its own.
    for (size_t k = 0; k < wanted.size(); k++) {
        std::vector<std::string> part = telling(wanted[k]);
        if (part.empty()) part = words(wanted[k]);
        std::vector<bool> covered(part.size(), false);
        double less = 1 - 0.15 * double(k);
        // What it's about, less the words for a part of it: "burn treatment" asks for Burn by name.
        std::vector<std::string> named;
        for (auto& w : part) if (!saysWhichPart(w)) named.push_back(w);
        for (size_t n = std::min<size_t>(4, part.size()); n > 0; n--) {
            if (n == part.size() && n > 1 && articles.size() > 8) break;
            for (size_t at = 0; at + n <= part.size() && articles.size() < 12; at++) {
                bool inside = true;
                for (size_t i = at; i < at + n; i++) inside = inside && covered[i];
                if (inside) continue;
                std::vector<std::string> names(part.begin() + long(at), part.begin() + long(at + n));
                // Nor is it about First aid, which a travel guide has as Travel health kit.
                if (n < part.size() && std::all_of(names.begin(), names.end(), saysWhichPart)) continue;
                std::string phrase;
                for (auto& w : names) phrase += (phrase.empty() ? "" : " ") + w;
                std::vector<std::string> forms{phrase};
                if (n == 1 && phrase.size() <= 5) {  // CPR, AIDS
                    std::string upper = phrase;
                    for (auto& c : upper) if (c >= 'a' && c <= 'z') c = char(c - 'a' + 'A');
                    forms.push_back(upper);
                }
                if (n == 2) forms.push_back(names[0] + names[1]);  // snake bite: Snakebite
                bool found = false;
                for (auto& src : snap->sources) {
                    if (!src->searched || !src->archive) continue;
                    std::string path, title;
                    bool hit = false;
                    for (auto it = forms.rbegin(); it != forms.rend() && !hit; ++it) hit = src->exactTitle(*it, &path, &title);
                    if (!hit) continue;
                    double says = 0;
                    for (auto& w : names) says = std::max(says, rarity[stem(w)] / rarest);
                    add(src, path, names == named ? 1.6 - 0.25 * double(k) - redirected(title, phrase) : less * (0.2 * double(n) + 0.7 * says - 0.05 * double(at)), names);
                    found = true;
                }
                if (found && n > 1) for (size_t i = at; i < at + n; i++) covered[i] = true;
            }
        }
    }
    // Then what the full-text search finds for each. Every word has to match, so when that's too
    // little, again with fewer: without the last word, and without the one that says least.
    std::vector<std::pair<std::string, double>> tries;
    auto joined = [](const std::vector<std::string>& w) {
        std::string s;
        for (auto& x : w) s += (s.empty() ? "" : " ") + x;
        return s;
    };
    auto attempt = [&](const std::vector<std::string>& w, double weight) {
        std::string t = joined(w);
        if (!t.empty() && std::none_of(tries.begin(), tries.end(), [&](auto& x) { return x.first == t; })) tries.push_back({t, weight});
    };
    for (size_t k = 0; k < wanted.size(); k++) attempt(telling(wanted[k]), 1 - 0.15 * double(k));
    if (about != subject && about.size() <= 6) attempt(about, 0.8);
    if (about.size() > 2) {
        // The question's two most telling words: "grill", "garage".
        auto two = about;
        std::stable_sort(two.begin(), two.end(), [&](auto& a, auto& b) { return rarity[stem(a)] > rarity[stem(b)]; });
        two.resize(2);
        attempt(two, 0.75);
    }
    for (size_t k = 0; k < wanted.size() && k < 2; k++) {
        auto shorter = telling(wanted[k]), key = shorter;
        while (shorter.size() > 1) {
            shorter.pop_back();
            key.erase(std::min_element(key.begin(), key.end(), [&](auto& a, auto& b) { return rarity[stem(a)] < rarity[stem(b)]; }));
            attempt(key, 0.7);
            attempt(shorter, 0.7);
        }
    }
    size_t limit = articles.size() + 8;
    for (size_t n = 0; n < tries.size() && n < 8 && articles.size() < limit; n++) {
        double rank = 0;
        size_t before = articles.size(), most = n == 0 && wanted.size() == 1 ? 6 : 3;
        for (auto& h : ranked(snap.get(), tries[n].first)) {
            if (articles.size() >= limit || articles.size() >= before + most) break;
            add(h.src, h.path, double(h.score) / 100.0 * tries[n].second - 0.06 * rank++, {});
        }
    }

    std::vector<std::string> terms;
    for (auto& w : every) { std::string t = stem(w); if (std::find(terms.begin(), terms.end(), t) == terms.end()) terms.push_back(t); }
    // An article is judged by the newest question and the query, a passage by the question before
    // it as well, a little.
    std::map<std::string, double> weight;
    for (auto& t : terms) weight[t] = 0.15;
    for (auto& w : about) weight[stem(w)] = 0.5;
    for (auto& w : subject) weight[stem(w)] = wanted.size() == 1 || weight[stem(w)] >= 0.5 ? 1 : 0.5;
    std::vector<std::vector<const Passage*>> of(articles.size());
    for (auto& p : pool) of[p.article].push_back(&p);
    std::vector<std::set<std::string>> headings;
    for (auto& p : pool) {
        std::set<std::string> h;
        for (auto& w : words(p.heading)) h.insert(stem(w));
        headings.push_back(std::move(h));
    }
    auto has = [&](const Passage* p, const std::string& t) { return p->terms.count(t) || headings[size_t(p - pool.data())].count(t); };

    // An article: how much of the query it has anywhere, how much in one place, how much in its
    // title. One that never mentions a tooth isn't about a tooth knocked out, whatever its title
    // ("Knocked Out", a song). `told`: words an article already chosen is about; the next is for
    // the rest of the question ("burn with blisters": Blister, then Burn).
    std::set<std::string> told, parts;
    for (auto& w : every) if (saysWhichPart(w)) parts.insert(stem(w));
    bool onlyParts = std::all_of(subject.begin(), subject.end(), saysWhichPart);
    auto relevance = [&](size_t a) {
        const Article& article = articles[a];
        double all = 0.0001, holds = 0, about = 0, titled = 0, together = 0;
        for (auto& t : terms) {
            if (weight[t] < 0.5) continue;
            double worth = weight[t] * rarity[t] * (told.count(t) ? 0.35 : 1);
            all += weight[t] * rarity[t];
            bool title = article.titleTerms.count(t) > 0 && !(parts.count(t) && !onlyParts);
            if (title) { about += worth; titled += 1; }
            if (title || std::any_of(of[a].begin(), of[a].end(), [&](auto* p) { return has(p, t); })) holds += worth;
        }
        for (auto* p : of[a]) {
            double here = 0;
            for (auto& t : terms) if (weight[t] >= 0.5 && (article.titleTerms.count(t) || has(p, t))) here += weight[t] * rarity[t] * (told.count(t) ? 0.35 : 1);
            together = std::max(together, here);
        }
        double exact = titled / double(std::max<size_t>(1, article.titleTerms.size()));
        // A travel guide is about its place: Wilmington's parking garages say nothing of a grill in one.
        double place = article.src->id.rfind("wikivoyage", 0) == 0 && exact < 1 && article.prior < 1 ? 0.5 : 1;
        return place * (holds / all) * (0.3 + together / all) * (1 + article.prior + (1 + 0.5 * exact) * about / all);
    };
    // A passage: the words that set it apart in its own article. In "Frostbite" every passage says
    // frostbite; the ones to read for "frostbite treatment" are those about treatment.
    std::vector<std::string> spoken = words(asked);
    int after = purpose(spoken);
    if (after == 0) after = purpose(words(q));
    if (after == 0 && onlyTells(spoken)) after = 1;
    auto ranking = [&](size_t a) {
        double count = double(of[a].size()), average = 1;
        for (auto* p : of[a]) average += double(p->length) / count;
        std::map<std::string, double> holding;  // passages with each word
        for (auto& t : terms) holding[t] = double(std::count_if(of[a].begin(), of[a].end(), [&](auto* p) { return has(p, t); }));
        std::vector<std::pair<double, const Passage*>> out;
        for (auto* p : of[a]) {
            // The opening says what it is, and in an encyclopedia sums up the rest.
            double score = p->order > 0 ? 0.01 : after == 1 || after == 5 ? 0.5 : 2;
            for (auto& t : terms) {
                double n = holding[t];
                auto it = p->terms.find(t);
                double tf = (it == p->terms.end() ? 0 : it->second) + (headings[size_t(p - pool.data())].count(t) ? 3 : 0);
                double idf = std::log(1 + (count - n + 0.5) / (n + 0.5));
                score += weight[t] * (0.3 + 0.7 * rarity[t] / rarest) * idf * tf * 2.2 / (tf + 1.2 * (0.25 + 0.75 * double(p->length) / average));
            }
            if (after == 1 && saysWhatToDoFirst(p->text)) score += 1.5;
            out.push_back({(score + 0.3) * fits(p->heading, after), p});
        }
        // A section holds together: "Mild" and "Severe", under Signs and symptoms.
        auto section = [](const Passage* p) { return p->heading.substr(0, p->heading.find(": ")); };
        std::map<std::string, double> top;
        for (auto& [score, p] : out) top[section(p)] = std::max(top[section(p)], score);
        for (auto& [score, p] : out) if (!p->heading.empty()) score += 0.6 * top[section(p)];
        std::stable_sort(out.begin(), out.end(), [](auto& x, auto& y) { return x.first > y.first; });
        return out;
    };

    // Whole passages while they fit: the best article's best, then what a second and a third add.
    std::vector<size_t> chosenArticles;
    std::map<size_t, std::vector<const Passage*>> chosen;
    size_t left = size_t(length);
    double best = 0;
    for (int turn = 0; turn < 3 && left >= 200; turn++) {
        size_t article = none;
        double top = 0;
        for (size_t a = 0; a < articles.size(); a++) {
            // Two archives' articles of one name: only the better one.
            if (std::any_of(chosenArticles.begin(), chosenArticles.end(), [&](size_t c) { return foldForMatch(articles[c].title) == foldForMatch(articles[a].title); })) continue;
            double r = relevance(a);
            if (r > top) { top = r; article = a; }
        }
        // With room to spare, an article on the same subject will do.
        if (article == none || (turn > 0 && top < best * (left * 2 > size_t(length) ? 0.08 : 0.25))) break;
        if (turn == 0) {
            best = top;
            // Nothing found is titled for what was asked, and the best only shares some words with
            // it: a medical encyclopedia, asked about a faucet. Better to say there's nothing.
            double titled = 0, all = 0.0001;
            for (auto& t : terms) if (weight[t] >= 0.5) all += weight[t] * rarity[t];
            for (auto& a : articles) {
                double here = 0;
                for (auto& t : terms) if (weight[t] >= 0.5 && a.titleTerms.count(t)) here += weight[t] * rarity[t];
                titled = std::max(titled, here);
            }
            if (titled < 0.2 * all && best < 1.8) break;
        }
        // The first article gets most of the room, unless it isn't about all of the question.
        bool covers = true;
        for (auto& t : terms) if (weight[t] >= 1 && rarity[t] > rarest * 0.6 && !articles[article].titleTerms.count(t)) covers = false;
        size_t share = turn == 2 ? left : turn == 1 ? left * 2 / 3 : size_t(length) * (covers ? 4 : 3) / 5;
        size_t used = 0;
        for (auto& [score, p] : ranking(article)) {
            size_t size = scalarCount(p->text) + scalarCount(p->heading) + 5;
            if (used > 0 && (used + size > share || size > left)) continue;
            if (size > left && !chosenArticles.empty()) continue;
            if (!chosen.count(article)) chosenArticles.push_back(article);
            chosen[article].push_back(p);
            used += size;
            left -= std::min(left, size);
        }
        if (!chosen.count(article)) break;
        for (auto& t : articles[article].titleTerms) told.insert(t);
    }
    Json out = Json::array();
    for (size_t i : chosenArticles) {
        auto& list = chosen[i];
        std::sort(list.begin(), list.end(), [](auto* a, auto* b) { return a->order < b->order; });
        std::string text, heading;
        for (auto* p : list) {
            if (!text.empty()) text += "\n";
            if (!p->heading.empty() && p->heading != heading) text += "## " + p->heading + "\n";
            heading = p->heading;
            text += p->text;
        }
        const Article& a = articles[i];
        Json r = Json::object();
        r.set("id", a.src->id + "/" + a.path).set("title", a.title).set("source", a.src->title).set("source_id", a.src->id)
            .set("excerpt", excerptOf(text, size_t(length)));
        out.push(r);
    }
    Json j = Json::object();
    j.set("results", out).set("searched", snap->full.size() + snap->titles.size()).set("ms", msSince(t0));
    return j;
}

Json Library::readOnce(const std::string& id, const std::string* sectionIn, int length) const {
    length = std::clamp(length, 100, 100000);
    size_t slash = id.find('/');
    if (slash == std::string::npos || slash == 0 || slash + 1 >= id.size())
        throw Error(kBadParams, "bad_params", "The id should look like source/path, exactly as search_library gave it.");
    auto snap = impl_->current();
    std::string sid = id.substr(0, slash), path = id.substr(slash + 1);
    std::shared_ptr<Source> src;
    if (auto it = snap->byId.find(sid); it != snap->byId.end()) src = it->second;
    else if (auto f = snap->byFoldedId.find(lowerAscii(sid)); f != snap->byFoldedId.end()) src = f->second;
    if (!src) throw Error(kNotFound, "not_found", "There's no source “" + sid + "” in the library.");
    const zim::Archive& a = *src->archive;

    // The exact path, with spaces as underscores, as a title, then the best title suggestion.
    std::unique_ptr<zim::Entry> entry;
    auto attempt = [&](auto&& f) {
        if (entry) return;
        try { entry = std::make_unique<zim::Entry>(f()); } catch (zim::EntryNotFound&) {} catch (std::out_of_range&) {}
    };
    std::string underscored = path, spaced = path;
    std::replace(underscored.begin(), underscored.end(), ' ', '_');
    std::replace(spaced.begin(), spaced.end(), '_', ' ');
    attempt([&] { return a.getEntryByPath(path); });
    if (underscored != path) attempt([&] { return a.getEntryByPath(underscored); });
    attempt([&] { return a.getEntryByTitle(path); });
    if (spaced != path) attempt([&] { return a.getEntryByTitle(spaced); });
    if (!entry) {
        try {
            auto found = src->suggestTitles(spaced, 1);
            if (!found.empty()) entry = std::make_unique<zim::Entry>(a.getEntryByPath(found[0].first));
        } catch (zim::EntryNotFound&) {} catch (std::out_of_range&) {}
    }
    if (!entry) throw Error(kNotFound, "not_found", "There's no article “" + spaced + "” in " + src->title + ".");

    zim::Item item = entry->getItem(true);
    // A section redirect ("Frostbite treatment" → Frostbite#Treatment) reads as that section.
    std::string fragment, impliedSection;
    if (auto target = refreshTarget(a, item, &fragment)) {
        item = target->getItem(true);
        impliedSection = fragment;
        std::replace(impliedSection.begin(), impliedSection.end(), '_', ' ');
        if (!sectionIn && !impliedSection.empty()) sectionIn = &impliedSection;
    }
    auto parts = sectionsOf(item);
    Json sections = Json::array();
    for (size_t p = 1; p < parts.size(); p++) sections.push(parts[p].heading);

    // A section by loose name: exact (case-folded), containment either way, then shared words.
    int found = -1;
    if (sectionIn && !sectionIn->empty()) {
        std::string want = foldForMatch(*sectionIn);
        auto headingKey = [&](size_t p) {
            std::string h = parts[p].heading;
            size_t paren = h.find(" (");
            if (paren != std::string::npos) h = h.substr(0, paren); // "Accepted answer (42 votes)"
            return foldForMatch(h);
        };
        for (size_t p = 1; p < parts.size() && found < 0; p++) if (headingKey(p) == want) found = int(p);
        for (size_t p = 1; p < parts.size() && found < 0; p++) {
            std::string h = headingKey(p);
            if (!h.empty() && !want.empty() && (h.find(want) != std::string::npos || want.find(h) != std::string::npos)) found = int(p);
        }
        if (found < 0) {
            std::vector<std::string> ww = words(*sectionIn);
            size_t best = 0;
            for (size_t p = 1; p < parts.size(); p++) {
                std::vector<std::string> hw = words(headingKey(p));
                size_t shared = 0;
                for (auto& w : ww) if (w.size() >= 4 && std::find(hw.begin(), hw.end(), w) != hw.end()) shared++;
                if (shared > best) { best = shared; found = int(p); }
            }
        }
    }

    std::string text;
    if (found > 0) {
        text = parts[size_t(found)].text;
    } else {
        text = parts[0].text;
        for (size_t p = 1; p < parts.size(); p++) {
            if (!text.empty()) text += "\n\n";
            text += "## " + parts[p].heading;
            if (!parts[p].text.empty()) text += "\n" + parts[p].text;
        }
    }
    size_t total = scalarCount(text);
    bool cut = false;
    std::string shown = cutAtWord(text, size_t(length), &cut);

    Json j = Json::object();
    j.set("id", src->id + "/" + item.getPath())
        .set("title", item.getTitle())
        .set("source", src->title)
        .set("source_id", src->id)
        .set("text", shown)
        .set("sections", sections);
    if (sectionIn) {
        if (found > 0) j.set("section", parts[size_t(found)].heading);
        j.set("section_found", found > 0);
    }
    if (cut) j.set("total", total);
    return j;
}

Json Library::health() const {
    std::shared_ptr<const Snapshot> snap;
    {
        std::lock_guard<std::mutex> l(impl_->mu);
        snap = impl_->snap;
    }
    Json j = Json::object();
    j.set("ok", true).set("version", version()).set("libzim", libzimVersion());
    j.set("folder", snap ? Json(snap->folder) : Json());
    size_t open = 0;
    if (snap) for (auto& s : snap->sources) if (s->archive) open++;
    j.set("open", open);
#ifdef __APPLE__
    mach_task_basic_info_data_t info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, task_info_t(&info), &count) == KERN_SUCCESS)
        j.set("rss", uint64_t(info.resident_size));
    task_vm_info_data_t vm;
    mach_msg_type_number_t vmCount = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, task_info_t(&vm), &vmCount) == KERN_SUCCESS)
        j.set("footprint", uint64_t(vm.phys_footprint));
#endif
    j.set("uptime", long(std::chrono::duration_cast<std::chrono::seconds>(Clock::now() - impl_->started).count()));
    return j;
}

} // namespace zimkit
