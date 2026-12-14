//! A compressed bitmap over the 64-bit universe [0, 2^64 - 1), the native
//! Zig port of the sparsemap C library.
//!
//! The set is kept as a sorted array of entries, one per occupied 2048-bit
//! window or per run of set bits that starts on a window boundary.  A
//! bitmap entry stores the C library's 2-bit-per-word descriptor and only
//! its mixed words; a run entry stores a 64-bit length.  See DESIGN.md.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// Bits in one window.  The C library calls this the chunk capacity.
pub const window_bits: u64 = 2048;
/// 64-bit words in one window.
pub const window_words: usize = 32;
/// The largest value that can ever be a member: 2^64 - 2.  The value
/// 2^64 - 1 is outside the member universe, as in the C library, where it
/// is the SM_IDX_MAX "not found" sentinel.
pub const max_member: u64 = std.math.maxInt(u64) - 1;

/// Start of the highest window, whose last bit is maxInt(u64).
const top_window: u64 = std.math.maxInt(u64) - (window_bits - 1);

/// One window's bits, word 0 holding bits 0..63.
pub const Window = [window_words]u64;

/// The descriptor tag of a run entry.  A bitmap descriptor never uses the
/// 2-bit flag 01 (the C library's reduced-capacity flag) in slot 31, so
/// the top bits 01 are free to mark a run, exactly as in the C RLE chunk.
const run_tag: u64 = 0x4000_0000_0000_0000;
const hi_bits: u64 = 0xAAAA_AAAA_AAAA_AAAA;
const lo_bits: u64 = 0x5555_5555_5555_5555;

/// Errors of the mutating operations that allocate.
pub const Error = error{OutOfMemory};
/// Errors of add-style operations: allocation failure, or an index outside
/// the member universe (only maxInt(u64)).
pub const AddError = error{ OutOfMemory, OutOfRange };

/// Errors of `SparseMap.fromSorted` and `SparseMap.addSorted`.
pub const SortedError = error{
    OutOfMemory,
    /// A value is maxInt(u64), which is never a member.
    OutOfRange,
    /// A value is smaller than the one before it.
    Unsorted,
};

/// One element of the sorted entry array.
const Entry = struct {
    /// First bit the entry covers; always a multiple of window_bits.
    start: u64,
    /// Bitmap: 32 two-bit flags (00 zero word, 11 all-ones word, 10 mixed
    /// word kept in the pool).  Run: exactly run_tag.
    desc: u64,
    /// Bitmap: index of the first mixed word in the word pool.  Run: the
    /// number of set bits [start, start + aux), at least 1.
    aux: u64,
    /// Members in the earlier entries of the same rank-directory block;
    /// see `SparseMap.cumAt`.  The Builder stores the absolute count.
    cum: u64,

    fn isRun(e: Entry) bool {
        return e.desc == run_tag;
    }

    /// Index of the last window the entry covers.  Kept as a window index
    /// so the top window never needs the unrepresentable value 2^64.
    fn lastWindow(e: Entry) u64 {
        if (e.isRun()) return (e.start + (e.aux - 1)) >> 11;
        return e.start >> 11;
    }
};

/// The bits of `desc` marking mixed slots: bit 2s+1 set for slot s.
fn mixedMask(desc: u64) u64 {
    return desc & hi_bits & ~(desc << 1);
}

/// Number of mixed words a bitmap descriptor keeps in the pool.
fn mixedCount(desc: u64) u64 {
    return @popCount(mixedMask(desc));
}

/// Number of all-ones slots in a bitmap descriptor.
fn onesCount(desc: u64) u64 {
    return @popCount(desc & hi_bits & (desc << 1));
}

/// The 2-bit flag of slot `slot` in a bitmap descriptor.
fn slotFlag(desc: u64, slot: u6) u2 {
    return @truncate(desc >> (@as(u6, slot) * 2));
}

/// The flag a word gets in a bitmap descriptor.
fn flagOf(word: u64) u64 {
    if (word == 0) return 0b00;
    if (word == std.math.maxInt(u64)) return 0b11;
    return 0b10;
}

/// The shape of a window's contents.
const Shape = union(enum) {
    empty,
    /// Bits [0, n) set and nothing else, 0 < n <= 2048.
    prefix: u64,
    mixed,
};

/// Classify a bitmap descriptor and its mixed words (in slot order).
fn classify(desc: u64, mixed: []const u64) Shape {
    if (desc == 0) return .empty;
    const full_bits: u64 = @ctz(~desc);
    const full_slots = full_bits / 2;
    if (full_slots == 32) return .{ .prefix = window_bits };
    const rest = desc >> @intCast(full_slots * 2);
    if (rest == 0) return .{ .prefix = full_slots * 64 };
    if (rest == 0b10) {
        const w = mixed[0];
        if (w & (w +% 1) == 0) return .{ .prefix = full_slots * 64 + @popCount(w) };
    }
    return .mixed;
}

/// Accumulates entries in ascending window order and emits them in the
/// canonical form: no empty entry, a window holding only a prefix of its
/// bits is a run, and a run ending on a window boundary absorbs a run that
/// starts there.  Every bulk operation builds its result through this.
const Builder = struct {
    gpa: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    words: std.ArrayList(u64) = .empty,
    run_start: u64 = 0,
    run_len: u64 = 0,
    card: u64 = 0,

    fn deinit(b: *Builder) void {
        b.entries.deinit(b.gpa);
        b.words.deinit(b.gpa);
    }

    fn done(b: *const Builder) bool {
        _ = b;
        return false;
    }

    /// Emit the pending run, if any.
    fn flush(b: *Builder) Error!void {
        const gpa = b.gpa;
        if (b.run_len == 0) return;
        try b.entries.append(gpa, .{ .start = b.run_start, .desc = run_tag, .aux = b.run_len, .cum = b.card });
        b.card += b.run_len;
        b.run_len = 0;
    }

    /// Add the run [start, start + len); start is window-aligned and lies
    /// past everything pushed so far.
    fn pushRun(b: *Builder, start: u64, len: u64) Error!void {
        assert(start % window_bits == 0 and len > 0);
        if (b.run_len > 0 and b.run_len % window_bits == 0 and b.run_start + b.run_len == start) {
            b.run_len += len;
            return;
        }
        try b.flush();
        b.run_start = start;
        b.run_len = len;
    }

    /// Add a bitmap window given as a descriptor plus its mixed words in
    /// slot order.  The window lies past everything pushed so far.
    fn pushDesc(b: *Builder, start: u64, desc: u64, mixed: []const u64) Error!void {
        const gpa = b.gpa;
        switch (classify(desc, mixed)) {
            .empty => {},
            .prefix => |n| try b.pushRun(start, n),
            .mixed => {
                try b.flush();
                try b.entries.ensureUnusedCapacity(gpa, 1);
                try b.words.appendSlice(gpa, mixed);
                b.entries.appendAssumeCapacity(.{ .start = start, .desc = desc, .aux = b.words.items.len - mixed.len, .cum = b.card });
                b.card += onesCount(desc) * 64;
                for (mixed) |w| b.card += @popCount(w);
            },
        }
    }

    /// Add a whole window of bits.
    fn pushWindow(b: *Builder, start: u64, w: *const Window) Error!void {
        var desc: u64 = 0;
        var mixed: [window_words]u64 = undefined;
        var n: usize = 0;
        for (w, 0..) |word, s| {
            const f = flagOf(word);
            desc |= f << @intCast(s * 2);
            if (f == 0b10) {
                mixed[n] = word;
                n += 1;
            }
        }
        try b.pushDesc(start, desc, mixed[0..n]);
    }

    /// Add the window `x op y`.
    fn pushViews(b: *Builder, start: u64, op: Op, x: DescView, y: DescView) Error!void {
        var buf: [window_words]u64 = undefined;
        const v = combineViews(op, x, y, &buf);
        try b.pushDesc(start, v.desc, v.mixed);
    }

    fn finish(b: *Builder) Error!void {
        try b.flush();
    }
};

/// Feeds a Builder members given as ascending runs and words at any bit
/// position, buffering the one window that is still filling.  `shifted`
/// uses it, because its output windows do not line up with its input's.
/// Every call must place bits above everything placed before.
const Placer = struct {
    b: *Builder,
    /// Index of the buffered window.
    win: u64 = 0,
    buf: Window = @splat(0),
    dirty: bool = false,

    fn flushWindow(p: *Placer) Error!void {
        if (!p.dirty) return;
        try p.b.pushWindow(p.win << 11, &p.buf);
        p.buf = @splat(0);
        p.dirty = false;
    }

    fn goTo(p: *Placer, win: u64) Error!void {
        if (p.dirty and win != p.win) try p.flushWindow();
        p.win = win;
    }

    /// Place the members [lo, hi), lo < hi <= maxInt(u64).  Whole windows
    /// go to the builder as one run, so a 2^43-bit range costs O(1).
    fn range(p: *Placer, lo: u64, hi: u64) Error!void {
        var x = lo;
        while (x < hi) {
            const base = x & ~(window_bits - 1);
            if (x == base and hi - x >= window_bits) {
                // Everything placed so far lies below x, so in an
                // earlier window than the run.
                const n = (hi - x) & ~(window_bits - 1);
                try p.flushWindow();
                try p.b.pushRun(x, n);
                x += n;
                continue;
            }
            try p.goTo(base >> 11);
            const end = @min(hi - base, window_bits);
            setBits(&p.buf, @intCast(x - base), @intCast(end));
            p.dirty = true;
            x = base + end;
        }
    }

    /// OR the 64 bits of `w` into positions [pos, pos + 64).  Every set
    /// bit of `w` must land on a position <= max_member.
    fn word(p: *Placer, pos: u64, w: u64) Error!void {
        const sh: u6 = @truncate(pos);
        const at = pos - sh;
        try p.aligned(at, w << sh);
        if (sh == 0) return;
        const high = w >> @intCast(64 - @as(u7, sh));
        if (high != 0) try p.aligned(at + 64, high);
    }

    fn aligned(p: *Placer, at: u64, w: u64) Error!void {
        if (w == 0) return;
        try p.goTo(at >> 11);
        p.buf[@intCast((at >> 6) & 31)] |= w;
        p.dirty = true;
    }

    fn finish(p: *Placer) Error!void {
        try p.flushWindow();
        try p.b.finish();
    }
};

