// SPDX-License-Identifier: GPL-3.0-or-later

/*
 * ZimKit's C API: a folder of ZIM archives searched and read as one library (libzim inside).
 * Every call is safe from any thread, concurrently; none throws or aborts. Strings in and out are
 * UTF-8. Results are JSON (malloc'ed, freed with zk_string_free): the method's result object, or
 * {"error": {"code": <int>, "message": "…", "data": {"reason": "…"}}} on failure. The JSON shapes
 * are the lantern-zim protocol's, in Packages/ZimKit/README.md.
 *
 * SPDX-License-Identifier: GPL-3.0-or-later
 */
#ifndef ZIMKIT_H
#define ZIMKIT_H

#ifdef __cplusplus
extern "C" {
#endif

typedef struct zk_library zk_library;

/* A library with no folder open yet. NULL only if memory ran out. */
zk_library *zk_library_new(void);
/* Frees it. No call on it may be running. */
void zk_library_free(zk_library *library);

/* Opens (or rechecks) a folder; settle_seconds: files modified more recently wait (default 60). */
char *zk_open(zk_library *library, const char *folder, int settle_seconds);
char *zk_sources(zk_library *library);
/* limit 1–20 (5), excerpt 50–2000 characters (500); 0 for the defaults. */
char *zk_search(zk_library *library, const char *query, int limit, int excerpt);
/* The passages that answer a question (may be NULL), whole, from up to three articles. The query
   names articles or a subject, commas between alternatives. A search's results, whose excerpts hold `length` characters together (300-20000, 0 for 4000). */
char *zk_passages(zk_library *library, const char *query, const char *question, int length);
/* section may be NULL; length 100–100000 characters (8000), 0 for the default. */
char *zk_read(zk_library *library, const char *id, const char *section, int length);
char *zk_health(zk_library *library);
/* Any method by name with its params as a JSON object (NULL for none). */
char *zk_call(zk_library *library, const char *method, const char *params_json);

void zk_string_free(char *string);

const char *zk_version(void);        /* ZimKit's version */
const char *zk_libzim_version(void); /* the libzim it was built with */

#ifdef __cplusplus
}
#endif

#endif /* ZIMKIT_H */
