// libyaml (C) benchmark harness for cross-engine YAML 1.2 comparison.
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include <yaml.h>

static const char *CASE_IDS[] = {
    "k8s_manifest",
    "github_actions",
    "docker_compose",
    "openapi_spec",
    "numbers_and_flow",
    "small_config",
};
static const size_t NUM_CASES = sizeof(CASE_IDS) / sizeof(CASE_IDS[0]);

static int64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
}

static int cmp_double(const void *a, const void *b) {
    double da = *(const double *)a;
    double db = *(const double *)b;
    return (da > db) - (da < db);
}

static char *read_file(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(1); }
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *buf = (char *)malloc((size_t)sz + 1);
    if (!buf) exit(1);
    if (sz > 0 && fread(buf, 1, (size_t)sz, f) != (size_t)sz) { perror("fread"); exit(1); }
    buf[sz] = '\0';
    fclose(f);
    *out_len = (size_t)sz;
    return buf;
}

static uint64_t count_nodes(yaml_document_t *doc, yaml_node_t *node) {
    if (!node) return 0;
    uint64_t total = 1;
    if (node->type == YAML_SEQUENCE_NODE) {
        for (yaml_node_item_t *it = node->data.sequence.items.start;
             it < node->data.sequence.items.top; ++it) {
            total += count_nodes(doc, yaml_document_get_node(doc, *it));
        }
    } else if (node->type == YAML_MAPPING_NODE) {
        for (yaml_node_pair_t *p = node->data.mapping.pairs.start;
             p < node->data.mapping.pairs.top; ++p) {
            total += count_nodes(doc, yaml_document_get_node(doc, p->value));
        }
    }
    return total;
}

typedef struct {
    unsigned char *data;
    size_t len;
    size_t cap;
} OutBuf;

static int write_handler(void *data, unsigned char *buffer, size_t size) {
    OutBuf *b = (OutBuf *)data;
    if (b->len + size > b->cap) {
        size_t ncap = b->cap ? b->cap * 2 : 4096;
        while (ncap < b->len + size) ncap *= 2;
        unsigned char *nb = (unsigned char *)realloc(b->data, ncap);
        if (!nb) return 0;
        b->data = nb;
        b->cap = ncap;
    }
    memcpy(b->data + b->len, buffer, size);
    b->len += size;
    return 1;
}

static int emit_node(yaml_emitter_t *em, yaml_document_t *doc, yaml_node_t *node) {
    yaml_event_t ev;
    if (node->type == YAML_SCALAR_NODE) {
        yaml_scalar_event_initialize(
            &ev, NULL, NULL,
            node->data.scalar.value, (int)node->data.scalar.length,
            1, 1, node->data.scalar.style);
        return yaml_emitter_emit(em, &ev);
    } else if (node->type == YAML_SEQUENCE_NODE) {
        yaml_sequence_start_event_initialize(&ev, NULL, NULL, 1, node->data.sequence.style);
        if (!yaml_emitter_emit(em, &ev)) return 0;
        for (yaml_node_item_t *it = node->data.sequence.items.start;
             it < node->data.sequence.items.top; ++it) {
            if (!emit_node(em, doc, yaml_document_get_node(doc, *it))) return 0;
        }
        yaml_sequence_end_event_initialize(&ev);
        return yaml_emitter_emit(em, &ev);
    } else if (node->type == YAML_MAPPING_NODE) {
        yaml_mapping_start_event_initialize(&ev, NULL, NULL, 1, node->data.mapping.style);
        if (!yaml_emitter_emit(em, &ev)) return 0;
        for (yaml_node_pair_t *p = node->data.mapping.pairs.start;
             p < node->data.mapping.pairs.top; ++p) {
            if (!emit_node(em, doc, yaml_document_get_node(doc, p->key))) return 0;
            if (!emit_node(em, doc, yaml_document_get_node(doc, p->value))) return 0;
        }
        yaml_mapping_end_event_initialize(&ev);
        return yaml_emitter_emit(em, &ev);
    }
    return 1;
}

