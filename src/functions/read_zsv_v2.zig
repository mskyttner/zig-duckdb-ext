///! Table function: zig_v2_read_zsv(path VARCHAR, partition VARCHAR := NULL) -> one column per
///! zsv column, typed from the file's own header metadata.
///!
///! `zsv` (codeberg.org/jangorecki/zsv) is a csv file whose header row also carries a schema
///! and an optional partition map: `NAME~TYPE-index~N~zsv` for the first cell, `NAME~TYPE` or
///! `NAME~TYPE-partition{VALUE@OFFSET|...}` for others (see its SPEC.md). A reader can seek
///! straight to one partition's byte range instead of scanning the whole file — that's the
///! `partition` argument here, forwarded directly to zsv's own `Options.partition`.
///!
///! `zsv`'s package (`b.addModule("zsv", ...)`, src/root.zig) only re-exports `run`/`Options`/
///! `Format`/`Ctx`/`spec_version` — not its internal `schema.zig` (`Type`, `Header.parse`) or
///! `csv.zig` (the quote-aware field splitter). So this file re-implements the header-cell
///! grammar itself, straight from SPEC.md's "Header" section ("cells are parsed from the
///! right, so NAME may contain ~ and -"), and a small quote-aware CSV field splitter — both
///! self-contained, not reaching into zsv's unexported internals.
///!
///! Decodes the whole (selected-partition) result into memory in `initGlobal` (deferred past
///! `bind` so filter pushdown gets a chance to narrow the partition first — see that
///! callback's own doc comment), same overall pattern as `read_matrix_opfs_v2.zig`: `exec` just
///! paginates an already-decoded, already-typed columnar buffer. Known simplification: a data
///! row is assumed to fit on one line (a quoted field holding a literal newline is not handled)
///! — reasonable for a first pass, since zsv itself bounds a row to one read-buffer's worth of
///! bytes (1 MiB) and real-world zsv data is machine-generated, not hand-quoted prose.
///!
///! The decode itself is parallelized (`decodeRowsParallel`): profiling against a real 5.6 MB
///! partition showed `runZsv`'s own partition-seek-and-copy is ~1% of this function's total
///! time, and the rest — per-row field-splitting and type conversion — was single-threaded and
///! the actual reason a pruned-but-still-multi-MB partition read lost to DuckDB's own
///! multithreaded, vectorized CSV reader scanning the *whole* file in a partition-pruning vs.
///! `read_csv` benchmark. Row boundaries are indexed once up front (`indexDataLines`, cheap —
///! a `memchr`-style walk, not the bottleneck), then split into contiguous row ranges decoded
///! by real `std.Thread`s (same bounded-fixed-array dispatch as `matmul.zig`'s
///! `matmulSimdParallelRawThreads`), each writing disjoint rows of the same pre-allocated
///! column arrays — no locking needed, since no two threads ever touch the same row index.
const std = @import("std");
const v2 = @import("duckdb_v2_api");
const helpers = @import("v2_helpers");
const zsv = @import("zsv");

const max_rows_per_chunk = 2048;
/// Same size as zsv's own CLI (`main.zig`'s static `mem: [4 << 20]u8`): fixed memory for the
/// header row and columns that `zsv.run` itself needs while decoding.
const zsv_arena_size = 4 << 20;

/// Mirrors `schema.Type` (not exported by the `zsv` package) — the type names SPEC.md's
/// header grammar allows.
const ZsvType = enum {
    u8,
    u16,
    u32,
    u64,
    u128,
    i8,
    i16,
    i32,
    i64,
    i128,
    f32,
    f64,
    bool,
    str,

    fn parse(s: []const u8) ?ZsvType {
        return std.meta.stringToEnum(ZsvType, s);
    }

    fn isSigned(t: ZsvType) bool {
        return switch (t) {
            .i8, .i16, .i32, .i64, .i128 => true,
            else => false,
        };
    }

    fn isUnsigned(t: ZsvType) bool {
        return switch (t) {
            .u8, .u16, .u32, .u64, .u128 => true,
            else => false,
        };
    }

    fn duckdbTypeId(t: ZsvType) v2.DUCKDB_V2_LOGICAL_TYPE_ID {
        return switch (t) {
            .u8 => .LOGICAL_TYPE_ID_UTINYINT,
            .u16 => .LOGICAL_TYPE_ID_USMALLINT,
            .u32 => .LOGICAL_TYPE_ID_UINTEGER,
            .u64 => .LOGICAL_TYPE_ID_UBIGINT,
            .u128 => .LOGICAL_TYPE_ID_UHUGEINT,
            .i8 => .LOGICAL_TYPE_ID_TINYINT,
            .i16 => .LOGICAL_TYPE_ID_SMALLINT,
            .i32 => .LOGICAL_TYPE_ID_INTEGER,
            .i64 => .LOGICAL_TYPE_ID_BIGINT,
            .i128 => .LOGICAL_TYPE_ID_HUGEINT,
            .f32 => .LOGICAL_TYPE_ID_FLOAT,
            .f64 => .LOGICAL_TYPE_ID_DOUBLE,
            .bool => .LOGICAL_TYPE_ID_BOOLEAN,
            .str => .LOGICAL_TYPE_ID_VARCHAR,
        };
    }
};

/// One field of a csv row: its text (quotes stripped, doubled quotes kept as-is — only str
/// columns need the doubled-quote-to-single unescape, done lazily where used) and whether it
/// was quoted at all (an empty UNQUOTED field is NA; `""` is an empty string — SPEC.md's
/// "Values" section).
const Field = struct {
    text: []const u8,
    quoted: bool,

    fn isNa(f: Field) bool {
        return !f.quoted and f.text.len == 0;
    }
};

/// The next field of `line` starting at `pos.*`, advancing it past the field and its
/// separator. A quote opens a field only at its start; inside a quoted field a doubled `"` is
/// a literal quote and does not close it. Single-line only (see this file's own doc comment).
fn nextField(line: []const u8, pos: *usize, sep: u8) Field {
    const start = pos.*;
    if (start < line.len and line[start] == '"') {
        var i = start + 1;
        while (i < line.len) {
            if (line[i] == '"') {
                if (i + 1 < line.len and line[i + 1] == '"') {
                    i += 2;
                    continue;
                }
                const text = line[start + 1 .. i];
                var after = i + 1;
                if (after < line.len and line[after] == sep) after += 1;
                pos.* = after;
                return .{ .text = text, .quoted = true };
            }
            i += 1;
        }
        pos.* = line.len;
        return .{ .text = line[start + 1 ..], .quoted = true };
    }
    const sep_pos = std.mem.indexOfScalarPos(u8, line, start, sep) orelse line.len;
    pos.* = if (sep_pos < line.len) sep_pos + 1 else line.len;
    return .{ .text = line[start..sep_pos], .quoted = false };
}