/// Number of windows in the universe: 2^53.  Window indices fit a u64
/// with room to spare, so window arithmetic never wraps.
const window_count: u64 = 1 << 53;

/// What a source holds over a span of windows starting at the window
/// asked about: nothing, all ones, or one window of mixed bits.
const SegKind = enum { zero, ones, bits };
const Seg = struct {
    kind: SegKind,
    /// Exclusive end window of the span; win + 1 for `bits`.
    end: u64,
};

/// The set operation a merge applies, word by word.
pub const Op = enum {
    @"and",
    @"or",
    andnot,
    xor,

    fn word(op: Op, a: u64, b: u64) u64 {
        return switch (op) {
            .@"and" => a & b,
            .@"or" => a | b,
            .andnot => a & ~b,
            .xor => a ^ b,
        };
    }

    fn bit(op: Op, a: bool, b: bool) bool {
        return op.word(@intFromBool(a), @intFromBool(b)) != 0;
    }
};

/// Reads a map window by window in ascending order.
const MapCursor = struct {
    m: *const SparseMap,
    i: usize,
    tmp: [2]u64 = undefined,

    fn init(m: *const SparseMap, win: u64) MapCursor {
        var c: MapCursor = .{ .m = m, .i = 0 };
        if (m.findEntry(win << 11)) |i| c.i = i;
        return c;
    }

    /// The span of windows starting at `win`; `win` must not decrease
    /// between calls.
    fn seg(c: *MapCursor, win: u64) Seg {
        const starts = c.m.entries.items(.start);
        const descs = c.m.entries.items(.desc);
        const auxs = c.m.entries.items(.aux);
        while (c.i < starts.len and lastWindowOf(starts[c.i], descs[c.i], auxs[c.i]) < win) c.i += 1;
        if (c.i == starts.len) return .{ .kind = .zero, .end = window_count };
        const sw = starts[c.i] >> 11;
        if (sw > win) return .{ .kind = .zero, .end = sw };
        if (descs[c.i] == run_tag) {
            const full = sw + auxs[c.i] / window_bits;
            if (win < full) return .{ .kind = .ones, .end = full };
        }
        return .{ .kind = .bits, .end = win + 1 };
    }

    /// Window `win`, which `seg` just reported as `bits`, as a descriptor
    /// view.  The view may point into `c`, so it is valid until the next
    /// call.
    fn window(c: *MapCursor, win: u64) DescView {
        const e = c.m.entryAt(c.i);
        if (!e.isRun()) return .{ .desc = e.desc, .mixed = c.m.mixedWords(e) };
        // The partial last window of a run: bits [0, n), 0 < n < 2048.
        const n = e.aux - ((win << 11) - e.start);
        return rangeView(0, @intCast(n), &c.tmp);
    }
};

fn lastWindowOf(start: u64, desc: u64, aux: u64) u64 {
    if (desc == run_tag) return (start + (aux - 1)) >> 11;
    return start >> 11;
}

/// The half-open range [lo, hi) as a merge source; lo < hi <= maxInt(u64).
const RangeSource = struct {
    lo: u64,
    hi: u64,
    tmp: [2]u64 = undefined,

    fn seg(r: *RangeSource, win: u64) Seg {
        const first = r.lo >> 11;
        const last = (r.hi - 1) >> 11;
        if (win < first) return .{ .kind = .zero, .end = first };
        if (win > last) return .{ .kind = .zero, .end = window_count };
        const full_lo = first + @intFromBool(r.lo % window_bits != 0);
        const full_hi = r.hi >> 11;
        if (win >= full_lo and win < full_hi) return .{ .kind = .ones, .end = full_hi };
        return .{ .kind = .bits, .end = win + 1 };
    }

    fn window(r: *RangeSource, win: u64) DescView {
        const base = win << 11;
        const a: usize = @intCast(@max(r.lo, base) - base);
        const b: usize = @intCast(@min(r.hi - base, window_bits));
        return rangeView(a, b, &r.tmp);
    }
};

/// One window as a bitmap descriptor plus its mixed words in slot order,
/// the form entries keep in the pool.  Merges work on views, so a window
/// is never expanded to 32 words.
const DescView = struct {
    desc: u64,
    mixed: []const u64,

    /// Word `slot` (given as its flag bit 2 * slot + 1); `mm` is
    /// mixedMask(desc).
    fn word(v: DescView, mm: u64, flag_bit: u6) u64 {
        const m = @as(u64, 1) << flag_bit;
        if (mm & m != 0) return v.mixed[@popCount(mm & (m - 1))];
        return if (v.desc & m != 0) std.math.maxInt(u64) else 0;
    }
};

const all_ones_desc: u64 = std.math.maxInt(u64);

/// The view of a window holding bits [a, b), a < b <= 2048, with its at
/// most two mixed words in `tmp`.
fn rangeView(a: usize, b: usize, tmp: *[2]u64) DescView {
    var desc: u64 = 0;
    var n: usize = 0;
    var s = a / 64;
    while (s * 64 < b) : (s += 1) {
        const lo: u7 = @intCast(@max(a, s * 64) - s * 64);
        const hi: u7 = @intCast(@min(b, s * 64 + 64) - s * 64);
        const w = maskBits(lo, hi);
        const f = flagOf(w);
        desc |= f << @intCast(s * 2);
        if (f == 0b10) {
            tmp[n] = w;
            n += 1;
        }
    }
    return .{ .desc = desc, .mixed = tmp[0..n] };
}

/// Bits [lo, hi) of a word, lo < hi <= 64.
fn maskBits(lo: u7, hi: u7) u64 {
    const top: u64 = if (hi == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(hi)) - 1;
    return top & (@as(u64, std.math.maxInt(u64)) << @intCast(lo));
}

/// The view a source reports for `win`.
fn sourceView(src: anytype, s: Seg, win: u64) DescView {
    return switch (s.kind) {
        .zero => .{ .desc = 0, .mixed = &.{} },
        .ones => .{ .desc = all_ones_desc, .mixed = &.{} },
        .bits => src.window(win),
    };
}

/// The flag bits (2 * slot + 1) of the slots where `op` can give a
/// non-zero word, among the slots where x or y is mixed.
fn activeSlots(op: Op, x: u64, y: u64) u64 {
    const mixed = mixedMask(x) | mixedMask(y);
    return mixed & switch (op) {
        .@"and" => x & y,
        .andnot => x,
        .@"or", .xor => hi_bits,
    };
}

/// The slots, as flag bits, where neither side is mixed and `op` of the
/// two constant words is all ones.
fn constOnes(op: Op, x: u64, y: u64) u64 {
    const ones_x = x & hi_bits & (x << 1);
    const ones_y = y & hi_bits & (y << 1);
    return op.word(ones_x, ones_y) & hi_bits & ~(mixedMask(x) | mixedMask(y));
}

/// `x op y` as a view whose mixed words go to `buf`.  Slots where neither
/// side is mixed combine their flags only; the rest combine words.
fn combineViews(op: Op, x: DescView, y: DescView, buf: *[window_words]u64) DescView {
    const ones = constOnes(op, x.desc, y.desc);
    var desc = ones | (ones >> 1);
    const mx = mixedMask(x.desc);
    const my = mixedMask(y.desc);
    var todo = activeSlots(op, x.desc, y.desc);
    var n: usize = 0;
    while (todo != 0) {
        const fb: u6 = @intCast(@ctz(todo));
        todo &= todo - 1;
        const w = op.word(x.word(mx, fb), y.word(my, fb));
        const f = flagOf(w);
        desc |= f << (fb - 1);
        if (f == 0b10) {
            buf[n] = w;
            n += 1;
        }
    }
    return .{ .desc = desc, .mixed = buf[0..n] };
}

/// The number of bits set in `x op y`, without building it.
fn countViews(op: Op, x: DescView, y: DescView) u64 {
    var n: u64 = @as(u64, @popCount(constOnes(op, x.desc, y.desc))) * 64;
    const mx = mixedMask(x.desc);
    const my = mixedMask(y.desc);
    var todo = activeSlots(op, x.desc, y.desc);
    while (todo != 0) {
        const fb: u6 = @intCast(@ctz(todo));
        todo &= todo - 1;
        n += @popCount(op.word(x.word(mx, fb), y.word(my, fb)));
    }
    return n;
}

/// Feed `a op b` over windows [win_lo, win_hi) to `sink` (a Builder or a
/// Counter).  Spans where neither side has mixed bits cost O(1) however
/// many windows they cover.
fn merge(sink: anytype, a: anytype, b: anytype, op: Op, win_lo: u64, win_hi: u64) !void {
    var win = win_lo;
    while (win < win_hi and !sink.done()) {
        const sa = a.seg(win);
        const sb = b.seg(win);
        // Spans where the result is empty whatever the other side holds.
        const a_kills = sa.kind == .zero and (op == .@"and" or op == .andnot);
        const b_kills = (sb.kind == .zero and op == .@"and") or (sb.kind == .ones and op == .andnot);
        if (a_kills or b_kills) {
            var end = win_hi;
            if (a_kills) end = @min(end, sa.end);
            if (b_kills) end = @min(end, sb.end);
            if (a_kills and b_kills) end = @min(win_hi, @max(sa.end, sb.end));
            win = end;
            continue;
        }
        if (sa.kind != .bits and sb.kind != .bits) {
            const end = @min(sa.end, sb.end, win_hi);
            if (op.bit(sa.kind == .ones, sb.kind == .ones)) {
                try sink.pushRun(win << 11, (end - win) << 11);
            }
            win = end;
            continue;
        }
        try sink.pushViews(win << 11, op, sourceView(a, sa, win), sourceView(b, sb, win));
        win += 1;
    }
}

