//! Compare packed desktop frames and keep the previous frame up to date.
//! Only the distinction between unchanged, small and large matters to Pace.
use super::SMALL;

// Skip equal blocks with slice comparison before locating the differing byte.
fn prefix(a: &[u8], b: &[u8]) -> usize {
    let equal = a.as_chunks::<64>().0.iter().zip(b.as_chunks::<64>().0).take_while(|(a, b)| a == b).count() * 64;
    equal + a[equal..].iter().zip(&b[equal..]).take_while(|(a, b)| a == b).count()
}

fn suffix(a: &[u8], b: &[u8]) -> usize {
    let equal = a.rchunks_exact(64).zip(b.rchunks_exact(64)).take_while(|(a, b)| a == b).count() * 64;
    let end = a.len() - equal;
    equal + a[..end].iter().zip(&b[..end]).rev().take_while(|(a, b)| a == b).count()
}

pub(super) fn update(before: &mut Vec<u8>, now: &[u8], stride: usize) -> f64 {
    if before.len() != now.len() || stride == 0 {
        before.clear();
        before.extend_from_slice(now);
        return 1.0;
    }
    // Skip whole bands with a single comparison, including on idle screens.
    let band = stride.saturating_mul(64);
    let Some(index) = before.chunks(band).zip(now.chunks(band)).position(|(a, b)| a != b) else {
        return 0.0;
    };
    let start = index * band;
    let (mut first, mut left, mut right) = (None, stride, 0);
    let mut area = 0;
    for (y, (a, b)) in before[start..].chunks_mut(stride).zip(now[start..].chunks(stride)).enumerate() {
        if a == b {
            continue;
        }
        let top = *first.get_or_insert(y);
        // Only differences outside the known horizontal span can widen it.
        let end = left.min(a.len());
        if a[..end] != b[..end] {
            left = prefix(&a[..end], &b[..end]);
        }
        if right < a.len() && a[right..] != b[right..] {
            right = a.len() - suffix(&a[right..], &b[right..]);
        }
        area = (y - top + 1) * (right - left);
        if area as f64 / now.len() as f64 >= SMALL {
            // Further changes can only enlarge the box. Copy the rest in bulk.
            let offset = start + y * stride;
            before[offset..].copy_from_slice(&now[offset..]);
            return 1.0;
        }
        a.copy_from_slice(b);
    }
    if area == 0 { 0.0 } else { area as f64 / now.len() as f64 }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tracks_sparse_changes_and_switches_at_the_exact_threshold() {
        let mut previous = vec![0; 5000];
        let mut frame = previous.clone();
        assert_eq!(update(&mut previous, &frame, 100), 0.0);
        frame[1020] = 1;
        frame[1928] = 1;
        assert_eq!(update(&mut previous, &frame, 100), 0.018);
        frame[1020] = 2;
        frame[1929] = 1;
        frame[4999] = 3;
        assert_eq!(update(&mut previous, &frame, 100), 1.0);
        assert_eq!(previous, frame);
        frame.truncate(103);
        assert_eq!(update(&mut previous, &frame, 100), 1.0);
        frame[102] = 4;
        assert!(update(&mut previous, &frame, 100) > 0.0);
        assert_eq!(previous, frame);
    }
}

#[cfg(test)]
mod comparison {
    use super::*;

    // A deliberately simple oracle. Check the exact threshold and the updated
    // backing bytes across repeated changes, including partial rows and padding.
    #[test]
    fn matches_full_scan() {
        let mut seed = 57u64;
        let mut next = || {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
            (seed >> 32) as usize
        };
        for stride in [1, 63, 64, 65, 257, 1024] {
            let mut frame = vec![0u8; 8197];
            let mut previous = frame.clone();
            for _ in 0..200 {
                for _ in 0..next() % 8 {
                    let i = next() % frame.len();
                    frame[i] ^= 1;
                }
                let (mut top, mut bottom, mut left, mut right) = (usize::MAX, 0, stride, 0);
                for (i, (a, b)) in previous.iter().zip(&frame).enumerate() {
                    if a != b {
                        top = top.min(i / stride);
                        bottom = i / stride + 1;
                        left = left.min(i % stride);
                        right = right.max(i % stride + 1);
                    }
                }
                let area = bottom.saturating_sub(top) * right.saturating_sub(left);
                let expected = area as f64 / frame.len() as f64;
                let actual = update(&mut previous, &frame, stride);
                assert!(actual == expected || (actual >= SMALL && expected >= SMALL));
                assert_eq!(previous, frame);
            }
        }
    }
}
