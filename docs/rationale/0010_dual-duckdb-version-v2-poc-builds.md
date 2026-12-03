# 0010 — Building the same v2/v2-poc extension against two DuckDB versions

## Status

Accepted. Implemented: every native v2/v2-poc extension (`ext-v2`, `ext-cookbook`, `zig_ext_bad`, `v2-poc`,
`v2-poc-braille`, `v2-poc-stipple`, `v2-poc-zpq`, `v2-poc-zio`, `v2-poc-zsv`) has a `*-v2-0-1` sibling build step,
each verified loading against the real `/home/markus/.duckdb/cli/2.0.1/duckdb`. The three `wasm32-emscripten`
PoC steps (`v2-poc-matmul-wasm`-family) are not — see "Not done" below.

## Context

A v2 extension built and stamped for v2.0.0 does not load against a v2.0.1 engine, and the cause is not what it
looks like. Bumping the footer's version string and the string `get_api` requests still fails cleanly (a plain
`Invalid Input Error`, no crash) — because for a `C_STRUCT_UNSTABLE` extension, DuckDB's own `ExtensionGetAPIV2`
(`src/main/capi/v2/capi_v2_extension.cpp`) skips the version-string check entirely and always hands back the
engine's current, real vtable. v2.0.1 inserted 21 new `stats`-related functions as one contiguous block at the
very front of that vtable (confirmed field-for-field against the real `extension_api_v2.hpp`: 0 removed, the
relative order of all 620 v2.0.0 fields preserved, the 21 new ones a single front insertion, not an append or
interleave) — so a v2.0.0-shaped Zig struct reads every field at the wrong byte offset the moment it runs against
a v2.0.1 engine. The only fix is a second, correctly-shaped set of generated bindings, not a version string.

This project already has the generator for that (`tools/gen_v2_bindings.zig`, ADR-0007) — the only new work is
fetching the target version's real `api_spec/v2` YAML tree (a `git sparse-checkout` of the right tag is enough,
no full DuckDB clone needed) and wiring the output into `build.zig` as a sibling build, not a replacement.

## Decision

**Naming and directory convention**, generalized from the first proof (`v2-poc-zsv-v2-0-1`):

- Generated bindings for a second version live at `src/lib/duckdb_v2_{types,dynamic}_v2_0_1.zig` — same names as
  the default ones with a `_v2_0_1` suffix, committed next to them, never overwriting them. (`duckdb_v2_static.zig`
  is skipped for the second version: nothing here yet needs a second static/direct-link backend.)
- The installed `.duckdb_extension` file keeps the exact SAME basename as the default build, but goes in a
  version-named subdirectory: `lib/v2_0_1/<name>.duckdb_extension`, not `lib/<name>_v2_0_1.duckdb_extension`.
  This is required, not stylistic: DuckDB's loader derives the expected exported entrypoint symbol
  (`<installed-filename>_init_c_api_v2`) from the filename it's loading, not from any metadata — confirmed live
  (renaming only the installed file produced `"did not contain function '..._v2_0_1_init_c_api_v2'"` against an
  unchanged `init_*.zig` that still exports the un-suffixed symbol). Reusing the init file unmodified is the
  point of this whole approach, so the directory carries the version distinction instead.
