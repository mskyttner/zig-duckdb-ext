///! Speculative, fully isolated v2-poc demo: `read_zpq(path, schema := MAP{})`, built directly on
///! zpq's `core.parquet`/`core.filter` surface (footer parsing, per-column-chunk decode) rather
///! than its `core.scan` aggregate-pipeline worker pool or its `io.*` surface (S3/TLS/epoll) — see
///! docs/rationale for the investigation that scoped this to exactly that subset, and
///! build.zig.zon's `.zpq` entry for the live confirmation that `io.*`/BoringSSL never actually
///! compile from this file alone.
///!
///! Multi-column (Phase 1 of PLAN-zpq-multi.md): `schema` is a named `MAP(VARCHAR, STRUCT(name
///! VARCHAR, type VARCHAR))` parameter, modeled on native `read_parquet`'s own `schema` argument
///! — keys are file column names, each entry's `name` renames the output column and `type` must
///! be `'BIGINT'` (this PoC is still INT64-only per Phase 2's own scope, not yet attempted). An
///! empty/omitted `schema` (its default) selects every INT64-eligible leaf column in the file, in
///! schema order, unrenamed — closer to native `read_parquet`'s own no-`schema` behavior than a
///! required argument would be. Filter pushdown (below) stays single-column-only on purpose:
///! generalizing `filterCompact` to keep every column's output array aligned under a pushed-down
///! filter is real additional logic (see PLAN-zpq-multi.md's own Phase 1.6) that this prototype
///! doesn't attempt — `pushdown` declines every filter outright once more than one column is
///! selected, so DuckDB's own executor re-applies it afterward instead, correctness preserved.
///!
///! Builds as its own separate `.duckdb_extension` (`zig build v2-poc-zpq`), entirely independent
///! of `init_v2_poc.zig`/`zig_ext_v2_poc` — same full-isolation reasoning as
///! `init_v2_poc_braille.zig`/`init_v2_poc_stipple.zig`: this is the only place in the project
///! pulling in `zpq`, so nothing else is ever affected if it has trouble building or fetching.
///!
///! Deliberately narrow: one INT64 column, REQUIRED or singly-OPTIONAL (max_def <= 1), never
///! repeated; no row_gate. `bind` reads only the footer (a fixed-size tail read, not the whole
///! file — see `readFooter`); `exec` positionally reads each row group's own column-chunk byte
///! range on demand, off the one file handle `bind` opened and every thread shares (`pread`-style
///! positioned reads carry their own offset per call, so this needs no locking — see
///! PLAN-zpq-parallel.md's profiling section for why this replaced an earlier whole-file
///! `readFileAlloc`). OPTIONAL support isn't a nice-to-have —
///! DuckDB's own `COPY ... TO PARQUET` emits columns as
///! OPTIONAL by default (confirmed live: a REQUIRED-only first cut rejected every file DuckDB
///! itself writes). Extending beyond max_def <= 1 (nested/repeated) is follow-up work.
///!
///! Tuned to parity with DuckDB's own single-threaded native `read_parquet` on a 10M-row column
///! (confirmed live, both at 0.06s): decode straight into the output vector's own buffer instead
///! of through a stack copy, reset the per-scan arena after each row group instead of letting
///! zpq's scratch allocations accumulate across all of them, and vectorize the validity-bit
///! writer (`writeValidityBits` below: one `@reduce(.Or, ...)` per 64-row word instead of 64
///! scalar read-modify-writes) — see git history for the step-by-step benchmark progression.
///!
///! Filter pushdown (`pushdown` below, up to `max_pushdown_filters` recognized comparisons of
///! `value <op> constant`): two independent layers, both built on zpq's `core.filter` surface, not
///! `core.scan`'s aggregate engine —
///!   - Whole-row-group skip: `filter_prune.pruneRowGroup` judges a row group from its column
///!     chunk statistics alone (min/max/null_count), before any decode. `unknown`/`keep` still
///!     decode normally; `skip` means the row group's bytes are never even read off disk, let
///!     alone decoded; `always_match` (a full-match proof) skips the per-row
///!     recheck below for that row group's rows, since they're already known to all pass.
///!   - Per-row filter + compaction: no page-level statistics are wired (that would need the
///!     footer's ColumnIndex/OffsetIndex, out of scope here), so a `keep`/`unknown` row group
///!     still decodes in full; a `SelectionVector` then marks which decoded rows actually pass
///!     (a NULL row never passes any comparison — standard SQL filter semantics), and its
///!     iterator walks the marked rows in order while `filterCompact` compacts them down in
///!     place inside the output vector's own buffer (same no-extra-copy approach `exec`'s
///!     unfiltered path already uses for decode).
///! Only `pruneRowGroup`'s metadata-only judgment is ever allowed to be an under-approximation
///! (an OOM mid-`ast.join` falls back to a single leaf instead of the full AND, which only prunes
///! less — always safe). The per-row step has no such fallback: an OOM building the
///! `SelectionVector` fails the query with a real error instead of silently returning unfiltered
///! rows, since skipping the filter there would be a correctness bug, not just a slower query.
///!
///! Parallel row-group scanning (see PLAN-zpq-parallel.md for the scoping, and why zpq's own
///! `core.scan` engine isn't reused for this): `GlobalState` holds only an atomic "next row group
///! to claim" counter over the shared, read-only `BindData` — `ColumnChunkReader(i64)` already
///! carries no state across row groups, so there's nothing else to share. Each thread's own
///! `LocalState` holds its own arena/reader/`row_group_always_match`, claimed via
///! `claimNextRowGroup`'s `fetchAdd`, so no two threads ever decode the same row group and no
///! locking is needed in `exec` itself. `partition_data` reports the claimed row-group index as
///! the batch index — row groups already have a stable file order, so the index doubles as the
///! batch index for free, keeping output in file order under `preserve_insertion_order`.
const std = @import("std");
const v2 = @import("duckdb_v2_api");
const build_options = @import("build_options");
const helpers = @import("v2_helpers");
const zpq = @import("zpq");

const schema = zpq.core.schema;
const metadata = zpq.core.parquet.metadata;
const column = zpq.core.parquet.column;
const ast = zpq.core.filter.ast;
const prune = zpq.core.filter.prune;
const selection = zpq.core.filter.selection;
const decimal = zpq.core.parquet.decimal;

const Err = *v2.duckdb_v2_error_info_handle;

fn fail(err: Err, code: v2.DUCKDB_V2_ERROR, comptime fmt: []const u8, args: anytype) void {
    var buf: [200]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..0];
    _ = v2.duckdb_v2_error_info_set_code(err.*, code);
    _ = helpers.setErrorText(err.*, msg);
}

/// Parquet's fixed trailer layout: 4-byte little-endian footer length, then the 4-byte "PAR1"
/// magic, both at the very end of the file. `readFooter` below reads exactly these two fields
/// without reading the whole file.
const footer_tail_len: usize = 8;
const parquet_magic: [4]u8 = .{ 'P', 'A', 'R', '1' };

/// DuckDB's own `STANDARD_VECTOR_SIZE`. A larger value (122880, the row-group size
/// duckdb.org/docs/2.0/guides/performance/file_formats found fastest for writes) was tried here —
/// genuinely honored by `vector_set_size` with no filter, or with a filter this file's own
/// `pushdown` accepts, matching native `read_parquet` exactly and with no measurable timing
/// difference either way (the scaling gap it was tried against lives elsewhere — see
/// PLAN-zpq-parallel.md). But it crashes ("Vector::SetSize out of range... capacity 2048")
/// whenever a filter is NOT pushed down and DuckDB's own executor applies it after the scan
/// instead — confirmed live while prototyping multi-column `schema` support, where `pushdown`
/// declines every filter on purpose (see this file's module doc comment), and reproduced on the
/// single-column path too with any filter `recognize` doesn't understand (e.g. `a % 2 = 0`): the
/// physical FILTER operator DuckDB inserts downstream apparently ties the scan's own chunk to a
/// fixed, standard-size buffer regardless of what `vector_set_size` is asked to reserve. Not
/// safe in every pipeline shape this function can end up in, so back to 2048 — the one value
/// guaranteed safe everywhere, since it's what every other chunk in the engine assumes.
const max_rows_per_batch = 2048;

/// The constant side of a recognized pushdown predicate, one variant per `PhysicalType` — a
/// filtered column can be any of them now (Phase 2.7), not just INT64. Picked at recognition
/// time from the *column's own* resolved physical type, never from whichever `value_get_*`
/// happens not to error: `duckdb_v2_value_get_bigint`'s own doc comment says a value of a
/// different type is converted through the default cast set, so it does NOT fail for a
/// FLOAT/DOUBLE/BOOLEAN constant — it silently casts it, which would have made the wrong
/// comparison look "recognized" if that incidental success were trusted instead.
// Its own tag enum, not `union(PhysicalType)`: BLOB is never recognized as a pushdown filter
// (see `recognize`'s own `.blob => return null` arm), so there's no value to hold for it —
// tying this union to `PhysicalType` directly would require a field for every variant of that
// enum, including the one this can never produce.
//
// `.varchar` is the one owned, heap-allocated variant (`std.heap.c_allocator`, freed in
// `destroyBindData`) — every other variant is a plain scalar copied by value. A VARCHAR
// constant's bytes, from `duckdb_v2_value_get_varchar`, are only a *borrowed* view valid until
// `value_destroy`, which `pushdown` already calls on the constant before returning — so
// `recognize` dupes them (same pattern `copyArgString` already uses) rather than keep a
// dangling view.
const FilterValue = union(enum) { boolean: bool, int32: i32, int64: i64, float: f32, double: f64, varchar: []const u8 };

/// A recognized `<column> <op> constant` pushdown predicate, independent of DuckDB's own
/// `v2.duckdb_v2_expression_handle` (which doesn't outlive the `pushdown` callback) and of zpq's
/// `ast.Leaf(T)` (which needs `col_idx` — not known as a fixed constant here the way a literal
/// struct field would be, since it's `bind_data.cols[declared_col].col_idx`, resolved per file at
/// bind time). `declared_col` is a position into `bind_data.cols` (which of the *selected*
/// columns this filter applies to), not the file's own `col_idx` — needed both to build that
/// `ast.Leaf` in `claimNextRowGroup` and to index the right decoded array in `exec`/
/// `filterAndCompactAll`.
const FilterSpec = struct { declared_col: usize, op: ast.Operator, value: FilterValue };
const max_pushdown_filters = 4;

const BindData = struct {
    /// Opened once here, shared read-only by every thread's `claimNextRowGroup` for its own
    /// positioned reads — see this file's module doc comment for why that needs no locking.
    file: std.Io.File,
    file_len: u64,
    /// Backs `meta`'s internal slices (parsed straight out of this buffer, never copied) — must
    /// outlive it, same lifetime rule the old whole-file `file_bytes` had, just sized to the
    /// footer alone now instead of the whole file.
    footer_bytes: []u8,
    meta: schema.FileMetaData,
    /// One entry per result column, in output order — resolved from the explicit `schema` MAP
    /// argument, or every leaf whose physical type this PoC supports when it's empty. Owned
    /// (`std.heap.c_allocator`).
    cols: []ResolvedColumn,
    /// May reference any of `cols`, not just the first (Phase 1.6) — see `destroyBindData` for
    /// why any `.varchar` entry here needs its own cleanup, unlike every other filter value.
    filters: [max_pushdown_filters]FilterSpec = undefined,
    filter_count: usize = 0,
};

fn destroyBindData(ptr: *anyopaque) callconv(.c) void {
    const data: *BindData = @ptrCast(@alignCast(ptr));
    // The first (and only) owned filter value this file has — every other `FilterValue` variant
    // is a plain scalar with nothing to free.
    for (data.filters[0..data.filter_count]) |spec| {
        if (spec.value == .varchar) std.heap.c_allocator.free(spec.value.varchar);
    }
    data.meta.deinit(std.heap.c_allocator);
    std.heap.c_allocator.free(data.footer_bytes);
    std.heap.c_allocator.free(data.cols);
    data.file.close(std.Io.Threaded.global_single_threaded.io());
    std.heap.c_allocator.destroy(data);
}

