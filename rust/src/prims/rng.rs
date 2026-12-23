//! xoshiro256** and SplitMix64 (`Xoshiro` of the Scala version).

use num_bigint::BigInt;

pub type Seed = [u64; 4];

pub fn seed_of(mut x: u64) -> Seed {
    std::array::from_fn(|_| {
        x = x.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let z = (x ^ x >> 30).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        let z = (z ^ z >> 27).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ z >> 31
    })
}

fn next(mut s: Seed) -> (u64, Seed) {
    let result = s[1].wrapping_mul(5).rotate_left(7).wrapping_mul(9);
    let t = s[1] << 17;
    s[2] ^= s[0];
    s[3] ^= s[1];
    s[1] ^= s[2];
    s[0] ^= s[3];
    s[2] ^= t;
    s[3] = s[3].rotate_left(45);
    (result, s)
}

pub fn float(s: Seed) -> (f64, Seed) {
    let (v, s) = next(s);
    ((v >> 11) as f64 / (1u64 << 53) as f64, s)
}

/// A number from the smaller to the larger bound, both included.
pub fn int(a: BigInt, b: BigInt, mut s: Seed) -> (BigInt, Seed) {
    let (lo, hi) = if a > b { (b, a) } else { (a, b) };
    let n: BigInt = hi - &lo + 1;
    let words = n.bits().div_ceil(64);
    let total = BigInt::from(1) << (64 * words);
    let limit = &total - &total % &n;
    loop {
        let mut x = BigInt::from(0);
        for _ in 0..words {
            let (v, t) = next(s);
            s = t;
            x = (x << 64) + v;
        }
        if x < limit {
            return (lo + x % n, s);
        }
    }
}

/// A seed from random bytes.
pub fn seed_from(bytes: &[u8; 32]) -> Seed {
    let seed = std::array::from_fn(|i| u64::from_le_bytes(bytes[8 * i..8 * i + 8].try_into().expect("8 bytes")));
    // all zeros is no state of the generator
    if seed == [0; 4] { seed_of(0) } else { seed }
}