/// Unescapes a quoted field's doubled quotes into a freshly OWNED copy, always — `f.text` is
/// a slice into the decode buffer `decodeRows` frees before `bind` returns, so every string a
/// column keeps past that point must be its own allocation, never a borrow.
fn unescape(allocator: std.mem.Allocator, f: Field) ![]const u8 {
    if (!f.quoted or std.mem.indexOf(u8, f.text, "\"\"") == null) return allocator.dupe(u8, f.text);
    return std.mem.replaceOwned(u8, allocator, f.text, "\"\"", "\"");
}

const ParsedCell = struct {
    name: []const u8,
    type: ?ZsvType,
    is_partition: bool,
};

/// SPEC.md's "Header" grammar, parsed from the right as it says a reader must, since `NAME`
/// may itself contain `~`/`-`:
///   first cell:  NAME ~ COLMETA ~ VER ~zsv
///   other cells: NAME ~ COLMETA
///   COLMETA:     [TYPE] [-index] [-partition{MAP}], in this order, each optional
/// A header without the `~zsv` marker on its first cell is plain csv (SPEC.md): every column
/// comes back untyped (`null`), decoded as VARCHAR.
fn parseHeaderCell(cell: []const u8, is_first: bool) ParsedCell {
    var rest = cell;
    if (is_first) {
        if (!std.mem.endsWith(u8, rest, "~zsv")) return .{ .name = cell, .type = null, .is_partition = false };
        rest = rest[0 .. rest.len - 4];
        const ver_tilde = std.mem.lastIndexOfScalar(u8, rest, '~') orelse return .{ .name = rest, .type = null, .is_partition = false };
        rest = rest[0..ver_tilde]; // NAME~COLMETA
    }
    var is_partition = false;
    if (std.mem.endsWith(u8, rest, "}")) {
        if (std.mem.lastIndexOf(u8, rest, "-partition{")) |idx| {
            rest = rest[0..idx];
            is_partition = true;
        }
    }
    if (std.mem.endsWith(u8, rest, "-index")) rest = rest[0 .. rest.len - "-index".len];
    const type_tilde = std.mem.lastIndexOfScalar(u8, rest, '~') orelse return .{ .name = rest, .type = null, .is_partition = is_partition };
    const name = rest[0..type_tilde];
    const type_str = rest[type_tilde + 1 ..];
    return .{ .name = name, .type = if (type_str.len == 0) null else ZsvType.parse(type_str), .is_partition = is_partition };
}

/// A column's decoded values, one per row, columnar. Signed widths up to i64 and unsigned
/// widths up to u64 all fit `ints: i128`; only u128 needs its own array, since it is the one
/// width wider than i128's own range.
const ColumnData = union(enum) {
    bools: []bool,
    ints: []i128,
    big_uints: []u128,
    floats: []f64,
    strs: [][]const u8,
};

const Column = struct {
    name: []const u8,
    zsv_type: ?ZsvType,
    data: ColumnData,
    is_null: []bool,
};

const BindData = struct {
    columns: []Column,
    row_count: usize,
    /// Owned; kept alive past `bind` because `initGlobal` opens the file itself (the actual
    /// decode is deferred that far — see `initGlobal`'s own doc comment for why).
    path: []const u8,
    /// Owned. The explicit `partition` SQL argument, if the caller gave one. When this is
    /// non-null, filter pushdown declines entirely (see `filterPushdown`) rather than trying
    /// to reconcile an explicit argument with a filter-derived one.
    explicit_partition: ?[]const u8,
    /// Owned. Starts as a copy of `explicit_partition`; a matched, accepted filter overwrites
    /// it (see `filterPushdown`). What `initGlobal` actually passes to `zsv.run`.
    partition: ?[]const u8,
    /// The declared column index of the column marked `-partition{...}` in the header, if any
    /// — `filterPushdown` only narrows a filter against this column.
    partition_column_index: ?usize,
};

fn destroyBindData(ptr: *anyopaque) callconv(.c) void {
    const data: *BindData = @ptrCast(@alignCast(ptr));
    for (data.columns) |col| {
        std.heap.c_allocator.free(col.is_null);
        switch (col.data) {
            .bools => |a| std.heap.c_allocator.free(a),
            .ints => |a| std.heap.c_allocator.free(a),
            .big_uints => |a| std.heap.c_allocator.free(a),
            .floats => |a| std.heap.c_allocator.free(a),
            .strs => |a| {
                for (a) |s| std.heap.c_allocator.free(s);
                std.heap.c_allocator.free(a);
            },
        }
        std.heap.c_allocator.free(col.name);
    }
    std.heap.c_allocator.free(data.columns);
    std.heap.c_allocator.free(data.path);
    if (data.explicit_partition) |p| std.heap.c_allocator.free(p);
    if (data.partition) |p| std.heap.c_allocator.free(p); // always its own allocation, never aliases explicit_partition
    std.heap.c_allocator.destroy(data);
}

const GlobalState = struct {
    pos: usize,
};

fn destroyGlobalState(ptr: *anyopaque) callconv(.c) void {
    const state: *GlobalState = @ptrCast(@alignCast(ptr));
    std.heap.c_allocator.destroy(state);
}

/// `err` is a live error slot — never NULL, and never pointing at NULL — populated with a
/// code and a message, for an error that originated in Zig (file I/O, zsv itself) rather than
/// from a v2 API call that already filled it in on failure.
fn failWith(err: *v2.duckdb_v2_error_info_handle, name: []const u8) void {
    _ = v2.duckdb_v2_error_info_set_code(err.*, .ERROR_INPUT_INVALID);
    _ = v2.duckdb_v2_error_info_set_text(err.*, &helpers.str(name));
}