/// A merge sink that only counts the members it is given.
const Counter = struct {
    count: u64 = 0,
    /// Stop as soon as one member is seen (for intersects/isSubset).
    any: bool = false,

    fn done(c: *const Counter) bool {
        return c.any and c.count > 0;
    }

    fn pushRun(c: *Counter, start: u64, len: u64) error{}!void {
        _ = start;
        c.count += len;
    }

    fn pushViews(c: *Counter, start: u64, op: Op, x: DescView, y: DescView) error{}!void {
        _ = start;
        c.count += countViews(op, x, y);
    }
};

/// Errors of `SparseMap.deserialize`.
pub const DecodeError = error{
    /// Shorter than the 16-byte header plus the 8-byte body header.
    TooShort,
    /// The magic does not read as "sm10" in the byte order the flags claim.
    BadMagic,
    /// The version byte is not 2.
    UnsupportedVersion,
    /// The body is malformed: truncated, trailing bytes, chunks out of
    /// order, overlapping or unaligned, a run longer than its capacity, a
    /// chunk past the end of the universe, or bit maxInt(u64) set.
    Corrupt,
    OutOfMemory,
};

/// Wire format v2 constants and word-level reading and writing.
const wire = struct {
    const header_len = 16;
    /// "sm10" as a u32.
    const magic: u64 = 0x3031_6d73;
    const version: u8 = 2;
    const flag_le: u8 = 0x01;
    const small_flag: u64 = 1 << 63;
    const small_max_words = 64;
    const rle_mask: u64 = 0xC000_0000_0000_0000;
    const rle_field: u64 = 0x7FFF_FFFF;
    /// The C 5.9 writer splits runs into RLE chunks of at most this many
    /// bits: the largest multiple of 2048 below 2^31.
    const rle_split: u64 = 0x7FFF_F800;

    const Writer = struct {
        buf: []u8,
        pos: usize = 0,

        fn word(w: *Writer, x: u64) void {
            std.mem.writeInt(u64, w.buf[w.pos..][0..8], x, .little);
            w.pos += 8;
        }
    };

    const Reader = struct {
        body: []const u8,
        endian: std.builtin.Endian,
        pos: usize = 0,

        fn word(r: *Reader) ?u64 {
            if (r.body.len - r.pos < 8) return null;
            const x = std.mem.readInt(u64, r.body[r.pos..][0..8], r.endian);
            r.pos += 8;
            return x;
        }
    };
};

/// Decode a small-set body: `head` holds the word count in its low 32 bits
/// (bits 32..62 are ignored, as in C), then that many bitmap words from
/// bit 0 with a non-zero last word.
fn decodeSmall(b: *Builder, r: *wire.Reader, head: u64) DecodeError!void {
    const n = head & 0xFFFF_FFFF;
    if (n > wire.small_max_words) return error.Corrupt;
    if (r.body.len - r.pos != n * 8) return error.Corrupt;
    var words: [wire.small_max_words]u64 = @splat(0);
    for (words[0..@intCast(n)]) |*w| w.* = r.word().?;
    if (n > 0 and words[@intCast(n - 1)] == 0) return error.Corrupt;
    // The words span up to wire.small_max_words / window_words windows;
    // pushWindow drops an empty one.
    var at: usize = 0;
    while (at < n) : (at += window_words) {
        var win: Window = @splat(0);
        const end = @min(@as(usize, @intCast(n)), at + window_words);
        @memcpy(win[0 .. end - at], words[at..end]);
        try b.pushWindow(@as(u64, at) * 64, &win);
    }
}

/// Decode `count` chunks with the C sm_validate rules.
fn decodeChunks(b: *Builder, r: *wire.Reader, count: u64) DecodeError!void {
    // Exclusive end of the previous chunk's span; null before the first
    // chunk, and top = true once a span reached 2^64.
    var prev_end: ?u64 = null;
    var top = false;
    var left = count;
    while (left > 0) : (left -= 1) {
        const start = r.word() orelse return error.Corrupt;
        const desc = r.word() orelse return error.Corrupt;
        const is_rle = desc & wire.rle_mask == run_tag;
        var mixed: [window_words]u64 = undefined;
        const nmixed: usize = if (is_rle) 0 else @intCast(mixedCount(desc));
        for (mixed[0..nmixed]) |*m| m.* = r.word() orelse return error.Corrupt;
        // An empty chunk is dropped before validation, as C does.
        const len = desc & wire.rle_field;
        if (is_rle and len == 0) continue;
        if (!is_rle and desc & hi_bits == 0) continue;

        if (start % window_bits != 0) return error.Corrupt;
        var cap: u64 = undefined;
        if (is_rle) {
            cap = (desc >> 31) & wire.rle_field;
            if (len > cap) return error.Corrupt;
        } else {
            const none: u64 = @popCount(desc & lo_bits & ~(desc >> 1));
            cap = window_bits - 64 * none;
            const highest: u64 = (63 - @clz(desc & hi_bits)) / 2;
            if ((highest + 1) * 64 > cap) return error.Corrupt;
        }
        // [start, start + cap) must end at or before 2^64.
        const end = start +% cap;
        const reaches_top = end == 0;
        if (!reaches_top and end < start) return error.Corrupt;
        if (prev_end) |p| if (top or start < p) return error.Corrupt;
        prev_end = end;
        top = reaches_top;

        if (is_rle) {
            if (reaches_top and len == cap) return error.Corrupt;
            try b.pushRun(start, len);
        } else {
            var w: Window = undefined;
            expandDesc(desc & ~(lo_bits & ~(desc >> 1)), mixed[0..nmixed], &w);
            if (start == top_window and w[31] >> 63 != 0) return error.Corrupt;
            try b.pushWindow(start, &w);
        }
    }
}

