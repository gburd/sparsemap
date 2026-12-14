//! Wire-compatible serialization with the C sparsemap library.
//!
//! The format is a 16-byte header followed by the body the C library
//! keeps in memory:
//!
//! ```text
//! offset  size  field
//!   0      4    magic       0x30316d73  ("sm10", little-endian)
//!   4      1    version     2
//!   5      1    flags       bit0 = 1 if the body is little-endian
//!   6      2    reserved    0
//!   8      8    cardinality hint (recomputed on read)
//!  16      8    chunk-count header (u64 little-endian)
//!  24    ...    chunks
//! ```
//!
//! Each chunk is `[u64 start][u64 descriptor][u64 payload...]`.  A
//! descriptor whose top two bits are `01` is a run-length chunk
//! (capacity in bits 61:31, length in bits 30:0); otherwise it is a
//! sparse chunk of thirty-two 2-bit flags (`00` zero, `11` one, `10`
//! mixed-with-payload), least-significant slot first.
//!
//! Chunk starts are 64-bit, so the format addresses the full 64-bit
//! member universe `[0, u64::MAX)`.
//!
//! The C writer is host-endian: the magic, the cardinality hint, and
//! every body word go out in the writer's byte order, and flags bit 0
//! says which.  Every body field is a 64-bit word, so reading honors
//! the declared order word by word, and a buffer written on a
//! big-endian host reads the same as one from a little-endian host.
//! [`SparseMap::to_bytes`] always writes little-endian, on any host.
//!
//! Version 2 of the wire format (sparsemap 4.0.0+).  Earlier 4-byte-
//! start v1 buffers are not read; consumers should re-serialize through
//! the C 4.0.0 (or later) library, which produces v2.
//!
//! The chunk-count header is a full 64-bit value (sparsemap 5.1.0+).
//! It was a u32 in the low 4 bytes of the 8-byte slot through 5.0,
//! with the high 4 bytes always zero; reading and writing the whole
//! slot as u64 is byte-identical for any count < 2^32 (every real
//! map), so v2 buffers stay mutually readable across 5.0 and 5.1.
//! The wider count removes the 2^32-chunk ceiling.

use crate::{Chunk, SparseMap, BITS_PER_WORD, CHUNK_BITS, WORDS_PER_CHUNK};
use alloc::boxed::Box;
use alloc::vec::Vec;

const MAGIC: u32 = 0x3031_6d73;
const VERSION: u8 = 2;
const HEADER_LEN: usize = 16;
const FLAG_LE: u8 = 0x01;
/* On-disk overhead (chunk-count header and per-chunk start width) is
 * 8 bytes, matching the C library's SM_SIZEOF_OVERHEAD =
 * sizeof(uint64_t).  The count occupies the full 8-byte header as a
 * little-endian u64 (sparsemap 5.1.0+; wire-compatible with the
 * earlier u32-in-low-4-bytes encoding because the high bytes were
 * always zero). */
const OVERHEAD: usize = 8;
const RLE_FLAG_BITS: u64 = 0b01 << 62;
const RLE_FLAG_MASK: u64 = 0b11 << 62;
const RLE_MAX_SPAN: u64 = 0x7FFF_FFFF; // 31-bit cap/len fields
/// Small-set marker: the C library sets the top bit of the body's
/// 8-byte header word (where chunk mode stores the chunk count) to mark
/// a bare `uint64` bitmapword array from bit 0.  The low 32 bits hold
/// the word count.  A real chunk count never nears 2^63, so the bit is
/// unambiguous.  The Rust encoder never emits this form (it always
/// writes chunk mode); the decoder must read it because the C encoder
/// does emit it for near-zero sets.
const SMALL_FLAG: u64 = 1 << 63;
const SMALL_WMASK: u64 = (1 << 32) - 1;
/// Hard cap on the word count, mirroring C's `SM_SMALL_MAX_WORDS` (64).
const SMALL_MAX_WORDS: u64 = 64;