/// Shared by every thread of one scan. The only thing that needs sharing: which row group
/// hasn't been claimed yet — see this file's own module doc comment on why nothing else does.
const GlobalState = struct {
    next_rg: std.atomic.Value(usize),
};

fn destroyGlobalState(ptr: *anyopaque) callconv(.c) void {
    const state: *GlobalState = @ptrCast(@alignCast(ptr));
    std.heap.c_allocator.destroy(state);
}

/// Phase 2 of PLAN-zpq-multi.md: the fixed-width physical types `ColumnChunkReader(T)` already
/// supports (confirmed by reading `column.zig`'s own `PlainDecoderFor` — `T` is one of `i32`,
/// `i64`, `f32`, `f64`, `bool`, or `[]const u8`), plus (Phase 2 item 4, investigated before
/// coding, not assumed) `[]const u8` itself for `BYTE_ARRAY`/`FIXED_LEN_BYTE_ARRAY` — a fixed-
/// size slice *header*, so `dest: []T` is still a uniform-stride array the same way the other
/// five are, even though the bytes each header points to are variable-length. `.varchar`/
/// `.blob` share that same Zig type; which one a column resolves to comes from its *logical*
/// type (`physicalTypeOf`), not the physical one alone — see `resolveSupportedColumn`. One
/// physical type is resolved per column at bind time and carried in its own `ResolvedColumn`;
/// `Reader` below is the type-erasure this needs the moment more than one physical type can
/// appear — chosen once per column in `claimNextRowGroup`, switched on in `exec`'s decode step
/// via `decodeColumn`.
const PhysicalType = enum { boolean, int32, int64, float, double, varchar, blob, decimal32, decimal64, decimal128 };

/// `.decimal32`/`.decimal64`/`.decimal128` all decode to `i128` here regardless of declared
/// precision — not DuckDB's own narrower `i16`/`i32`/`i64` storage for a small-precision DECIMAL.
/// This keeps `moveElement`'s generic per-`PhysicalType` compaction correct (one fixed stride per
/// tag, same as every other type) without complicating it with a *runtime* width; narrowing to
/// whatever `decimalStorageWidth(precision)` says DuckDB actually stores happens once, in `exec`,
/// only for rows that survive filtering — the same "decode to a uniform scratch type, box into
/// the real vector shape last" split VARCHAR/BLOB already use for `duckdb_v2_bytes`.
fn ZigType(comptime p: PhysicalType) type {
    return switch (p) {
        .boolean => bool,
        .int32 => i32,
        .int64 => i64,
        .float => f32,
        .double => f64,
        .varchar, .blob => []const u8,
        .decimal32, .decimal64, .decimal128 => i128,
    };
}

/// The DuckDB logical type a resolved column's physical type becomes in the result — same
/// Zig-type-to-`LOGICAL_TYPE_ID` correspondence `comptime_scalar_v2.zig`'s own `duckdbV2TypeId`
/// uses, just the Parquet-physical-type side of it instead of a Zig function's return type.
/// DECIMAL's actual logical type (with its `(precision, scale)` parameters) is created via
/// `helpers.createDecimalType` in `bind` instead of `helpers.createTypeFromId` — this is still
/// used for the schema-argument type-name check's id, where only the bare type id matters.
fn duckdbTypeIdFor(p: PhysicalType) v2.DUCKDB_V2_LOGICAL_TYPE_ID {
    return switch (p) {
        .boolean => .LOGICAL_TYPE_ID_BOOLEAN,
        .int32 => .LOGICAL_TYPE_ID_INTEGER,
        .int64 => .LOGICAL_TYPE_ID_BIGINT,
        .float => .LOGICAL_TYPE_ID_FLOAT,
        .double => .LOGICAL_TYPE_ID_DOUBLE,
        .varchar => .LOGICAL_TYPE_ID_VARCHAR,
        .blob => .LOGICAL_TYPE_ID_BLOB,
        .decimal32, .decimal64, .decimal128 => .LOGICAL_TYPE_ID_DECIMAL,
    };
}

/// The canonical SQL spelling an explicit `schema` entry's `type` field must match
/// (case-insensitively) for this physical type — not DuckDB's own type-name resolution (this
/// PoC never calls `create_type_from_name` on it), just a fixed string this file checks a
/// column's *actual* physical type against, the same way "must be `'BIGINT'`" worked before
/// more than one type existed. All three DECIMAL backings share the one spelling — the file's own
/// schema, not the caller, decides the actual `(precision, scale)` (see `resolveSupportedColumn`).
fn sqlNameFor(p: PhysicalType) []const u8 {
    return switch (p) {
        .boolean => "BOOLEAN",
        .int32 => "INTEGER",
        .int64 => "BIGINT",
        .float => "FLOAT",
        .double => "DOUBLE",
        .varchar => "VARCHAR",
        .blob => "BLOB",
        .decimal32, .decimal64, .decimal128 => "DECIMAL",
    };
}

/// The native storage width DuckDB itself picks for a `DECIMAL(precision, _)` column — the exact
/// thresholds from `duckdb/common/types/decimal.hpp`'s `MAX_WIDTH_INT16`/`_INT32`/`_INT64`/
/// `_INT128` (4/9/18/38), not assumed or rederived. Drives the narrowing write in `exec`'s own
/// boxing loop: the wire-decoded `i128` is always exact, but the real vector buffer DuckDB
/// allocated for this column may be a narrower native width.
const DecimalWidth = enum { i16, i32, i64, i128 };
fn decimalStorageWidth(precision: u8) DecimalWidth {
    if (precision <= 4) return .i16;
    if (precision <= 9) return .i32;
    if (precision <= 18) return .i64;
    return .i128;
}

/// `@bitCast` between `i128` and this `extern struct` directly isn't accepted by the compiler
/// (same bit size, but not a bitcast-eligible pair) — done as an explicit split/recombine instead.
/// Still the same little-endian "low 64 bits in `lower`" layout confirmed live in
/// `duckdb_v2_hugeint_t bitcasts to/from i128 losslessly` below, just assembled by hand.
fn i128ToHugeint(v: i128) v2.duckdb_v2_hugeint_t {
    const u: u128 = @bitCast(v);
    return .{ .lower = @truncate(u), .upper = @bitCast(@as(u64, @truncate(u >> 64))) };
}

fn hugeintToI128(h: v2.duckdb_v2_hugeint_t) i128 {
    const upper_u: u64 = @bitCast(h.upper);
    const u: u128 = (@as(u128, upper_u) << 64) | @as(u128, h.lower);
    return @bitCast(u);
}

/// `null` for a missing type (groups/the root have none — never actually passed a leaf's own
/// `element`, but the field itself is `?Type`) or `INT96`/`BYTE_ARRAY`-backed DECIMAL (legacy
/// timestamp and the rare DECIMAL backing — Phase 2 items 6 and 2.10's own item 4, both still
/// deferred). DECIMAL is checked first via `decimal.kindFromSchema` (recognizes both the modern
/// `logical_type=DECIMAL{scale,precision}` form and the legacy `converted_type=DECIMAL` one,
/// confirmed by reading `decimal.zig` directly) — only `INT32`/`INT64`/`FIXED_LEN_BYTE_ARRAY`
/// backings are supported (Phase 2.10 items 1-2); `BYTE_ARRAY`-backed DECIMAL and INT96-backed
/// DECIMAL fall through to `null` here rather than being silently read as plain BLOB/unsupported.
/// Otherwise, `BYTE_ARRAY`/`FIXED_LEN_BYTE_ARRAY` resolve to `.varchar` when the element's own
/// logical type (`effectiveLogicalType`, resolving either the modern `logical_type` or the legacy
/// `converted_type` fallback — checked directly in `schema.zig`, not assumed) says `.STRING`,
/// `.blob` otherwise.
fn physicalTypeOf(element: *const schema.SchemaElement) ?PhysicalType {
    if (decimal.kindFromSchema(element)) |kind| {
        return switch (kind.physical) {
            .INT32 => .decimal32,
            .INT64 => .decimal64,
            .FIXED_LEN_BYTE_ARRAY => .decimal128,
            else => null,
        };
    }
    return switch (element.type orelse return null) {
        .BOOLEAN => .boolean,
        .INT32 => .int32,
        .INT64 => .int64,
        .FLOAT => .float,
        .DOUBLE => .double,
        .BYTE_ARRAY, .FIXED_LEN_BYTE_ARRAY => if (element.effectiveLogicalType()) |lt|
            (if (lt == .STRING) PhysicalType.varchar else PhysicalType.blob)
        else
            .blob,
        .INT96 => null,
    };
}

/// Type-erased `ColumnChunkReader(T)`, one variant per `PhysicalType` — needed the moment more
/// than one physical type can appear, even one column at a time across different queries (this
/// is also Phase 1's own `readers: []?ColumnChunkReader(T)` type-erasure need, solved once here
/// instead of twice, per PLAN-zpq-multi.md's own suggested order). `.varchar` and `.blob` share
/// the same underlying `ColumnChunkReader([]const u8)` — two tags, one payload type, same as
/// any other union with more than one variant of the same shape.
const Reader = union(PhysicalType) {
    boolean: column.ColumnChunkReader(bool),
    int32: column.ColumnChunkReader(i32),
    int64: column.ColumnChunkReader(i64),
    float: column.ColumnChunkReader(f32),
    double: column.ColumnChunkReader(f64),
    varchar: column.ColumnChunkReader([]const u8),
    blob: column.ColumnChunkReader([]const u8),
    // Wire format only — `.decimal32`/`.decimal64` are plain fixed-width int columns (same reader
    // type as `.int32`/`.int64`), `.decimal128` a fixed-length byte column (same reader type as
    // `.varchar`/`.blob`'s FIXED_LEN_BYTE_ARRAY case). The unscaled-integer *interpretation* (and
    // widening to `i128`) happens in `decodeColumn`, not here.
    decimal32: column.ColumnChunkReader(i32),
    decimal64: column.ColumnChunkReader(i64),
    decimal128: column.ColumnChunkReader([]const u8),
};

const DecodeResult = struct { count: usize, ptr: *anyopaque };