fn copyOptionalArgString(info: v2.duckdb_v2_function_bind_info_handle, index: u64, err: *v2.duckdb_v2_error_info_handle) !?[]u8 {
    var value: v2.duckdb_v2_value_handle = undefined;
    if (v2.duckdb_v2_function_bind_get_arg_value(info, index, &value, err) != .ERROR_NONE) {
        return error.FailedToGetArgValue;
    }
    defer _ = v2.duckdb_v2_value_destroy(&value);
    var is_null: bool = undefined;
    if (v2.duckdb_v2_value_is_null(value, &is_null, err) != .ERROR_NONE) return error.FailedToCheckNull;
    if (is_null) return null;
    var out: v2.duckdb_v2_str = undefined;
    if (v2.duckdb_v2_value_get_varchar(value, &out, err) != .ERROR_NONE) {
        return error.FailedToGetVarchar;
    }
    const ptr = out.ptr orelse return @as(?[]u8, try std.heap.c_allocator.dupe(u8, ""));
    const len: usize = @intCast(out.len);
    return try std.heap.c_allocator.dupe(u8, ptr[0..len]);
}

/// Reads just the file's header line (SPEC.md: a reader need only parse the header row to
/// know a zsv file's columns), parsed into `(name, declared type)` pairs. Plain-csv columns
/// (no `~` metadata at all) come back with `type = null`.
fn readHeaderCells(io: std.Io, path: []const u8) !struct { cells: []ParsedCell, owned_line: []u8 } {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buf: [1 << 20]u8 = undefined; // same row-length bound as zsv's own reader
    var r = file.reader(io, &buf);
    const raw_line = r.interface.takeDelimiterExclusive('\n') catch |e| switch (e) {
        error.EndOfStream => return error.EmptyFile,
        else => return e,
    };
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    const owned_line = try std.heap.c_allocator.dupe(u8, line);
    errdefer std.heap.c_allocator.free(owned_line);

    var cells: std.ArrayList(ParsedCell) = .empty;
    errdefer cells.deinit(std.heap.c_allocator);
    var pos: usize = 0;
    var first = true;
    while (pos < owned_line.len) {
        const f = nextField(owned_line, &pos, ',');
        // SPEC.md: "~zsv ... ends the first header cell, and appears nowhere else. A header
        // row without ~zsv is plain csv." Checked here, not left to `zsv.run`: that call's own
        // rules are about csv<->zsv *conversion*, a different thing from what this function
        // does, and its error for a plain-csv path ("a csv input always becomes zsv") is
        // confusing out of that context.
        if (first and !std.mem.endsWith(u8, f.text, "~zsv")) return error.NotAZsvFile; // errdefer frees `cells`
        try cells.append(std.heap.c_allocator, parseHeaderCell(f.text, first));
        first = false;
    }
    return .{ .cells = try cells.toOwnedSlice(std.heap.c_allocator), .owned_line = owned_line };
}

/// Runs `zsv.run` (format: csv, the selected `partition` only) and decodes its output rows
/// into `columns`, whose types were already declared from `readHeaderCells`.
/// Runs `zsv.run` once (format: csv, the selected `partition` only) and returns its full
/// output as owned bytes — the caller frees them. One call, not two: counting rows and
/// decoding them both read this same buffer, so they can never disagree with each other the
/// way two separate `zsv.run` passes genuinely could (a `Column` array sized by one pass and
/// filled by a second, divergent one leaves its tail uninitialized — garbage pointers that a
/// later free crashes on for `.strs` columns specifically. Found live, not hypothesized: the
/// first version of this file did exactly that and `munmap_chunk(): invalid pointer`'d on its
/// first real run).
fn runZsv(io: std.Io, path: []const u8, partition: ?[]const u8, err: *v2.duckdb_v2_error_info_handle) !?[]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var in_buf: [1 << 20]u8 = undefined;
    var r = file.reader(io, &in_buf);

    const zsv_mem = try std.heap.c_allocator.alloc(u8, zsv_arena_size);
    defer std.heap.c_allocator.free(zsv_mem);
    var fixed: std.heap.FixedBufferAllocator = .init(zsv_mem);
    var ctx: zsv.Ctx = .{ .arena = fixed.allocator(), .heap = std.heap.c_allocator };

    var out: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    errdefer out.deinit();
    // No explicit `.format`: the default ("the other one of the input") is already csv for a
    // zsv input, which is what this function wants — zsv's own rule is that `.format` is
    // meaningful for zsv input only ("a csv input always becomes zsv; --format is for zsv
    // input"), so setting it here would reject a plain-csv `path` with a confusing message
    // instead of this function's own, clearer "not a zsv file" one.
    zsv.run(&ctx, &r, &out.writer, .{ .partition = partition }) catch |e| switch (e) {
        error.Invalid => {
            out.deinit();
            failWith(err, ctx.msg); // zsv's own reason, e.g. "the input is empty"
            return null;
        },
        else => return e,
    };
    return try out.toOwnedSlice();
}

/// One data line's byte range in `bytes` (`\r`-trimmed, header and any trailing blank line
/// already excluded) — found once, up front, so the expensive part (field-splitting and type
/// conversion, `decodeLineRange`) can be split across threads over disjoint `lines` index
/// ranges without any thread re-scanning for line boundaries itself.
const LineRange = struct { start: usize, end: usize };

/// One pass over `bytes` (one call to `runZsv`'s output), finding every data line — its own
/// header line, and any trailing blank line, don't count (SPEC.md). This pass itself stays
/// single-threaded: it's a cheap `indexOfScalarPos` walk, not the bottleneck (confirmed by
/// profiling: ~1% of this function's total time on a multi-MB partition) — the actual cost is
/// per-row field-splitting and type conversion, which `decodeRowsParallel` distributes.
fn indexDataLines(allocator: std.mem.Allocator, bytes: []const u8) ![]LineRange {
    var lines: std.ArrayList(LineRange) = .empty;
    errdefer lines.deinit(allocator);
    var line_start: usize = 0;
    var first = true;
    while (line_start < bytes.len) {
        const nl = std.mem.indexOfScalarPos(u8, bytes, line_start, '\n') orelse bytes.len;
        const end = std.mem.trimEnd(u8, bytes[line_start..nl], "\r").len + line_start;
        const next_line_start = if (nl < bytes.len) nl + 1 else bytes.len;
        if (first) {
            first = false;
            line_start = next_line_start;
            continue;
        }
        if (end == line_start and next_line_start >= bytes.len) break; // trailing blank line, if any
        try lines.append(allocator, .{ .start = line_start, .end = end });
        line_start = next_line_start;
    }
    return lines.toOwnedSlice(allocator);
}

