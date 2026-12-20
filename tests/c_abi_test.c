#include "zyaml.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond)                                                               \
    do {                                                                          \
        if (!(cond)) {                                                            \
            fprintf(stderr, "CHECK failed at %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            abort();                                                              \
        }                                                                         \
    } while (0)

static int str_eq(zyaml_str_t s, const char *expected) {
    size_t elen = strlen(expected);
    return s.ptr != NULL && s.len == elen && memcmp(s.ptr, expected, elen) == 0;
}

int main(void) {
    CHECK(zyaml_abi_version() == 1);
    printf("z-yaml C-ABI v%u (%s)\n", zyaml_abi_version(), zyaml_version());

    const char *yaml =
        "name: Ada\n"
        "empty: \"\"\n"
        "\"\": empty_key_val\n"
        "age: 36\n"
        "pi: 3.14\n"
        "active: true\n"
        "none: ~\n"
        "tags: [zig, simd]\n";

    CHECK(zyaml_validate(yaml, strlen(yaml)));
    CHECK(!zyaml_validate("a:\n\tb: 1\n", 9));
    CHECK(!zyaml_validate(NULL, 5));

    ZYamlDocument *doc = zyaml_parse(yaml, strlen(yaml));
    CHECK(doc != NULL);
    CHECK(zyaml_doc_count(doc) == 1);

    size_t root = zyaml_doc_root(doc);
    CHECK(root != ZYAML_INVALID_INDEX);
    CHECK(zyaml_node_tag(doc, root) == ZYAML_TAG_MAP);
    CHECK(zyaml_node_len(doc, root) == 8);

    /* Lookup by key */
    size_t name_idx = zyaml_map_get(doc, root, "name", 4);
    CHECK(name_idx != ZYAML_INVALID_INDEX);
    CHECK(zyaml_node_tag(doc, name_idx) == ZYAML_TAG_STRING);
    CHECK(str_eq(zyaml_node_str(doc, name_idx), "Ada"));

    /* Empty string vs NULL/missing */
    size_t empty_idx = zyaml_map_get(doc, root, "empty", 5);
    CHECK(empty_idx != ZYAML_INVALID_INDEX);
    zyaml_str_t empty_val = zyaml_node_str(doc, empty_idx);
    CHECK(empty_val.ptr != NULL && empty_val.len == 0);

    size_t ek_idx = zyaml_map_get(doc, root, "", 0);
    CHECK(ek_idx != ZYAML_INVALID_INDEX);
    CHECK(str_eq(zyaml_node_str(doc, ek_idx), "empty_key_val"));
    zyaml_str_t k2 = zyaml_map_key_at(doc, root, 2);
    CHECK(k2.ptr != NULL && k2.len == 0);

    CHECK(zyaml_map_get(doc, root, "missing", 7) == ZYAML_INVALID_INDEX);
    CHECK(zyaml_map_get(doc, root, NULL, 4) == ZYAML_INVALID_INDEX);

    /* Scalars */
    size_t age_idx = zyaml_map_get(doc, root, "age", 3);
    CHECK(zyaml_node_tag(doc, age_idx) == ZYAML_TAG_INT);
    CHECK(zyaml_node_i64(doc, age_idx) == 36);
    CHECK(zyaml_node_f64(doc, age_idx) == 36.0);

    size_t pi_idx = zyaml_map_get(doc, root, "pi", 2);
    CHECK(zyaml_node_tag(doc, pi_idx) == ZYAML_TAG_FLOAT);
    CHECK(fabs(zyaml_node_f64(doc, pi_idx) - 3.14) < 1e-12);

    size_t act_idx = zyaml_map_get(doc, root, "active", 6);
    CHECK(zyaml_node_tag(doc, act_idx) == ZYAML_TAG_BOOL);
    CHECK(zyaml_node_bool(doc, act_idx) == true);

    size_t none_idx = zyaml_map_get(doc, root, "none", 4);
    CHECK(zyaml_node_tag(doc, none_idx) == ZYAML_TAG_NULL);

    /* Sequence */
    size_t tags_idx = zyaml_map_get(doc, root, "tags", 4);
    CHECK(zyaml_node_tag(doc, tags_idx) == ZYAML_TAG_SEQ);
    CHECK(zyaml_node_len(doc, tags_idx) == 2);
    CHECK(str_eq(zyaml_node_str(doc, zyaml_seq_at(doc, tags_idx, 0)), "zig"));
    CHECK(str_eq(zyaml_node_str(doc, zyaml_seq_at(doc, tags_idx, 1)), "simd"));
    CHECK(zyaml_seq_at(doc, tags_idx, 2) == ZYAML_INVALID_INDEX);

    /* Map index iteration + OOB guards */
    CHECK(str_eq(zyaml_map_key_at(doc, root, 0), "name"));
    CHECK(zyaml_map_val_at(doc, root, 0) == name_idx);
    CHECK(zyaml_map_key_at(doc, root, 99).ptr == NULL);
    CHECK(zyaml_map_val_at(doc, root, 99) == ZYAML_INVALID_INDEX);

    /* Stringify + NULL/OOB sentinels */
    zyaml_str_t dumped = zyaml_stringify(doc);
    CHECK(dumped.ptr != NULL && dumped.len > 0);
    zyaml_string_free(dumped);

    zyaml_str_t null_dump = zyaml_stringify(NULL);
    CHECK(null_dump.ptr == NULL && null_dump.len == 0);
    zyaml_string_free(null_dump);

    CHECK(zyaml_node_tag(NULL, 0) == ZYAML_TAG_INVALID);
    CHECK(zyaml_node_tag(doc, ZYAML_INVALID_INDEX) == ZYAML_TAG_INVALID);
    CHECK(zyaml_node_str(doc, age_idx).ptr == NULL);
    CHECK(zyaml_node_str(doc, ZYAML_INVALID_INDEX).ptr == NULL);
    CHECK(zyaml_doc_root(NULL) == ZYAML_INVALID_INDEX);
    CHECK(zyaml_parse(NULL, 10) == NULL);

    zyaml_free(doc);

    /* Multi-document stream + empty stream */
    const char *multi = "---\na: 1\n---\nb: 2\n";
    ZYamlDocument *mdoc = zyaml_parse_all(multi, strlen(multi));
    CHECK(mdoc != NULL && zyaml_doc_count(mdoc) == 2);
    size_t r0 = zyaml_doc_root_at(mdoc, 0);
    size_t r1 = zyaml_doc_root_at(mdoc, 1);
    CHECK(r0 != ZYAML_INVALID_INDEX && r1 != ZYAML_INVALID_INDEX);
    CHECK(zyaml_doc_root_at(mdoc, 2) == ZYAML_INVALID_INDEX);
    CHECK(zyaml_node_i64(mdoc, zyaml_map_get(mdoc, r0, "a", 1)) == 1);
    CHECK(zyaml_node_i64(mdoc, zyaml_map_get(mdoc, r1, "b", 1)) == 2);
    zyaml_free(mdoc);

    ZYamlDocument *edoc = zyaml_parse_all("", 0);
    CHECK(edoc != NULL);
    CHECK(zyaml_doc_count(edoc) == 0);
    CHECK(zyaml_doc_root(edoc) == ZYAML_INVALID_INDEX);
    zyaml_free(edoc);

    /* Depth option enforcement + thread-local error diagnostics */
    CHECK(zyaml_parse_opts("[[[1]]]", 7, 2, 0) == NULL);
    CHECK(zyaml_last_error_code() == ZYAML_ERR_DEPTH_EXCEEDED);
    CHECK(strcmp(zyaml_error_name(ZYAML_ERR_DEPTH_EXCEEDED), "DEPTH_EXCEEDED") == 0);
    CHECK(strstr(zyaml_last_error_message(), "DEPTH_EXCEEDED") != NULL);
    zyaml_error_info_t einfo;
    CHECK(zyaml_last_error_info(&einfo));
    CHECK(einfo.code == ZYAML_ERR_DEPTH_EXCEEDED);
    CHECK(strcmp(einfo.name, "DEPTH_EXCEEDED") == 0);
    CHECK(einfo.line == 1 && einfo.column >= 1);
    CHECK(!zyaml_last_error_info(NULL));

    /* Validate populates last error on failure and clears on success */
    CHECK(!zyaml_validate("a:\n\tb: 1\n", 9));
    CHECK(zyaml_last_error_info(&einfo));
    CHECK(einfo.code == ZYAML_ERR_TAB_INDENTATION);
    CHECK(strcmp(einfo.name, "TAB_INDENTATION") == 0);
    CHECK(einfo.line == 2 && einfo.column == 1 && einfo.offset == 3);

    CHECK(!zyaml_validate(NULL, 5));
    CHECK(zyaml_last_error_code() == ZYAML_ERR_INVALID_ARGUMENT);

    CHECK(zyaml_stringify(NULL).ptr == NULL);
    CHECK(zyaml_last_error_code() == ZYAML_ERR_INVALID_ARGUMENT);

    ZYamlDocument *d_ok = zyaml_parse_opts("[[[1]]]", 7, 8, 0);
    CHECK(d_ok != NULL);
    CHECK(zyaml_last_error_code() == ZYAML_ERR_OK);
    CHECK(!zyaml_last_error_info(&einfo));
    CHECK(einfo.code == ZYAML_ERR_OK && strcmp(einfo.name, "OK") == 0);
    zyaml_free(d_ok);

    printf("z-yaml C-ABI assertions OK!\n");
    return 0;
}
