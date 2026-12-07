//! The Rust side of the cross-language wire corpus check
//! (scripts/wire_corpus.sh), the counterpart of tests/wire/wire_corpus.c.
//! The script copies this file into rust/examples/ on the ports/rust
//! branch and builds it with cargo; it is not part of the crate.
//!
//!   wire_corpus write SHAPES DIR   build each shape, write DIR/<name>.bin
//!   wire_corpus read FILE...       decode each file, print its description
//!
//! A description is one line: the shape name, the cardinality, then the
//! member runs as lo:hi (half open), found with rank and select only, the
//! same way the C and Zig tools find them.  A rejected stream prints
//! REJECT.  Shapes marked `!` are skipped as a writer: insert_range costs
//! O(windows), and they span 2^32 windows.
use sparsemap::SparseMap;
use std::fs;
use std::io::Write;
use std::path::Path;

fn parse_range(tok: &str) -> Vec<(u64, u64)> {
    let (lo, rest) = tok.split_once(':').expect("lo:hi");
    let lo: u64 = lo.parse().expect("lo");
    let (hi, count, stride) = match rest.split_once('*') {
        Some((hi, rep)) => {
            let (n, s) = rep.split_once('+').expect("*N+S");
            (hi, n.parse().expect("N"), s.parse().expect("S"))
        }
        None => (rest, 1u64, 0u64),
    };
    let hi: u64 = hi.parse().expect("hi");
    (0..count).map(|k| (lo + k * stride, hi + k * stride)).collect()
}

fn write_all(shapes: &str, dir: &str) {
    let text = fs::read_to_string(shapes).expect("read shapes");
    for line in text.lines() {
        let mut toks = line.split_whitespace();
        let Some(name) = toks.next() else { continue };
        if name.starts_with('#') || name.starts_with('!') {
            continue;
        }
        let mut m = SparseMap::new();
        for tok in toks {
            for (lo, hi) in parse_range(tok) {
                m.insert_range(lo, hi);
            }
        }
        fs::write(format!("{dir}/{name}.bin"), m.to_bytes()).expect("write");
    }
}

fn describe(out: &mut impl Write, name: &str, m: &SparseMap) {
    let card = m.cardinality();
    write!(out, "{name} card={card}").unwrap();
    let mut k = 0u64;
    while k < card {
        let lo = m.select(k).expect("k < card");
        let mut good = lo + 1;
        let mut bad = u64::MAX;
        while bad - good > 1 {
            let mid = good + (bad - good) / 2;
            if m.rank(mid) - k == mid - lo {
                good = mid;
            } else {
                bad = mid;
            }
        }
        if bad == u64::MAX && m.rank(bad) - k == bad - lo {
            good = bad;
        }
        write!(out, " {lo}:{good}").unwrap();
        k += good - lo;
    }
    writeln!(out).unwrap();
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let stdout = std::io::stdout();
    let mut out = stdout.lock();
    match args.get(1).map(String::as_str) {
        Some("write") if args.len() == 4 => write_all(&args[2], &args[3]),
        Some("read") => {
            for path in &args[2..] {
                let bytes = fs::read(path).expect("read stream");
                let name = Path::new(path).file_stem().unwrap().to_string_lossy();
                match SparseMap::from_bytes(&bytes) {
                    Ok(m) => describe(&mut out, &name, &m),
                    Err(_) => writeln!(out, "{name} REJECT").unwrap(),
                }
            }
        }
        _ => {
            eprintln!("usage: wire_corpus write SHAPES DIR | read FILE...");
            std::process::exit(2);
        }
    }
}