static size_t emit_document(yaml_document_t *doc) {
    OutBuf out = {NULL, 0, 0};
    yaml_emitter_t em;
    yaml_event_t ev;
    yaml_emitter_initialize(&em);
    yaml_emitter_set_output(&em, write_handler, &out);
    yaml_stream_start_event_initialize(&ev, YAML_UTF8_ENCODING);
    yaml_emitter_emit(&em, &ev);
    yaml_document_start_event_initialize(&ev, NULL, NULL, NULL, 1);
    yaml_emitter_emit(&em, &ev);
    emit_node(&em, doc, yaml_document_get_root_node(doc));
    yaml_document_end_event_initialize(&ev, 1);
    yaml_emitter_emit(&em, &ev);
    yaml_stream_end_event_initialize(&ev);
    yaml_emitter_emit(&em, &ev);
    yaml_emitter_delete(&em);
    size_t len = out.len;
    free(out.data);
    return len;
}

int main(int argc, char **argv) {
    const char *corpus_dir = argc > 1 ? argv[1] : "bench/compare/corpus";
    printf("{\"engine\":\"libyaml\",\"version\":\"%s\",\"cases\":{", yaml_get_version_string());

    for (size_t idx = 0; idx < NUM_CASES; ++idx) {
        const char *cid = CASE_IDS[idx];
        char path[512];
        snprintf(path, sizeof(path), "%s/%s.yaml", corpus_dir, cid);
        size_t len = 0;
        char *input = read_file(path, &len);

        if (idx != 0) printf(",");

        yaml_parser_t parser;
        yaml_document_t warm_doc;
        yaml_parser_initialize(&parser);
        yaml_parser_set_input_string(&parser, (const unsigned char *)input, len);
        if (!yaml_parser_load(&parser, &warm_doc)) {
            fprintf(stderr, "libyaml parse failed on %s: %s\n", cid, parser.problem);
            return 1;
        }
        yaml_parser_delete(&parser);

        uint64_t checksum = count_nodes(&warm_doc, yaml_document_get_root_node(&warm_doc));
        size_t str_bytes = emit_document(&warm_doc);

        int is_small = len < 4096;
        int parse_iters = is_small ? 2000 : 4;
        int str_iters = is_small ? 2000 : 4;

        double parse_samples[5];
        for (int s = 0; s < 5; ++s) {
            int64_t t0 = now_ns();
            for (int it = 0; it < parse_iters; ++it) {
                yaml_parser_t p;
                yaml_document_t d;
                yaml_parser_initialize(&p);
                yaml_parser_set_input_string(&p, (const unsigned char *)input, len);
                if (!yaml_parser_load(&p, &d)) return 1;
                yaml_parser_delete(&p);
                yaml_document_delete(&d);
            }
            parse_samples[s] = (double)(now_ns() - t0) / (double)parse_iters;
        }
        qsort(parse_samples, 5, sizeof(double), cmp_double);

        double str_samples[5];
        for (int s = 0; s < 5; ++s) {
            int64_t t0 = now_ns();
            for (int it = 0; it < str_iters; ++it) {
                volatile size_t n = emit_document(&warm_doc);
                (void)n;
            }
            str_samples[s] = (double)(now_ns() - t0) / (double)str_iters;
        }
        qsort(str_samples, 5, sizeof(double), cmp_double);

        double parse_ns = parse_samples[2];
        double parse_mbps = ((double)len / (1024.0 * 1024.0)) / (parse_ns / 1e9);
        double str_ns = str_samples[2];
        double str_mbps = ((double)str_bytes / (1024.0 * 1024.0)) / (str_ns / 1e9);

        printf("\"%s\":{\"bytes\":%zu,\"parse_mbps\":%.2f,\"parse_ns\":%.1f,\"stringify_mbps\":%.2f,\"stringify_ns\":%.1f,\"stringify_bytes\":%zu,\"checksum\":%llu}",
               cid, len, parse_mbps, parse_ns, str_mbps, str_ns, str_bytes, (unsigned long long)checksum);

        yaml_document_delete(&warm_doc);
        free(input);
    }

    printf("}}\n");
    return 0;
}