/// Decodes up to `n` rows of `reader`'s own physical type, writing into `out_data` when given
/// (this column's own vector buffer, already reserved by the caller) or, when `out_data` is
/// `null`, into a fresh `local.arena`-owned scratch buffer instead (a column a pushed-down
/// filter needs but the final query doesn't project — see `initLocal`'s own `projected`/
/// `output_count` split — has no vector at all to decode into). Returns the row count and the
/// pointer actually written to, so the caller doesn't need to track which case applied.
///
/// For the fixed-width types, that's the whole story: `ColumnChunkReader(T).decode`/
/// `decodeWithLevels` straight into a `[*]T`, since DuckDB's own vector storage for these types
/// already *is* a flat array of that same `T`. VARCHAR/BLOB are different: this only ever
/// decodes into a `local.arena`-owned `[]const u8` scratch array, projected or not — DuckDB's
/// vector storage for them is `duckdb_v2_bytes` (an inline-or-pointer union, checked against the
/// real v2 header before committing to this, not assumed), not a flat `[]const u8` array a
/// `ColumnChunkReader([]const u8)` could write into directly. Boxing the *final*, possibly
/// filtered-and-compacted scratch into the vector's own `duckdb_v2_bytes` cells (via
/// `vector_get_arena` + `v2_helpers.makeBytesValue`) is `exec`'s own job, done once row_count is
/// final — not here, and not for a filter-only column at all, since boxing a row before knowing
/// whether a filter will discard it is wasted work the old, pre-projection-pushdown design paid
/// for every row regardless.
fn decodeColumn(reader: *Reader, max_def: i32, local: *LocalState, out_data: ?*anyopaque, n: usize, def_levels: []u32) !DecodeResult {
    switch (reader.*) {
        inline .varchar, .blob => |*r| {
            const scratch = try local.arena.allocator().alloc([]const u8, n);
            const count = if (max_def == 0) try r.decode(scratch) else try r.decodeWithLevels(scratch, def_levels[0..n]);
            return .{ .count = count, .ptr = @ptrCast(scratch.ptr) };
        },
        inline .boolean, .int32, .int64, .float, .double => |*r, tag| {
            const T = ZigType(tag);
            // SAFETY: when given, `out_data` is this column's own vector buffer, declared with
            // the logical type `duckdbTypeIdFor` maps this same `PhysicalType` to in `bind`.
            const out: [*]T = if (out_data) |d| @ptrCast(@alignCast(d)) else (try local.arena.allocator().alloc(T, n)).ptr;
            const count = if (max_def == 0) try r.decode(out[0..n]) else try r.decodeWithLevels(out[0..n], def_levels[0..n]);
            return .{ .count = count, .ptr = out };
        },
        // DECIMAL: always decoded into a fresh `local.arena`-owned `i128` scratch, never straight
        // into `out_data` — the real vector buffer DuckDB allocated for this column may be a
        // narrower native width (`i16`/`i32`/`i64`) than the wire-decoded value needs in general,
        // so writing it directly here (the way the plain numeric types above do) would use the
        // wrong stride for a small-precision DECIMAL. `exec`'s own boxing loop narrows this
        // scratch into the vector's real width once `row_count` is final, same split VARCHAR/BLOB
        // already use for `duckdb_v2_bytes`.
        .decimal32 => |*r| {
            const wire = try local.arena.allocator().alloc(i32, n);
            const count = if (max_def == 0) try r.decode(wire[0..n]) else try r.decodeWithLevels(wire[0..n], def_levels[0..n]);
            const scratch = try local.arena.allocator().alloc(i128, n);
            for (0..count) |i| scratch[i] = wire[i];
            return .{ .count = count, .ptr = @ptrCast(scratch.ptr) };
        },
        .decimal64 => |*r| {
            const wire = try local.arena.allocator().alloc(i64, n);
            const count = if (max_def == 0) try r.decode(wire[0..n]) else try r.decodeWithLevels(wire[0..n], def_levels[0..n]);
            const scratch = try local.arena.allocator().alloc(i128, n);
            for (0..count) |i| scratch[i] = wire[i];
            return .{ .count = count, .ptr = @ptrCast(scratch.ptr) };
        },
        // FIXED_LEN_BYTE_ARRAY: big-endian two's-complement bytes, same wire shape `.varchar`/
        // `.blob`'s FIXED_LEN_BYTE_ARRAY case already decodes — `flbaToI128` (zpq's own reusable
        // primitive, confirmed to exist independent of its lossy `f64` conversion path) does the
        // byte-reverse + sign-extend.
        .decimal128 => |*r| {
            const wire = try local.arena.allocator().alloc([]const u8, n);
            const count = if (max_def == 0) try r.decode(wire[0..n]) else try r.decodeWithLevels(wire[0..n], def_levels[0..n]);
            const scratch = try local.arena.allocator().alloc(i128, n);
            for (0..count) |i| scratch[i] = decimal.flbaToI128(wire[i]);
            return .{ .count = count, .ptr = @ptrCast(scratch.ptr) };
        },
    }
}

/// One thread's own scan state — nothing here is ever touched by another thread.
const LocalState = struct {
    arena: std.heap.ArenaAllocator,
    /// `projected[0..output_count]` are the `BindData.cols` indices exec's output chunk vectors
    /// `0..output_count` hold, in that order — with projection pushdown enabled, a (possibly
    /// reordered, possibly smaller) subset of all declared columns; the identity mapping when
    /// the query projects everything. `projected[output_count..]`, if any, are columns a
    /// pushed-down filter needs but the query's own `SELECT` list doesn't project — confirmed
    /// live, not assumed, that DuckDB does *not* include those in the projected set on its own
    /// (see PLAN-zpq-multi.md's own projection-pushdown writeup), so `initLocal` appends them
    /// itself; they get a `Reader` and get decoded like any other column, but never an output
    /// vector — `exec` only ever calls `duckdb_v2_data_chunk_get_vector` for indices `<
    /// output_count`. Owned (`std.heap.c_allocator`), built once in `initLocal`.
    projected: []usize,
    output_count: usize,
    /// One reader per `projected` entry, same order, all backed by the same row group — see
    /// `claimNextRowGroup`. Owned (`std.heap.c_allocator`), sized once in `initLocal`.
    readers: []?Reader,
    /// `exec`'s own scratch for `decodeWithLevels`, one `max_rows_per_batch`-sized segment per
    /// `projected` entry — allocated once here instead of per batch so a row group with many
    /// batches doesn't grow the arena repeatedly. Owned, sized `projected.len *
    /// max_rows_per_batch`.
    def_levels: []u32,
    done: bool,
    /// Whether `pruneRowGroup` already proved every row of the row group currently open in
    /// `readers` passes the pushed-down filter — set by `claimNextRowGroup`, read by `exec` to
    /// skip the redundant per-row recheck for that row group. Meaningless (never read) when
    /// `BindData.filter_count == 0`, which is always true once `BindData.cols.len > 1` — see
    /// `pushdown`'s own guard.
    row_group_always_match: bool = true,
    /// The row-group index backing `readers` right now — doubles as the batch index
    /// `partition_data` reports, since row groups already have a stable file order.
    rg_idx: usize = 0,
};

fn destroyLocalState(ptr: *anyopaque) callconv(.c) void {
    const state: *LocalState = @ptrCast(@alignCast(ptr));
    state.arena.deinit();
    std.heap.c_allocator.free(state.projected);
    std.heap.c_allocator.free(state.readers);
    std.heap.c_allocator.free(state.def_levels);
    std.heap.c_allocator.destroy(state);
}

fn defLevelsFor(state: *LocalState, col: usize) *[max_rows_per_batch]u32 {
    return state.def_levels[col * max_rows_per_batch ..][0..max_rows_per_batch];
}

fn copyArgString(info: v2.duckdb_v2_function_bind_info_handle, index: u64, err: Err) ![]u8 {
    var value: v2.duckdb_v2_value_handle = undefined;
    if (v2.duckdb_v2_function_bind_get_arg_value(info, index, &value, err) != .ERROR_NONE) {
        return error.FailedToGetArgValue;
    }
    defer _ = v2.duckdb_v2_value_destroy(&value);
    var out: v2.duckdb_v2_str = undefined;
    if (v2.duckdb_v2_value_get_varchar(value, &out, err) != .ERROR_NONE) {
        return error.FailedToGetVarchar;
    }
    const ptr = out.ptr orelse return std.heap.c_allocator.dupe(u8, "");
    return std.heap.c_allocator.dupe(u8, ptr[0..out.len]);
}

const ResolvedColumn = struct {
    col_idx: usize,
    max_def: i32,
    phys: PhysicalType,
    /// `FIXED_LEN_BYTE_ARRAY`'s fixed value width in bytes, else meaningless (0) — set on the
    /// `Reader`'s own `type_length` field after `init` in `claimNextRowGroup`, per
    /// `column.zig`'s own doc comment on it ("set by the caller after init").
    type_length: usize = 0,
    /// Meaningless (0) unless `phys` is one of `.decimal32`/`.decimal64`/`.decimal128` — the
    /// file's own declared `(precision, scale)`, from `decimal.kindFromSchema`. Drives both the
    /// logical type `bind` declares (`helpers.createDecimalType`) and the native storage width
    /// `exec`'s boxing loop narrows into (`decimalStorageWidth(decimal_precision)`).
    decimal_precision: u8 = 0,
    decimal_scale: u8 = 0,
};

/// `(precision, scale)` for a column already known to be one of the three supported DECIMAL
/// backings, else zeros — a thin wrapper over `decimal.kindFromSchema` so call sites don't each
/// re-derive "is this actually a DECIMAL" themselves.
fn decimalMetaOf(element: *const schema.SchemaElement) struct { precision: u8, scale: u8 } {
    const kind = decimal.kindFromSchema(element) orelse return .{ .precision = 0, .scale = 0 };
    return .{ .precision = @intCast(kind.precision), .scale = @intCast(kind.scale) };
}

/// Resolves `column_name` to a leaf index and validates it's a shape this
/// PoC supports: a physical type `physicalTypeOf` recognizes, not repeated (max_rep == 0), and
/// at most singly-nullable (max_def <= 1 — REQUIRED or top-level OPTIONAL).
fn resolveSupportedColumn(meta: *const schema.FileMetaData, column_name: []const u8) !ResolvedColumn {
    const col_idx = try metadata.resolveColumn(meta, column_name);
    var scratch = schema.LeafIterator.init(meta.schema.items);
    const leaf = meta.leafAt(col_idx, &scratch) orelse return error.UnknownColumn;
    if (leaf.max_def > 1 or leaf.max_rep != 0) return error.UnsupportedColumnShape;
    const phys = physicalTypeOf(leaf.element) orelse return error.UnsupportedColumnType;
    const type_length: usize = @intCast(@max(leaf.element.type_length orelse 0, 0));
    const dec = decimalMetaOf(leaf.element);
    return .{ .col_idx = col_idx, .max_def = leaf.max_def, .phys = phys, .type_length = type_length, .decimal_precision = dec.precision, .decimal_scale = dec.scale };
}

const Footer = struct { meta: schema.FileMetaData, footer_bytes: []u8 };

/// Reads and parses the footer alone: the trailing 8-byte length+magic field, then exactly
/// `footer_len` bytes before it, then (best-effort, same as `metadata.open`'s own two checks)
/// the 4-byte leading magic — three small positioned reads regardless of file size, instead of
/// `bind`'s old `readFileAlloc` of the whole file. Mirrors `metadata.open`'s own validation
/// (encrypted-footer check, both magics, footer-fits-the-file bound) but hands the footer bytes
/// to `metadata.openFooter` directly — zpq's own entry point for "footer fetched separately from
/// the full file body" (its doc comment names exactly this S3-range-read shape; a local file's
/// footer tail is the same shape, just fetched with `pread` instead of a ranged GET).
fn readFooter(io: std.Io, file: std.Io.File, file_len: u64, allocator: std.mem.Allocator) !Footer {
    if (file_len < footer_tail_len + parquet_magic.len) return error.TooSmall;

    var tail: [footer_tail_len]u8 = undefined;
    if (try file.readPositionalAll(io, &tail, file_len - tail.len) != tail.len) return error.TooSmall;
    if (metadata.hasEncryptedFooter(&tail)) return error.EncryptedFile;
    if (!std.mem.eql(u8, tail[4..8], &parquet_magic)) return error.BadMagic;

    const footer_len = std.mem.readInt(u32, tail[0..4], .little);
    if (footer_len > file_len - tail.len - parquet_magic.len) return error.FooterTooLarge;

    var leading: [parquet_magic.len]u8 = undefined;
    if (try file.readPositionalAll(io, &leading, 0) != leading.len or !metadata.hasLeadingMagic(&leading)) {
        return error.BadMagic;
    }

    const footer_start = file_len - tail.len - footer_len;
    const footer_bytes = try allocator.alloc(u8, footer_len);
    errdefer allocator.free(footer_bytes);
    if (try file.readPositionalAll(io, footer_bytes, footer_start) != footer_bytes.len) return error.TooSmall;

    const meta = try metadata.openFooter(allocator, footer_bytes);
    return .{ .meta = meta, .footer_bytes = footer_bytes };
}

/// A `(name, value)` pair this PoC's result columns need, resolved to the file's own column and
/// an output name — never the file column name's own borrowed memory, since `meta`'s lifetime is
/// tied to `BindData`, not to this one `bind` call: `name` is always a fresh copy.
const NamedColumn = struct { col: ResolvedColumn, name: []u8 };

