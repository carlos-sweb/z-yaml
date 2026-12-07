// rapidyaml (C++17) benchmark harness for cross-engine YAML 1.2 comparison.
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#include <ryml.hpp>
#include <ryml_std.hpp>

static const char *CASE_IDS[] = {
    "k8s_manifest",
    "github_actions",
    "docker_compose",
    "openapi_spec",
    "numbers_and_flow",
    "small_config",
};

static uint64_t count_nodes(ryml::ConstNodeRef n) {
    uint64_t total = 1;
    if (n.is_seq() || n.is_map()) {
        for (ryml::ConstNodeRef ch : n.children()) {
            total += count_nodes(ch);
        }
    }
    return total;
}

static std::string read_file(const std::string &path) {
    std::ifstream ifs(path, std::ios::binary);
    if (!ifs) {
        std::fprintf(stderr, "Failed to open %s\n", path.c_str());
        std::exit(1);
    }
    std::ostringstream oss;
    oss << ifs.rdbuf();
    return oss.str();
}

int main(int argc, char **argv) {
    std::string corpus_dir = argc > 1 ? argv[1] : "bench/compare/corpus";
    std::printf("{\"engine\":\"rapidyaml\",\"version\":\"%s\",\"cases\":{", RYML_VERSION);

    for (size_t idx = 0; idx < sizeof(CASE_IDS) / sizeof(CASE_IDS[0]); ++idx) {
        std::string cid = CASE_IDS[idx];
        std::string input = read_file(corpus_dir + "/" + cid + ".yaml");
        if (idx != 0) std::printf(",");

        ryml::Tree warm_tree = ryml::parse_in_arena(c4::to_csubstr(input));
        uint64_t checksum = count_nodes(warm_tree.crootref());
        std::string warm_out = ryml::emitrs_yaml<std::string>(warm_tree);
        size_t str_bytes = warm_out.size();

        bool is_small = input.size() < 4096;
        int parse_iters = is_small ? 2000 : 10;
        int str_iters = is_small ? 2000 : 10;

        double parse_samples[5];
        for (int s = 0; s < 5; ++s) {
            auto t0 = std::chrono::steady_clock::now();
            for (int it = 0; it < parse_iters; ++it) {
                ryml::Tree t = ryml::parse_in_arena(c4::to_csubstr(input));
                asm volatile("" : : "r"(t.size()) : "memory");
            }
            auto dt = std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - t0).count();
            parse_samples[s] = dt / parse_iters;
        }
        std::sort(parse_samples, parse_samples + 5);

        double str_samples[5];
        for (int s = 0; s < 5; ++s) {
            auto t0 = std::chrono::steady_clock::now();
            for (int it = 0; it < str_iters; ++it) {
                std::string out = ryml::emitrs_yaml<std::string>(warm_tree);
                asm volatile("" : : "r"(out.data()) : "memory");
            }
            auto dt = std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - t0).count();
            str_samples[s] = dt / str_iters;
        }
        std::sort(str_samples, str_samples + 5);

        double parse_ns = parse_samples[2];
        double parse_mbps = (static_cast<double>(input.size()) / (1024.0 * 1024.0)) / (parse_ns / 1e9);
        double str_ns = str_samples[2];
        double str_mbps = (static_cast<double>(str_bytes) / (1024.0 * 1024.0)) / (str_ns / 1e9);

        std::printf("\"%s\":{\"bytes\":%zu,\"parse_mbps\":%.2f,\"parse_ns\":%.1f,\"stringify_mbps\":%.2f,\"stringify_ns\":%.1f,\"stringify_bytes\":%zu,\"checksum\":%llu}",
                    cid.c_str(), input.size(), parse_mbps, parse_ns, str_mbps, str_ns, str_bytes,
                    static_cast<unsigned long long>(checksum));
    }

    std::printf("}}\n");
    return 0;
}