fn setCell(col: *Column, row: usize, f: Field) !void {
    if (f.isNa()) {
        col.is_null[row] = true;
        switch (col.data) {
            .bools => |a| a[row] = false,
            .ints => |a| a[row] = 0,
            .big_uints => |a| a[row] = 0,
            .floats => |a| a[row] = 0,
            // Allocator-owned, not a literal: `destroyBindData` frees every `.strs` entry. The
            // slot already holds a valid, freeable placeholder (see `allocColumnData`), so a
            // `dupe` failure here (OOM only) leaves it in a still-safe-to-free state.
            .strs => |a| a[row] = try std.heap.c_allocator.dupe(u8, ""),
        }
        return;
    }
    col.is_null[row] = false;
    switch (col.data) {
        .bools => |a| a[row] = std.ascii.eqlIgnoreCase(f.text, "true"),
        .ints => |a| a[row] = std.fmt.parseInt(i128, f.text, 10) catch 0,
        .big_uints => |a| a[row] = std.fmt.parseInt(u128, f.text, 10) catch 0,
        .floats => |a| a[row] = std.fmt.parseFloat(f64, f.text) catch 0,
        .strs => |a| a[row] = try unescape(std.heap.c_allocator, f),
    }
}

/// Decodes rows `[lo, hi)` of `lines` into `columns` at those same row indices — a disjoint
/// slice of each column's array, so concurrent calls for non-overlapping ranges need no
/// synchronization. A `setCell` failure (OOM only) is swallowed, not propagated: `is_null` is
/// already set by the time the one fallible write in `setCell` runs, and every `.strs` slot
/// already holds a valid placeholder (see `allocColumnData`), so skipping the write leaves that
/// one cell NA or empty rather than corrupting the buffer.
fn decodeLineRange(lines: []const LineRange, bytes: []const u8, lo: usize, hi: usize, columns: []Column) void {
    for (lo..hi) |row| {
        const line = bytes[lines[row].start..lines[row].end];
        var pos: usize = 0;
        for (columns) |*col| {
            if (pos > line.len) break;
            const f = nextField(line, &pos, ',');
            setCell(col, row, f) catch {};
        }
    }
}

/// Rows per thread below which spawning isn't worth it — chosen generously (a few chunks'
/// worth), since each row costs at least one allocation (its NA/string placeholder).
const min_rows_per_task = 4096;
/// Same bounded-fixed-array dispatch as `matmul.zig`'s `matmulSimdParallelRawThreads`: a real
/// `std.Thread` per task up to this many, anything past it (or a failed spawn) runs inline on
/// the calling thread instead — never fewer rows get decoded, just serially for the excess.
const max_raw_tasks = 32;

/// Splits `[0, lines.len)` into up to `std.Thread.getCpuCount()` (bounded by `max_raw_tasks`,
/// and skipped below `min_rows_per_task` rows) contiguous row ranges and decodes each with a
/// real `std.Thread`, joining before returning — this is the actual bottleneck `runZsv` itself
/// isn't (confirmed by profiling: for a single pruned partition, `runZsv`'s own seek-and-copy
/// is ~1% of this function's total time; everything else is field-splitting and type
/// conversion, exactly what this distributes).
fn decodeRowsParallel(bytes: []const u8, lines: []const LineRange, columns: []Column) void {
    const cpu_count = std.Thread.getCpuCount() catch 1;
    const wanted_tasks = lines.len / min_rows_per_task;
    const tasks = @max(@as(usize, 1), @min(@min(cpu_count, wanted_tasks), max_raw_tasks));

    if (tasks <= 1) {
        decodeLineRange(lines, bytes, 0, lines.len, columns);
        return;
    }

    var threads: [max_raw_tasks]?std.Thread = @splat(null);
    const base = lines.len / tasks;
    const extra = lines.len % tasks;
    var lo: usize = 0;
    for (0..tasks) |t| {
        const hi = lo + base + @as(usize, if (t < extra) 1 else 0);
        const ran_on_a_real_thread = spawn: {
            threads[t] = std.Thread.spawn(.{}, decodeLineRange, .{ lines, bytes, lo, hi, columns }) catch break :spawn false;
            break :spawn true;
        };
        if (!ran_on_a_real_thread) decodeLineRange(lines, bytes, lo, hi, columns);
        lo = hi;
    }
    for (threads) |maybe_thread| {
        if (maybe_thread) |thread| thread.join();
    }
}

/// `.strs` columns are pre-filled with an owned, freeable empty string at every row, before any
/// decode starts: `decodeLineRange` may run many rows concurrently across threads, and a
/// `setCell` failure (OOM) on one cell must never leave a `.strs` slot holding uninitialized
/// memory — `destroyBindData` frees every element of a `.strs` array unconditionally, and
/// freeing a garbage pointer crashes.
fn allocColumnData(zsv_type: ?ZsvType, row_count: usize) !ColumnData {
    const t = zsv_type orelse return allocStrColumnData(row_count);
    return switch (t) {
        .bool => .{ .bools = try std.heap.c_allocator.alloc(bool, row_count) },
        .str => allocStrColumnData(row_count),
        .f32, .f64 => .{ .floats = try std.heap.c_allocator.alloc(f64, row_count) },
        .u128 => .{ .big_uints = try std.heap.c_allocator.alloc(u128, row_count) },
        else => .{ .ints = try std.heap.c_allocator.alloc(i128, row_count) }, // every other int width
    };
}

fn allocStrColumnData(row_count: usize) !ColumnData {
    const a = try std.heap.c_allocator.alloc([]const u8, row_count);
    errdefer std.heap.c_allocator.free(a);
    var filled: usize = 0;
    errdefer for (a[0..filled]) |s| std.heap.c_allocator.free(s);
    while (filled < row_count) : (filled += 1) a[filled] = try std.heap.c_allocator.dupe(u8, "");
    return .{ .strs = a };
}