/// Copies child `index` of `value` (a STRUCT or MAP value) as VARCHAR text — same dupe-then-
/// destroy shape as `copyArgString`, just over a value's own child instead of a function
/// argument's.
fn childVarcharDupe(value: v2.duckdb_v2_value_handle, index: u64, allocator: std.mem.Allocator, err: Err) ![]u8 {
    var child: v2.duckdb_v2_value_handle = undefined;
    if (v2.duckdb_v2_value_get_child(value, index, &child, err) != .ERROR_NONE) return error.FailedToGetChild;
    defer _ = v2.duckdb_v2_value_destroy(&child);
    var out: v2.duckdb_v2_str = undefined;
    if (v2.duckdb_v2_value_get_varchar(child, &out, err) != .ERROR_NONE) return error.FailedToGetVarchar;
    const ptr = out.ptr orelse return allocator.dupe(u8, "");
    return allocator.dupe(u8, ptr[0..out.len]);
}

/// Resolves the `schema` argument to the list of result columns, in output order: every entry of
/// an explicit, non-empty `schema` MAP (keys are file column names; each entry's STRUCT child 0
/// is the output name, child 1 the declared type — checked against the column's own *actual*
/// resolved physical type, via `sqlNameFor`, not a fixed string: `'BIGINT'` for an INT64 column,
/// `'INTEGER'` for INT32, and so on), or, when `schema` is empty (its default), every leaf column
/// in the file's own schema order whose physical type this PoC supports at all (`physicalTypeOf`
/// — fixed-width only, see this file's module doc comment), unrenamed. See this file's module
/// doc comment for why an explicit `schema` is the only way to select fewer than all the eligible
/// columns, and why a declared type that doesn't match the column's own is a hard error rather
/// than a silent skip (the caller asked for that column by name; silently dropping it is a
/// correctness surprise, not an optimization).
fn resolveColumns(meta: *const schema.FileMetaData, schema_value: v2.duckdb_v2_value_handle, allocator: std.mem.Allocator, err: Err) ![]NamedColumn {
    var child_count: u64 = 0;
    if (v2.duckdb_v2_value_get_child_count(schema_value, &child_count, err) != .ERROR_NONE) {
        return error.FailedToReadSchema;
    }

    var cols: std.ArrayList(NamedColumn) = .empty;
    errdefer {
        for (cols.items) |c| allocator.free(c.name);
        cols.deinit(allocator);
    }

    if (child_count == 0) {
        var it = schema.LeafIterator.init(meta.schema.items);
        while (it.next()) |leaf| {
            if (leaf.max_rep != 0 or leaf.max_def > 1) continue;
            const phys = physicalTypeOf(leaf.element) orelse continue;
            const type_length: usize = @intCast(@max(leaf.element.type_length orelse 0, 0));
            const dec = decimalMetaOf(leaf.element);
            const name = try allocator.dupe(u8, leaf.element.name);
            errdefer allocator.free(name);
            try cols.append(allocator, .{ .col = .{ .col_idx = leaf.index, .max_def = leaf.max_def, .phys = phys, .type_length = type_length, .decimal_precision = dec.precision, .decimal_scale = dec.scale }, .name = name });
        }
        if (cols.items.len == 0) return error.NoSupportedColumns;
        return cols.toOwnedSlice(allocator);
    }

    const entry_count = child_count / 2; // MAP children alternate key, value — see ADR-0003 §9.
    for (0..entry_count) |i| {
        const file_col_name = try childVarcharDupe(schema_value, i * 2, allocator, err);
        defer allocator.free(file_col_name);

        var entry: v2.duckdb_v2_value_handle = undefined;
        if (v2.duckdb_v2_value_get_child(schema_value, i * 2 + 1, &entry, err) != .ERROR_NONE) {
            return error.FailedToReadSchema;
        }
        defer _ = v2.duckdb_v2_value_destroy(&entry);

        const resolved = resolveSupportedColumn(meta, file_col_name) catch return error.UnsupportedSchemaColumn;
        const type_name = try childVarcharDupe(entry, 1, allocator, err);
        defer allocator.free(type_name);
        if (!std.ascii.eqlIgnoreCase(type_name, sqlNameFor(resolved.phys))) return error.UnsupportedSchemaType;

        const out_name = try childVarcharDupe(entry, 0, allocator, err);
        errdefer allocator.free(out_name);
        try cols.append(allocator, .{ .col = resolved, .name = out_name });
    }
    return cols.toOwnedSlice(allocator);
}

fn bind(
    info: v2.duckdb_v2_function_bind_info_handle,
    result: v2.duckdb_v2_table_function_bind_info_handle,
    context: v2.duckdb_v2_context_handle,
    err: Err,
) callconv(.c) void {
    const path = copyArgString(info, 0, err) catch return;
    defer std.heap.c_allocator.free(path);

    var schema_value: v2.duckdb_v2_value_handle = undefined;
    if (v2.duckdb_v2_function_bind_get_arg_value(info, 1, &schema_value, err) != .ERROR_NONE) return;
    defer _ = v2.duckdb_v2_value_destroy(&schema_value);

    // Zig 0.17's I/O overhaul requires an explicit `Io` implementation for
    // any filesystem call. `global_single_threaded` is std.Io's own
    // documented choice for exactly this case (a one-off blocking call,
    // no concurrency/cancelation needed) — see its doc comment in
    // std/Io/Threaded.zig. Positional reads through it are safe to share
    // across every scanning thread later: confirmed live by reading
    // `Threaded.zig`'s own `fileReadPositional`, which discards its
    // `userdata` and goes straight to `pread`/`preadv` — no shared state,
    // and POSIX guarantees `pread` doesn't race on the fd's cursor the way
    // plain `read` would.
    const io = std.Io.Threaded.global_single_threaded.io();
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |e| {
        return fail(err, .ERROR_IO_GENERAL, "read_zpq: could not open '{s}': {s}", .{ path, @errorName(e) });
    };
    const file_len = file.length(io) catch |e| {
        file.close(io);
        return fail(err, .ERROR_IO_GENERAL, "read_zpq: could not stat '{s}': {s}", .{ path, @errorName(e) });
    };

    const footer = readFooter(io, file, file_len, std.heap.c_allocator) catch |e| {
        file.close(io);
        return fail(err, .ERROR_INPUT_INVALID, "read_zpq: bad parquet footer in '{s}': {s}", .{ path, @errorName(e) });
    };
    var meta = footer.meta;
    const named_cols = resolveColumns(&meta, schema_value, std.heap.c_allocator, err) catch |e| {
        meta.deinit(std.heap.c_allocator);
        std.heap.c_allocator.free(footer.footer_bytes);
        file.close(io);
        return fail(err, .ERROR_INPUT_INVALID, "read_zpq: bad schema for '{s}': {s}", .{ path, @errorName(e) });
    };
    defer {
        for (named_cols) |nc| std.heap.c_allocator.free(nc.name);
        std.heap.c_allocator.free(named_cols);
    }

    // One logical type per column — they're no longer all BIGINT now that Phase 2 resolves each
    // column's own physical type (`nc.col.phys`); created and destroyed per iteration rather
    // than hoisted, since `duckdbTypeIdFor` can differ from one column to the next.
    for (named_cols) |nc| {
        var col_type: v2.duckdb_v2_logical_type_handle = undefined;
        // DECIMAL needs its actual `(precision, scale)`, not just the bare type id —
        // `createDecimalType` builds `LOGICAL_TYPE_ID_DECIMAL` with those parameters attached.
        const create_err = switch (nc.col.phys) {
            .decimal32, .decimal64, .decimal128 => helpers.createDecimalType(context, nc.col.decimal_precision, nc.col.decimal_scale, &col_type, err),
            else => helpers.createTypeFromId(context, duckdbTypeIdFor(nc.col.phys), &col_type, err),
        };
        if (create_err != .ERROR_NONE) {
            meta.deinit(std.heap.c_allocator);
            std.heap.c_allocator.free(footer.footer_bytes);
            file.close(io);
            return;
        }
        defer _ = v2.duckdb_v2_logical_type_destroy(&col_type);
        const col_name = helpers.str(nc.name);
        if (v2.duckdb_v2_table_function_bind_add_result_column(result, &col_name, col_type, err) != .ERROR_NONE) {
            meta.deinit(std.heap.c_allocator);
            std.heap.c_allocator.free(footer.footer_bytes);
            file.close(io);
            return;
        }
    }

    const cols = std.heap.c_allocator.alloc(ResolvedColumn, named_cols.len) catch {
        meta.deinit(std.heap.c_allocator);
        std.heap.c_allocator.free(footer.footer_bytes);
        file.close(io);
        return fail(err, .ERROR_RESOURCE_OUT_OF_MEMORY, "read_zpq: out of memory", .{});
    };
    for (named_cols, cols) |nc, *c| c.* = nc.col;

    const data = std.heap.c_allocator.create(BindData) catch {
        meta.deinit(std.heap.c_allocator);
        std.heap.c_allocator.free(footer.footer_bytes);
        std.heap.c_allocator.free(cols);
        file.close(io);
        return fail(err, .ERROR_RESOURCE_OUT_OF_MEMORY, "read_zpq: out of memory", .{});
    };
    data.* = .{
        .file = file,
        .file_len = file_len,
        .footer_bytes = footer.footer_bytes,
        .meta = meta,
        .cols = cols,
    };
    var boxed: v2.duckdb_v2_opaque = .{ .ptr = data, .destroy = destroyBindData, .equals = null };
    _ = v2.duckdb_v2_function_bind_set_bind_data(info, &boxed, err);
}

fn initGlobal(info: v2.duckdb_v2_table_function_init_global_info_handle, context: v2.duckdb_v2_context_handle, err: Err) callconv(.c) void {
    _ = context;
    var bind_ptr: ?*anyopaque = null;
    if (v2.duckdb_v2_table_function_init_global_get_bind_data(info, &bind_ptr, err) != .ERROR_NONE) return;
    const bind_data: *const BindData = @ptrCast(@alignCast(bind_ptr orelse return));

    // An upper bound: the engine may use fewer threads. More threads than row groups is wasted
    // dispatch — each thread's share of the work would be too small to be worth it (the same
    // lesson this project's matmul row-split benchmarking already learned).
    const row_groups = bind_data.meta.row_groups.items.len;
    const cpu_count = std.Thread.getCpuCount() catch 1;
    const max_threads = @max(@as(usize, 1), @min(cpu_count, row_groups));
    if (v2.duckdb_v2_table_function_init_global_set_max_threads(info, max_threads, err) != .ERROR_NONE) return;

    const state = std.heap.c_allocator.create(GlobalState) catch return;
    state.* = .{ .next_rg = .init(0) };
    var boxed: v2.duckdb_v2_opaque = .{ .ptr = state, .destroy = destroyGlobalState, .equals = null };
    _ = v2.duckdb_v2_table_function_init_global_set_global_state(info, &boxed, err);
}