/// Error returned by [`SparseMap::from_bytes`] for malformed input.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum DecodeError {
    /// The buffer is shorter than a valid header + body.
    TooShort,
    /// The magic number did not match.
    BadMagic,
    /// The version byte is not understood.
    UnsupportedVersion(u8),
    /// A chunk's declared size runs past the end of the buffer, the
    /// chunk starts are not strictly increasing, or the stream sets bit
    /// `u64::MAX`, which is never a member.
    Corrupt,
}

impl core::fmt::Display for DecodeError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            DecodeError::TooShort => f.write_str("buffer too short"),
            DecodeError::BadMagic => f.write_str("bad magic"),
            DecodeError::UnsupportedVersion(v) => {
                write!(f, "unsupported version {v}")
            }
            DecodeError::Corrupt => f.write_str("corrupt chunk stream"),
        }
    }
}

#[cfg(feature = "std")]
impl std::error::Error for DecodeError {}

/// Classify a word for the sparse flag encoding.
fn flag_of(word: u64) -> u64 {
    match word {
        0 => 0b00,
        u64::MAX => 0b11,
        _ => 0b10,
    }
}

impl SparseMap {
    /// Serializes the map into the C-compatible wire format (version 2:
    /// 8-byte chunk-start offsets, addressing the full 64-bit universe).
    #[must_use]
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(&MAGIC.to_le_bytes());
        out.push(VERSION);
        out.push(FLAG_LE);
        out.extend_from_slice(&[0, 0]); // reserved
        out.extend_from_slice(&self.cardinality().to_le_bytes());

        // Body: 8-byte chunk-count header (little-endian u64), then
        // chunks.
        let count_pos = out.len();
        out.extend_from_slice(&[0u8; OVERHEAD]);

