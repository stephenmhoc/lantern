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
        std::vector<std::string> forms{q};
        std::string cap = q;
        if (!cap.empty() && cap[0] >= 'a' && cap[0] <= 'z') cap[0] = char(cap[0] - 'a' + 'A');
        forms.push_back(cap);
        std::string tc = q;
        for (size_t i = 0; i < tc.size(); i++)
            if ((i == 0 || tc[i - 1] == ' ') && tc[i] >= 'a' && tc[i] <= 'z') tc[i] = char(tc[i] - 'a' + 'A');
        forms.push_back(tc);
        for (size_t f = 0; f < forms.size(); f++) {
            if (f > 0 && forms[f] == forms[f - 1]) continue;
            try {
                zim::Item item = archive->getEntryByTitle(forms[f]).getItem(true);
                *path = item.getPath();
                *title = item.getTitle();
                return true;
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

Json Library::search(const std::string& query, int limit, int excerpt) const {
    return impl_->withReopen([&] { return searchOnce(query, limit, excerpt); });
}

Json Library::read(const std::string& id, const std::string* section, int length) const {
    return impl_->withReopen([&] { return readOnce(id, section, length); });
}

Json Library::searchOnce(const std::string& query, int limit, int excerpt) const {
    auto t0 = Clock::now();
    std::string q = query;
    while (!q.empty() && isspace((unsigned char)q.back())) q.pop_back();
    while (!q.empty() && isspace((unsigned char)q.front())) q.erase(0, 1);
    if (q.empty()) throw Error(kBadParams, "bad_params", "The search needs a query.");
    if (scalarCount(q) > 500) throw Error(kBadParams, "bad_params", "The query is too long (500 characters at most).");
    limit = std::clamp(limit, 1, 20);
    excerpt = std::clamp(excerpt, 50, 2000);
    auto snap = impl_->current();
    std::string folded = foldForMatch(q);
    std::vector<std::string> qwords = words(q);

    struct Hit {
        std::shared_ptr<Source> src;
        std::string path, title;
        int score = 0;
        bool titleHit = false; // from a titles-only archive
        bool exact = false;    // titled exactly as the query
    };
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
    std::vector<Hit> ranked;
    std::map<std::string, size_t> byTitle;
    for (auto& h : hits) {
        std::string key = foldForMatch(h.title);
        auto it = byTitle.find(key);
        if (it == byTitle.end()) { byTitle[key] = ranked.size(); ranked.push_back(h); continue; }
        Hit& kept = ranked[it->second];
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
    std::vector<Hit> candidates = ranked;
    if (!strong.empty()) candidates.insert(candidates.begin() + long(std::min<size_t>(2, candidates.size())), strong.front());
    for (size_t i = 1; i < strong.size(); i++) candidates.push_back(strong[i]);
    for (auto& w : weak) candidates.push_back(w);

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