fn initLocal(info: v2.duckdb_v2_table_function_init_local_info_handle, context: v2.duckdb_v2_context_handle, err: Err) callconv(.c) void {
    _ = context;
    var bind_ptr: ?*anyopaque = null;
    if (v2.duckdb_v2_table_function_init_local_get_bind_data(info, &bind_ptr, err) != .ERROR_NONE) return;
    const bind_data: *const BindData = @ptrCast(@alignCast(bind_ptr orelse return));

    // With projection pushdown enabled (`registerReadParquet`), the columns DuckDB actually
    // projects through us — the identity mapping without it. `count` falling to 0 (a pure
    // `count(*)`, say) isn't handled specially: `claimNextRowGroup`/`exec` need at least one
    // column to drive row-group iteration regardless of output, so this falls back to column 0.
    var count: u64 = 0;
    if (v2.duckdb_v2_table_function_init_local_get_column_count(info, &count, err) != .ERROR_NONE) return;

    var list: std.ArrayList(usize) = .empty;
    if (count == 0) {
        list.append(std.heap.c_allocator, 0) catch return;
    } else {
        for (0..count) |i| {
            var declared: u64 = undefined;
            if (v2.duckdb_v2_table_function_init_local_get_column_index(info, i, &declared, err) != .ERROR_NONE) {
                list.deinit(std.heap.c_allocator);
                return;
            }
            list.append(std.heap.c_allocator, declared) catch {
                list.deinit(std.heap.c_allocator);
                return;
            };
        }
    }
    const output_count = list.items.len;

    // Append any filtered column the projected set above doesn't already cover — see
    // `LocalState.projected`'s own doc comment for why this is needed at all.
    for (bind_data.filters[0..bind_data.filter_count]) |spec| {
        var found = false;
        for (list.items) |d| {
            if (d == spec.declared_col) {
                found = true;
                break;
            }
        }
        if (!found) {
            list.append(std.heap.c_allocator, spec.declared_col) catch {
                list.deinit(std.heap.c_allocator);
                return;
            };
        }
    }

    const projected = list.toOwnedSlice(std.heap.c_allocator) catch {
        list.deinit(std.heap.c_allocator);
        return;
    };

    const readers = std.heap.c_allocator.alloc(?Reader, projected.len) catch {
        std.heap.c_allocator.free(projected);
        return;
    };
    @memset(readers, null);
    const def_levels = std.heap.c_allocator.alloc(u32, projected.len * max_rows_per_batch) catch {
        std.heap.c_allocator.free(projected);
        std.heap.c_allocator.free(readers);
        return;
    };

    const state = std.heap.c_allocator.create(LocalState) catch {
        std.heap.c_allocator.free(projected);
        std.heap.c_allocator.free(readers);
        std.heap.c_allocator.free(def_levels);
        return;
    };
    state.* = .{
        .arena = std.heap.ArenaAllocator.init(std.heap.c_allocator),
        .projected = projected,
        .output_count = output_count,
        .readers = readers,
        .def_levels = def_levels,
        .done = false,
    };
    var boxed: v2.duckdb_v2_opaque = .{ .ptr = state, .destroy = destroyLocalState, .equals = null };
    if (v2.duckdb_v2_table_function_init_local_set_local_state(info, &boxed, err) != .ERROR_NONE) destroyLocalState(state);
}

/// Claims the next unclaimed row group (via `global.next_rg.fetchAdd` — every row group index
/// is claimed by exactly one thread across the whole scan, whether it ends up pruned, invalid,
/// or actually read) and opens one column chunk reader per `bind_data.cols` entry into
/// `local.readers`, all backed by that same row group (every column chunk in a row group shares
/// its row count, so the readers stay in lockstep — see `exec`), or sets `local.done` once row
/// groups are exhausted. A claimed-but-skipped/invalid row group is never retried by this or any
/// other thread — the global counter only ever moves forward. If even one column's metadata for
/// a row group is malformed, the whole row group is skipped (it's not usable for any column
/// consistently) — see the labeled `continue :row_groups` below.
///
/// Resets the arena first: the previous row group's `ColumnChunkReader`s (their scratch
/// allocations, dictionary pages, etc.) are always gone by the time this runs — callers null
/// every entry of `local.readers` before calling — so nothing here still needs that memory.
/// Without this, scratch from every row group this thread has read accumulates for the whole
/// scan instead of just the one currently being decoded.
///
/// Returns `false` when it already reported a real query failure through `err` (an OOM
/// allocating a row group's read buffer, or a failed/short positioned read) — the caller must
/// stop. Every other outcome, including a row group `pruneRowGroup`/malformed-metadata skip (not
/// a resource failure, so not an error) and the ordinary "row groups exhausted" case
/// (`local.done = true`), returns `true`.
fn claimNextRowGroup(local: *LocalState, global: *GlobalState, bind_data: *const BindData, err: Err) bool {
    _ = local.arena.reset(.free_all);
    const io = std.Io.Threaded.global_single_threaded.io();
    row_groups: while (true) {
        const idx = global.next_rg.fetchAdd(1, .monotonic);
        if (idx >= bind_data.meta.row_groups.items.len) break;
        const rg = &bind_data.meta.row_groups.items[idx];
        local.rg_idx = idx;

        local.row_group_always_match = true;
        if (bind_data.filter_count > 0) {
            // Each filter names its own column (`declared_col`, a position in `bind_data.cols`)
            // and carries its own value type (`spec.value`'s own tag, Phase 2.7) — both resolve
            // independently per leaf. `pruneRowGroup`'s AND/OR combination resolves each leaf's
            // own `col_idx` (confirmed by reading `core/filter/prune.zig` directly: its
            // `and_filter`/`or_filter` case recurses per child and combines the resulting
            // `Decision`s, with no assumption the children share a column or a value type), so
            // leaves on different columns, of different `ast.Filter` variants, combine correctly
            // here with no special-casing.
            var leaves: [max_pushdown_filters]ast.Filter = undefined;
            for (bind_data.filters[0..bind_data.filter_count], 0..) |spec, i| {
                const col_idx = bind_data.cols[spec.declared_col].col_idx;
                leaves[i] = switch (spec.value) {
                    .boolean => |v| .{ .boolean = .{ .col_idx = col_idx, .op = spec.op, .value = v } },
                    .int32 => |v| .{ .int32 = .{ .col_idx = col_idx, .op = spec.op, .value = v } },
                    .int64 => |v| .{ .int64 = .{ .col_idx = col_idx, .op = spec.op, .value = v } },
                    .float => |v| .{ .float = .{ .col_idx = col_idx, .op = spec.op, .value = v } },
                    .double => |v| .{ .double = .{ .col_idx = col_idx, .op = spec.op, .value = v } },
                    // The leaf only borrows `v` for this one `pruneRowGroup` call, well within
                    // the filter's own longer-lived ownership (`bind_data.filters`, freed in
                    // `destroyBindData`).
                    .varchar => |v| .{ .string = .{ .col_idx = col_idx, .op = spec.op, .value = v } },
                };
            }
            // `ast.join` only allocates (the flattened `children` slice) when
            // combining 2+ operands; the single-filter case returns that
            // leaf unchanged, no allocation at all. An OOM here falls back
            // to pruning with just the first filter instead of the full
            // AND — a weaker, still-correct judgment (it can only prune
            // LESS aggressively), unlike the per-row step below, which has
            // no safe way to under-apply the filter.
            const combined: ast.Filter = if (bind_data.filter_count == 1)
                leaves[0]
            else
                ast.join(local.arena.allocator(), true, leaves[0..bind_data.filter_count]) catch leaves[0];
            const decision = prune.pruneRowGroup(rg, combined, &bind_data.meta);
            if (decision == .skip) continue; // whole row group pruned — never even read off disk
            local.row_group_always_match = (decision == .always_match);
        }

        for (local.projected, local.readers) |declared_idx, *reader_slot| {
            const spec = bind_data.cols[declared_idx];
            const chunk = &rg.columns.items[spec.col_idx];
            const col_meta = chunk.meta_data orelse continue :row_groups;
            const start = col_meta.dictionary_page_offset orelse col_meta.data_page_offset;
            if (start < 0 or col_meta.total_compressed_size < 0) continue :row_groups;
            const start_u: u64 = @intCast(start);
            const length: u64 = @intCast(col_meta.total_compressed_size);
            if (length > bind_data.file_len or start_u > bind_data.file_len - length) continue :row_groups;

            // Unlike the old whole-file slice, this is real I/O that can fail — an allocation
            // failure or a short/failed read is a genuine resource/correctness problem, never
            // safe to silently skip the way a merely-malformed-metadata row group is above.
            const chunk_bytes = local.arena.allocator().alloc(u8, length) catch {
                fail(err, .ERROR_RESOURCE_OUT_OF_MEMORY, "read_zpq: out of memory reading row group {d}", .{idx});
                return false;
            };
            const n = bind_data.file.readPositionalAll(io, chunk_bytes, start_u) catch |e| {
                fail(err, .ERROR_IO_GENERAL, "read_zpq: could not read row group {d}: {s}", .{ idx, @errorName(e) });
                return false;
            };
            if (n != chunk_bytes.len) {
                fail(err, .ERROR_IO_GENERAL, "read_zpq: short read on row group {d}: got {d} of {d} bytes", .{ idx, n, chunk_bytes.len });
                return false;
            }

            const levels: schema.Levels = .{ .max_def = spec.max_def, .max_rep = 0 };
            reader_slot.* = switch (spec.phys) {
                .boolean => .{ .boolean = column.ColumnChunkReader(bool).init(chunk_bytes, col_meta.codec, levels, local.arena.allocator()) },
                .int32 => .{ .int32 = column.ColumnChunkReader(i32).init(chunk_bytes, col_meta.codec, levels, local.arena.allocator()) },
                .int64 => .{ .int64 = column.ColumnChunkReader(i64).init(chunk_bytes, col_meta.codec, levels, local.arena.allocator()) },
                .float => .{ .float = column.ColumnChunkReader(f32).init(chunk_bytes, col_meta.codec, levels, local.arena.allocator()) },
                .double => .{ .double = column.ColumnChunkReader(f64).init(chunk_bytes, col_meta.codec, levels, local.arena.allocator()) },
                // `type_length` is 0 for plain, length-prefixed BYTE_ARRAY (VARCHAR/BLOB from a
                // variable-length column) and non-zero for FIXED_LEN_BYTE_ARRAY — set on the
                // reader itself after `init`, per `column.zig`'s own doc comment on the field.
                .varchar => blk: {
                    var r = column.ColumnChunkReader([]const u8).init(chunk_bytes, col_meta.codec, levels, local.arena.allocator());
                    r.type_length = spec.type_length;
                    break :blk .{ .varchar = r };
                },
                .blob => blk: {
                    var r = column.ColumnChunkReader([]const u8).init(chunk_bytes, col_meta.codec, levels, local.arena.allocator());
                    r.type_length = spec.type_length;
                    break :blk .{ .blob = r };
                },
                .decimal32 => .{ .decimal32 = column.ColumnChunkReader(i32).init(chunk_bytes, col_meta.codec, levels, local.arena.allocator()) },
                .decimal64 => .{ .decimal64 = column.ColumnChunkReader(i64).init(chunk_bytes, col_meta.codec, levels, local.arena.allocator()) },
                .decimal128 => blk: {
                    var r = column.ColumnChunkReader([]const u8).init(chunk_bytes, col_meta.codec, levels, local.arena.allocator());
                    r.type_length = spec.type_length;
                    break :blk .{ .decimal128 = r };
                },
            };
        }
        return true;
    }
    local.done = true;
    return true;
}

/// Writes one validity bit per row of `def_levels` into `bits` (DuckDB's
/// own flat validity mask: 1 = valid, 0 = NULL). `def_levels[i]` is
/// always 0 or 1 here — this PoC only supports max_def <= 1 — so "is it
/// defined" collapses to a lane select against a per-bit constant instead
/// of a per-row branch, and a 64-row group reduces to one word with one
/// `@reduce(.Or, ...)` instead of 64 sequential scalar read-modify-writes.
/// Full 64-row words first, then a scalar tail for whatever doesn't
/// divide evenly.
fn writeValidityBits(bits: [*]u64, def_levels: []const u32) void {
    const V = @Vector(64, u64);
    const bit_consts: V = comptime blk: {
        var arr: [64]u64 = undefined;
        for (0..64) |b| arr[b] = @as(u64, 1) << b;
        break :blk arr;
    };
    const zero: V = @splat(0);

    var i: usize = 0;
    while (i + 64 <= def_levels.len) : (i += 64) {
        const defs: @Vector(64, u32) = def_levels[i..][0..64].*;
        const is_defined = defs == @as(@Vector(64, u32), @splat(1));
        bits[i / 64] = @reduce(.Or, @select(u64, is_defined, bit_consts, zero));
    }
    while (i < def_levels.len) : (i += 1) {
        const word = i / 64;
        const bit: u6 = @intCast(i % 64);
        if (def_levels[i] == 1) {
            bits[word] |= (@as(u64, 1) << bit);
        } else {
            bits[word] &= ~(@as(u64, 1) << bit);
        }
    }
}