        let mut count: u64 = 0;
        for (&base, chunk) in &self.chunks {
            match chunk {
                Chunk::Dense(w) => {
                    write_sparse_chunk(&mut out, base, w);
                    count += 1;
                }
                Chunk::Run(n) => {
                    // One RLE chunk per <=2^31-bit span.
                    let mut remaining = *n * CHUNK_BITS;
                    let mut start = base;
                    while remaining > 0 {
                        let span = remaining.min(RLE_MAX_SPAN & !(CHUNK_BITS - 1));
                        write_rle_chunk(&mut out, start, span, span);
                        // The final add may reach 2^64 for a run that
                        // touches the top of the universe; the wrapped
                        // value is never read because the loop then ends.
                        start = start.wrapping_add(span);
                        remaining -= span;
                        count += 1;
                    }
                }
            }
        }
        out[count_pos..count_pos + OVERHEAD].copy_from_slice(&count.to_le_bytes());
        out
    }

    /// Deserializes a buffer produced by [`SparseMap::to_bytes`] or by
    /// the C `sm_serialize`.
    ///
    /// # Errors
    ///
    /// Returns a [`DecodeError`] for any malformed input rather than
    /// panicking; arbitrary bytes are safe to feed in.
    // A decoder is a single coherent state machine over the wire
    // header + chunk stream; splitting it only to satisfy the line
    // count would scatter the format contract across helpers.
    #[allow(clippy::too_many_lines)]
    pub fn from_bytes(buf: &[u8]) -> Result<SparseMap, DecodeError> {
        if buf.len() < HEADER_LEN + OVERHEAD {
            return Err(DecodeError::TooShort);
        }
        // The writer stores the magic and every body word in its own
        // byte order and says which in flags bit 0, so the magic must
        // read back in that same order: bytes 73 6d 31 30 from a
        // little-endian writer, 30 31 6d 73 from a big-endian one.  The
        // C 5.9 reader accepts both the same way.
        let le = buf[5] & FLAG_LE != 0;
        let magic_bytes: [u8; 4] = buf[0..4].try_into().unwrap();
        let magic = if le {
            u32::from_le_bytes(magic_bytes)
        } else {
            u32::from_be_bytes(magic_bytes)
        };
        if magic != MAGIC {
            return Err(DecodeError::BadMagic);
        }
        let version = buf[4];
        if version != VERSION {
            return Err(DecodeError::UnsupportedVersion(version));
        }

        let body = &buf[HEADER_LEN..];
        let count = read_u64(body, 0, le).ok_or(DecodeError::Corrupt)?;

        // Small-set body: the header word's top bit is set and the low
        // 32 bits hold the word count.  The body is a bare uint64
        // bitmapword[] from bit 0 (bit i in word i/64), exactly like the
        // C small-set form.  Validate to the same rules the C
        // sm_validate applies (nwords <= cap, body length exact, no
        // trailing all-zero word) so a malformed small stream is
        // rejected, not mis-decoded.
        if count & SMALL_FLAG != 0 {
            let nwords = count & SMALL_WMASK;
            if nwords > SMALL_MAX_WORDS {
                return Err(DecodeError::Corrupt);
            }
            let need = OVERHEAD + (nwords as usize) * 8;
            if body.len() != need {
                return Err(DecodeError::Corrupt);
            }
            let mut map = SparseMap::new();
            let mut last_word = 0u64;
            for w in 0..nwords as usize {
                let word = read_u64(body, OVERHEAD + w * 8, le).ok_or(DecodeError::Corrupt)?;
                last_word = word;
                if word == 0 {
                    continue;
                }
                let base = (w as u64) * 64;
                let mut bits = word;
                while bits != 0 {
                    let b = u64::from(bits.trailing_zeros());
                    bits &= bits - 1;
                    map.insert(base + b);
                }
            }
            // Canonical: the top word must be non-zero when nwords > 0
            // (the C encoder trims trailing zero words).
            if nwords > 0 && last_word == 0 {
                return Err(DecodeError::Corrupt);
            }
            return Ok(map);
        }

        // Chunks begin after the 8-byte chunk-count header.
        let mut pos = OVERHEAD;

        let mut chunks = alloc::collections::BTreeMap::new();
        // Run-coalescing builder state.
        let mut run_base = 0u64;
        let mut run_len = 0u64;
        // Inclusive index of the last bit the previous chunk's span
        // claimed; the next chunk must start strictly above it (no
        // overlap).  Tracked inclusively so a chunk touching the top of
        // the universe (last bit == u64::MAX) needs no 2^64 sentinel.
        // `None` before the first chunk.
        let mut prev_last: Option<u64> = None;

        for _ in 0..count {
            let start = read_u64(body, pos, le).ok_or(DecodeError::Corrupt)?;
            // Chunk starts must be aligned to the window width, exactly
            // as the C library emits them; an unaligned start cannot be
            // reproduced on round-trip.
            if start % CHUNK_BITS != 0 {
                return Err(DecodeError::Corrupt);
            }
            // Strictly ascending, and no overlap with the previous
            // chunk's claimed span.
            if let Some(last) = prev_last {
                if start <= last {
                    return Err(DecodeError::Corrupt);
                }
            }
            pos += 8;
            let desc = read_u64(body, pos, le).ok_or(DecodeError::Corrupt)?;
            pos += 8;

            if desc & RLE_FLAG_MASK == RLE_FLAG_BITS {
                // RLE: capacity in bits 61:31, length in bits 30:0.  The
                // chunk claims `cap` bits [start, start+cap); the first
                // `len` of them are set.
                let len = desc & RLE_MAX_SPAN;
                let cap = (desc >> 31) & RLE_MAX_SPAN;
                // A run cannot be longer than its capacity, its capacity
                // must be positive, and its last claimed bit must not run
                // off the end of the universe.
                if len > cap || cap == 0 {
                    return Err(DecodeError::Corrupt);
                }
                let last = start.checked_add(cap - 1).ok_or(DecodeError::Corrupt)?;
                prev_last = Some(last);
                // len <= cap and start + (cap-1) did not overflow, so
                // every add/mul on `start` below stays in range.
                let full = len / CHUNK_BITS;
                if full > 0 {
                    push_run(&mut chunks, &mut run_base, &mut run_len, start, full);
                }
                let rem = len % CHUNK_BITS;
                if rem > 0 {
                    // Flush any pending run first.
                    if run_len > 0 {
                        chunks.insert(run_base, Chunk::Run(run_len));
                        run_len = 0;
                    }
                    let pbase = start + full * CHUNK_BITS;
                    let mut w = Box::new([0u64; WORDS_PER_CHUNK]);
                    fill_prefix(&mut w, rem as usize);
                    insert_window(&mut chunks, &mut run_base, &mut run_len, pbase, *w);
                }
            } else {
                // Sparse chunk claims exactly one window; its last bit is
                // start + CHUNK_BITS - 1 (== u64::MAX for the top
                // window, which is valid and must round-trip).
                let last = start
                    .checked_add(CHUNK_BITS - 1)
                    .ok_or(DecodeError::Corrupt)?;
                prev_last = Some(last);
                // Sparse: 32 flags, payload word per mixed slot.
                let mut w = [0u64; WORDS_PER_CHUNK];
                for (i, slot) in w.iter_mut().enumerate() {
                    match (desc >> (2 * i)) & 0b11 {
                        0b00 | 0b01 => *slot = 0,
                        0b11 => *slot = u64::MAX,
                        _ => {
                            *slot = read_u64(body, pos, le).ok_or(DecodeError::Corrupt)?;
                            pos += 8;
                        }
                    }
                }
                insert_window(&mut chunks, &mut run_base, &mut run_len, start, w);
            }
        }
        if run_len > 0 {
            chunks.insert(run_base, Chunk::Run(run_len));
        }
        let map = SparseMap { chunks };
        // Bit 2^64 - 1 is not a member; the C sm_validate rejects a
        // stream that sets it, and so does this reader.
        if map.max() == Some(u64::MAX) {
            return Err(DecodeError::Corrupt);
        }
        Ok(map)
    }
}

