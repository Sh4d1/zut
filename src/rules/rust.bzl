# Canonical Rust build rules for zut. Loaded via load("@builtin//:rust.bzl", ...).
#
# Conventions:
#   crate_root    the crate's entry .rs (compiled by rustc)
#   srcs          all crate source files (materialized so `mod` resolves)
#   edition       e.g. "2021"
#   deps          rust_library targets (linked via --extern + transitive rlibs)
#   macros        rust_proc_macro targets (loaded at compile time via --extern)
#   build_script  a rust_build_script target (its cfg directives + OUT_DIR codegen)
#   native_deps   zig_library (or similar) targets, linked as static libs
#
# All crates compile with the default panic strategy (unwind) so libraries,
# binaries, and tests are link-compatible; the host libgcc (via the zig cc link
# driver) provides the unwinder. The host toolchain comes from ctx.toolchain.rust.

def _cargo_env(tc, extra):
    e = {}
    for k in tc.env:
        e[k] = tc.env[k]
    for k in extra:
        e[k] = extra[k]
    return e

# The CARGO_PKG_* vars cargo sets for EVERY rustc invocation (a crate may read
# them via env!("CARGO_PKG_VERSION_PATCH") etc. — e.g. serde_derive). Derived from
# the package name + semver.
def _pkg_extra(ctx):
    v = ctx.attr.version.split(".")
    return {
        "CARGO_PKG_NAME": ctx.attr.pkg_name,
        "CARGO_PKG_VERSION": ctx.attr.version,
        "CARGO_PKG_VERSION_MAJOR": v[0],
        "CARGO_PKG_VERSION_MINOR": v[1] if len(v) > 1 else "0",
        "CARGO_PKG_VERSION_PATCH": v[2] if len(v) > 2 else "0",
    }

# Assemble the dependency-related rustc args + inputs + env from a crate's deps,
# proc-macros, native libs, and optional build script. Returns (args, inputs, env).
def _wire(ctx, args, inputs):
    tc = ctx.toolchain.rust
    env = tc.env
    for d in ctx.attr.deps:
        args = args + ["--extern", d.crate_name + "=" + d.rlib.path]
        inputs = inputs + d.rlibs
        # Transitive proc-macro dylibs: a lib that re-exports a derive (serde →
        # serde_derive) must make that .so findable (via -Ldependency=.) to a
        # downstream crate, even though the downstream doesn't --extern it.
        inputs = inputs + d.dylibs
    for m in ctx.attr.macros:
        args = args + ["--extern", m.crate_name + "=" + m.dylib.path]
        inputs = inputs + [m.dylib]
    # Native (Zig/C) deps need the `zig cc` link driver; pure-Rust crates use
    # rustc's default linker (system cc from the read-only host), which avoids
    # zig cc rebuilding its bundled runtime against the sandbox's ephemeral cache
    # on every link — a ~10s/link cost that dominated hermetic builds.
    if ctx.attr.native_deps:
        args = args + ["-Clinker=./zig-cc", "-Clink-self-contained=no"]
    for nd in ctx.attr.native_deps:
        args = args + ["-L", ".", "-l", "static=" + nd.libname]
        inputs = inputs + [nd.lib]
    bs = ctx.attr.build_script
    if bs:
        args = ["@" + bs.cfg_args.path] + args
        inputs = inputs + [bs.cfg_args, bs.out_dir]
        env = _cargo_env(tc, {"OUT_DIR": bs.out_dir.path})
    return args, inputs, env

# The transitive closure a library target propagates: rlibs (this crate's + deps')
# for linking, and dylibs (this crate's proc-macro deps' .so + deps' dylibs) so a
# re-exported derive stays findable downstream.
def _propagate(ctx, out):
    rlibs = [out]
    dylibs = []
    for m in ctx.attr.macros:
        dylibs = dylibs + [m.dylib]
    for d in ctx.attr.deps:
        rlibs = rlibs + d.rlibs
        dylibs = dylibs + d.dylibs
    return rlibs, dylibs

# Shared base flags: edition, -Ldependency=. (so rustc finds dependency rlibs in
# the materialized input root), and the output. The link driver is left as rustc's
# default (system cc) unless a native dep pulls in `zig cc` (see _wire).
def _base(ctx, out):
    return ["--edition", ctx.attr.edition, "-Ldependency=.", "-o", out.path]

