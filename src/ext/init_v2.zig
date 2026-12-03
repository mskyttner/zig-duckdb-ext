///! Real v2 DuckDB extension entry point — written in Zig.
///!
///! Exports `zig_ext_v2_init_c_api_v2` (the name v2's `get_api` loader
///! convention expects: `<extension_name>_init_c_api_v2` for extension_name
///! = "zig_ext_v2"). This is the permanent, parallel-to-v1 extension named
///! in build.zig's `ext-v2` step — distinct from `src/ext/init_v2_poc.zig`,
///! which stays a disposable scratch harness for new-API experiments, not
///! a growing part of the real extension.
///!
///! Registers all 9 functions ported off v1 — the full set — each written against the generated
///! bindings (`duckdb_v2_dynamic`), whose `init` fetches the function table from `get_api`.
const v2 = @import("duckdb_v2_api");
const build_options = @import("build_options");
const helpers = @import("v2_helpers");
const add_numbers = @import("../functions/add_numbers_v2.zig");
const ct_add_numbers = @import("../functions/ct_add_numbers_v2.zig");
const hello = @import("../functions/hello_v2.zig");
const tp_bar = @import("../functions/tp_bar_v2.zig");
const tokenize = @import("../functions/tokenize_v2.zig");
const ct_tokenize = @import("../functions/ct_tokenize_v2.zig");
const tp_line = @import("../functions/tp_line_v2.zig");
const tp_treemap = @import("../functions/tp_treemap_v2.zig");
const tp_snakemap = @import("../functions/tp_snakemap_v2.zig");

export fn zig_ext_v2_init_c_api_v2(input: *const v2.duckdb_v2_extension_input) callconv(.c) void {
    if (!helpers.init(input, build_options.duckdb_v2_version)) return;

    add_numbers.register(input) catch return;
    ct_add_numbers.register(input) catch return;
    hello.register(input) catch return;
    tp_bar.register(input) catch return;
    tokenize.register(input) catch return;
    ct_tokenize.register(input) catch return;
    tp_line.register(input) catch return;
    tp_treemap.register(input) catch return;
    tp_snakemap.register(input) catch return;
}