/// Extend or start a run of `span` all-ones windows at `base`,
/// flushing any non-adjacent pending run.
fn push_run(
    chunks: &mut alloc::collections::BTreeMap<u64, Chunk>,
    run_base: &mut u64,
    run_len: &mut u64,
    base: u64,
    span: u64,
) {
    // The pending run ends at `run_base + run_len*CHUNK_BITS`; that sum
    // never overflows here because `from_bytes` rejects any chunk whose
    // span reaches 2^64, but use a checked compare so the invariant is
    // explicit rather than assumed.
    let contiguous = *run_len > 0 && run_base.checked_add(*run_len * CHUNK_BITS) == Some(base);
    if contiguous {
        *run_len += span;
    } else {
        if *run_len > 0 {
            chunks.insert(*run_base, Chunk::Run(*run_len));
        }
        *run_base = base;
        *run_len = span;
    }
}

/// Push a fully decoded window, coalescing runs and canonicalizing.
fn insert_window(
    chunks: &mut alloc::collections::BTreeMap<u64, Chunk>,
    run_base: &mut u64,
    run_len: &mut u64,
    base: u64,
    w: [u64; WORDS_PER_CHUNK],
) {
    if w.iter().all(|&x| x == 0) {
        return;
    }
    if w.iter().all(|&x| x == u64::MAX) {
        push_run(chunks, run_base, run_len, base, 1);
        return;
    }
    if *run_len > 0 {
        chunks.insert(*run_base, Chunk::Run(*run_len));
        *run_len = 0;
    }
    chunks.insert(base, Chunk::Dense(Box::new(w)));
}

fn fill_prefix(w: &mut [u64; WORDS_PER_CHUNK], bits: usize) {
    let full = bits / 64;
    for slot in w.iter_mut().take(full) {
        *slot = u64::MAX;
    }
    let rem = bits % 64;
    if rem > 0 {
        w[full] = (1u64 << rem) - 1;
    }
}

fn write_sparse_chunk(out: &mut Vec<u8>, start: u64, w: &[u64; WORDS_PER_CHUNK]) {
    let mut desc = 0u64;
    for (i, &word) in w.iter().enumerate() {
        desc |= flag_of(word) << (2 * i);
    }
    out.extend_from_slice(&start.to_le_bytes());
    out.extend_from_slice(&desc.to_le_bytes());
    for &word in w {
        if flag_of(word) == 0b10 {
            out.extend_from_slice(&word.to_le_bytes());
        }
    }
}

fn write_rle_chunk(out: &mut Vec<u8>, start: u64, cap: u64, len: u64) {
    let desc = RLE_FLAG_BITS | ((cap & RLE_MAX_SPAN) << 31) | (len & RLE_MAX_SPAN);
    out.extend_from_slice(&start.to_le_bytes());
    out.extend_from_slice(&desc.to_le_bytes());
}