/// Declares columns and types only — the actual decode is deferred to `initGlobal`, which
/// runs after `filterPushdown` has had a chance to narrow `partition` from a `WHERE` clause
/// (see that callback's own doc comment for why: by the time `bind` returns, the real work
/// would already be done, too early for a filter discovered afterward to still help).
fn bind(
    info: v2.duckdb_v2_function_bind_info_handle,
    result: v2.duckdb_v2_table_function_bind_info_handle,
    context: v2.duckdb_v2_context_handle,
    err: *v2.duckdb_v2_error_info_handle,
) callconv(.c) void {
    const io = std.Io.Threaded.global_single_threaded.io();

    // `path` has no default (see `register`), so DuckDB never calls `bind` with it NULL.
    const path = (copyOptionalArgString(info, 0, err) catch return) orelse return;
    const explicit_partition = copyOptionalArgString(info, 1, err) catch {
        std.heap.c_allocator.free(path);
        return;
    };

    const header = readHeaderCells(io, path) catch |e| {
        failWith(err, @errorName(e));
        std.heap.c_allocator.free(path);
        if (explicit_partition) |p| std.heap.c_allocator.free(p);
        return;
    };
    defer std.heap.c_allocator.free(header.owned_line);
    defer std.heap.c_allocator.free(header.cells);

    const columns = std.heap.c_allocator.alloc(Column, header.cells.len) catch {
        std.heap.c_allocator.free(path);
        if (explicit_partition) |p| std.heap.c_allocator.free(p);
        return;
    };
    var declared: usize = 0;
    var partition_column_index: ?usize = null;
    for (header.cells, 0..) |cell, i| {
        const type_id: v2.DUCKDB_V2_LOGICAL_TYPE_ID = if (cell.type) |t| t.duckdbTypeId() else .LOGICAL_TYPE_ID_VARCHAR;
        var duck_type: v2.duckdb_v2_logical_type_handle = undefined;
        if (helpers.createTypeFromId(context, type_id, &duck_type, err) != .ERROR_NONE) break;
        defer _ = v2.duckdb_v2_logical_type_destroy(&duck_type);
        const name = std.heap.c_allocator.dupe(u8, cell.name) catch break;
        const col_name = helpers.str(name);
        if (v2.duckdb_v2_table_function_bind_add_result_column(result, &col_name, duck_type, err) != .ERROR_NONE) {
            std.heap.c_allocator.free(name);
            break;
        }
        // Empty placeholders — `initGlobal` replaces these once it knows the real row count.
        // `destroyBindData` must always find something freeable here, even for a query that
        // never executes past `bind` (e.g. EXPLAIN): never leave these `undefined`.
        columns[i] = .{
            .name = name,
            .zsv_type = cell.type,
            .data = allocColumnData(cell.type, 0) catch break,
            .is_null = std.heap.c_allocator.alloc(bool, 0) catch break,
        };
        declared += 1;
        if (cell.is_partition) partition_column_index = i;
    }
    if (declared != header.cells.len) {
        for (columns[0..declared]) |col| {
            std.heap.c_allocator.free(col.name);
            std.heap.c_allocator.free(col.is_null);
            switch (col.data) {
                .bools => |a| std.heap.c_allocator.free(a),
                .ints => |a| std.heap.c_allocator.free(a),
                .big_uints => |a| std.heap.c_allocator.free(a),
                .floats => |a| std.heap.c_allocator.free(a),
                .strs => |a| std.heap.c_allocator.free(a),
            }
        }
        std.heap.c_allocator.free(columns);
        std.heap.c_allocator.free(path);
        if (explicit_partition) |p| std.heap.c_allocator.free(p);
        return;
    }

    const partition_copy = if (explicit_partition) |p| std.heap.c_allocator.dupe(u8, p) catch null else null;
    const data = std.heap.c_allocator.create(BindData) catch return;
    data.* = .{
        .columns = columns,
        .row_count = 0,
        .path = path,
        .explicit_partition = explicit_partition,
        .partition = partition_copy,
        .partition_column_index = partition_column_index,
    };
    var boxed: v2.duckdb_v2_opaque = .{ .ptr = data, .destroy = destroyBindData, .equals = null };
    _ = v2.duckdb_v2_function_bind_set_bind_data(info, &boxed, err);
}

/// Narrows `bind_data.partition` from a `WHERE` filter on the file's own partition column,
/// when the caller didn't already pass an explicit `partition` argument. Only `=` and `IN`
/// are translated — never a range (`BETWEEN`, `<`, `>=`, ...). SPEC.md is explicit that zsv's
/// partition blocks "need not be sorted": its own `a..b` syntax means "the blocks from `a` to
/// `b` *in file order*", not "values between a and b". Translating a SQL range filter onto
/// that syntax would silently return wrong (incomplete) results for a file whose blocks
/// aren't stored in value order — unlike `=`/`IN`, which select by value regardless of block
/// order and are always exact.
fn filterPushdown(
    info: v2.duckdb_v2_table_function_filter_pushdown_info_handle,
    context: v2.duckdb_v2_context_handle,
    err: *v2.duckdb_v2_error_info_handle,
) callconv(.c) void {
    _ = context;
    var bind_data_ptr: ?*anyopaque = null;
    if (v2.duckdb_v2_table_function_filter_pushdown_get_bind_data(info, &bind_data_ptr, err) != .ERROR_NONE) return;
    // SAFETY: `bind` stored a `BindData` as this function's bind data.
    const bind_data: *BindData = @ptrCast(@alignCast(bind_data_ptr.?));

    if (bind_data.explicit_partition != null) return; // caller already chose; don't second-guess it
    const partition_col = bind_data.partition_column_index orelse return; // no partition column at all
    if (bind_data.partition != null) return; // already narrowed by an earlier pushdown call

    var filter_count: u64 = 0;
    if (v2.duckdb_v2_table_function_filter_pushdown_get_filter_count(info, &filter_count, err) != .ERROR_NONE) return;

    for (0..filter_count) |i| {
        var filter: v2.duckdb_v2_expression_handle = undefined;
        if (v2.duckdb_v2_table_function_filter_pushdown_get_filter(info, i, &filter, err) != .ERROR_NONE) continue;
        var ftype: v2.DUCKDB_V2_EXPRESSION_TYPE = undefined;
        if (v2.duckdb_v2_expression_get_type(filter, &ftype, err) != .ERROR_NONE) continue;

        const partition_str = switch (ftype) {
            .EXPRESSION_TYPE_COMPARE_EQUAL => equalPartitionValue(info, filter, partition_col, err),
            .EXPRESSION_TYPE_COMPARE_IN => inPartitionValues(info, filter, partition_col, err),
            else => null,
        } orelse continue;

        bind_data.partition = partition_str;
        _ = v2.duckdb_v2_table_function_filter_pushdown_accept(info, i, err);
        return; // one matched filter is enough; a second would need intersecting value sets
    }
}