/// Moves element `r` to slot `w` of `ptr` — one `switch` arm per `PhysicalType`, needed because
/// `outs` (see `exec`/`filterAndCompactAll`) is raw `*anyopaque`: columns can have different
/// element sizes now (Phase 2), so a `[*]i64`-typed move would read/write the wrong stride for
/// anything narrower (`bool`, `i32`, `f32`) or alias the wrong bytes entirely. `.varchar`/
/// `.blob` are exactly `ZigType`'s own `[]const u8` here, same as every other type — `ptr` is
/// always `decodeColumn`'s own returned `.ptr` (a `local.arena`-owned `[]const u8` scratch array
/// for these two, never the vector's `duckdb_v2_bytes` cells directly; boxing into those happens
/// later, in `exec`, only for whichever rows survive filtering).
fn moveElement(phys: PhysicalType, ptr: *anyopaque, w: usize, r: usize) void {
    switch (phys) {
        inline else => |tag| {
            const T = ZigType(tag);
            const p: [*]T = @ptrCast(@alignCast(ptr));
            p[w] = p[r];
        },
    }
}

/// `ptr[row] <op> spec.value`, reading `ptr` as whichever `PhysicalType` `spec.value`'s own tag
/// says the filtered column actually is. `bool` has no `<`/`>`/`<=`/`>=` in Zig, so it can't
/// share the generic `inline` dispatch the four ordered numeric types do — kept as its own
/// explicit arm, `Eq`/`NotEq` only, matching the restriction `recognize` already enforces before
/// a boolean filter is ever accepted (not a comptime-conditional branch buried inside one
/// shared generic body).
fn evalFilter(spec: FilterSpec, ptr: *anyopaque, row: usize) bool {
    switch (spec.value) {
        .boolean => |want| {
            const p: [*]bool = @ptrCast(ptr);
            return switch (spec.op) {
                .Eq => p[row] == want,
                .NotEq => p[row] != want,
                else => unreachable, // recognize() never accepts an ordering op on a boolean column
            };
        },
        inline .int32, .int64, .float, .double => |want| {
            const T = @TypeOf(want);
            const p: [*]T = @ptrCast(@alignCast(ptr));
            const got = p[row];
            return switch (spec.op) {
                .Eq => got == want,
                .NotEq => got != want,
                .Lt => got < want,
                .LtEq => got <= want,
                .Gt => got > want,
                .GtEq => got >= want,
            };
        },
        // `ptr` here is `decodeColumn`'s own `[]const u8` scratch array (never the vector's
        // `duckdb_v2_bytes` cells — see its own doc comment), so this reads the same way the
        // four numeric arms above do, just without a native Zig operator. Byte-wise
        // lexicographic order, matching DuckDB's own collation-less `string_t::operator>`
        // (checked directly in `duckdb/common/types/string_type.hpp`, not assumed — see
        // PLAN-zpq-multi.md's Phase 2.8) — the same order `std.mem.order` computes.
        .varchar => |want| {
            const p: [*][]const u8 = @ptrCast(@alignCast(ptr));
            const got = p[row];
            const order = std.mem.order(u8, got, want);
            return switch (spec.op) {
                .Eq => order == .eq,
                .NotEq => order != .eq,
                .Lt => order == .lt,
                .LtEq => order != .gt,
                .Gt => order == .gt,
                .GtEq => order != .lt,
            };
        },
    }
}

/// The position in `local.projected`/`local.readers`/`outs` that declared column `declared_idx`
/// lives at this exec call, or `null` if that column isn't projected at all — a linear scan over
/// at most a handful of entries, not worth a map.
fn projectedPosOf(local: *const LocalState, declared_idx: usize) ?usize {
    for (local.projected, 0..) |d, i| {
        if (d == declared_idx) return i;
    }
    return null;
}

/// Builds one `SelectionVector` by evaluating every pushed-down filter against its own column's
/// decoded value and validity (a NULL row never passes a filter actually declared on its own
/// column — standard SQL filter semantics: a NULL comparison is UNKNOWN, which WHERE treats as
/// false — but an *unfiltered* column being NULL never disqualifies a row; that guarantee only
/// held in the single-column original this generalizes, where there was nothing else to check),
/// then compacts every selected column's own `outs[i]` array and `defLevelsFor(local, i)` buffer
/// in place using that one shared selection — the write index never passes the read index, so
/// this is safe in place. Unlike the single-column original, a kept row here is *not* guaranteed
/// non-NULL in every column (only in whichever columns actually have a filter on them), so the
/// caller still needs to write validity bits for every column afterward. Returns the compacted
/// row count, or `null` if it already reported a real query failure through `err` (an OOM
/// building the selection vector) — see this file's module doc comment on why there's no safe
/// fallback here, unlike `pruneRowGroup`'s.
fn filterAndCompactAll(bind_data: *const BindData, local: *LocalState, outs: []const *anyopaque, row_count: usize, err: Err) ?usize {
    var sel = selection.SelectionVector.init(std.heap.c_allocator, row_count) catch {
        fail(err, .ERROR_RESOURCE_OUT_OF_MEMORY, "read_zpq: out of memory building selection vector", .{});
        return null;
    };
    defer sel.deinit();

    for (bind_data.filters[0..bind_data.filter_count]) |spec| {
        const col = bind_data.cols[spec.declared_col];
        // The filtered column must be among `local.projected` for this to find it — true in
        // every case tested so far (DuckDB appears to always include a pushed-down-and-accepted
        // filter's own column in what it projects through us, even when the final `SELECT` list
        // doesn't reference it), but reported as a real query failure rather than silently
        // mis-filtering if that ever turns out false for some plan shape not yet seen.
        const pos = projectedPosOf(local, spec.declared_col) orelse {
            fail(err, .ERROR_QUERY_EXECUTOR, "read_zpq: filtered column {d} is not in the projected set", .{spec.declared_col});
            return null;
        };
        const ptr = outs[pos];
        const levels = defLevelsFor(local, pos);
        for (0..row_count) |i| {
            const is_valid = col.max_def == 0 or levels[i] == 1;
            if (!is_valid or !evalFilter(spec, ptr, i)) sel.set(i, false);
        }
    }

    var w: usize = 0;
    var it = sel.iterator();
    while (it.next()) |r| {
        if (r != w) {
            for (local.projected, outs, 0..) |declared_idx, out_ptr, c| {
                const spec = bind_data.cols[declared_idx];
                moveElement(spec.phys, out_ptr, w, r);
                if (spec.max_def != 0) {
                    const levels = defLevelsFor(local, c);
                    levels[w] = levels[r];
                }
            }
        }
        w += 1;
    }
    return w;
}