fn read_u64(b: &[u8], at: usize, le: bool) -> Option<u64> {
    let s = b.get(at..at + 8)?;
    let a: [u8; 8] = s.try_into().unwrap();
    Some(if le {
        u64::from_le_bytes(a)
    } else {
        u64::from_be_bytes(a)
    })
}

const _: () = assert!(BITS_PER_WORD == 64);

#[cfg(test)]
mod hostile {
    //! Structural-validation tests: hostile serialized buffers must be
    //! rejected with [`DecodeError::Corrupt`], not decoded into a
    //! corrupt map (that iterates out of order, fails round-trip, or
    //! overflows on iteration).  These reproduce the 2026-09 fuzzing
    //! findings; each one decoded `Ok(..)` (or panicked) before the
    //! overflow/validation hardening.
    use super::*;
    use crate::SparseMap;
    use alloc::vec::Vec;

    const SPAN31: u64 = 0x7FFF_FFFF;

    fn header(count: u64) -> Vec<u8> {
        let mut b = Vec::new();
        b.extend_from_slice(&MAGIC.to_le_bytes());
        b.push(VERSION);
        b.push(FLAG_LE);
        b.extend_from_slice(&[0, 0]);
        b.extend_from_slice(&0u64.to_le_bytes()); // cardinality hint (recomputed)
        b.extend_from_slice(&count.to_le_bytes());
        b
    }

    fn chunk(b: &mut Vec<u8>, start: u64, desc: u64) {
        b.extend_from_slice(&start.to_le_bytes());
        b.extend_from_slice(&desc.to_le_bytes());
    }

    fn rle_desc(cap: u64, len: u64) -> u64 {
        RLE_FLAG_BITS | ((cap & SPAN31) << 31) | (len & SPAN31)
    }

    /// A sparse descriptor with every slot ONES (`0b11`).
    fn sparse_all_ones() -> u64 {
        let mut d = 0u64;
        for i in 0..WORDS_PER_CHUNK {
            d |= 0b11u64 << (2 * i);
        }
        d
    }

    #[test]
    fn rejects_rle_length_exceeding_capacity() {
        let mut b = header(1);
        chunk(&mut b, 0, rle_desc(CHUNK_BITS, CHUNK_BITS * 2));
        assert_eq!(SparseMap::from_bytes(&b), Err(DecodeError::Corrupt));
    }

    #[test]
    fn rejects_unaligned_chunk_start() {
        let mut b = header(1);
        chunk(&mut b, 100, rle_desc(CHUNK_BITS, CHUNK_BITS));
        assert_eq!(SparseMap::from_bytes(&b), Err(DecodeError::Corrupt));
    }

    #[test]
    fn rejects_start_plus_capacity_overflow() {
        // A run whose last claimed bit runs past u64::MAX.
        let mut b = header(1);
        chunk(
            &mut b,
            u64::MAX - (CHUNK_BITS - 1),
            rle_desc(CHUNK_BITS * 2, CHUNK_BITS * 2),
        );
        assert_eq!(SparseMap::from_bytes(&b), Err(DecodeError::Corrupt));
    }

    #[test]
    fn rejects_overlapping_chunk_spans() {
        // Chunk 0 claims [0, 4096); chunk 1 starts at 2048, inside it.
        let mut b = header(2);
        chunk(&mut b, 0, rle_desc(CHUNK_BITS * 2, CHUNK_BITS * 2));
        chunk(&mut b, CHUNK_BITS, sparse_all_ones());
        assert_eq!(SparseMap::from_bytes(&b), Err(DecodeError::Corrupt));
    }

    #[test]
    fn rejects_non_ascending_starts() {
        let mut b = header(2);
        chunk(&mut b, CHUNK_BITS, sparse_all_ones());
        chunk(&mut b, 0, sparse_all_ones());
        assert_eq!(SparseMap::from_bytes(&b), Err(DecodeError::Corrupt));
    }

    #[test]
    fn rejects_duplicate_starts() {
        let mut b = header(2);
        chunk(&mut b, CHUNK_BITS, sparse_all_ones());
        chunk(&mut b, CHUNK_BITS, sparse_all_ones());
        assert_eq!(SparseMap::from_bytes(&b), Err(DecodeError::Corrupt));
    }

