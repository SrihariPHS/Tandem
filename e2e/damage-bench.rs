//! Run from the repository root with
//! rustc --edition 2024 -O e2e/damage-bench.rs -o /tmp/tandem-damage && /tmp/tandem-damage
//! Compares the complete previous-frame update against 72becbb, excluding
//! capture, conversion, encoding and transport. Alternate both algorithms.
const SMALL: f64 = 0.02;
#[path = "../crates/host/src/screen/damage.rs"]
mod damage;
/// The share of the picture inside the smallest box holding every difference.
fn original(before: &[u8], now: &[u8], stride: usize) -> f64 {
    if before.len() != now.len() || stride == 0 {
        return 1.0;
    }
    let (mut rows, mut left, mut right) = (None, stride, 0);
    for (y, (a, b)) in before
        .chunks(stride)
        .zip(now.chunks(stride))
        .enumerate()
        .filter(|(_, (a, b))| a != b)
    {
        rows = Some((rows.map_or(y, |(first, _)| first), y));
        left = left.min(a.iter().zip(b).position(|(a, b)| a != b).unwrap_or(0));
        right = right.max(a.iter().zip(b).rposition(|(a, b)| a != b).unwrap_or(0) + 1);
    }
    let Some((first, last)) = rows else {
        return 0.0;
    };
    ((last - first + 1) * (right - left)) as f64 / now.len() as f64
}

use std::{hint::black_box as bb, time::Instant};
fn main() {
    for kind in ["static", "cursor", "scroll", "column", "full"] {
        let stride = 1920 * 4;
        let a = vec![0u8; 1080 * stride];
        let mut b = a.clone();
        for (i, v) in b.iter_mut().enumerate() {
            let (x, y) = (i % stride, i / stride);
            *v = match kind {
                "static" => 0,
                "cursor" => u8::from((500..520).contains(&y) && (4000..4080).contains(&x)),
                "scroll" => u8::from((1000..7000).contains(&x)),
                "column" => u8::from(x == 4000),
                _ => 1,
            };
        }
        let mut pre = a.clone();
        for new in [false, true, false, true] {
            let t = Instant::now();
            for i in 0..100 {
                let now = bb(if i % 2 == 0 { &b } else { &a });
                if new {
                    bb(damage::update(&mut pre, now, stride));
                } else if pre != *now {
                    bb(original(&pre, now, stride));
                    pre.clear();
                    pre.extend_from_slice(now);
                }
                bb(&pre);
            }
            println!(
                "{kind} {} {:.0} us/frame",
                if new { "updated" } else { "original" },
                t.elapsed().as_micros() as f64 / 100.
            );
        }
    }
}