/// A compressed set of u64 values in [0, 2^64 - 1).
///
/// Not thread-safe: concurrent reads of an unmodified map are safe, any
/// mutation needs exclusive access.  The map owns its memory and must be
/// released with `deinit` using the allocator given to `init`.
pub const SparseMap = struct {
    gpa: Allocator,
    entries: std.MultiArrayList(Entry) = .empty,
    /// The mixed words of every bitmap entry.  An entry's words are
    /// contiguous and in slot order, but entries need not be in pool
    /// order: an entry that grows moves its words to the end, leaving
    /// `garbage` words that no entry uses until the next compaction.
    words: std.ArrayList(u64) = .empty,
    /// The rank directory: members in all entries before each block of
    /// `block_len` entries.
    blocks: std.ArrayList(u64) = .empty,
    garbage: usize = 0,
    total: u64 = 0,

    /// Entries per rank-directory block.  A point mutation updates at
    /// most block_len local counts plus entries / block_len block counts.
    const block_len = 256;

    fn blockCount(n: usize) usize {
        return (n + block_len - 1) / block_len;
    }

    /// Members in the entries before entry `i`; cumAt(len) is the
    /// cardinality.  O(1).
    fn cumAt(self: *const SparseMap, i: usize) u64 {
        if (i == self.entries.len) return self.total;
        return self.blocks.items[i / block_len] + self.entries.items(.cum)[i];
    }

    /// Record that entry `i` gained (up) or lost one member.
    fn bumpCard(self: *SparseMap, i: usize, up: bool) void {
        const delta: u64 = if (up) 1 else std.math.maxInt(u64);
        const cum = self.entries.items(.cum);
        const block_end = @min(cum.len, (i / block_len + 1) * block_len);
        for (cum[i + 1 .. block_end]) |*c| c.* +%= delta;
        for (self.blocks.items[i / block_len + 1 ..]) |*b| b.* +%= delta;
        self.total +%= delta;
    }

    /// Rebuild the directory for entries from `from` on, whose `cum`
    /// fields hold absolute counts; earlier entries must be unchanged.
    /// The caller has reserved blockCount(len) blocks.
    fn rebuildDirectory(self: *SparseMap, from: usize) void {
        const n = self.entries.len;
        self.blocks.items.len = blockCount(n);
        const cum = self.entries.items(.cum);
        for (from..n) |j| {
            const k = j / block_len;
            if (j % block_len == 0) self.blocks.items[k] = cum[j];
            cum[j] -= self.blocks.items[k];
        }
    }

    /// Repack the pool in entry order when more than a quarter of it is
    /// garbage, so relocations cost O(1) amortized and the pool stays
    /// within 4/3 of the live words.  Allocates the new pool first, so
    /// OutOfMemory changes nothing.
    fn maybeCompact(self: *SparseMap) Error!void {
        if (self.garbage <= 64 or self.garbage * 4 <= self.words.items.len) return;
        const fresh = try packPool(self.gpa, &self.entries, self.words.items, self.words.items.len - self.garbage);
        self.words.deinit(self.gpa);
        self.words = fresh;
        self.garbage = 0;
    }

    /// Create an empty map that allocates from `gpa`.  Does not allocate.
    pub fn init(gpa: Allocator) SparseMap {
        return .{ .gpa = gpa };
    }

    /// Release all memory.  The map must not be used afterwards.
    pub fn deinit(self: *SparseMap) void {
        self.entries.deinit(self.gpa);
        self.words.deinit(self.gpa);
        self.blocks.deinit(self.gpa);
        self.* = undefined;
    }

    /// Remove every member, keeping the allocated capacity.
    pub fn clear(self: *SparseMap) void {
        self.entries.clearRetainingCapacity();
        self.words.clearRetainingCapacity();
        self.blocks.clearRetainingCapacity();
        self.garbage = 0;
        self.total = 0;
    }

    /// True when the map has no members.  O(1).
    pub fn isEmpty(self: *const SparseMap) bool {
        return self.total == 0;
    }

    /// The number of members.  O(1).
    pub fn cardinality(self: *const SparseMap) u64 {
        return self.total;
    }

    fn entryAt(self: *const SparseMap, i: usize) Entry {
        return self.entries.get(i);
    }

    /// Index of the last entry whose start is <= x, or null when every
    /// entry starts above x.  O(log entries).
    fn findEntry(self: *const SparseMap, x: u64) ?usize {
        const starts = self.entries.items(.start);
        var lo: usize = 0;
        var hi: usize = starts.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (starts[mid] <= x) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) null else lo - 1;
    }

    /// The mixed words of bitmap entry `e`, in slot order.
    fn mixedWords(self: *const SparseMap, e: Entry) []const u64 {
        const n: usize = @intCast(mixedCount(e.desc));
        const off: usize = @intCast(e.aux);
        return self.words.items[off..][0..n];
    }

    /// Word `slot` of bitmap entry `e`.
    fn slotWord(self: *const SparseMap, e: Entry, slot: u6) u64 {
        return switch (slotFlag(e.desc, slot)) {
            0b11 => std.math.maxInt(u64),
            0b10 => blk: {
                const below = mixedMask(e.desc) & ((@as(u64, 1) << (@as(u6, slot) * 2)) -% 1);
                const pos: usize = @intCast(e.aux + @popCount(below));
                break :blk self.words.items[pos];
            },
            else => 0,
        };
    }

    /// True when `x` is a member.  O(log entries).
    pub fn contains(self: *const SparseMap, x: u64) bool {
        const i = self.findEntry(x) orelse return false;
        const e = self.entryAt(i);
        const rel = x - e.start;
        if (e.isRun()) return rel < e.aux;
        if (rel >= window_bits) return false;
        const word = self.slotWord(e, @intCast(rel >> 6));
        return (word >> @intCast(rel & 63)) & 1 != 0;
    }

    /// Add `x`.  Returns true when it was not already a member.
    /// Errors: OutOfRange for maxInt(u64), which is never a member (the
    /// map is unchanged); OutOfMemory (the map is unchanged).  When x's
    /// window already holds a bitmap that stays one, O(log entries +
    /// entries / 256 + 256) plus amortized O(1) pool work; otherwise (a
    /// new window, a run, a window that becomes a run) O(entries).
    pub fn add(self: *SparseMap, x: u64) AddError!bool {
        if (x > max_member) return error.OutOfRange;
        if (self.contains(x)) return false;
        try self.setBit(x, true);
        return true;
    }

    /// Remove `x`.  Returns true when it was a member.  Can allocate (to
    /// split a run, or to give a bitmap one more mixed word); on
    /// OutOfMemory the map is unchanged.  Cost as for `add`.
    pub fn remove(self: *SparseMap, x: u64) Error!bool {
        if (!self.contains(x)) return false;
        try self.setBit(x, false);
        return true;
    }

    /// Flip bit `x` to `value`; the caller has checked it differs.
    fn setBit(self: *SparseMap, x: u64, value: bool) Error!void {
        if (try self.setBitInPlace(x, value)) return;
        if (value and try self.insertBitWindow(x)) return;
        var r: RangeSource = .{ .lo = x, .hi = x + 1 };
        try self.rewrite(&r, if (value) .@"or" else .andnot, x >> 11, (x >> 11) + 1);
    }

    /// Flip bit `x` (the caller has checked it is not `value`) inside its
    /// bitmap entry when the window stays a mixed bitmap: the descriptor
    /// changes, and the entry's mixed words are rewritten in place or, if
    /// it needs one more, moved to the end of the pool.  Returns false,
    /// having changed nothing, when the general path is needed.
    fn setBitInPlace(self: *SparseMap, x: u64, value: bool) Error!bool {
        const i = self.findEntry(x) orelse return false;
        const desc = self.entries.items(.desc)[i];
        const rel = x - self.entries.items(.start)[i];
        if (desc == run_tag or rel >= window_bits) return false;

        // The new window as a descriptor plus mixed words.
        const s: u6 = @intCast(rel >> 6);
        const fb: u6 = s * 2 + 1;
        const mm = mixedMask(desc);
        const n_old: usize = @popCount(mm);
        const aux: usize = @intCast(self.entries.items(.aux)[i]);
        const old = self.words.items[aux..][0..n_old];
        const at: usize = @popCount(mm & ((@as(u64, 1) << fb) - 1));
        const was_mixed: usize = @intCast((mm >> fb) & 1);
        const view: DescView = .{ .desc = desc, .mixed = old };
        const w = view.word(mm, fb) ^ (@as(u64, 1) << @intCast(rel & 63));
        const f = flagOf(w);
        const new_desc = (desc & ~(@as(u64, 3) << (fb - 1))) | (f << (fb - 1));
        var buf: [window_words]u64 = undefined;
        @memcpy(buf[0..at], old[0..at]);
        var n = at;
        if (f == 0b10) {
            buf[n] = w;
            n += 1;
        }
        const rest = old[at + was_mixed ..];
        @memcpy(buf[n..][0..rest.len], rest);
        n += rest.len;
        if (classify(new_desc, buf[0..n]) != .mixed) return false;

        // Commit: reserve first, so OutOfMemory changes nothing.
        try self.maybeCompact();
        var off: usize = @intCast(self.entries.items(.aux)[i]);
        if (n > n_old and off + n_old != self.words.items.len) {
            try self.words.ensureUnusedCapacity(self.gpa, n);
            self.garbage += n_old;
            off = self.words.items.len;
            self.words.items.len += n;
            self.entries.items(.aux)[i] = off;
        } else if (n > n_old) {
            // The entry's words end the pool: grow them where they are.
            try self.words.ensureUnusedCapacity(self.gpa, n - n_old);
            self.words.items.len += n - n_old;
        } else {
            self.garbage += n_old - n;
        }
        @memcpy(self.words.items[off..][0..n], buf[0..n]);
        self.entries.items(.desc)[i] = new_desc;
        self.bumpCard(i, value);
        return true;
    }

    /// Add `x` as a new bitmap entry when its window has no entry and x is
    /// not the window's first bit (a lone first bit is a run of one, which
    /// may merge with a run before it).  One move of the later entries
    /// and one pass over their directory counts; no builder.  Returns
    /// false, having changed nothing, when the general path is needed.
    fn insertBitWindow(self: *SparseMap, x: u64) Error!bool {
        const rel = x % window_bits;
        if (rel == 0) return false;
        const wstart = x - rel;
        var k: usize = 0;
        if (self.findEntry(x)) |i| {
            if (self.entryAt(i).lastWindow() >= wstart >> 11) return false;
            k = i + 1;
        }
        try self.maybeCompact();
        const n = self.entries.len;
        try self.entries.ensureTotalCapacity(self.gpa, n + 1);
        try self.blocks.ensureTotalCapacity(self.gpa, blockCount(n + 1));
        try self.words.ensureUnusedCapacity(self.gpa, 1);

        // Later entries move up one; their counts become absolute (one
        // more member below them) for rebuildDirectory.
        const before = self.cumAt(k);
        self.entries.len = n + 1;
        var sl = self.entries.slice();
        inline for (.{ .start, .desc, .aux }) |fld| {
            const items = sl.items(fld);
            std.mem.copyBackwards(u64, items[k + 1 ..][0 .. n - k], items[k..][0 .. n - k]);
        }
        const cum = sl.items(.cum);
        var j = n;
        while (j > k) : (j -= 1) cum[j] = cum[j - 1] + self.blocks.items[(j - 1) / block_len] + 1;
        const s: u6 = @intCast(rel >> 6);
        sl.set(k, .{
            .start = wstart,
            .desc = @as(u64, 0b10) << (s * 2),
            .aux = self.words.items.len,
            .cum = before,
        });
        self.words.appendAssumeCapacity(@as(u64, 1) << @intCast(rel & 63));
        self.total += 1;
        self.rebuildDirectory(k);
        return true;
    }

    /// Set every bit in [lo, hi).  The range is half open and hi is at
    /// most maxInt(u64), so it never includes the non-member maxInt(u64).
    /// lo >= hi is a no-op.  O(log entries + entries touched + output),
    /// however wide the range: a 2^43-bit range is one run entry.  On
    /// OutOfMemory the map is unchanged.
    pub fn addRange(self: *SparseMap, lo: u64, hi: u64) Error!void {
        try self.applyRange(lo, hi, .@"or");
    }

    /// Clear every bit in [lo, hi).  lo >= hi is a no-op.  Same cost and
    /// failure contract as `addRange`.
    pub fn removeRange(self: *SparseMap, lo: u64, hi: u64) Error!void {
        try self.applyRange(lo, hi, .andnot);
    }

    /// Complement every bit in [lo, hi): members leave, non-members join.
    /// lo >= hi is a no-op.  Same cost and failure contract as `addRange`.
    pub fn flipRange(self: *SparseMap, lo: u64, hi: u64) Error!void {
        try self.applyRange(lo, hi, .xor);
    }

    fn applyRange(self: *SparseMap, lo: u64, hi: u64, op: Op) Error!void {
        if (lo >= hi) return;
        var r: RangeSource = .{ .lo = lo, .hi = hi };
        try self.rewrite(&r, op, lo >> 11, ((hi - 1) >> 11) + 1);
    }

    /// Replace the map over windows [win_lo, win_hi) with `self op src`,
    /// where `src` holds nothing outside that span, re-canonicalizing the
    /// touched entries together with one neighbour on each side.  On
    /// OutOfMemory the map is unchanged.
    fn rewrite(self: *SparseMap, src: anytype, op: Op, win_lo: u64, win_hi: u64) Error!void {
        const n = self.entries.len;
        const starts = self.entries.items(.start);
        // First entry reaching win_lo, and first entry starting at or
        // after win_hi.
        var k_lo: usize = 0;
        if (self.findEntry(win_lo << 11)) |i| {
            k_lo = if (self.entryAt(i).lastWindow() >= win_lo) i else i + 1;
        }
        var k_hi = k_lo;
        while (k_hi < n and (starts[k_hi] >> 11) < win_hi) k_hi += 1;
        const lo = if (k_lo > 0) k_lo - 1 else 0;
        const hi = @min(n, k_hi + 1);
        var span_lo = win_lo;
        var span_hi = win_hi;
        if (lo < hi) {
            span_lo = @min(span_lo, starts[lo] >> 11);
            span_hi = @max(span_hi, self.entryAt(hi - 1).lastWindow() + 1);
        }

        var b: Builder = .{ .gpa = self.gpa };
        defer b.deinit();
        var mc = MapCursor.init(self, span_lo);
        try merge(&b, &mc, src, op, span_lo, span_hi);
        try b.finish();
        try self.splice(lo, hi, &b);
    }

    /// Feed an existing canonical entry to a builder.
    fn pushEntry(self: *const SparseMap, b: *Builder, e: Entry) Error!void {
        if (e.isRun()) return b.pushRun(e.start, e.aux);
        try b.pushDesc(e.start, e.desc, self.mixedWords(e));
    }

    /// Replace entries [lo, hi) with the builder's output.  The new
    /// entries' words go to the end of the pool and the old ones become
    /// garbage, so later entries keep their word offsets; the rank
    /// directory is rebuilt from `lo`.  Reserves all memory first, so
    /// OutOfMemory changes nothing.  O(entries from lo + output).
    fn splice(self: *SparseMap, lo: usize, hi: usize, b: *const Builder) Error!void {
        try self.maybeCompact();
        const old_n = self.entries.len;
        const new_n = old_n - (hi - lo) + b.entries.items.len;
        try self.entries.ensureTotalCapacity(self.gpa, new_n);
        try self.blocks.ensureTotalCapacity(self.gpa, blockCount(new_n));
        try self.words.ensureUnusedCapacity(self.gpa, b.words.items.len);

        const cum_lo = self.cumAt(lo);
        const card_delta = b.card -% (self.cumAt(hi) - cum_lo);
        for (self.entries.items(.desc)[lo..hi]) |d| {
            if (d != run_tag) self.garbage += @intCast(mixedCount(d));
        }
        // Tail counts become absolute, for rebuildDirectory.
        const cum = self.entries.items(.cum);
        for (hi..old_n) |j| cum[j] = cum[j] +% self.blocks.items[j / block_len] +% card_delta;
        const w_base = self.words.items.len;
        self.words.appendSliceAssumeCapacity(b.words.items);

        // Move the tail, then write the new entries.
        const tail = old_n - hi;
        const dst = lo + b.entries.items.len;
        if (new_n > old_n) {
            self.entries.len = new_n;
            const sl = self.entries.slice();
            inline for (.{ .start, .desc, .aux, .cum }) |fld| {
                const items = sl.items(fld);
                std.mem.copyBackwards(u64, items[dst..][0..tail], items[hi..][0..tail]);
            }
        } else if (new_n < old_n) {
            const sl = self.entries.slice();
            inline for (.{ .start, .desc, .aux, .cum }) |fld| {
                const items = sl.items(fld);
                std.mem.copyForwards(u64, items[dst..][0..tail], items[hi..][0..tail]);
            }
            self.entries.len = new_n;
        }
        var sl = self.entries.slice();
        for (b.entries.items, lo..) |e, j| {
            var ne = e;
            if (!ne.isRun()) ne.aux += w_base;
            ne.cum += cum_lo;
            sl.set(j, ne);
        }
        self.total +%= card_delta;
        self.rebuildDirectory(lo);
    }

    /// Members held by entry `i`.
    fn entryCard(self: *const SparseMap, i: usize) u64 {
        return self.cumAt(i + 1) - self.cumAt(i);
    }

    /// Members of bitmap entry `e` at window positions below `rel`.
    fn windowRank(self: *const SparseMap, e: Entry, rel: u64) u64 {
        assert(rel < window_bits);
        const slot: u6 = @intCast(rel >> 6);
        const below = (@as(u64, 1) << (slot * 2)) -% 1;
        var n = onesCount(e.desc & below) * 64;
        const first: usize = @intCast(e.aux);
        const m: usize = @popCount(mixedMask(e.desc) & below);
        for (self.words.items[first..][0..m]) |w| n += @popCount(w);
        const bit: u6 = @intCast(rel & 63);
        if (bit != 0) n += @popCount(self.slotWord(e, slot) & ((@as(u64, 1) << bit) - 1));
        return n;
    }

    /// The number of members strictly below `x` (rank1 of the succinct
    /// structure literature).  rank(0) is 0 and rank(maxInt(u64)) is the
    /// cardinality.  O(log entries).
    pub fn rank(self: *const SparseMap, x: u64) u64 {
        const i = self.findEntry(x) orelse return 0;
        const e = self.entryAt(i);
        const rel = x - e.start;
        const before = self.cumAt(i);
        if (e.isRun()) return before + @min(rel, e.aux);
        if (rel >= window_bits) return self.cumAt(i + 1);
        return before + self.windowRank(e, rel);
    }

    /// The number of positions in the inclusive range [lo, hi] whose
    /// membership equals `value`, like the C sm_rank.  lo > hi gives 0.
    /// The unset count includes position maxInt(u64), which is never a
    /// member; the width of [0, maxInt(u64)] saturates at maxInt(u64).
    /// O(log entries).
    pub fn rankRange(self: *const SparseMap, lo: u64, hi: u64, value: bool) u64 {
        if (lo > hi) return 0;
        const upto = if (hi == std.math.maxInt(u64)) self.total else self.rank(hi + 1);
        const set = upto - self.rank(lo);
        if (value) return set;
        return ((hi - lo) +| 1) - set;
    }

    /// Fill `out[i]` with `rank(xs[i])`.  `xs` need not be sorted.
    /// Asserts out.len >= xs.len.  O(xs.len * log entries).
    pub fn rankMany(self: *const SparseMap, xs: []const u64, out: []u64) void {
        assert(out.len >= xs.len);
        for (xs, out[0..xs.len]) |x, *o| o.* = self.rank(x);
    }

    /// The `n`-th (0-based) position whose membership equals `value`, or
    /// null when there are not n + 1 such positions in [0, 2^64 - 1).  For
    /// value false this counts the non-members before, between, inside and
    /// after the entries, like the C 5.9 sm_select, so select(n, false) is
    /// defined for every n < 2^64 - 1 - cardinality.  O(log entries).
    pub fn select(self: *const SparseMap, n: u64, value: bool) ?u64 {
        if (value) return self.select1(n);
        return self.select0(n);
    }

    fn select1(self: *const SparseMap, n: u64) ?u64 {
        if (n >= self.total) return null;
        // Last entry whose prefix count is <= n.
        var lo: usize = 0;
        var hi: usize = self.entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.cumAt(mid) <= n) lo = mid + 1 else hi = mid;
        }
        const e = self.entryAt(lo - 1);
        const k = n - self.cumAt(lo - 1);
        if (e.isRun()) return e.start + k;
        return e.start + self.windowSelect(e, k, true);
    }

    fn select0(self: *const SparseMap, n: u64) ?u64 {
        const starts = self.entries.items(.start);
        // Last entry with at most n non-members before its start; the
        // count start - cumAt never decreases from one entry to the next.
        var lo: usize = 0;
        var hi: usize = starts.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (starts[mid] - self.cumAt(mid) <= n) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return if (n <= max_member) n else null;
        const i = lo - 1;
        const e = self.entryAt(i);
        const before = self.cumAt(i);
        const card = self.entryCard(i);
        const k = n - (e.start - before);
        if (!e.isRun() and k < window_bits - card) {
            const x = e.start + self.windowSelect(e, k, false);
            return if (x <= max_member) x else null;
        }
        // Past the entry: n non-members and every member up to here lie
        // below the answer.
        const x = std.math.add(u64, n, before + card) catch return null;
        return if (x <= max_member) x else null;
    }

    /// Window position of the `k`-th bit equal to `value` in bitmap entry
    /// `e`; the caller guarantees it exists.
    fn windowSelect(self: *const SparseMap, e: Entry, k: u64, value: bool) u64 {
        var left = k;
        var pool: usize = @intCast(e.aux);
        for (0..window_words) |s| {
            const flag = slotFlag(e.desc, @intCast(s));
            var w: u64 = switch (flag) {
                0b11 => std.math.maxInt(u64),
                0b10 => blk: {
                    pool += 1;
                    break :blk self.words.items[pool - 1];
                },
                else => 0,
            };
            if (!value) w = ~w;
            const c: u64 = @popCount(w);
            if (left < c) return s * 64 + selectInWord(w, left);
            left -= c;
        }
        unreachable; // The caller checked the count.
    }

    /// Fill `out[i]` with `select(ks[i], true)`.  `ks` need not be sorted.
    /// Asserts out.len >= ks.len.  O(ks.len * log entries).
    pub fn selectMany(self: *const SparseMap, ks: []const u64, out: []?u64) void {
        assert(out.len >= ks.len);
        for (ks, out[0..ks.len]) |k, *o| o.* = self.select1(k);
    }

    /// The smallest member, or null for the empty map.  O(1).
    pub fn minimum(self: *const SparseMap) ?u64 {
        if (self.entries.len == 0) return null;
        return self.entryMin(self.entryAt(0));
    }

    /// The largest member, or null for the empty map.  O(1).
    pub fn maximum(self: *const SparseMap) ?u64 {
        if (self.entries.len == 0) return null;
        return self.entryMax(self.entryAt(self.entries.len - 1));
    }

    fn entryMin(self: *const SparseMap, e: Entry) u64 {
        if (e.isRun()) return e.start;
        const s: u6 = @intCast(@ctz(e.desc) / 2);
        return e.start + @as(u64, s) * 64 + @ctz(self.slotWord(e, s));
    }

    fn entryMax(self: *const SparseMap, e: Entry) u64 {
        if (e.isRun()) return e.start + (e.aux - 1);
        const s: u6 = @intCast((63 - @clz(e.desc)) / 2);
        return e.start + @as(u64, s) * 64 + (63 - @clz(self.slotWord(e, s)));
    }

    /// The smallest member >= `x`, or null.  Note that the C sm_next_member
    /// is exclusive: sm_next_member(m, p) is nextMember(p + 1).
    /// O(log entries).
    pub fn nextMember(self: *const SparseMap, x: u64) ?u64 {
        var next: usize = 0;
        if (self.findEntry(x)) |i| {
            const e = self.entryAt(i);
            const rel = x - e.start;
            if (e.isRun()) {
                if (rel < e.aux) return x;
            } else if (rel < window_bits) {
                if (self.windowNext(e, rel)) |p| return e.start + p;
            }
            next = i + 1;
        }
        if (next == self.entries.len) return null;
        return self.entryMin(self.entryAt(next));
    }

    /// The largest member <= `x`, or null.  Note that the C sm_prev_member
    /// is exclusive: sm_prev_member(m, p) is prevMember(p - 1).
    /// O(log entries).
    pub fn prevMember(self: *const SparseMap, x: u64) ?u64 {
        const i = self.findEntry(x) orelse return null;
        const e = self.entryAt(i);
        const rel = x - e.start;
        if (e.isRun()) return e.start + @min(rel, e.aux - 1);
        if (rel >= window_bits) return self.entryMax(e);
        if (self.windowPrev(e, rel)) |p| return e.start + p;
        if (i == 0) return null;
        return self.entryMax(self.entryAt(i - 1));
    }

    /// The smallest non-member >= `x`.  Never fails, because maxInt(u64)
    /// is never a member.  O(log entries + entries the members from x on
    /// cross without a gap).
    fn nextAbsent(self: *const SparseMap, x: u64) u64 {
        var i = self.findEntry(x) orelse return x;
        const starts = self.entries.items(.start);
        var pos = x;
        while (true) {
            const e = self.entryAt(i);
            const rel = pos - e.start;
            if (e.isRun()) {
                if (rel >= e.aux) return pos;
                pos = e.start + e.aux;
            } else {
                if (rel >= window_bits) return pos;
                if (self.windowNextZero(e, rel)) |r| return e.start + r;
                // Not the top window: its last bit is never set.
                pos = e.start + window_bits;
            }
            i += 1;
            if (i == starts.len or starts[i] != pos) return pos;
        }
    }

    /// First unset window position >= rel in bitmap entry `e`.
    fn windowNextZero(self: *const SparseMap, e: Entry, rel: u64) ?u64 {
        var s: u6 = @intCast(rel >> 6);
        var w = ~self.slotWord(e, s) & (@as(u64, std.math.maxInt(u64)) << @intCast(rel & 63));
        while (w == 0) {
            if (s == 31) return null;
            s += 1;
            w = ~self.slotWord(e, s);
        }
        return @as(u64, s) * 64 + @ctz(w);
    }

    /// The smallest position >= `x` whose membership is `value`, where a
    /// non-member answer must be a valid member index (<= max_member).
    fn nextWith(self: *const SparseMap, x: u64, value: bool) ?u64 {
        if (value) return self.nextMember(x);
        const y = self.nextAbsent(x);
        return if (y <= max_member) y else null;
    }

    /// The first position p >= `start` such that the `len` positions
    /// [p, p + len) all have membership `value`, or null, like the C
    /// sm_span.  As in C, an unset span may end on maxInt(u64), which is
    /// never a member, but never starts there, and len 0 gives the first
    /// position >= start with membership `value`.  Costs O(log entries)
    /// for each maximal run of `value` that is too short.
    pub fn span(self: *const SparseMap, start: u64, len: u64, value: bool) ?u64 {
        var p = self.nextWith(start, value) orelse return null;
        while (true) {
            // The run of `value` at p ends at q; an unset run past the
            // last member reaches 2^64.
            const q: ?u64 = if (value) self.nextAbsent(p) else self.nextMember(p);
            const end = q orelse {
                if (len == 0 or len - 1 <= std.math.maxInt(u64) - p) return p;
                return null;
            };
            if (end - p >= len) return p;
            p = self.nextWith(end, value) orelse return null;
        }
    }

    /// A new map, allocated from `gpa`, holding every member x of this map
    /// moved to x + offset; members that would fall below 0 are dropped.
    /// The result is the C sm_offset result.  Errors: OutOfRange when the
    /// largest member would reach maxInt(u64) or beyond, failing the whole
    /// shift as C does (C sets errno ERANGE); OutOfMemory.  Where C returns
    /// NULL for an empty result (no members, or all shifted below 0), this
    /// returns an empty map.  The input never changes.  O(entries + mixed
    /// words); a run costs O(1) however long it is.  The caller owns the
    /// result.
    pub fn shifted(self: *const SparseMap, gpa: Allocator, offset: i64) AddError!SparseMap {
        const top = self.maximum() orelse return SparseMap.init(gpa);
        if (offset == 0) return self.clone(gpa);
        if (offset > 0 and top >= std.math.maxInt(u64) - @as(u64, @intCast(offset))) {
            return error.OutOfRange;
        }
        var b: Builder = .{ .gpa = gpa };
        defer b.deinit();
        var p: Placer = .{ .b = &b };
        const off: i128 = offset;
        for (0..self.entries.len) |i| {
            const e = self.entryAt(i);
            if (e.isRun()) {
                const hi = @as(i128, e.start) + @as(i128, e.aux) + off;
                if (hi <= 0) continue;
                const lo = @max(@as(i128, e.start) + off, 0);
                try p.range(@intCast(lo), @intCast(hi));
                continue;
            }
            for (0..window_words) |s| {
                const w = self.slotWord(e, @intCast(s));
                if (w == 0) continue;
                const pos = @as(i128, e.start) + @as(i128, @intCast(s * 64)) + off;
                if (pos <= -64) continue;
                if (pos < 0) {
                    try p.word(0, w >> @intCast(-pos));
                } else try p.word(@intCast(pos), w);
            }
        }
        try p.finish();
        return fromBuilder(gpa, &b);
    }

    /// Move every member >= `idx` into a new map allocated from this map's
    /// allocator, which the caller owns; this map keeps the members below
    /// `idx`.  As in the C sm_split, idx == maxInt(u64) (never a member)
    /// asks for a median split: the new map takes the members from
    /// select(cardinality / 2) on, and a map with fewer than two members
    /// is left whole.  On OutOfMemory nothing changes.  O(entries).
    pub fn split(self: *SparseMap, idx: u64) Error!SparseMap {
        var at = idx;
        if (idx == std.math.maxInt(u64)) {
            if (self.total < 2) return SparseMap.init(self.gpa);
            at = self.select1(self.total / 2).?;
        }
        var b: Builder = .{ .gpa = self.gpa };
        defer b.deinit();
        var mc = MapCursor.init(self, at >> 11);
        var r: RangeSource = .{ .lo = at, .hi = std.math.maxInt(u64) };
        try merge(&b, &mc, &r, .@"and", at >> 11, window_count);
        try b.finish();
        var upper = try fromBuilder(self.gpa, &b);
        errdefer upper.deinit();
        try self.removeRange(at, std.math.maxInt(u64));
        return upper;
    }

    /// First set window position >= rel in bitmap entry `e`.
    fn windowNext(self: *const SparseMap, e: Entry, rel: u64) ?u64 {
        const s0: u6 = @intCast(rel >> 6);
        const w = self.slotWord(e, s0) & (@as(u64, std.math.maxInt(u64)) << @intCast(rel & 63));
        if (w != 0) return @as(u64, s0) * 64 + @ctz(w);
        if (s0 == 31) return null;
        const d = e.desc & (@as(u64, std.math.maxInt(u64)) << (s0 + 1) * 2);
        if (d == 0) return null;
        const s: u6 = @intCast(@ctz(d) / 2);
        return @as(u64, s) * 64 + @ctz(self.slotWord(e, s));
    }

    /// Last set window position <= rel in bitmap entry `e`.
    fn windowPrev(self: *const SparseMap, e: Entry, rel: u64) ?u64 {
        const s0: u6 = @intCast(rel >> 6);
        const bit: u6 = @intCast(rel & 63);
        const keep = if (bit == 63) std.math.maxInt(u64) else (@as(u64, 2) << bit) - 1;
        const w = self.slotWord(e, s0) & keep;
        if (w != 0) return @as(u64, s0) * 64 + (63 - @clz(w));
        const d = e.desc & ((@as(u64, 1) << (s0 * 2)) -% 1);
        if (d == 0) return null;
        const s: u6 = @intCast((63 - @clz(d)) / 2);
        return @as(u64, s) * 64 + (63 - @clz(self.slotWord(e, s)));
    }

    /// An ascending iterator over the members.  The map must not change
    /// while the iterator is in use.
    pub fn iterator(self: *const SparseMap) Iterator {
        return .{ .m = self, .i = 0 };
    }

    /// A descending iterator over the members.  The map must not change
    /// while the iterator is in use.
    pub fn reverseIterator(self: *const SparseMap) ReverseIterator {
        return .{ .m = self, .i = self.entries.len };
    }

    /// Ascending member iteration; see `SparseMap.iterator`.
    pub const Iterator = struct {
        m: *const SparseMap,
        /// Next entry to load.
        i: usize,
        /// Unvisited bits of the current word, whose bit 0 is `base`.
        word: u64 = 0,
        base: u64 = 0,
        /// Unvisited slots of the current bitmap entry.
        desc: u64 = 0,
        start: u64 = 0,
        pool: usize = 0,
        /// Unvisited part of the current run.
        run_next: u64 = 0,
        run_left: u64 = 0,

        /// The next member in ascending order, or null at the end.
        pub fn next(it: *Iterator) ?u64 {
            while (true) {
                if (it.word != 0) {
                    const b = @ctz(it.word);
                    it.word &= it.word - 1;
                    return it.base + b;
                }
                if (it.run_left != 0) {
                    it.run_left -= 1;
                    it.run_next += 1;
                    return it.run_next - 1;
                }
                if (it.desc != 0) {
                    const s: u6 = @intCast(@ctz(it.desc) / 2);
                    const flag: u2 = @truncate(it.desc >> (s * 2));
                    it.desc &= ~(@as(u64, 3) << (s * 2));
                    it.base = it.start + @as(u64, s) * 64;
                    if (flag == 0b11) {
                        it.word = std.math.maxInt(u64);
                    } else {
                        it.word = it.m.words.items[it.pool];
                        it.pool += 1;
                    }
                    continue;
                }
                if (it.i == it.m.entries.len) return null;
                const e = it.m.entryAt(it.i);
                it.i += 1;
                if (e.isRun()) {
                    it.run_next = e.start;
                    it.run_left = e.aux;
                } else {
                    it.desc = e.desc;
                    it.start = e.start;
                    it.pool = @intCast(e.aux);
                }
            }
        }
    };

    /// Descending member iteration; see `SparseMap.reverseIterator`.
    pub const ReverseIterator = struct {
        m: *const SparseMap,
        /// One past the next entry to load.
        i: usize,
        /// Unvisited bits of the current word, whose bit 0 is `base`.
        word: u64 = 0,
        base: u64 = 0,
        /// Unvisited slots of the current bitmap entry.
        desc: u64 = 0,
        start: u64 = 0,
        /// One past the last unvisited mixed word.
        pool: usize = 0,
        /// Unvisited part of the current run: [run_start, run_start + run_left).
        run_start: u64 = 0,
        run_left: u64 = 0,

        /// The next member in descending order, or null at the end.
        pub fn next(it: *ReverseIterator) ?u64 {
            while (true) {
                if (it.word != 0) {
                    const b: u6 = @intCast(63 - @clz(it.word));
                    it.word &= ~(@as(u64, 1) << b);
                    return it.base + b;
                }
                if (it.run_left != 0) {
                    it.run_left -= 1;
                    return it.run_start + it.run_left;
                }
                if (it.desc != 0) {
                    const s: u6 = @intCast((63 - @clz(it.desc)) / 2);
                    const flag: u2 = @truncate(it.desc >> (s * 2));
                    it.desc &= ~(@as(u64, 3) << (s * 2));
                    it.base = it.start + @as(u64, s) * 64;
                    if (flag == 0b11) {
                        it.word = std.math.maxInt(u64);
                    } else {
                        it.pool -= 1;
                        it.word = it.m.words.items[it.pool];
                    }
                    continue;
                }
                if (it.i == 0) return null;
                it.i -= 1;
                const e = it.m.entryAt(it.i);
                if (e.isRun()) {
                    it.run_start = e.start;
                    it.run_left = e.aux;
                } else {
                    it.desc = e.desc;
                    it.start = e.start;
                    it.pool = @intCast(e.aux + mixedCount(e.desc));
                }
            }
        }
    };

    /// Every member in ascending order, in a new slice allocated from
    /// `gpa` that the caller frees.  Errors: OutOfMemory, including when
    /// the cardinality does not fit a usize.
    pub fn toArray(self: *const SparseMap, gpa: Allocator) Error![]u64 {
        const n = std.math.cast(usize, self.total) orelse return error.OutOfMemory;
        const out = try gpa.alloc(u64, n);
        var it = self.iterator();
        for (out) |*o| o.* = it.next().?;
        return out;
    }

    /// The exact number of bytes `serialize` writes.  O(entries).
    pub fn serializedSize(self: *const SparseMap) usize {
        var n: usize = wire.header_len + 8;
        const descs = self.entries.items(.desc);
        const auxs = self.entries.items(.aux);
        for (descs, auxs) |d, a| {
            if (d == run_tag) {
                n += 16 * @as(usize, @intCast(a / wire.rle_split + @intFromBool(a % wire.rle_split != 0)));
            } else n += 16 + 8 * @as(usize, @intCast(mixedCount(d)));
        }
        return n;
    }

    /// Write the wire format v2 stream (the C library's sm_serialize
    /// layout) into `out`, little-endian on every host, and return the
    /// number of bytes written.  Asserts out.len >= serializedSize().
    /// Runs longer than 0x7FFFF800 bits are split into several RLE chunks,
    /// as the C 5.9 writer does.  Does not allocate.
    pub fn serializeInto(self: *const SparseMap, out: []u8) usize {
        assert(out.len >= self.serializedSize());
        var w: wire.Writer = .{ .buf = out };
        w.word(wire.magic | @as(u64, wire.version) << 32 | @as(u64, wire.flag_le) << 40);
        w.word(self.total);
        const count_at = w.pos;
        w.word(0);
        var count: u64 = 0;
        for (0..self.entries.len) |i| {
            const e = self.entryAt(i);
            if (!e.isRun()) {
                w.word(e.start);
                w.word(e.desc);
                for (self.mixedWords(e)) |m| w.word(m);
                count += 1;
                continue;
            }
            var start = e.start;
            var left = e.aux;
            while (left > 0) {
                const len = @min(left, wire.rle_split);
                const cap = std.mem.alignForward(u64, len, window_bits);
                w.word(start);
                w.word(run_tag | cap << 31 | len);
                count += 1;
                left -= len;
                // Wraps to 0 only after the last chunk of a run reaching
                // 2^64, when the loop ends.
                start +%= len;
            }
        }
        std.mem.writeInt(u64, out[count_at..][0..8], count, .little);
        return w.pos;
    }

    /// The wire format v2 stream in a new slice allocated from `gpa`; the
    /// caller frees it.  See `serializeInto`.
    pub fn serialize(self: *const SparseMap, gpa: Allocator) Error![]u8 {
        const out = try gpa.alloc(u8, self.serializedSize());
        _ = self.serializeInto(out);
        return out;
    }

    /// Decode a wire format v2 stream written by this port, the C library
    /// (sm_serialize) on a host of either byte order, or the Rust crate.
    /// The cardinality hint is not trusted.  Arbitrary bytes are safe: any
    /// stream the C reader rejects is an error here, and a stream that
    /// decodes always yields a valid map.  Empty chunks are dropped before
    /// any other check, as in C.  The caller owns the result.
    /// O(bytes).
    pub fn deserialize(gpa: Allocator, bytes: []const u8) DecodeError!SparseMap {
        if (bytes.len < wire.header_len + 8) return error.TooShort;
        const little = bytes[5] & wire.flag_le != 0;
        const endian: std.builtin.Endian = if (little) .little else .big;
        if (std.mem.readInt(u32, bytes[0..4], endian) != @as(u32, @truncate(wire.magic))) return error.BadMagic;
        if (bytes[4] != wire.version) return error.UnsupportedVersion;
        const body = bytes[wire.header_len..];
        if (body.len % 8 != 0) return error.Corrupt;
        var r: wire.Reader = .{ .body = body, .endian = endian };
        const head = r.word() orelse return error.Corrupt;
        var b: Builder = .{ .gpa = gpa };
        defer b.deinit();
        if (head & wire.small_flag != 0) {
            try decodeSmall(&b, &r, head);
        } else {
            try decodeChunks(&b, &r, head);
        }
        if (r.pos != body.len) return error.Corrupt;
        try b.finish();
        return fromBuilder(gpa, &b);
    }

    /// A new map, allocated from `gpa`, holding the values of `xs`, which
    /// must be in ascending order; repeated values are allowed and count
    /// once.  One pass through the builder: O(xs.len), no sorting and no
    /// per-member search.  Errors: Unsorted when a value is smaller than
    /// the one before it, OutOfRange for maxInt(u64), OutOfMemory; no map
    /// is returned on error and nothing leaks.  The caller owns the result.
    pub fn fromSorted(gpa: Allocator, xs: []const u64) SortedError!SparseMap {
        var b: Builder = .{ .gpa = gpa };
        defer b.deinit();
        var win: Window = @splat(0);
        // Index of the window `win` collects; valid once a value is seen.
        var cur: u64 = 0;
        for (xs, 0..) |x, i| {
            if (i > 0 and x < xs[i - 1]) return error.Unsorted;
            if (x > max_member) return error.OutOfRange;
            if (i > 0 and x >> 11 != cur) {
                try b.pushWindow(cur << 11, &win);
                win = @splat(0);
            }
            cur = x >> 11;
            win[@intCast((x >> 6) & 31)] |= @as(u64, 1) << @intCast(x & 63);
        }
        if (xs.len > 0) try b.pushWindow(cur << 11, &win);
        try b.finish();
        return fromBuilder(gpa, &b);
    }

    /// Add every value of `xs`, which must be ascending (repeats allowed),
    /// like the C sm_add_many but without its sort.  Builds the values with
    /// `fromSorted`, then merges once: O(xs.len + entries).  Errors as
    /// `fromSorted`; on any error the map is unchanged.
    pub fn addSorted(self: *SparseMap, xs: []const u64) SortedError!void {
        var add_map = try fromSorted(self.gpa, xs);
        defer add_map.deinit();
        if (self.isEmpty()) {
            self.takeFrom(&add_map);
            return;
        }
        try self.unionWith(&add_map);
    }

    /// Move a builder's output into a new map owned by `gpa`.  The
    /// builder is left empty.
    fn fromBuilder(gpa: Allocator, b: *Builder) Error!SparseMap {
        var m = SparseMap.init(gpa);
        errdefer m.deinit();
        try m.entries.setCapacity(gpa, b.entries.items.len);
        try m.blocks.ensureTotalCapacityPrecise(gpa, blockCount(b.entries.items.len));
        for (b.entries.items) |e| m.entries.appendAssumeCapacity(e);
        m.rebuildDirectory(0);
        // Drop the builder's growth slack when it is large (more than an
        // eighth): one exact allocation and copy, failing as OutOfMemory
        // rather than silently, so allocation-failure tests stay exact.
        const len = b.words.items.len;
        if (b.words.capacity - len > len / 8) {
            m.words = try .initCapacity(gpa, len);
            m.words.appendSliceAssumeCapacity(b.words.items);
        } else {
            m.words = b.words;
            b.words = .empty;
        }
        m.total = b.card;
        return m;
    }

    /// Replace this map's contents with `other`'s, taking its memory.
    fn takeFrom(self: *SparseMap, other: *SparseMap) void {
        self.entries.deinit(self.gpa);
        self.words.deinit(self.gpa);
        self.blocks.deinit(self.gpa);
        self.entries = other.entries;
        self.words = other.words;
        self.blocks = other.blocks;
        self.garbage = other.garbage;
        self.total = other.total;
        other.* = SparseMap.init(other.gpa);
    }

    /// A new map, allocated from `gpa`, holding `a op b`.  Neither input
    /// changes.  O(entries of a + entries of b + output); runs on both
    /// sides combine in O(1) however long they are.  The caller owns the
    /// result and frees it with `deinit`.
    pub fn combine(gpa: Allocator, a: *const SparseMap, b: *const SparseMap, op: Op) Error!SparseMap {
        var bld: Builder = .{ .gpa = gpa };
        defer bld.deinit();
        var ca = MapCursor.init(a, 0);
        var cb = MapCursor.init(b, 0);
        try merge(&bld, &ca, &cb, op, 0, window_count);
        try bld.finish();
        return fromBuilder(gpa, &bld);
    }

    /// A new map holding the members of `a` or `b` (or both).  See
    /// `combine` for cost and ownership.
    pub fn unionOf(gpa: Allocator, a: *const SparseMap, b: *const SparseMap) Error!SparseMap {
        return combine(gpa, a, b, .@"or");
    }

    /// A new map holding the members of both `a` and `b`.  See `combine`.
    pub fn intersectionOf(gpa: Allocator, a: *const SparseMap, b: *const SparseMap) Error!SparseMap {
        return combine(gpa, a, b, .@"and");
    }

    /// A new map holding the members of `a` that `b` lacks.  See `combine`.
    pub fn differenceOf(gpa: Allocator, a: *const SparseMap, b: *const SparseMap) Error!SparseMap {
        return combine(gpa, a, b, .andnot);
    }

    /// A new map holding the members of exactly one of `a` and `b`.  See
    /// `combine`.
    pub fn symmetricDifferenceOf(gpa: Allocator, a: *const SparseMap, b: *const SparseMap) Error!SparseMap {
        return combine(gpa, a, b, .xor);
    }

    /// Replace this map with `self op other`.  `other` may be `self`.  On
    /// OutOfMemory the map is unchanged.  Cost as `combine`; the old
    /// storage is freed once the result is built.
    pub fn combineWith(self: *SparseMap, other: *const SparseMap, op: Op) Error!void {
        var r = try combine(self.gpa, self, other, op);
        self.takeFrom(&r);
    }

    /// Add every member of `other`.  See `combineWith`.
    pub fn unionWith(self: *SparseMap, other: *const SparseMap) Error!void {
        if (other.isEmpty()) return;
        try self.combineWith(other, .@"or");
    }

    /// Keep only the members `other` also holds.  See `combineWith`.
    pub fn intersectWith(self: *SparseMap, other: *const SparseMap) Error!void {
        if (self.isEmpty()) return;
        try self.combineWith(other, .@"and");
    }

    /// Remove every member of `other`.  See `combineWith`.
    pub fn differenceWith(self: *SparseMap, other: *const SparseMap) Error!void {
        if (self.isEmpty() or other.isEmpty()) return;
        try self.combineWith(other, .andnot);
    }

    /// Keep the members held by exactly one of the two maps.  See
    /// `combineWith`.
    pub fn symmetricDifferenceWith(self: *SparseMap, other: *const SparseMap) Error!void {
        if (other.isEmpty()) return;
        try self.combineWith(other, .xor);
    }

    /// Count `a op b` without building it.
    fn countOp(a: *const SparseMap, b: *const SparseMap, op: Op, any: bool) u64 {
        var c: Counter = .{ .any = any };
        var ca = MapCursor.init(a, 0);
        var cb = MapCursor.init(b, 0);
        merge(&c, &ca, &cb, op, 0, window_count) catch |e| switch (e) {};
        return c.count;
    }

    /// The number of members of `a` and `b` both.  Does not allocate.
    /// O(entries of a + entries of b).
    pub fn intersectionCardinality(a: *const SparseMap, b: *const SparseMap) u64 {
        return countOp(a, b, .@"and", false);
    }

    /// The number of members of `a` or `b`.  Does not allocate.  Same cost
    /// as `intersectionCardinality`.
    pub fn unionCardinality(a: *const SparseMap, b: *const SparseMap) u64 {
        return a.total + (b.total - intersectionCardinality(a, b));
    }

    /// The number of members of `a` that `b` lacks.  Does not allocate.
    pub fn differenceCardinality(a: *const SparseMap, b: *const SparseMap) u64 {
        return a.total - intersectionCardinality(a, b);
    }

    /// The number of members of exactly one of `a` and `b`.  Does not
    /// allocate.
    pub fn xorCardinality(a: *const SparseMap, b: *const SparseMap) u64 {
        const both = intersectionCardinality(a, b);
        return (a.total - both) + (b.total - both);
    }

    /// True when `a` and `b` share a member.  Stops at the first shared
    /// window.  Does not allocate.
    pub fn intersects(a: *const SparseMap, b: *const SparseMap) bool {
        return countOp(a, b, .@"and", true) != 0;
    }

    /// True when every member of `a` is a member of `b`.  Does not
    /// allocate.
    pub fn isSubset(a: *const SparseMap, b: *const SparseMap) bool {
        if (a.total > b.total) return false;
        return countOp(a, b, .andnot, true) == 0;
    }

    /// True when `a` and `b` hold the same members.  The representation is
    /// canonical, so this compares entries and their mixed words directly:
    /// O(entries + mixed words).
    pub fn equals(a: *const SparseMap, b: *const SparseMap) bool {
        if (a.total != b.total or a.entries.len != b.entries.len) return false;
        if (!std.mem.eql(u64, a.entries.items(.start), b.entries.items(.start))) return false;
        if (!std.mem.eql(u64, a.entries.items(.desc), b.entries.items(.desc))) return false;
        for (0..a.entries.len) |i| {
            const ea = a.entryAt(i);
            const eb = b.entryAt(i);
            if (ea.isRun()) {
                if (ea.aux != eb.aux) return false;
            } else if (!std.mem.eql(u64, a.mixedWords(ea), b.mixedWords(eb))) return false;
        }
        return true;
    }

    /// A deep copy allocated from `gpa`.  The caller owns it.
    /// The copy's pool is packed, with no garbage.
    pub fn clone(self: *const SparseMap, gpa: Allocator) Error!SparseMap {
        var m = SparseMap.init(gpa);
        errdefer m.deinit();
        m.entries = try self.entries.clone(gpa);
        m.blocks = try self.blocks.clone(gpa);
        m.words = try packPool(gpa, &m.entries, self.words.items, self.words.items.len - self.garbage);
        m.total = self.total;
        return m;
    }

    /// Check every structural invariant; used by the tests and after
    /// decoding.  Returns false on the first violation.
    pub fn validate(self: *const SparseMap) bool {
        var words: usize = 0;
        var card: u64 = 0;
        var prev_last: ?u64 = null;
        const n = self.entries.len;
        if (self.blocks.items.len != blockCount(n)) return false;
        for (0..n) |i| {
            const e = self.entryAt(i);
            if (e.start % window_bits != 0) return false;
            if (prev_last) |p| if ((e.start >> 11) <= p) return false;
            if (i % block_len == 0 and e.cum != 0) return false;
            if (self.cumAt(i) != card) return false;
            if (e.isRun()) {
                if (e.aux == 0) return false;
                if (e.aux - 1 > max_member - e.start) return false;
                card += e.aux;
            } else {
                if (e.desc & lo_bits & ~(e.desc >> 1) != 0) return false; // flag 01
                const len = mixedCount(e.desc);
                if (e.aux > self.words.items.len or len > self.words.items.len - e.aux) return false;
                const mixed = self.mixedWords(e);
                for (mixed) |m| if (m == 0 or m == std.math.maxInt(u64)) return false;
                if (classify(e.desc, mixed) != .mixed) return false;
                // Bit 2^64 - 1 is never a member.
                if (e.start == top_window and self.slotWord(e, 31) >> 63 != 0) return false;
                words += mixed.len;
                card += onesCount(e.desc) * 64;
                for (mixed) |m| card += @popCount(m);
            }
            if (i > 0) {
                const p = self.entryAt(i - 1);
                // Two runs that could merge are not canonical.
                if (p.isRun() and e.isRun() and p.aux % window_bits == 0 and p.start + p.aux == e.start) return false;
            }
            prev_last = e.lastWindow();
        }
        // Note that this does not prove the entries' word ranges disjoint;
        // an overlap would also break the live + garbage count, which is.
        return words + self.garbage == self.words.items.len and card == self.total;
    }
};