    #[test]
    fn rejects_zero_capacity_rle() {
        let mut b = header(1);
        chunk(&mut b, 0, rle_desc(0, 0));
        assert_eq!(SparseMap::from_bytes(&b), Err(DecodeError::Corrupt));
    }

    #[test]
    fn accepts_single_bit_in_top_window() {
        // A sparse chunk at the top window claims [2^64-2048, 2^64):
        // valid, and its span's last bit is exactly u64::MAX.
        let base = u64::MAX - (CHUNK_BITS - 1);
        let mut m = SparseMap::new();
        m.insert(base);
        let back = SparseMap::from_bytes(&m.to_bytes()).expect("top-window bit is valid");
        assert_eq!(back, m);
    }

    #[test]
    fn rejects_bit_u64_max() {
        // Bit 2^64 - 1 is not a member, so every stream that sets it is
        // rejected, as the C sm_validate does: a sparse top window with
        // slot 31 all ones or with the top bit in its mixed payload, an
        // RLE run whose length reaches 2^64, and a run spanning several
        // windows up to 2^64.
        let base = u64::MAX - (CHUNK_BITS - 1);
        let mut bufs: Vec<Vec<u8>> = Vec::new();

        let mut b = header(1);
        chunk(&mut b, base, sparse_all_ones());
        bufs.push(b);

        let mut b = header(1);
        chunk(&mut b, base, 0b10u64 << 62);
        b.extend_from_slice(&(1u64 << 63).to_le_bytes());
        bufs.push(b);

        let mut b = header(1);
        chunk(&mut b, base, rle_desc(CHUNK_BITS, CHUNK_BITS));
        bufs.push(b);

        let mut b = header(1);
        chunk(
            &mut b,
            base - 3 * CHUNK_BITS,
            rle_desc(4 * CHUNK_BITS, 4 * CHUNK_BITS),
        );
        bufs.push(b);

        for buf in bufs {
            assert_eq!(SparseMap::from_bytes(&buf), Err(DecodeError::Corrupt));
        }
    }

    #[test]
    fn accepts_top_window_short_of_u64_max() {
        // A chunk that reaches 2^64 is valid when its last bit is clear:
        // an RLE run of 2047 bits in the top window, and a sparse top
        // window with every bit but u64::MAX set.
        let base = u64::MAX - (CHUNK_BITS - 1);
        let mut b = header(1);
        chunk(&mut b, base, rle_desc(CHUNK_BITS, CHUNK_BITS - 1));
        let m = SparseMap::from_bytes(&b).expect("run short of u64::MAX is valid");
        assert_eq!(m.cardinality(), CHUNK_BITS - 1);
        assert_eq!(m.max(), Some(u64::MAX - 1));

        let mut b = header(1);
        chunk(
            &mut b,
            base,
            (sparse_all_ones() & !(0b11u64 << 62)) | (0b10u64 << 62),
        );
        b.extend_from_slice(&(u64::MAX >> 1).to_le_bytes());
        let m2 = SparseMap::from_bytes(&b).expect("sparse window short of u64::MAX");
        assert_eq!(m2, m);
        assert_eq!(SparseMap::from_bytes(&m.to_bytes()).as_ref(), Ok(&m));
    }

    #[test]
    fn decoded_maps_are_ascending_and_stable() {
        // Every buffer either rejects or yields a map that iterates
        // strictly ascending and round-trips unchanged.  A spread of
        // hostile descriptors that used to decode into corrupt maps.
        let base_top = u64::MAX - (CHUNK_BITS - 1);
        let mut bufs: Vec<Vec<u8>> = Vec::new();
        for &(start, desc) in &[
            (0u64, rle_desc(CHUNK_BITS, CHUNK_BITS * 2)),
            (base_top, rle_desc(SPAN31, SPAN31)),
            (0, rle_desc(SPAN31, SPAN31)),
            (CHUNK_BITS, sparse_all_ones()),
            (base_top, sparse_all_ones()),
        ] {
            let mut b = header(1);
            chunk(&mut b, start, desc);
            bufs.push(b);
        }
        for buf in bufs {
            if let Ok(m) = SparseMap::from_bytes(&buf) {
                let bits: Vec<u64> = m.iter().take(8192).collect();
                assert!(
                    bits.windows(2).all(|w| w[0] < w[1]),
                    "decoded map iterates non-ascending"
                );
                let re = SparseMap::from_bytes(&m.to_bytes());
                assert_eq!(re.as_ref(), Ok(&m), "decoded map is not round-trip stable");
            }
        }
    }

