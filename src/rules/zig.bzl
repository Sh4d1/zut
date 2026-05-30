# Canonical Zig build rules for zut. Loaded via load("@builtin//:zig.bzl", ...).
# Host toolchain (zig path + env) comes from ctx.toolchain.zig.

def _zig_library_impl(ctx):
    tc = ctx.toolchain.zig
    out = ctx.actions.declare_file("lib" + ctx.attr.libname + ".a")
    ctx.actions.run(
        executable = tc.compiler,
        arguments = ["build-lib", "-fPIC", "-OReleaseSafe", "-femit-bin=" + out.path, "-Mroot=" + ctx.attr.src],
        inputs = [ctx.attr.src],
        outputs = [out],
        env = tc.env,
    )
    # Expose the static lib + its base name so a rust_binary can link it (-l static).
    return struct(files = [out], lib = out, libname = ctx.attr.libname)

zig_library = rule(
    implementation = _zig_library_impl,
    attrs = {"src": attrs.string(), "libname": attrs.string()},
)