fn exec(info: v2.duckdb_v2_table_function_exec_info_handle, context: v2.duckdb_v2_context_handle, err: Err) callconv(.c) void {
    _ = context;
    var chunk: v2.duckdb_v2_data_chunk_handle = undefined;
    if (v2.duckdb_v2_table_function_exec_get_output_chunk(info, &chunk, err) != .ERROR_NONE) return;

    var bind_data_ptr: ?*anyopaque = null;
    if (v2.duckdb_v2_table_function_exec_get_bind_data(info, &bind_data_ptr, err) != .ERROR_NONE) return;
    // `bind` can fail (file I/O, bad footer, unsupported column) and
    // return without ever calling `function_bind_set_bind_data`. Not yet
    // reverified against this release whether DuckDB still calls `exec`
    // in that case now that `bind` reports a real error via
    // `error_info_set_code`/`setErrorText` (it did on the earlier alpha,
    // before this project could set a real error at all) — this guard
    // costs nothing either way, so it stays rather than assume the fix
    // in f1bc510 (a different bug: an uninitialized error slot during
    // registration) also covers this path.
    const bind_data: *BindData = @ptrCast(@alignCast(bind_data_ptr orelse {
        var vec0: v2.duckdb_v2_vector_handle = undefined;
        if (v2.duckdb_v2_data_chunk_get_vector(chunk, 0, &vec0, err) != .ERROR_NONE) return;
        _ = v2.duckdb_v2_vector_set_size(vec0, 0, err);
        return;
    }));

    var global_ptr: ?*anyopaque = null;
    if (v2.duckdb_v2_table_function_exec_get_global_state(info, &global_ptr, err) != .ERROR_NONE) return;
    const global: *GlobalState = @ptrCast(@alignCast(global_ptr.?));
    var local_ptr: ?*anyopaque = null;
    if (v2.duckdb_v2_table_function_exec_get_local_state(info, &local_ptr, err) != .ERROR_NONE) return;
    const local: *LocalState = @ptrCast(@alignCast(local_ptr.?));

    // `initLocal` only ever falls back to `output_count == 0` when DuckDB's own projected set
    // was empty AND no filter needed a column either — i.e. no real vector exists to drive
    // this batch's row count or report it back through. Not something a live query has
    // actually produced (even a bare `count(*)` still projects one column, confirmed live), but
    // reported as a real failure rather than an out-of-bounds vector access if it ever did.
    if (local.output_count == 0) {
        fail(err, .ERROR_QUERY_EXECUTOR, "read_zpq: internal error: no projected column to drive the scan", .{});
        return;
    }

    if (local.readers[0] == null and !local.done) {
        if (!claimNextRowGroup(local, global, bind_data, err)) return;
    }

    while (local.readers[0] != null) {
        // Decode column 0 first — its row count (or exhaustion/error) drives this batch's
        // control flow for every other column too, since every column shares this row group's
        // row count (see `claimNextRowGroup`'s own doc comment). Always a real, projected
        // column (`output_count > 0`, checked above), so there's always a vector 0 to reserve
        // capacity in and decode straight into — no stack scratch + memcpy for the fixed-width
        // types; `max_rows_per_batch` matches DuckDB's standard vector size, so the buffer
        // backing it is already allocated for this many rows regardless of what size is set.
        var vec0: v2.duckdb_v2_vector_handle = undefined;
        if (v2.duckdb_v2_data_chunk_get_vector(chunk, 0, &vec0, err) != .ERROR_NONE) return;
        if (v2.duckdb_v2_vector_set_size(vec0, max_rows_per_batch, err) != .ERROR_NONE) return;
        var out0_data: ?*anyopaque = null;
        if (v2.duckdb_v2_vector_get_data_mutable(vec0, &out0_data, err) != .ERROR_NONE) return;
        const levels0 = defLevelsFor(local, 0);

        const spec0 = bind_data.cols[local.projected[0]];
        const result0 = decodeColumn(&local.readers[0].?, spec0.max_def, local, out0_data, max_rows_per_batch, levels0) catch {
            for (local.readers) |*r| r.* = null;
            local.done = true;
            break;
        };
        var row_count = result0.count;
        if (row_count == 0) {
            for (local.readers) |*r| r.* = null;
            if (!claimNextRowGroup(local, global, bind_data, err)) return;
            continue;
        }

        // Every column in `local.projected` must be decoded before any filtering now that a
        // filter can reference any of them — collect each one's own vector handle (`null` for a
        // column past `output_count`: filtered but not projected, so it has none) and output
        // pointer as we go, needed either way: for the unfiltered write-out below, or to both
        // evaluate and then compact every column once filtering (if any) has decided the
        // surviving rows. `local.arena` already backs this thread's own per-row-group scratch
        // (reset in `claimNextRowGroup`), so these small per-batch arrays live there too.
        const vecs = local.arena.allocator().alloc(?v2.duckdb_v2_vector_handle, local.projected.len) catch {
            fail(err, .ERROR_RESOURCE_OUT_OF_MEMORY, "read_zpq: out of memory", .{});
            return;
        };
        vecs[0] = vec0;
        for (vecs[1..]) |*v| v.* = null;
        const outs = local.arena.allocator().alloc(*anyopaque, local.projected.len) catch {
            fail(err, .ERROR_RESOURCE_OUT_OF_MEMORY, "read_zpq: out of memory", .{});
            return;
        };
        outs[0] = result0.ptr;

        // Every other column shares this row group's row count — decode each bounded to exactly
        // `row_count` (not the batch's max capacity): column 0 already proved that many rows
        // remain in this row group, so every other column's own reader, advanced in the same
        // lockstep, must have at least that many left too. The count-mismatch check below exists
        // only to catch a lockstep assumption this prototype hasn't actually verified could
        // fail — see claimNextRowGroup's own doc comment — not a scenario expected to trigger.
        for (local.projected[1..], local.readers[1..], 1..) |declared_idx, *reader_slot, i| {
            const spec = bind_data.cols[declared_idx];
            var out_data: ?*anyopaque = null;
            if (i < local.output_count) {
                var vec: v2.duckdb_v2_vector_handle = undefined;
                if (v2.duckdb_v2_data_chunk_get_vector(chunk, i, &vec, err) != .ERROR_NONE) return;
                if (v2.duckdb_v2_vector_set_size(vec, max_rows_per_batch, err) != .ERROR_NONE) return;
                if (v2.duckdb_v2_vector_get_data_mutable(vec, &out_data, err) != .ERROR_NONE) return;
                vecs[i] = vec;
            }
            const levels = defLevelsFor(local, i);
            const result = decodeColumn(&reader_slot.*.?, spec.max_def, local, out_data, row_count, levels) catch |e| {
                fail(err, .ERROR_IO_GENERAL, "read_zpq: column {d} failed to decode row group {d}: {s}", .{ i, local.rg_idx, @errorName(e) });
                return;
            };
            if (result.count != row_count) {
                fail(err, .ERROR_QUERY_EXECUTOR, "read_zpq: row count mismatch in row group {d}: column 0 decoded {d}, column {d} decoded {d}", .{ local.rg_idx, row_count, i, result.count });
                return;
            }
            outs[i] = result.ptr;
        }

        if (bind_data.filter_count > 0 and !local.row_group_always_match) {
            row_count = filterAndCompactAll(bind_data, local, outs, row_count, err) orelse return;
            // Zero matches in THIS BATCH is not the same thing as the
            // reader being exhausted — `local.readers[0]` is still mid-
            // row-group and may well have a match a few batches further
            // in (confirmed live: a batch straddling a selective filter's
            // match can easily decode 2048 non-matching rows before
            // reaching the one that passes). `continue` re-enters the
            // `while (local.readers[0] != null)` loop and decodes the
            // next batch off the SAME still-live reader; only `decode`/
            // `decodeWithLevels` itself returning 0 (checked above,
            // before filtering) means the row group is actually done.
            if (row_count == 0) continue;
        }

        if (v2.duckdb_v2_vector_set_size(vec0, row_count, err) != .ERROR_NONE) return;
        // Only the projected columns (`0..output_count`) have a vector to finish writing: box
        // VARCHAR/BLOB's own (possibly filtered-and-compacted) `[]const u8` scratch into the
        // vector's real `duckdb_v2_bytes` cells now that `row_count` is final — not during
        // `decodeColumn`, so a row a filter discards never pays for a `makeBytesValue` copy it
        // didn't need — then write validity bits for every column still needs them, filtered or
        // not: a row surviving a filter on a *different* column can still be NULL here (see
        // `filterAndCompactAll`'s own doc comment on why that guarantee doesn't generalize past
        // one column).
        for (local.projected[0..local.output_count], 0..) |declared_idx, i| {
            const spec = bind_data.cols[declared_idx];
            const vec = vecs[i].?;
            if (spec.phys == .varchar or spec.phys == .blob) {
                var arena: v2.duckdb_v2_arena_handle = undefined;
                if (v2.duckdb_v2_vector_get_arena(vec, &arena, err) != .ERROR_NONE) return;
                var out_data: ?*anyopaque = null;
                if (v2.duckdb_v2_vector_get_data_mutable(vec, &out_data, err) != .ERROR_NONE) return;
                // SAFETY: this column's own VARCHAR/BLOB vector buffer — `duckdb_v2_bytes`
                // cells, not a flat `[]const u8` array, per `vector_get_arena`'s own doc comment.
                const out: [*]v2.duckdb_v2_bytes = @ptrCast(@alignCast(out_data));
                // SAFETY: `outs[i]` is `decodeColumn`'s own `[]const u8` scratch for this column.
                const strs: [*][]const u8 = @ptrCast(@alignCast(outs[i]));
                for (0..row_count) |r| {
                    out[r] = helpers.makeBytesValue(arena, strs[r], err) catch {
                        fail(err, .ERROR_RESOURCE_OUT_OF_MEMORY, "read_zpq: out of memory writing column {d}", .{i});
                        return;
                    };
                }
            }
            if (spec.phys == .decimal32 or spec.phys == .decimal64 or spec.phys == .decimal128) {
                var out_data: ?*anyopaque = null;
                if (v2.duckdb_v2_vector_get_data_mutable(vec, &out_data, err) != .ERROR_NONE) return;
                // SAFETY: `outs[i]` is `decodeColumn`'s own `i128` scratch for this column —
                // always exact (never DuckDB's possibly-narrower native storage), narrowed into
                // the vector's real width below per `decimalStorageWidth`.
                const src: [*]i128 = @ptrCast(@alignCast(outs[i]));
                // SAFETY: the vector's own buffer, in whichever native width `decimalStorageWidth`
                // says this column's declared precision maps to — the same thresholds DuckDB's
                // own `decimal.hpp` uses, so this always matches what `bind` actually declared via
                // `helpers.createDecimalType`.
                switch (decimalStorageWidth(spec.decimal_precision)) {
                    .i16 => {
                        const out: [*]i16 = @ptrCast(@alignCast(out_data));
                        for (0..row_count) |r| out[r] = @intCast(src[r]);
                    },
                    .i32 => {
                        const out: [*]i32 = @ptrCast(@alignCast(out_data));
                        for (0..row_count) |r| out[r] = @intCast(src[r]);
                    },
                    .i64 => {
                        const out: [*]i64 = @ptrCast(@alignCast(out_data));
                        for (0..row_count) |r| out[r] = @intCast(src[r]);
                    },
                    // `duckdb_v2_hugeint_t` is `{ lower: u64, upper: i64 }` — bit-identical to
                    // Zig's native `i128` on a little-endian platform (low 64 bits first, two's
                    // complement); see `decimalHugeintBitcastMatchesI128` below for the live check
                    // backing this `@bitCast` instead of trusting the field order alone.
                    .i128 => {
                        const out: [*]v2.duckdb_v2_hugeint_t = @ptrCast(@alignCast(out_data));
                        for (0..row_count) |r| out[r] = i128ToHugeint(src[r]);
                    },
                }
            }
            if (spec.max_def == 0) continue;
            var validity_ptr: *u64 = undefined;
            if (v2.duckdb_v2_vector_flat_get_validity_mutable(vec, &validity_ptr, err) != .ERROR_NONE) return;
            // SAFETY: the mask is a flat array of words covering every row of this vector.
            const bits: [*]u64 = @ptrCast(validity_ptr);
            writeValidityBits(bits, defLevelsFor(local, i)[0..row_count]);
        }
        return;
    }

    var vec0: v2.duckdb_v2_vector_handle = undefined;
    if (v2.duckdb_v2_data_chunk_get_vector(chunk, 0, &vec0, err) != .ERROR_NONE) return;
    if (v2.duckdb_v2_vector_set_size(vec0, 0, err) != .ERROR_NONE) return;
}

/// After each `exec`, on the same thread: reports the claimed row group's own index as the
/// batch index, but only when `requires_batch_index` says the engine actually needs one (an
/// unordered sink, say) — skips the lookup entirely otherwise.
fn partitionData(info: v2.duckdb_v2_table_function_partition_data_info_handle, context: v2.duckdb_v2_context_handle, err: Err) callconv(.c) void {
    _ = context;
    var needed = false;
    if (v2.duckdb_v2_table_function_partition_data_requires_batch_index(info, &needed, err) != .ERROR_NONE) return;
    if (!needed) return;

    var local_ptr: ?*anyopaque = null;
    if (v2.duckdb_v2_table_function_partition_data_get_local_state(info, &local_ptr, err) != .ERROR_NONE) return;
    const local: *const LocalState = @ptrCast(@alignCast(local_ptr.?));
    _ = v2.duckdb_v2_table_function_partition_data_set_batch_index(info, local.rg_idx, err);
}

// --- filter pushdown -------------------------------------------------------------------------

fn opOf(t: v2.DUCKDB_V2_EXPRESSION_TYPE) ?ast.Operator {
    return switch (t) {
        .EXPRESSION_TYPE_COMPARE_EQUAL => .Eq,
        .EXPRESSION_TYPE_COMPARE_NOTEQUAL => .NotEq,
        .EXPRESSION_TYPE_COMPARE_LESSTHAN => .Lt,
        .EXPRESSION_TYPE_COMPARE_LESSTHANOREQUALTO => .LtEq,
        .EXPRESSION_TYPE_COMPARE_GREATERTHAN => .Gt,
        .EXPRESSION_TYPE_COMPARE_GREATERTHANOREQUALTO => .GtEq,
        else => null,
    };
}

fn typeOf(e: v2.duckdb_v2_expression_handle, err: Err) ?v2.DUCKDB_V2_EXPRESSION_TYPE {
    var t: v2.DUCKDB_V2_EXPRESSION_TYPE = undefined;
    if (v2.duckdb_v2_expression_get_type(e, &t, err) != .ERROR_NONE) return null;
    return t;
}

/// Recognizes `<column> <op> constant`, the column always on the left (the optimizer rewrites
/// `90 < value` to `value > 90` before this callback ever sees it, per the equivalent cookbook
/// recipe, `table_pushdown.zig`, which this follows closely) — `<column>` may be any of
/// `bind_data.cols`, of any supported `PhysicalType` (Phase 2.7), not just the first or INT64.
/// Null means "not mine, apply it yourself" — a declined predicate never breaks correctness,
/// only an optimization opportunity. `err` here is a scratch slot (see `pushdown` below): a
/// failed introspection call is also just "not mine," never a query failure.
fn recognize(info: v2.duckdb_v2_table_function_filter_pushdown_info_handle, bind_data: *const BindData, filter: v2.duckdb_v2_expression_handle, scratch: Err) ?FilterSpec {
    const op = opOf(typeOf(filter, scratch) orelse return null) orelse return null;
    var count: u64 = 0;
    if (v2.duckdb_v2_expression_get_child_count(filter, &count, scratch) != .ERROR_NONE or count != 2) return null;
    var left: v2.duckdb_v2_expression_handle = undefined;
    var right: v2.duckdb_v2_expression_handle = undefined;
    if (v2.duckdb_v2_expression_get_child(filter, 0, &left, scratch) != .ERROR_NONE) return null;
    if (v2.duckdb_v2_expression_get_child(filter, 1, &right, scratch) != .ERROR_NONE) return null;
    if ((typeOf(left, scratch) orelse return null) != .EXPRESSION_TYPE_BOUND_COLUMN_REF) return null;
    if ((typeOf(right, scratch) orelse return null) != .EXPRESSION_TYPE_VALUE_CONSTANT) return null;

    // The index in the expression is among the columns the query reads; `declared` is that
    // column's position in `bind_data.cols` (whichever one it turns out to be).
    var referenced: u64 = 0;
    if (v2.duckdb_v2_expression_column_ref_get_index(left, &referenced, scratch) != .ERROR_NONE) return null;
    var declared: u64 = 0;
    if (v2.duckdb_v2_table_function_filter_pushdown_get_column_index(info, referenced, &declared, scratch) != .ERROR_NONE) return null;
    if (declared >= bind_data.cols.len) return null;
    const phys = bind_data.cols[declared].phys;
    // `<`/`>`/`<=`/`>=` on a boolean never comes from DuckDB's own planner, but `evalFilter` has
    // no sound way to execute it if it somehow did — declined here, at recognition time, rather
    // than left as a deeper `unreachable`.
    if (phys == .boolean and op != .Eq and op != .NotEq) return null;

    var constant: v2.duckdb_v2_value_handle = undefined;
    if (v2.duckdb_v2_expression_constant_get_value(right, &constant, scratch) != .ERROR_NONE) return null;
    defer _ = v2.duckdb_v2_value_destroy(&constant);
    var is_null = false;
    if (v2.duckdb_v2_value_is_null(constant, &is_null, scratch) != .ERROR_NONE or is_null) return null;

    // Picked from the *column's* own resolved type, never from whichever getter happens not to
    // error — see `FilterValue`'s own doc comment on why `get_bigint`'s implicit cast makes that
    // unsafe to rely on.
    const value: FilterValue = switch (phys) {
        .boolean => blk: {
            var v: bool = false;
            if (v2.duckdb_v2_value_get_bool(constant, &v, scratch) != .ERROR_NONE) return null;
            break :blk .{ .boolean = v };
        },
        .int32 => blk: {
            var v: i32 = 0;
            if (v2.duckdb_v2_value_get_int(constant, &v, scratch) != .ERROR_NONE) return null;
            break :blk .{ .int32 = v };
        },
        .int64 => blk: {
            var v: i64 = 0;
            if (v2.duckdb_v2_value_get_bigint(constant, &v, scratch) != .ERROR_NONE) return null;
            break :blk .{ .int64 = v };
        },
        .float => blk: {
            var v: f32 = 0;
            if (v2.duckdb_v2_value_get_float(constant, &v, scratch) != .ERROR_NONE) return null;
            break :blk .{ .float = v };
        },
        .double => blk: {
            var v: f64 = 0;
            if (v2.duckdb_v2_value_get_double(constant, &v, scratch) != .ERROR_NONE) return null;
            break :blk .{ .double = v };
        },
        .varchar => blk: {
            var out: v2.duckdb_v2_str = undefined;
            if (v2.duckdb_v2_value_get_varchar(constant, &out, scratch) != .ERROR_NONE) return null;
            const ptr = out.ptr orelse break :blk .{ .varchar = &.{} };
            // Owned: `constant` (and the borrowed view `out` points into) is destroyed by the
            // `defer` above before this function returns — see `FilterValue`'s own doc comment.
            const owned = std.heap.c_allocator.dupe(u8, ptr[0..out.len]) catch return null;
            break :blk .{ .varchar = owned };
        },
        // Filter pushdown on BLOB is explicitly out of scope here — declined, same as any other
        // "not mine" case; DuckDB's own executor applies it instead.
        .blob => return null,
        // Same for DECIMAL (Phase 2.10 item 5, deliberately deferred): no `FilterValue` arm
        // exists for an `i128`-based comparison yet.
        .decimal32, .decimal64, .decimal128 => return null,
    };
    return .{ .declared_col = declared, .op = op, .value = value };
}