    // --- The other byte order: a big-endian writer stores the magic,
    // the cardinality hint, and every body word big-endian and clears
    // flags bit 0.  The reader must swap every body word. ---

    /// Rewrite a little-endian stream as a big-endian writer emits it.
    fn to_big_endian(le: &[u8]) -> Vec<u8> {
        let mut be = le.to_vec();
        be[0..4].reverse();
        be[5] &= !FLAG_LE;
        for word in be[8..].chunks_exact_mut(8) {
            word.reverse();
        }
        be
    }

    #[test]
    fn reads_big_endian_writer() {
        // Chunk mode with dense windows, multi-window runs, a run with a
        // dense tail, and the top window; then the small-set form.
        let top = u64::MAX - 1;
        let mut m: SparseMap = [0, 3, 2047, 2048, 100_000, top].into_iter().collect();
        m.insert_range(1 << 40, (1 << 40) + 5 * CHUNK_BITS + 77);
        let mut bufs = alloc::vec![m.to_bytes()];

        let mut small = small_header(2);
        small.extend_from_slice(&((1u64 << 0) | (1u64 << 63)).to_le_bytes());
        small.extend_from_slice(&(1u64 << 6).to_le_bytes());
        bufs.push(small);

        for le in bufs {
            let want = SparseMap::from_bytes(&le).expect("native stream");
            let be = to_big_endian(&le);
            assert_ne!(be, le);
            assert_eq!(SparseMap::from_bytes(&be).as_ref(), Ok(&want));
        }
    }

    #[test]
    fn rejects_corrupt_big_endian_stream() {
        let m: SparseMap = [5, 4096].into_iter().collect();
        let be = to_big_endian(&m.to_bytes());

        // The magic must match the declared byte order: a big-endian
        // body with the little-endian magic, or with the flag left set,
        // is not a stream any writer produces.
        let mut wrong_magic = be.clone();
        wrong_magic[0..4].copy_from_slice(&MAGIC.to_le_bytes());
        assert_eq!(
            SparseMap::from_bytes(&wrong_magic),
            Err(DecodeError::BadMagic)
        );
        let mut wrong_flag = be.clone();
        wrong_flag[5] |= FLAG_LE;
        assert_eq!(
            SparseMap::from_bytes(&wrong_flag),
            Err(DecodeError::BadMagic)
        );

        // A word left unswapped is caught by validation: here the chunk
        // count, which then reads as 2^57 chunks and runs off the end.
        let mut half_swapped = be.clone();
        half_swapped[HEADER_LEN..HEADER_LEN + OVERHEAD].reverse();
        assert_eq!(
            SparseMap::from_bytes(&half_swapped),
            Err(DecodeError::Corrupt)
        );

        // So is bit u64::MAX set through a big-endian top window.
        let mut b = header(1);
        chunk(&mut b, u64::MAX - (CHUNK_BITS - 1), sparse_all_ones());
        assert_eq!(
            SparseMap::from_bytes(&to_big_endian(&b)),
            Err(DecodeError::Corrupt)
        );
    }

    #[test]
    fn writer_output_is_unchanged() {
        // to_bytes always writes little-endian, flag set, the same bytes
        // as before the reader learned to swap.  {42, 4096..8192} as
        // written by the 5.8 crate.
        let mut m: SparseMap = [42].into_iter().collect();
        m.insert_range(4096, 8192);
        let mut want = header(2);
        want[8..16].copy_from_slice(&4097u64.to_le_bytes());
        chunk(&mut want, 0, 0b10);
        want.extend_from_slice(&(1u64 << 42).to_le_bytes());
        chunk(&mut want, 4096, rle_desc(4096, 4096));
        assert_eq!(m.to_bytes(), want);
    }

