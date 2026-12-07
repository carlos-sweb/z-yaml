package main

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"time"

	"github.com/goccy/go-yaml"
)

var caseIDs = []string{
	"k8s_manifest",
	"github_actions",
	"docker_compose",
	"openapi_spec",
	"numbers_and_flow",
	"small_config",
}

func countNodes(v any) uint64 {
	switch x := v.(type) {
	case []any:
		var n uint64 = 1
		for _, item := range x {
			n += countNodes(item)
		}
		return n
	case map[string]any:
		var n uint64 = 1
		for _, val := range x {
			n += countNodes(val)
		}
		return n
	case map[any]any:
		var n uint64 = 1
		for _, val := range x {
			n += countNodes(val)
		}
		return n
	default:
		return 1
	}
}

func main() {
	corpusDir := "bench/compare/corpus"
	if len(os.Args) > 1 {
		corpusDir = os.Args[1]
	}

	fmt.Printf(`{"engine":"go_yaml","version":"1.17.1","cases":{`)

	for idx, cid := range caseIDs {
		input, err := os.ReadFile(filepath.Join(corpusDir, cid+".yaml"))
		if err != nil {
			panic(err)
		}
		if idx != 0 {
			fmt.Print(",")
		}

		var warmVal any
		if err := yaml.Unmarshal(input, &warmVal); err != nil {
			panic(fmt.Errorf("parse %s: %w", cid, err))
		}
		checksum := countNodes(warmVal)
		warmOut, err := yaml.Marshal(warmVal)
		if err != nil {
			panic(fmt.Errorf("marshal %s: %w", cid, err))
		}
		strBytes := len(warmOut)

		isSmall := len(input) < 4096
		parseIters := 4
		strIters := 4
		if isSmall {
			parseIters = 1000
			strIters = 1000
		}

		parseSamples := make([]float64, 5)
		for s := 0; s < 5; s++ {
			t0 := time.Now()
			for it := 0; it < parseIters; it++ {
				var v any
				if err := yaml.Unmarshal(input, &v); err != nil {
					panic(err)
				}
			}
			parseSamples[s] = float64(time.Since(t0).Nanoseconds()) / float64(parseIters)
		}
		sort.Float64s(parseSamples)

		strSamples := make([]float64, 5)
		for s := 0; s < 5; s++ {
			t0 := time.Now()
			for it := 0; it < strIters; it++ {
				b, err := yaml.Marshal(warmVal)
				if err != nil || len(b) == 0 {
					panic("marshal failed")
				}
			}
			strSamples[s] = float64(time.Since(t0).Nanoseconds()) / float64(strIters)
		}
		sort.Float64s(strSamples)

		parseNs := parseSamples[2]
		parseMbps := (float64(len(input)) / (1024.0 * 1024.0)) / (parseNs / 1e9)
		strNs := strSamples[2]
		strMbps := (float64(strBytes) / (1024.0 * 1024.0)) / (strNs / 1e9)

		fmt.Printf(`"%s":{"bytes":%d,"parse_mbps":%.2f,"parse_ns":%.1f,"stringify_mbps":%.2f,"stringify_ns":%.1f,"stringify_bytes":%d,"checksum":%d}`,
			cid, len(input), parseMbps, parseNs, strMbps, strNs, strBytes, checksum)
	}

	fmt.Println("}}")
}