/// A raw `EXPRESSION_TYPE_BOUND_COLUMN_REF` index indexes the columns a query's filters
/// reference, not our own declared columns — `get_column_index` resolves it to our index
/// (the one `partition_col` is already in).
fn resolvedColumnIndex(info: v2.duckdb_v2_table_function_filter_pushdown_info_handle, raw_index: u64, err: *v2.duckdb_v2_error_info_handle) ?u64 {
    var resolved: u64 = undefined;
    if (v2.duckdb_v2_table_function_filter_pushdown_get_column_index(info, raw_index, &resolved, err) != .ERROR_NONE) return null;
    return resolved;
}

/// `col = const` or `const = col` on `partition_col` → the constant's text, owned. `null` if
/// this filter isn't that shape at all.
fn equalPartitionValue(info: v2.duckdb_v2_table_function_filter_pushdown_info_handle, filter: v2.duckdb_v2_expression_handle, partition_col: usize, err: *v2.duckdb_v2_error_info_handle) ?[]const u8 {
    var left: v2.duckdb_v2_expression_handle = undefined;
    var right: v2.duckdb_v2_expression_handle = undefined;
    if (v2.duckdb_v2_expression_get_child(filter, 0, &left, err) != .ERROR_NONE) return null;
    if (v2.duckdb_v2_expression_get_child(filter, 1, &right, err) != .ERROR_NONE) return null;

    const value = columnMatchConstant(info, left, right, partition_col, err) orelse
        columnMatchConstant(info, right, left, partition_col, err) orelse return null;
    return valueToOwnedString(value, err);
}

/// If `maybe_col` is a reference to `partition_col` and `maybe_const` is a constant, that
/// constant's value; else `null`.
fn columnMatchConstant(info: v2.duckdb_v2_table_function_filter_pushdown_info_handle, maybe_col: v2.duckdb_v2_expression_handle, maybe_const: v2.duckdb_v2_expression_handle, partition_col: usize, err: *v2.duckdb_v2_error_info_handle) ?v2.duckdb_v2_value_handle {
    var col_type: v2.DUCKDB_V2_EXPRESSION_TYPE = undefined;
    if (v2.duckdb_v2_expression_get_type(maybe_col, &col_type, err) != .ERROR_NONE) return null;
    if (col_type != .EXPRESSION_TYPE_BOUND_COLUMN_REF) return null;
    var raw_col_index: u64 = undefined;
    if (v2.duckdb_v2_expression_column_ref_get_index(maybe_col, &raw_col_index, err) != .ERROR_NONE) return null;
    const col_index = resolvedColumnIndex(info, raw_col_index, err) orelse return null;
    if (col_index != partition_col) return null;

    var const_type: v2.DUCKDB_V2_EXPRESSION_TYPE = undefined;
    if (v2.duckdb_v2_expression_get_type(maybe_const, &const_type, err) != .ERROR_NONE) return null;
    if (const_type != .EXPRESSION_TYPE_VALUE_CONSTANT) return null;
    var value: v2.duckdb_v2_value_handle = undefined;
    if (v2.duckdb_v2_expression_constant_get_value(maybe_const, &value, err) != .ERROR_NONE) return null;
    return value;
}

/// `col IN (v1, v2, ...)` on `partition_col` → "v1,v2,..." (zsv's own value-list syntax),
/// owned. `null` if this filter isn't that shape at all.
fn inPartitionValues(info: v2.duckdb_v2_table_function_filter_pushdown_info_handle, filter: v2.duckdb_v2_expression_handle, partition_col: usize, err: *v2.duckdb_v2_error_info_handle) ?[]const u8 {
    var child_count: u64 = undefined;
    if (v2.duckdb_v2_expression_get_child_count(filter, &child_count, err) != .ERROR_NONE) return null;
    if (child_count < 2) return null;
    var tested: v2.duckdb_v2_expression_handle = undefined;
    if (v2.duckdb_v2_expression_get_child(filter, 0, &tested, err) != .ERROR_NONE) return null;
    var tested_type: v2.DUCKDB_V2_EXPRESSION_TYPE = undefined;
    if (v2.duckdb_v2_expression_get_type(tested, &tested_type, err) != .ERROR_NONE) return null;
    if (tested_type != .EXPRESSION_TYPE_BOUND_COLUMN_REF) return null;
    var raw_tested_index: u64 = undefined;
    if (v2.duckdb_v2_expression_column_ref_get_index(tested, &raw_tested_index, err) != .ERROR_NONE) return null;
    const tested_index = resolvedColumnIndex(info, raw_tested_index, err) orelse return null;
    if (tested_index != partition_col) return null;

    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(std.heap.c_allocator);
    for (1..child_count) |i| {
        var candidate: v2.duckdb_v2_expression_handle = undefined;
        if (v2.duckdb_v2_expression_get_child(filter, i, &candidate, err) != .ERROR_NONE) return null;
        var candidate_type: v2.DUCKDB_V2_EXPRESSION_TYPE = undefined;
        if (v2.duckdb_v2_expression_get_type(candidate, &candidate_type, err) != .ERROR_NONE) return null;
        if (candidate_type != .EXPRESSION_TYPE_VALUE_CONSTANT) return null;
        var value: v2.duckdb_v2_value_handle = undefined;
        if (v2.duckdb_v2_expression_constant_get_value(candidate, &value, err) != .ERROR_NONE) return null;
        const text = valueToOwnedString(value, err) orelse return null;
        defer std.heap.c_allocator.free(text);
        if (i > 1) list.append(std.heap.c_allocator, ',') catch return null;
        list.appendSlice(std.heap.c_allocator, text) catch return null;
    }
    return list.toOwnedSlice(std.heap.c_allocator) catch null;
}