    // --- Small-set mode: the C encoder emits a bare bitmapword[] from
    // bit 0 behind a header word whose top bit is set.  The Rust
    // decoder must read it and reject malformed small bodies. ---

    fn small_header(nwords: u64) -> Vec<u8> {
        header(SMALL_FLAG | nwords)
    }

    #[test]
    fn small_decodes_near_zero_set() {
        // {0, 5, 70}: words[0] has bits 0 and 5, words[1] has bit 6.
        let mut b = small_header(2);
        b.extend_from_slice(&((1u64 << 0) | (1u64 << 5)).to_le_bytes());
        b.extend_from_slice(&(1u64 << 6).to_le_bytes());
        let m = SparseMap::from_bytes(&b).expect("valid small body");
        assert_eq!(m.cardinality(), 3);
        assert!(m.contains(0) && m.contains(5) && m.contains(70));
        assert!(!m.contains(1) && !m.contains(64));
        let bits: Vec<u64> = m.iter().collect();
        assert_eq!(bits, alloc::vec![0, 5, 70]);
    }

    #[test]
    fn small_empty_decodes_empty() {
        let b = small_header(0);
        let m = SparseMap::from_bytes(&b).expect("empty small body");
        assert!(m.is_empty());
    }

    #[test]
    fn small_dense_run_decodes() {
        // {0..127}: two all-ones words.
        let mut b = small_header(2);
        b.extend_from_slice(&u64::MAX.to_le_bytes());
        b.extend_from_slice(&u64::MAX.to_le_bytes());
        let m = SparseMap::from_bytes(&b).expect("valid small run");
        assert_eq!(m.cardinality(), 128);
        assert_eq!(m.min(), Some(0));
        assert_eq!(m.max(), Some(127));
    }

    #[test]
    fn small_decodes_two_windows() {
        let mut b = small_header(64);
        for _ in 0..64 {
            b.extend_from_slice(&1u64.to_le_bytes());
        }
        let m = SparseMap::from_bytes(&b).expect("valid 64-word small body");
        assert_eq!(m.len(), 64);
        assert!(m.contains(63 * 64));
        assert!(!m.contains(32 * 64 + 1));
    }

    #[test]
    fn small_rejects_nwords_over_cap() {
        let mut b = small_header(65);
        for _ in 0..65 {
            b.extend_from_slice(&1u64.to_le_bytes());
        }
        assert_eq!(SparseMap::from_bytes(&b), Err(DecodeError::Corrupt));
    }

    #[test]
    fn small_rejects_body_length_mismatch() {
        // Header claims 4 words but only 2 are present.
        let mut b = small_header(4);
        b.extend_from_slice(&1u64.to_le_bytes());
        b.extend_from_slice(&2u64.to_le_bytes());
        assert_eq!(SparseMap::from_bytes(&b), Err(DecodeError::Corrupt));
    }

    #[test]
    fn small_rejects_trailing_zero_word() {
        // nwords=2 with the top word zero is non-canonical.
        let mut b = small_header(2);
        b.extend_from_slice(&1u64.to_le_bytes());
        b.extend_from_slice(&0u64.to_le_bytes());
        assert_eq!(SparseMap::from_bytes(&b), Err(DecodeError::Corrupt));
    }

    #[test]
    fn small_rejects_truncated_buffer() {
        // nwords=2 but only one word follows the header.
        let mut b = small_header(2);
        b.extend_from_slice(&5u64.to_le_bytes());
        assert_eq!(SparseMap::from_bytes(&b), Err(DecodeError::Corrupt));
    }

    #[test]
    fn small_round_trips_through_rust_encoder() {
        // A C small body decodes to a map that the Rust encoder writes
        // back (in chunk mode) and re-reads unchanged.
        let mut b = small_header(2);
        b.extend_from_slice(&((1u64 << 0) | (1u64 << 5)).to_le_bytes());
        b.extend_from_slice(&(1u64 << 6).to_le_bytes());
        let m = SparseMap::from_bytes(&b).expect("valid small body");
        let re = SparseMap::from_bytes(&m.to_bytes()).expect("rust re-encode");
        assert_eq!(re, m);
    }
}
