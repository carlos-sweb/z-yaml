use serde_yaml_ng::Value;
use std::env;
use std::fs;
use std::hint::black_box;
use std::time::Instant;

const CASE_IDS: &[&str] = &[
    "k8s_manifest",
    "github_actions",
    "docker_compose",
    "openapi_spec",
    "numbers_and_flow",
    "small_config",
];

fn count_nodes(v: &Value) -> u64 {
    match v {
        Value::Sequence(seq) => 1 + seq.iter().map(count_nodes).sum::<u64>(),
        Value::Mapping(map) => 1 + map.values().map(count_nodes).sum::<u64>(),
        Value::Tagged(t) => count_nodes(&t.value),
        _ => 1,
    }
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let corpus_dir = args.get(1).map(|s| s.as_str()).unwrap_or("bench/compare/corpus");

    print!("{{\"engine\":\"serde_yaml_ng\",\"version\":\"0.10\",\"cases\":{{");

    for (idx, &cid) in CASE_IDS.iter().enumerate() {
        let path = format!("{}/{}.yaml", corpus_dir, cid);
        let input = fs::read_to_string(&path).expect("read corpus");
        if idx != 0 {
            print!(",");
        }

        let warm_val: Value = serde_yaml_ng::from_str(&input).expect("parse corpus");
        let checksum = count_nodes(&warm_val);
        let warm_out = serde_yaml_ng::to_string(&warm_val).expect("stringify corpus");
        let str_bytes = warm_out.len();

        let is_small = input.len() < 4096;
        let parse_iters = if is_small { 1000 } else { 4 };
        let str_iters = if is_small { 1000 } else { 4 };

        let mut parse_samples = [0.0f64; 5];
        for slot in &mut parse_samples {
            let t0 = Instant::now();
            for _ in 0..parse_iters {
                let v: Value = serde_yaml_ng::from_str(black_box(&input)).unwrap();
                black_box(v);
            }
            *slot = t0.elapsed().as_nanos() as f64 / parse_iters as f64;
        }
        parse_samples.sort_by(|a, b| a.partial_cmp(b).unwrap());

        let mut str_samples = [0.0f64; 5];
        for slot in &mut str_samples {
            let t0 = Instant::now();
            for _ in 0..str_iters {
                let s = serde_yaml_ng::to_string(black_box(&warm_val)).unwrap();
                black_box(s);
            }
            *slot = t0.elapsed().as_nanos() as f64 / str_iters as f64;
        }
        str_samples.sort_by(|a, b| a.partial_cmp(b).unwrap());

        let parse_ns = parse_samples[2];
        let parse_mbps = (input.len() as f64 / (1024.0 * 1024.0)) / (parse_ns / 1e9);
        let str_ns = str_samples[2];
        let str_mbps = (str_bytes as f64 / (1024.0 * 1024.0)) / (str_ns / 1e9);

        print!(
            "\"{}\":{{\"bytes\":{},\"parse_mbps\":{:.2},\"parse_ns\":{:.1},\"stringify_mbps\":{:.2},\"stringify_ns\":{:.1},\"stringify_bytes\":{},\"checksum\":{}}}",
            cid, input.len(), parse_mbps, parse_ns, str_mbps, str_ns, str_bytes, checksum
        );
    }

    println!("}}}}");
}