/// `value`'s plain textual form, owned — zsv's partition values are bare text (e.g. `2024`,
/// never quoted), so `duckdb_v2_value_to_string`'s "human-readable" rendering is exactly what
/// a numeric partition column needs. Not attempted for a `str` partition column — SQL text
/// values can contain the separators zsv's own `--partition` syntax uses, and getting that
/// escaping right isn't worth it for what's already a narrow optimization.
fn valueToOwnedString(value: v2.duckdb_v2_value_handle, err: *v2.duckdb_v2_error_info_handle) ?[]const u8 {
    var buf: [128]u8 = undefined;
    var len: u64 = undefined;
    if (v2.duckdb_v2_value_to_string(value, &buf, buf.len, &len, err) != .ERROR_NONE) return null;
    if (len >= buf.len) return null; // truncated; decline rather than risk a malformed partition string
    if (std.mem.indexOfAny(u8, buf[0..len], "%{}|@~\",")) |_| return null; // needs escaping zsv's syntax doesn't get from us
    return std.heap.c_allocator.dupe(u8, buf[0..len]) catch null;
}

/// Decodes the whole (now possibly partition-pruned) file — deferred this far specifically so
/// `filterPushdown` has already run and had its chance to narrow `bind_data.partition` from a
/// `WHERE` clause before this, the actually expensive step, happens.
fn initGlobal(
    info: v2.duckdb_v2_table_function_init_global_info_handle,
    context: v2.duckdb_v2_context_handle,
    err: *v2.duckdb_v2_error_info_handle,
) callconv(.c) void {
    _ = context;
    var bind_data_ptr: ?*anyopaque = null;
    if (v2.duckdb_v2_table_function_init_global_get_bind_data(info, &bind_data_ptr, err) != .ERROR_NONE) return;
    // SAFETY: `bind` stored a `BindData` as this function's bind data.
    const bind_data: *BindData = @ptrCast(@alignCast(bind_data_ptr.?));

    const io = std.Io.Threaded.global_single_threaded.io();
    const partition = bind_data.partition orelse bind_data.explicit_partition;
    const bytes = (runZsv(io, bind_data.path, partition, err) catch |e| {
        failWith(err, @errorName(e));
        return;
    }) orelse return; // runZsv already set err with zsv's own reason
    defer std.heap.c_allocator.free(bytes);

    const lines = indexDataLines(std.heap.c_allocator, bytes) catch |e| {
        failWith(err, @errorName(e));
        return;
    };
    defer std.heap.c_allocator.free(lines);
    const row_count = lines.len;
    for (bind_data.columns) |*col| {
        const new_is_null = std.heap.c_allocator.alloc(bool, row_count) catch return;
        const new_data = allocColumnData(col.zsv_type, row_count) catch {
            std.heap.c_allocator.free(new_is_null);
            return;
        };
        std.heap.c_allocator.free(col.is_null);
        switch (col.data) {
            .bools => |a| std.heap.c_allocator.free(a),
            .ints => |a| std.heap.c_allocator.free(a),
            .big_uints => |a| std.heap.c_allocator.free(a),
            .floats => |a| std.heap.c_allocator.free(a),
            .strs => |a| std.heap.c_allocator.free(a), // empty placeholder; no elements to free individually
        }
        col.is_null = new_is_null;
        col.data = new_data;
    }
    decodeRowsParallel(bytes, lines, bind_data.columns);
    bind_data.row_count = row_count;

    const state = std.heap.c_allocator.create(GlobalState) catch return;
    state.* = .{ .pos = 0 };
    var boxed: v2.duckdb_v2_opaque = .{ .ptr = state, .destroy = destroyGlobalState, .equals = null };
    _ = v2.duckdb_v2_table_function_init_global_set_global_state(info, &boxed, err);
}

fn writeColumn(vec: v2.duckdb_v2_vector_handle, col: Column, start: usize, emit: usize, context: v2.duckdb_v2_context_handle, err: *v2.duckdb_v2_error_info_handle) !void {
    for (0..emit) |i| {
        const row = start + i;
        if (col.is_null[row]) {
            if (v2.duckdb_v2_vector_set_null(vec, i, err) != .ERROR_NONE) return error.FailedToSetNull;
        }
    }
    switch (col.data) {
        .strs => |a| {
            for (0..emit) |i| {
                if (col.is_null[start + i]) continue;
                var value: v2.duckdb_v2_value_handle = undefined;
                if (helpers.createVarcharValue(context, a[start + i], &value, err) != .ERROR_NONE) return error.FailedToCreateValue;
                defer _ = v2.duckdb_v2_value_destroy(&value);
                if (v2.duckdb_v2_vector_set_value(vec, i, value, err) != .ERROR_NONE) return error.FailedToSetValue;
            }
        },
        else => {
            var data_ptr: ?*anyopaque = null;
            if (v2.duckdb_v2_vector_get_data_mutable(vec, &data_ptr, err) != .ERROR_NONE) return error.FailedToGetData;
            switch (col.data) {
                .bools => |a| {
                    const out: [*]bool = @ptrCast(@alignCast(data_ptr.?));
                    for (0..emit) |i| out[i] = a[start + i];
                },
                .floats => |a| {
                    if (col.zsv_type == .f32) {
                        const out: [*]f32 = @ptrCast(@alignCast(data_ptr.?));
                        for (0..emit) |i| out[i] = @floatCast(a[start + i]);
                    } else {
                        const out: [*]f64 = @ptrCast(@alignCast(data_ptr.?));
                        for (0..emit) |i| out[i] = a[start + i];
                    }
                },
                .big_uints => |a| {
                    const out: [*]v2.duckdb_v2_uhugeint_t = @ptrCast(@alignCast(data_ptr.?));
                    for (0..emit) |i| {
                        const v = a[start + i];
                        out[i] = .{ .lower = @truncate(v), .upper = @truncate(v >> 64) };
                    }
                },
                .ints => |a| switch (col.zsv_type orelse .i64) {
                    .i8, .u8 => {
                        const out: [*]i8 = @ptrCast(@alignCast(data_ptr.?));
                        for (0..emit) |i| out[i] = @truncate(a[start + i]);
                    },
                    .i16, .u16 => {
                        const out: [*]i16 = @ptrCast(@alignCast(data_ptr.?));
                        for (0..emit) |i| out[i] = @truncate(a[start + i]);
                    },
                    .i32, .u32 => {
                        const out: [*]i32 = @ptrCast(@alignCast(data_ptr.?));
                        for (0..emit) |i| out[i] = @truncate(a[start + i]);
                    },
                    .i64, .u64 => {
                        const out: [*]i64 = @ptrCast(@alignCast(data_ptr.?));
                        for (0..emit) |i| out[i] = @truncate(a[start + i]);
                    },
                    .i128 => {
                        const out: [*]v2.duckdb_v2_hugeint_t = @ptrCast(@alignCast(data_ptr.?));
                        for (0..emit) |i| {
                            const v: u128 = @bitCast(a[start + i]);
                            out[i] = .{ .lower = @truncate(v), .upper = @bitCast(@as(u64, @truncate(v >> 64))) };
                        }
                    },
                    else => unreachable,
                },
                else => unreachable,
            }
        },
    }
}