# Invoke rustc with `args + crate_root`. When a build script is present, run it
# through a tiny `/bin/sh` wrapper that makes OUT_DIR ABSOLUTE ($PWD/<reldir>):
# rustc resolves `include!(concat!(env!("OUT_DIR"), …))` relative to the *source
# file*, not the cwd, so a relative OUT_DIR breaks for a crate whose sources sit in
# a subdir (every vendored crate). The wrapper passes the compiler as $0 and execs
# it with the original args. No build script → invoke rustc directly.
def _compile(ctx, tc, args, inputs, env, out):
    full = args + [ctx.attr.crate_root]
    bs = ctx.attr.build_script
    if bs:
        # `sh -c SCRIPT sh <compiler> <args...>`: $0="sh", "$@"=[compiler, args...],
        # so `exec "$@"` runs the compiler with the original args + absolute OUT_DIR.
        script = "OUT_DIR=\"$PWD/" + bs.out_dir.path + "\" exec \"$@\""
        ctx.actions.run(executable = "/bin/sh", arguments = ["-c", script, "sh", tc.compiler] + full,
            inputs = inputs, outputs = [out], env = env)
    else:
        ctx.actions.run(executable = tc.compiler, arguments = full, inputs = inputs, outputs = [out], env = env)

def _rust_library_impl(ctx):
    tc = ctx.toolchain.rust
    out = ctx.actions.declare_file("lib" + ctx.attr.crate_name + ".rlib")
    base = ["--crate-type=rlib", "--crate-name", ctx.attr.crate_name] + _base(ctx, out)
    args, inputs, env = _wire(ctx, base, ctx.attr.srcs + ["zig-cc"])
    ctx.actions.run(executable = tc.compiler, arguments = args + [ctx.attr.crate_root], inputs = inputs, outputs = [out], env = env)
    # Propagate this crate's rlib + the transitive closure for downstream linking.
    rlibs, dylibs = _propagate(ctx, out)
    return struct(files = [out], crate_name = ctx.attr.crate_name, rlib = out, rlibs = rlibs, dylibs = dylibs)

def _rust_binary_impl(ctx):
    tc = ctx.toolchain.rust
    out = ctx.actions.declare_file(ctx.attr.out)
    args, inputs, env = _wire(ctx, _base(ctx, out), ctx.attr.srcs + ["zig-cc"])
    ctx.actions.run(executable = tc.compiler, arguments = args + [ctx.attr.crate_root], inputs = inputs, outputs = [out], env = env)
    return DefaultInfo(files = [out])

def _rust_test_impl(ctx):
    tc = ctx.toolchain.rust
    out = ctx.actions.declare_file(ctx.attr.out)
    args, inputs, env = _wire(ctx, ["--test"] + _base(ctx, out), ctx.attr.srcs + ["zig-cc"])
    ctx.actions.run(executable = tc.compiler, arguments = args + [ctx.attr.crate_root], inputs = inputs, outputs = [out], env = env)
    return DefaultInfo(files = [out])

# A vendored crates.io library: its source comes from a fetched, checksum-pinned
# CAS Tree (grafted via `src_tree = crate_tree("<name> <ver>", mount)`), not loose
# srcs. `crate_root` is the lib entry relative to the mount (e.g.
# "<mount>/src/lib.rs"); the whole tree is an input so `mod`/`include!` resolve.
# `features` become `--cfg feature="x"` (and, for build scripts, CARGO_FEATURE_*).
def _crate_library_impl(ctx):
    tc = ctx.toolchain.rust
    # Version-suffix the FILE name (not the crate name) so two versions of one
    # crate don't collide at the flat execroot root. rustc still loads it: direct
    # deps via the explicit --extern path, transitive deps by metadata SVH under
    # -Ldependency=. The crate's import name stays ctx.attr.crate_name.
    out = ctx.actions.declare_file("lib" + ctx.attr.crate_name + "-" + ctx.attr.version + ".rlib")
    base = ["--crate-type=rlib", "--crate-name", ctx.attr.crate_name] + _base(ctx, out)
    for f in ctx.attr.features:
        base = base + ["--cfg", "feature=\"" + f + "\""]
    args, inputs, env = _wire(ctx, base, [ctx.attr.src_tree, "zig-cc"])
    _compile(ctx, tc, args, inputs, env | _pkg_extra(ctx), out)
    rlibs, dylibs = _propagate(ctx, out)
    return struct(files = [out], crate_name = ctx.attr.crate_name, rlib = out, rlibs = rlibs, dylibs = dylibs)

