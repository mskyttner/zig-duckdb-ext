///! Minimal v2-ABI native extension carrying `zig_v2_read_zsv` (src/functions/read_zsv_v2.zig)
///! — a table function over jangorecki/zsv's csv-with-embedded-schema format. Same
///! "deliberately narrow, single-purpose demo file" convention as every other
///! `init_v2_poc_*.zig` in this project.
const v2 = @import("duckdb_v2_api");
const helpers = @import("v2_helpers");
const read_zsv_v2 = @import("read_zsv_v2");

export fn zig_ext_v2_poc_zsv_init_c_api_v2(input: *const v2.duckdb_v2_extension_input) callconv(.c) void {
    if (!helpers.init(input, "v2.0.0")) return;
    read_zsv_v2.register(input) catch {};
}
