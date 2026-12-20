#ifndef ZYAML_H
#define ZYAML_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ZYamlDocument ZYamlDocument;

typedef struct {
    const char *ptr;
    size_t len;
} zyaml_str_t;

typedef enum {
    ZYAML_TAG_NULL   = 0,
    ZYAML_TAG_BOOL   = 1,
    ZYAML_TAG_INT    = 2,
    ZYAML_TAG_FLOAT  = 3,
    ZYAML_TAG_STRING = 4,
    ZYAML_TAG_SEQ    = 5,
    ZYAML_TAG_MAP    = 6
} zyaml_tag_t;

#define ZYAML_INVALID_INDEX ((size_t)-1)
#define ZYAML_TAG_INVALID   ((uint32_t)0xFFFFFFFFu)

/* Stable error codes returned by zyaml_last_error_code() / zyaml_error_info_t.code */
#define ZYAML_ERR_OK                       0u
#define ZYAML_ERR_TAB_INDENTATION          1u
#define ZYAML_ERR_UNSUPPORTED_BLOCK_SCALAR 2u
#define ZYAML_ERR_UNSUPPORTED_FEATURE      3u
#define ZYAML_ERR_UNEXPECTED_TOKEN         4u
#define ZYAML_ERR_UNEXPECTED_END           5u
#define ZYAML_ERR_UNTERMINATED_STRING      6u
#define ZYAML_ERR_INVALID_ESCAPE           7u
#define ZYAML_ERR_BAD_INDENTATION          8u
#define ZYAML_ERR_DEPTH_EXCEEDED           9u
#define ZYAML_ERR_CIRCULAR_STRUCTURE       10u
#define ZYAML_ERR_ALIAS_LIMIT_EXCEEDED     11u
#define ZYAML_ERR_UNKNOWN_ALIAS            12u
#define ZYAML_ERR_INVALID_UTF8             13u
#define ZYAML_ERR_OUT_OF_MEMORY            14u
#define ZYAML_ERR_INVALID_ARGUMENT         15u

/* Structured diagnostic populated in thread-local storage on parse/validate/stringify failure.
 * Lifetime contract: `name` points to static read-only storage; `message` points to an internal
 * thread-local buffer valid ONLY until the next zyaml_* call on the same thread.
 * Callers MUST NOT pass `name` or `message` to free() or zyaml_string_free(). */
typedef struct {
    uint32_t    code;    /* ZYAML_ERR_* (0 = OK) */
    const char *name;    /* Stable SCREAMING_SNAKE_CASE code, e.g. "TAB_INDENTATION" */
    const char *message; /* Human-readable reason with line:col (thread-local, do NOT free) */
    size_t      offset;  /* 0-based byte offset in input (0 if N/A) */
    uint32_t    line;    /* 1-based line number (0 if N/A) */
    uint32_t    column;  /* 1-based column number (0 if N/A) */
} zyaml_error_info_t;

uint32_t zyaml_abi_version(void);
const char *zyaml_version(void);

/* Thread-local error diagnostics (cleared on each parse/validate/stringify call).
 * Returned `const char *` from zyaml_last_error_message() points to an internal thread-local
 * buffer valid ONLY until the next zyaml_* call on the same thread; callers MUST NOT free() it. */
uint32_t zyaml_last_error_code(void);
const char *zyaml_error_name(uint32_t code);
const char *zyaml_last_error_message(void);
/* Populates *out with the last error on the current thread. Returns true if an error is active,
 * false if last error is OK or out is NULL. */
bool zyaml_last_error_info(zyaml_error_info_t *out);

/* Validate YAML 1.2 input without returning a DOM. Clears thread-local last error at entry;
 * returns false and populates last error on invalid input or NULL with len > 0. */
bool zyaml_validate(const char *input, size_t input_len);

/* Parse a single YAML 1.2 document. Returns NULL on syntax/UTF-8/OOM error. */
ZYamlDocument *zyaml_parse(const char *input, size_t input_len);
/* Pass 0 for max_depth or max_alias_expansions to use library defaults. */
ZYamlDocument *zyaml_parse_opts(const char *input, size_t input_len, uint32_t max_depth, uint32_t max_alias_expansions);

/* Parse a multi-document YAML 1.2 stream. */
ZYamlDocument *zyaml_parse_all(const char *input, size_t input_len);
ZYamlDocument *zyaml_parse_all_opts(const char *input, size_t input_len, uint32_t max_depth, uint32_t max_alias_expansions);

void zyaml_free(ZYamlDocument *doc);

/* Serialize primary document to block-style YAML 1.2.
 * Returns {NULL, 0} if doc is NULL or allocation fails. Free with zyaml_string_free(). */
zyaml_str_t zyaml_stringify(const ZYamlDocument *doc);
void zyaml_string_free(zyaml_str_t s);

/* Document root handles */
size_t zyaml_doc_count(const ZYamlDocument *doc);
/* Returns primary root node index, or ZYAML_INVALID_INDEX if doc is NULL or empty stream. */
size_t zyaml_doc_root(const ZYamlDocument *doc);
size_t zyaml_doc_root_at(const ZYamlDocument *doc, size_t doc_idx);

/* Node inspection (all returned zyaml_str_t are BORROWED until zyaml_free(doc)) */
/* Returns one of zyaml_tag_t, or ZYAML_TAG_INVALID if doc is NULL or idx out of range. */
uint32_t zyaml_node_tag(const ZYamlDocument *doc, size_t idx);
bool zyaml_node_bool(const ZYamlDocument *doc, size_t idx);
int64_t zyaml_node_i64(const ZYamlDocument *doc, size_t idx);
double zyaml_node_f64(const ZYamlDocument *doc, size_t idx);
/* Returns {NULL, 0} on NULL doc, OOB idx, or non-string node; ptr != NULL && len == 0 for "". */
zyaml_str_t zyaml_node_str(const ZYamlDocument *doc, size_t idx);
size_t zyaml_node_len(const ZYamlDocument *doc, size_t idx);

/* Sequence & Mapping traversal */
size_t zyaml_seq_at(const ZYamlDocument *doc, size_t seq_idx, size_t elem_idx);
/* Returns {NULL, 0} on NULL doc, non-map, or OOB entry_idx; ptr != NULL && len == 0 for "". */
zyaml_str_t zyaml_map_key_at(const ZYamlDocument *doc, size_t map_idx, size_t entry_idx);
size_t zyaml_map_val_at(const ZYamlDocument *doc, size_t map_idx, size_t entry_idx);
/* O(1) hash lookup on large maps; returns ZYAML_INVALID_INDEX if absent or invalid args. */
size_t zyaml_map_get(const ZYamlDocument *doc, size_t map_idx, const char *key, size_t key_len);

#ifdef __cplusplus
}
#endif

#endif /* ZYAML_H */
