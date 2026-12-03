///! Minimal v2-ABI native extension carrying `zig_v2_read_zsv` (src/functions/read_zsv_v2.zig)
///! — a table function over jangorecki/zsv's csv-with-embedded-schema format — plus a
///! replacement scan so `FROM 'data.zsv'` rewrites to `zig_v2_read_zsv('data.zsv')`, the same
///! way `init_v2_poc_braille.zig`'s own replacement scan handles image URLs. Same
///! "deliberately narrow, single-purpose demo file" convention as every other
///! `init_v2_poc_*.zig` in this project. The replacement scan only covers the plain-path case
///! (no `partition`); call `zig_v2_read_zsv` directly for partition pruning.
const std = @import("std");
const v2 = @import("duckdb_v2_api");
const build_options = @import("build_options");
const helpers = @import("v2_helpers");
const read_zsv_v2 = @import("read_zsv_v2");

fn registerZsvReplacementScan(input: *const v2.duckdb_v2_extension_input) void {
    var err = (input.err orelse return).*;

    var scan: v2.duckdb_v2_replacement_scan_handle = undefined;
    if (v2.duckdb_v2_replacement_scan_create(helpers.factory(input.context, &err) orelse return, &scan, &err) != .ERROR_NONE) return;
    defer _ = v2.duckdb_v2_replacement_scan_destroy(&scan);

    if (v2.duckdb_v2_replacement_scan_set_callback(scan, zsvReplacementScanCallback, &err) != .ERROR_NONE) return;
    _ = v2.duckdb_v2_extension_register_replacement_scan(input.extension, scan, &err);
}

fn zsvReplacementScanCallback(info: v2.duckdb_v2_replacement_scan_info_handle, context: v2.duckdb_v2_context_handle, err: *v2.duckdb_v2_error_info_handle) callconv(.c) void {
    var qname: v2.duckdb_v2_qname_handle = undefined;
    if (v2.duckdb_v2_replacement_scan_get_name(info, &qname, err) != .ERROR_NONE) return;
    defer _ = v2.duckdb_v2_qname_destroy(&qname);

    var part_count: u64 = 0;
    if (v2.duckdb_v2_qname_get_part_count(qname, &part_count, err) != .ERROR_NONE) return;

    var object_name: v2.duckdb_v2_identifier_t = undefined;
    if (v2.duckdb_v2_qname_get_part(qname, part_count - 1, &object_name, err) != .ERROR_NONE) return;
    // SAFETY: `object_name` borrows from `qname`, valid until it's destroyed above.
    const name_slice: []const u8 = @as([*]const u8, @ptrCast(object_name.ptr))[0..object_name.len];

    if (!std.ascii.endsWithIgnoreCase(name_slice, ".zsv")) return; // decline — not a .zsv path

    var target: v2.duckdb_v2_qname_handle = undefined;
    const target_name = helpers.str("zig_v2_read_zsv");
    if (v2.duckdb_v2_qname_create(&.{target_name}, 1, &target, err) != .ERROR_NONE) return;
    defer _ = v2.duckdb_v2_qname_destroy(&target);
    if (v2.duckdb_v2_replacement_scan_set_function_name(info, target, err) != .ERROR_NONE) return;

    var path_value: v2.duckdb_v2_value_handle = undefined;
    if (helpers.createVarcharValue(context, name_slice, &path_value, err) != .ERROR_NONE) return;
    defer _ = v2.duckdb_v2_value_destroy(&path_value);
    _ = v2.duckdb_v2_replacement_scan_add_argument(info, path_value, err);
}

export fn zig_ext_v2_poc_zsv_init_c_api_v2(input: *const v2.duckdb_v2_extension_input) callconv(.c) void {
    if (!helpers.init(input, build_options.duckdb_v2_version)) return;
    read_zsv_v2.register(input) catch {};
    registerZsvReplacementScan(input);
}