/// A packed copy of the live mixed words in `words`, `live` of them, in
/// entry order, with every bitmap entry's offset in `entries` rewritten
/// to point into it.  Allocates before changing anything, so OutOfMemory
/// leaves `entries` as it was.
fn packPool(gpa: Allocator, entries: *std.MultiArrayList(Entry), words: []const u64, live: usize) Error!std.ArrayList(u64) {
    var fresh: std.ArrayList(u64) = try .initCapacity(gpa, live);
    const descs = entries.items(.desc);
    const auxs = entries.items(.aux);
    for (descs, auxs) |d, *a| {
        if (d == run_tag) continue;
        const n: usize = @intCast(mixedCount(d));
        const off: usize = @intCast(a.*);
        a.* = fresh.items.len;
        fresh.appendSliceAssumeCapacity(words[off..][0..n]);
    }
    return fresh;
}

/// Expand a bitmap descriptor and its mixed words (starting at
/// `mixed[0]`) into a full window.
fn expandDesc(desc: u64, mixed: []const u64, w: *Window) void {
    var m: usize = 0;
    var d = desc;
    for (w) |*x| {
        switch (@as(u2, @truncate(d))) {
            0b11 => x.* = std.math.maxInt(u64),
            0b10 => {
                x.* = mixed[m];
                m += 1;
            },
            else => x.* = 0,
        }
        d >>= 2;
    }
}

/// Position of the `k`-th (0-based) set bit of `w`; k < @popCount(w).
fn selectInWord(w: u64, k: u64) u64 {
    var x = w;
    var left = k;
    var pos: u64 = 0;
    inline for (.{ 32, 16, 8 }) |half| {
        const low: u64 = @popCount(x & ((@as(u64, 1) << half) - 1));
        if (left >= low) {
            left -= low;
            x >>= half;
            pos += half;
        }
    }
    while (left > 0) : (left -= 1) x &= x - 1;
    return pos + @ctz(x);
}

/// Set bits [a, b) of `w`, a <= b <= 2048.
fn setBits(w: *Window, a: usize, b: usize) void {
    var i = a;
    while (i < b) {
        const word = i / 64;
        const lo: u6 = @intCast(i % 64);
        const n = @min(b - i, 64 - @as(usize, lo));
        const mask = if (n == 64) std.math.maxInt(u64) else ((@as(u64, 1) << @intCast(n)) - 1) << lo;
        w[word] |= mask;
        i += n;
    }
}

test {
    _ = @import("tests.zig");
}