# A vendored proc-macro crate (host==target today): same grafted-Tree source model
# as crate_library, but compiled to a `.so` plugin loaded at compile time.
def _crate_proc_macro_impl(ctx):
    tc = ctx.toolchain.rust
    out = ctx.actions.declare_file("lib" + ctx.attr.crate_name + "-" + ctx.attr.version + ".so")
    base = ["--crate-type=proc-macro", "--extern", "proc_macro", "--crate-name", ctx.attr.crate_name] + _base(ctx, out)
    for f in ctx.attr.features:
        base = base + ["--cfg", "feature=\"" + f + "\""]
    args, inputs, env = _wire(ctx, base, [ctx.attr.src_tree, "zig-cc"])
    _compile(ctx, tc, args, inputs, env | _pkg_extra(ctx), out)
    # As a proc-macro it's consumed via `macros` (its .dylib); also expose rlibs/
    # dylibs so it composes if ever referenced as an ordinary dep.
    return struct(files = [out], crate_name = ctx.attr.crate_name, dylib = out, rlib = out, rlibs = [], dylibs = [out])

# A vendored crate's build.rs: compile it from the grafted source Tree, then run it
# (network-denied, with the cargo build-script env) to capture `cargo::rustc-cfg`
# directives → a rustc @argfile and any OUT_DIR codegen → a Tree. crate_library /
# crate_proc_macro consume the result via their `build_script` attr (see _wire).
# Scope: build scripts with NO build-dependencies (the common autocfg/codegen case).
def _crate_build_script_impl(ctx):
    tc = ctx.toolchain.rust
    # Name outputs from the (unique) target label, not the crate name, so two
    # versions of one crate don't collide in the shared //crates package.
    label = ctx.label
    bs = ctx.actions.declare_file(label + "_exe")
    comp = ["--edition", ctx.attr.edition, "-Ldependency=.", "-o", bs.path]
    inputs = [ctx.attr.src_tree, "zig-cc"]
    # Build-dependencies (e.g. autocfg): --extern them into the build.rs compile.
    for d in ctx.attr.deps:
        comp = comp + ["--extern", d.crate_name + "=" + d.rlib.path]
        inputs = inputs + d.rlibs + d.dylibs
    ctx.actions.run(executable = tc.compiler, arguments = comp + [ctx.attr.crate_root],
        inputs = inputs, outputs = [bs], env = tc.env)

    cfg = ctx.actions.declare_file(label + ".cfg")
    outd = ctx.actions.declare_directory(label + "_out")
    v = ctx.attr.version.split(".")
    extra = {
        "OUT_DIR": outd.path,
        "CARGO_MANIFEST_DIR": ctx.attr.manifest_dir,
        "CARGO_PKG_NAME": ctx.attr.pkg_name,
        "CARGO_PKG_VERSION": ctx.attr.version,
        "CARGO_PKG_VERSION_MAJOR": v[0],
        "CARGO_PKG_VERSION_MINOR": v[1] if len(v) > 1 else "0",
        "CARGO_PKG_VERSION_PATCH": v[2] if len(v) > 2 else "0",
        "TARGET": tc.host,
        "HOST": tc.host,
        "OPT_LEVEL": "0",
        "PROFILE": "debug",
        "RUSTC": tc.compiler,  # build scripts shell out to rustc for version detection
        "NUM_JOBS": "1",
    }
    for f in ctx.attr.features:
        extra["CARGO_FEATURE_" + "_".join(f.upper().split("-"))] = "1"
    env = _cargo_env(tc, extra)

    # Run the build script with the full cargo env: the CARGO_CFG_* vars cargo
    # derives from the target (TARGET_ARCH/OS/POINTER_WIDTH/…) come from
    # `rustc --print cfg` (a build.rs reads these, e.g. serde_json picks its limb
    # width from TARGET_POINTER_WIDTH). `set -e` so a build-script failure aborts
    # (instead of the pipe swallowing it); cargo::rustc-cfg directives → @argfile.
    sed = "sed -n 's/^\\([a-z0-9_]*\\)=\"\\(.*\\)\"$/export CARGO_CFG_\\U\\1\\E=\\2/p; s/^\\([a-z0-9_]*\\)$/export CARGO_CFG_\\U\\1\\E=/p'"
    awk = "awk '/^cargo::?rustc-cfg=/{sub(/^cargo::?rustc-cfg=/,\"\"); print \"--cfg=\" $0}'"
    bsout = bs.path + ".out"
    cmd = ("set -e; " +
           "eval \"$(" + tc.compiler + " --print cfg --target " + tc.host + " | " + sed + ")\"; " +
           "mkdir -p " + outd.path + "; " +
           "./" + bs.path + " > " + bsout + "; " +
           awk + " " + bsout + " > " + cfg.path)
    ctx.actions.run(executable = "/bin/sh", arguments = ["-c", cmd], inputs = [bs], outputs = [cfg, outd], env = env)
    return struct(files = [cfg], cfg_args = cfg, out_dir = outd)