- The build step is named `<default-step-name>-v2-0-1` (`v2-poc-braille` → `v2-poc-braille-v2-0-1`), and the
  internal Zig variable/library names get a `_v2_0_1` suffix purely for build-graph legibility (never written
  into the extension's own metadata or symbols).
- A third version would follow the same shape with its own suffix (e.g. `_v2_0_2`, `lib/v2_0_2/`), fetched and
  generated the same way.

**One reusable backend, built once, shared by every sibling build** — mirroring how the default-version
`v2_graph`/`duckdb_v2_dynamic_mod` are already built once and reused by every default-version step, rather than
each extension rebuilding its own copy (the original `v2-poc-zsv-v2-0-1` proof did rebuild its own copy; this
ADR's implementation hoists it to the shared backend other steps also use):

```zig
const duckdb_v2_types_v2_0_1_mod = b.createModule(.{ .root_source_file = b.path("src/lib/duckdb_v2_types_v2_0_1.zig"), ... });
const duckdb_v2_dynamic_v2_0_1_mod = b.createModule(.{ .root_source_file = b.path("src/lib/duckdb_v2_dynamic_v2_0_1.zig"), ... });
const v2_graph_v2_0_1 = v2Graph(b, target, optimize, duckdb_v2_dynamic_v2_0_1_mod); // same v2Graph ADR-0007 already has
const v2_0_1_version_options_mod = ...; // build_options.duckdb_v2_version = "v2.0.1"
```

**Two small helpers replace the copy-pasted ~15-20 line block** a hand-ported second version would otherwise
need per extension:

- `addV2Lib(b, target, optimize, name, root_source_file, imports)` — builds the dynamic library from a plain
  list of named module imports (`.{ .name = ..., .module = ... }` pairs), since `b.createModule`'s own `.imports`
  field already accepts exactly that shape. This replaces the usual "build, then `addImport` N times" pattern
  with one call whose argument list IS the module wiring, which is also the only thing that actually differs
  between a `-v2-0-1` build and its default sibling.
- `addV2DualVersionExtension(b, lib, name, target, duckdb_version, ext_version, version_dir, step_name,
  step_desc)` — stamps metadata, installs under `lib/<version_dir>/<name>.duckdb_extension`, and registers the
  build step, in one call.

Each extension's second-version block is then just: build the version-specific modules its init file imports
(swapping in `duckdb_v2_dynamic_v2_0_1_mod`/`v2_graph_v2_0_1.*`/`v2_0_1_version_options_mod` wherever the default
build used the v2.0.0 equivalents), call `addV2Lib`, call `addV2DualVersionExtension`. Version-*independent*
modules — anything that doesn't itself import `duckdb_v2_api` (`matmul`, `nethogs_trace`, `arrow`,
`braille_image`, `stipple_image`, `zpq`'s and `zio`'s own package modules) — are passed through unchanged; only
modules built against `duckdb_v2_api` (`v2_helpers`, `v2_values`, the five comptime frameworks,
`duckdb_v2_examples`, and any function module that itself imports `duckdb_v2_api`, e.g. `read_zsv_v2`) need a
version-specific instance.

## Consequences

- Adding a second DuckDB version to an extension that already exists is now a small, uniform addition (one
  `addV2Lib` call naming that extension's own imports, one `addV2DualVersionExtension` call) instead of
  hand-porting ~15-20 lines of library-building boilerplate per extension — proven across all 8 native
  extensions this ADR added, not just the one (`zsv`) that motivated it.
- The default (v2.0.0) build steps, paths, and artifacts are completely unchanged — this is additive, not a
  migration.
- Every native v2/v2-poc extension now has a verified-working v2.0.1 build: `ext-v2-v2-0-1`,
  `ext-cookbook-v2-0-1`, `ext-bad-v2-0-1`, `v2-poc-v2-0-1`, `v2-poc-braille-v2-0-1`, `v2-poc-stipple-v2-0-1`,
  `v2-poc-zpq-v2-0-1`, `v2-poc-zio-v2-0-1`, `v2-poc-zsv-v2-0-1`. Each was built and loaded against the real
  `/home/markus/.duckdb/cli/2.0.1/duckdb`; `zig_ext_v2`/`zig_ext_v2_poc`'s real functions (`tp_bar`,
  `zig_v2_matmul_naive_ct`) were called and returned correct results, and `zig_ext_bad`'s v2.0.1 build still
  fails registration with the same reason as its v2.0.0 build (a clean error, not a crash).

## Not done

- **The three `wasm32-emscripten` v2-poc steps** (`init_v2_poc_matmul_wasm.zig`,
  `init_v2_poc_matmul_wasm_threads.zig`, `init_v2_poc_read_matrix_opfs_wasm_threads.zig`) were not given v2.0.1
  siblings: they link with a real `emcc` from an activated emsdk, which is not available in the environment this
  work was done in (`emcc` not on `PATH`). The native-only `addV2Lib` helper does not attempt to cover the wasm
  recipe (`addWasmEmscriptenBuild`'s own `emcc`/SIDE_MODULE/metadata-tool chain) either — forcing a fit there
  would not have simplified anything, since the wasm recipe's own per-target module-rebuilding (already visible
  in `build.zig`'s "wasm-ext-v2-matmul-eh" block) is a different shape of repetition than the native one this ADR
  addresses. A future pass with `emcc` available can extend the same `_v2_0_1`/`lib/v2_0_1/` naming convention to
  those three once there's a reason to.
- **A third DuckDB version.** Nothing here has been exercised beyond v2.0.0/v2.0.1; the convention is written to
  generalize, but only two points are on the line.