fn pushdown(info: v2.duckdb_v2_table_function_filter_pushdown_info_handle, context: v2.duckdb_v2_context_handle, err: Err) callconv(.c) void {
    _ = context;
    var bind_ptr: ?*anyopaque = null;
    if (v2.duckdb_v2_table_function_filter_pushdown_get_bind_data(info, &bind_ptr, err) != .ERROR_NONE) return;
    const bind_data: *BindData = @ptrCast(@alignCast(bind_ptr orelse return));

    var count: u64 = 0;
    if (v2.duckdb_v2_table_function_filter_pushdown_get_filter_count(info, &count, err) != .ERROR_NONE) return;
    for (0..count) |i| {
        if (bind_data.filter_count >= max_pushdown_filters) break;
        var filter: v2.duckdb_v2_expression_handle = undefined;
        if (v2.duckdb_v2_table_function_filter_pushdown_get_filter(info, i, &filter, err) != .ERROR_NONE) return;

        // A failed introspection on one predicate means "not recognized," not "fail the query" —
        // same reasoning as `table_pushdown.zig`'s cookbook recipe: a scratch error slot of its
        // own, discarded, rather than the real `err` the caller cares about.
        var scratch_slot: ?v2.duckdb_v2_error_info_handle = null;
        const scratch: Err = @ptrCast(&scratch_slot);
        defer if (scratch_slot) |*e| {
            _ = v2.duckdb_v2_error_info_destroy(e);
        };
        const spec = recognize(info, bind_data, filter, scratch) orelse continue;
        bind_data.filters[bind_data.filter_count] = spec;
        bind_data.filter_count += 1;
        // From here on the scan applies it itself: the engine stops.
        if (v2.duckdb_v2_table_function_filter_pushdown_accept(info, i, err) != .ERROR_NONE) return;
    }
}

fn registerReadParquet(input: *const v2.duckdb_v2_extension_input, err: Err) !void {
    var function: v2.duckdb_v2_table_function_handle = undefined;
    if (v2.duckdb_v2_table_function_create(helpers.factory(input.context, err) orelse return error.FailedToGetFactory, &function, err) != .ERROR_NONE) {
        return error.FailedToCreateFunction;
    }
    defer _ = v2.duckdb_v2_table_function_destroy(&function);

    const fn_name = helpers.str("read_zpq");
    if (v2.duckdb_v2_table_function_set_name(function, &fn_name, err) != .ERROR_NONE) {
        return error.FailedToSetName;
    }

    var varchar_type: v2.duckdb_v2_logical_type_handle = undefined;
    if (helpers.createTypeFromId(input.context, .LOGICAL_TYPE_ID_VARCHAR, &varchar_type, err) != .ERROR_NONE) {
        return error.FailedToCreateType;
    }
    defer _ = v2.duckdb_v2_logical_type_destroy(&varchar_type);

    // The `schema` entry's own type — kept separate from the parameter's own MAP type below
    // (built fresh from the same text) only because `createMapValue` needs the key/value types
    // as their own handles, not the whole MAP type. See ADR-0003 §10 for why SQL text is enough
    // here instead of the (name, value)-pair builder dance: this type's shape is a fixed literal,
    // known at compile time, not assembled from a runtime child type.
    var entry_type: v2.duckdb_v2_logical_type_handle = undefined;
    if (helpers.createTypeFromText(input.context, "STRUCT(name VARCHAR, type VARCHAR)", &entry_type, err) != .ERROR_NONE) {
        return error.FailedToCreateType;
    }
    defer _ = v2.duckdb_v2_logical_type_destroy(&entry_type);
    var schema_type: v2.duckdb_v2_logical_type_handle = undefined;
    if (helpers.createTypeFromText(input.context, "MAP(VARCHAR, STRUCT(name VARCHAR, type VARCHAR))", &schema_type, err) != .ERROR_NONE) {
        return error.FailedToCreateType;
    }
    defer _ = v2.duckdb_v2_logical_type_destroy(&schema_type);
    // The default when `schema` is omitted: an empty MAP of that same shape — `resolveColumns`
    // reads an empty map as "no explicit selection, use every INT64-eligible leaf column."
    var empty_schema: v2.duckdb_v2_value_handle = undefined;
    if (helpers.createMapValue(input.context, varchar_type, entry_type, &.{}, &.{}, &empty_schema, err) != .ERROR_NONE) {
        return error.FailedToCreateDefaultValue;
    }
    defer _ = v2.duckdb_v2_value_destroy(&empty_schema);

    var sig: v2.duckdb_v2_function_signature_handle = undefined;
    if (v2.duckdb_v2_table_function_get_signature(function, &sig, err) != .ERROR_NONE) {
        return error.FailedToGetSignature;
    }
    const path_name = helpers.str("path");
    if (v2.duckdb_v2_function_signature_add_parameter(sig, &path_name, varchar_type, null, .FUNCTION_PARAMETER_KIND_STANDARD, err) != .ERROR_NONE) {
        return error.FailedToAddParameter;
    }
    const schema_name = helpers.str("schema");
    if (v2.duckdb_v2_function_signature_add_parameter(sig, &schema_name, schema_type, empty_schema, .FUNCTION_PARAMETER_KIND_NAMED_ONLY, err) != .ERROR_NONE) {
        return error.FailedToAddParameter;
    }

    if (v2.duckdb_v2_table_function_set_bind_callback(function, &bind, err) != .ERROR_NONE) {
        return error.FailedToSetBindCallback;
    }
    if (v2.duckdb_v2_table_function_set_init_global_callback(function, &initGlobal, err) != .ERROR_NONE) {
        return error.FailedToSetInitGlobalCallback;
    }
    if (v2.duckdb_v2_table_function_set_init_local_callback(function, &initLocal, err) != .ERROR_NONE) {
        return error.FailedToSetInitLocalCallback;
    }
    if (v2.duckdb_v2_table_function_set_exec_callback(function, &exec, err) != .ERROR_NONE) {
        return error.FailedToSetExecCallback;
    }
    if (v2.duckdb_v2_table_function_set_partition_data_callback(function, &partitionData, err) != .ERROR_NONE) {
        return error.FailedToSetPartitionDataCallback;
    }
    if (v2.duckdb_v2_table_function_set_filter_pushdown_callback(function, &pushdown, err) != .ERROR_NONE) {
        return error.FailedToSetFilterPushdownCallback;
    }
    // "Beneficial" whenever the query doesn't select every declared column — decoding only
    // `init_local`'s `projected` subset instead of always decoding `bind_data.cols` in full (see
    // PLAN-zpq-multi.md's own projection-pushdown finding). Never a correctness cost: a filtered
    // column not in the final `SELECT` list still shows up in `projected` (confirmed live,
    // not assumed — see `filterAndCompactAll`'s own defensive check for the case where it
    // wouldn't).
    if (v2.duckdb_v2_table_function_set_projection_pushdown(function, true, err) != .ERROR_NONE) {
        return error.FailedToSetProjectionPushdown;
    }

    if (v2.duckdb_v2_extension_register_table_function(input.extension, function, err) != .ERROR_NONE) {
        return error.FailedToRegisterFunction;
    }
}

/// Registers the demo. A failure leaves DuckDB's error info in the entrypoint's error slot.
pub fn register(input: *const v2.duckdb_v2_extension_input) !void {
    const err = input.err orelse return error.MissingErrorSlot;
    try registerReadParquet(input, err);
}

export fn zig_ext_v2_poc_zpq_init_c_api_v2(input: *const v2.duckdb_v2_extension_input) callconv(.c) void {
    if (!helpers.init(input, build_options.duckdb_v2_version)) return;
    register(input) catch {};
}

// Confirms live, not assumed from the struct's field order alone, that `duckdb_v2_hugeint_t`
// (`{ lower: u64, upper: i64 }`) and Zig's native `i128` share the same little-endian bit layout
// — the fact `exec`'s DECIMAL boxing loop relies on, via `i128ToHugeint`/`hugeintToI128`, to
// write into the vector's own HUGEINT-width buffer. Covers negative, min, and max values, not
// just zero.
test "i128ToHugeint/hugeintToI128 round-trip and match the expected little-endian split" {
    const cases = [_]i128{ 0, 1, -1, std.math.minInt(i128), std.math.maxInt(i128), 123456789012345678901234 };
    for (cases) |want| {
        const h = i128ToHugeint(want);
        const expected_lower: u64 = @truncate(@as(u128, @bitCast(want)));
        const expected_upper: i64 = @truncate(want >> 64);
        try std.testing.expectEqual(expected_lower, h.lower);
        try std.testing.expectEqual(expected_upper, h.upper);
        try std.testing.expectEqual(want, hugeintToI128(h));
    }
}

test "decimalStorageWidth matches DuckDB's own MAX_WIDTH_INT16/_INT32/_INT64/_INT128 thresholds" {
    try std.testing.expectEqual(DecimalWidth.i16, decimalStorageWidth(1));
    try std.testing.expectEqual(DecimalWidth.i16, decimalStorageWidth(4));
    try std.testing.expectEqual(DecimalWidth.i32, decimalStorageWidth(5));
    try std.testing.expectEqual(DecimalWidth.i32, decimalStorageWidth(9));
    try std.testing.expectEqual(DecimalWidth.i64, decimalStorageWidth(10));
    try std.testing.expectEqual(DecimalWidth.i64, decimalStorageWidth(18));
    try std.testing.expectEqual(DecimalWidth.i128, decimalStorageWidth(19));
    try std.testing.expectEqual(DecimalWidth.i128, decimalStorageWidth(38));
}
