// ZimKit: an article's HTML as clean text, in sections.
// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <string>
#include <vector>

namespace zimkit {

struct Section {
    std::string heading; // empty for the opening (what comes before the first h2)
    std::string text;
};

// The article's readable text: only what's inside <main> (or role="main") when there is one,
// else <body>; scripts, styles, navigation, infoboxes and navboxes, reference lists, figures,
// footnote marks, forms and hidden text dropped (Wikipedia/MDWiki/WikiMed, MDN and Stack Overflow
// containers known by class). h2 starts a section; h3/h4 are "### "/"#### " lines; list items
// start with "- "; table rows are cells joined by " | "; <pre> keeps its lines. On Stack Overflow
// each answer is a section of its own ("Accepted answer (42 votes)", "Answer 2 (15 votes)").
// Never throws.
std::vector<Section> htmlToSections(const std::string& html);

// Decodes HTML entities (named common ones and numeric).
std::string decodeEntities(const std::string& s);

// A Xapian snippet (or any fragment) as one line of plain text.
std::string fragmentToText(const std::string& html);

// UTF-8 helpers: length in Unicode scalars, and a cut to at most `max` scalars that backs off to a
// word boundary when one is near (within 15%), with nothing added.
size_t scalarCount(const std::string& s);
std::string cutAtWord(const std::string& s, size_t max, bool* wasCut = nullptr);

// Lowercased (ASCII and Latin-1 letters folded), punctuation as single spaces, trimmed.
std::string foldForMatch(const std::string& s);

} // namespace zimkit