fn exec(
    info: v2.duckdb_v2_table_function_exec_info_handle,
    context: v2.duckdb_v2_context_handle,
    err: *v2.duckdb_v2_error_info_handle,
) callconv(.c) void {
    var bind_data_ptr: ?*anyopaque = null;
    if (v2.duckdb_v2_table_function_exec_get_bind_data(info, &bind_data_ptr, err) != .ERROR_NONE) return;
    // SAFETY: `bind` stored a `BindData` as this function's bind data.
    const bind_data: *BindData = @ptrCast(@alignCast(bind_data_ptr.?));

    var state_ptr: ?*anyopaque = null;
    if (v2.duckdb_v2_table_function_exec_get_global_state(info, &state_ptr, err) != .ERROR_NONE) return;
    // SAFETY: `initGlobal` stored a `GlobalState` as this function's global state.
    const state: *GlobalState = @ptrCast(@alignCast(state_ptr.?));

    var chunk: v2.duckdb_v2_data_chunk_handle = undefined;
    if (v2.duckdb_v2_table_function_exec_get_output_chunk(info, &chunk, err) != .ERROR_NONE) return;

    const remaining = bind_data.row_count - state.pos;
    const emit = @min(remaining, max_rows_per_chunk);

    for (bind_data.columns, 0..) |col, ci| {
        var vec: v2.duckdb_v2_vector_handle = undefined;
        if (v2.duckdb_v2_data_chunk_get_vector(chunk, ci, &vec, err) != .ERROR_NONE) return;
        if (v2.duckdb_v2_vector_set_size(vec, emit, err) != .ERROR_NONE) return;
        if (emit > 0) writeColumn(vec, col, state.pos, emit, context, err) catch return;
    }
    state.pos += emit;
}

/// Register the zig_v2_read_zsv table function against the v2 extension being loaded.
pub fn register(input: *const v2.duckdb_v2_extension_input) !void {
    const err = input.err orelse return error.MissingErrorSlot;

    var function: v2.duckdb_v2_table_function_handle = undefined;
    if (v2.duckdb_v2_table_function_create(helpers.factory(input.context, err) orelse return error.FailedToGetFactory, &function, err) != .ERROR_NONE) {
        return error.FailedToCreateFunction;
    }
    defer _ = v2.duckdb_v2_table_function_destroy(&function);

    const fn_name = helpers.str("zig_v2_read_zsv");
    if (v2.duckdb_v2_table_function_set_name(function, &fn_name, err) != .ERROR_NONE) {
        return error.FailedToSetName;
    }

    var varchar_type: v2.duckdb_v2_logical_type_handle = undefined;
    if (helpers.createTypeFromId(input.context, .LOGICAL_TYPE_ID_VARCHAR, &varchar_type, err) != .ERROR_NONE) {
        return error.FailedToCreateType;
    }
    defer _ = v2.duckdb_v2_logical_type_destroy(&varchar_type);

    var sig: v2.duckdb_v2_function_signature_handle = undefined;
    if (v2.duckdb_v2_table_function_get_signature(function, &sig, err) != .ERROR_NONE) {
        return error.FailedToGetSignature;
    }
    const path_name = helpers.str("path");
    if (v2.duckdb_v2_function_signature_add_parameter(sig, &path_name, varchar_type, null, .FUNCTION_PARAMETER_KIND_STANDARD, err) != .ERROR_NONE) {
        return error.FailedToAddParameter;
    }

    var null_partition: v2.duckdb_v2_value_handle = undefined;
    const factory = helpers.factory(input.context, err) orelse return error.FailedToGetFactory;
    if (v2.duckdb_v2_value_create_null(factory, varchar_type, &null_partition, err) != .ERROR_NONE) {
        return error.FailedToCreateDefault;
    }
    defer _ = v2.duckdb_v2_value_destroy(&null_partition);
    const partition_name = helpers.str("partition");
    if (v2.duckdb_v2_function_signature_add_parameter(sig, &partition_name, varchar_type, null_partition, .FUNCTION_PARAMETER_KIND_STANDARD, err) != .ERROR_NONE) {
        return error.FailedToAddParameter;
    }

    if (v2.duckdb_v2_table_function_set_bind_callback(function, &bind, err) != .ERROR_NONE) {
        return error.FailedToSetBindCallback;
    }
    if (v2.duckdb_v2_table_function_set_filter_pushdown_callback(function, &filterPushdown, err) != .ERROR_NONE) {
        return error.FailedToSetFilterPushdownCallback;
    }
    if (v2.duckdb_v2_table_function_set_init_global_callback(function, &initGlobal, err) != .ERROR_NONE) {
        return error.FailedToSetInitGlobalCallback;
    }
    if (v2.duckdb_v2_table_function_set_exec_callback(function, &exec, err) != .ERROR_NONE) {
        return error.FailedToSetExecCallback;
    }

    var docs: v2.duckdb_v2_function_docs_handle = undefined;
    if (v2.duckdb_v2_table_function_get_docs(function, &docs, err) != .ERROR_NONE) return error.FailedToGetDocs;
    helpers.setDocs(docs, .{
        .description = "Reads a zsv file (codeberg.org/jangorecki/zsv): a csv whose header row carries a type/index/partition schema. Columns come back typed from the header. `partition` (e.g. '2024' or '2024..2026') seeks straight to that block instead of scanning the whole file.",
        .examples = &.{
            .{ .sql = "SELECT * FROM zig_v2_read_zsv('data.zsv');" },
            .{ .title = "One partition only", .sql = "SELECT * FROM zig_v2_read_zsv('data.zsv', partition := '2024');" },
        },
        .categories = &.{"table"},
    }, err) catch return error.FailedToSetDocs;

    if (v2.duckdb_v2_extension_register_table_function(input.extension, function, err) != .ERROR_NONE) {
        return error.FailedToRegisterFunction;
    }
}