def _rust_proc_macro_impl(ctx):
    tc = ctx.toolchain.rust
    out = ctx.actions.declare_file("lib" + ctx.attr.crate_name + ".so")
    base = ["--crate-type=proc-macro", "--extern", "proc_macro", "--crate-name", ctx.attr.crate_name] + _base(ctx, out)
    args, inputs, env = _wire(ctx, base, ctx.attr.srcs + ["zig-cc"])
    ctx.actions.run(executable = tc.compiler, arguments = args + [ctx.attr.crate_root], inputs = inputs, outputs = [out], env = env)
    return struct(files = [out], crate_name = ctx.attr.crate_name, dylib = out)

def _rust_build_script_impl(ctx):
    tc = ctx.toolchain.rust
    bs = ctx.actions.declare_file(ctx.label + "_bs")
    ctx.actions.run(executable = tc.compiler,
        arguments = ["--edition", ctx.attr.edition, "-Clinker=./zig-cc", "-Clink-self-contained=no", "-o", bs.path, ctx.attr.script],
        inputs = [ctx.attr.script, "zig-cc"], outputs = [bs], env = tc.env)
    cfg = ctx.actions.declare_file(ctx.label + ".cfg")
    outd = ctx.actions.declare_directory(ctx.label + "_out")
    env = _cargo_env(tc, {"OUT_DIR": outd.path, "CARGO_MANIFEST_DIR": ".", "TARGET": tc.host,
                          "HOST": tc.host, "OPT_LEVEL": "0", "PROFILE": "debug", "CARGO_PKG_NAME": ctx.label})
    # Run the script: cargo::rustc-cfg= directives → a rustc @argfile (cfg); any
    # files written to OUT_DIR are captured as a Tree (outd). Each directive emits
    # ONE argfile line `--cfg=<value>` (not a `--cfg` line + a value line): rustc
    # treats one argfile line as one argument, so a hostile cfg value can never
    # land on its own line and be parsed as an extra rustc flag/positional. The
    # worst a build script can do is pass a (possibly malformed) --cfg, which is
    # exactly its legitimate contract.
    ctx.actions.run(executable = "/bin/sh",
        arguments = ["-c", "mkdir -p " + outd.path + "; ./" + bs.path +
                     " | awk '/^cargo::rustc-cfg=/{sub(/^cargo::rustc-cfg=/,\"\"); print \"--cfg=\" $0}' > " + cfg.path],
        inputs = [bs], outputs = [cfg, outd], env = env)
    return struct(files = [cfg], cfg_args = cfg, out_dir = outd)

# The dep-wiring attrs shared by crate-compiling rules.
_dep_attrs = {
    "deps": attrs.label_list(),
    "macros": attrs.label_list(),
    "native_deps": attrs.label_list(),
    "build_script": attrs.label(),
}

rust_library = rule(
    implementation = _rust_library_impl,
    attrs = {"crate_name": attrs.string(), "crate_root": attrs.string(), "srcs": attrs.string_list(), "edition": attrs.string()} | _dep_attrs,
)
rust_binary = rule(
    implementation = _rust_binary_impl,
    attrs = {"crate_root": attrs.string(), "srcs": attrs.string_list(), "edition": attrs.string(), "out": attrs.string()} | _dep_attrs,
)
rust_test = rule(
    implementation = _rust_test_impl,
    attrs = {"crate_root": attrs.string(), "srcs": attrs.string_list(), "edition": attrs.string(), "out": attrs.string()} | _dep_attrs,
)
rust_proc_macro = rule(
    implementation = _rust_proc_macro_impl,
    attrs = {"crate_name": attrs.string(), "crate_root": attrs.string(), "srcs": attrs.string_list(), "edition": attrs.string()} | _dep_attrs,
)
_crate_attrs = {
    "crate_name": attrs.string(),
    "pkg_name": attrs.string(),
    "version": attrs.string(),
    "crate_root": attrs.string(),
    "src_tree": attrs.file(),
    "edition": attrs.string(),
    "features": attrs.string_list(),
}
crate_library = rule(
    implementation = _crate_library_impl,
    attrs = _crate_attrs | _dep_attrs,
)
crate_proc_macro = rule(
    implementation = _crate_proc_macro_impl,
    attrs = _crate_attrs | _dep_attrs,
)
crate_build_script = rule(
    implementation = _crate_build_script_impl,
    attrs = {"pkg_name": attrs.string(), "crate_root": attrs.string(), "src_tree": attrs.file(), "edition": attrs.string(),
             "version": attrs.string(), "manifest_dir": attrs.string(), "features": attrs.string_list(), "deps": attrs.label_list()},
)
rust_build_script = rule(
    implementation = _rust_build_script_impl,
    attrs = {"script": attrs.string(), "edition": attrs.string()},
)
