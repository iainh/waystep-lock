const std = @import("std");
const wstk_build = @import("wstk");

/// Libraries waystep-lock links (pkg-config) beyond wstk's.
const system_libs = [_][]const u8{
    "pam",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const wstk = b.dependency("wstk", .{ .target = target, .optimize = optimize, .jpeg = true, .tiff = true, .webp = true, .svg = true });

    // WayStep's data and global defaults, which waystep-lock reads for the
    // background: the same options as WayStep's build, so installing both
    // with the same prefix and options finds them. The PAM service file
    // goes in the same sysconfdir.
    const datadir = b.option([]const u8, "datadir", "Data directory, relative to the prefix (default: share)") orelse "share";
    const sysconfdir = b.option([]const u8, "sysconfdir", "Configuration directory, relative to the prefix (default: etc)") orelse "etc";
    const pkgdatadir = b.pathJoin(&.{ datadir, "waystep" });
    const pkgconfdir = b.pathJoin(&.{ sysconfdir, "waystep" });

    // One "c" module for waystep-lock and the toolkit, so both see the
    // same C types.
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    wstk_build.addIncludes(wstk, tc);
    for (system_libs) |lib| tc.linkSystemLibrary(lib, .{});
    const c_mod = tc.createModule();

    const build_options = subst(b, b.path("src/build_options.zig.in"), "build_options.zig", &.{
        .{ "@version@", .{ .text = zon.version } },
        .{ "@pkgdatadir@", deployed(b, pkgdatadir) },
        .{ "@pkgconfdir@", deployed(b, pkgconfdir) },
        .{ "@artdir@", deployed(b, b.pathJoin(&.{ datadir, "waystep-lock" })) },
    });
    const build_options_mod = b.createModule(.{ .root_source_file = build_options });

    const toolkit = wstk.module("wstk");
    toolkit.addImport("c", c_mod);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "toolkit", .module = toolkit },
        },
    });
    for (system_libs) |lib| mod.linkSystemLibrary(lib, .{});
    const exe = b.addExecutable(.{ .name = "waystep-lock", .root_module = mod });
    b.installArtifact(exe);
    for ([_][]const u8{ "waystep-lock", "waystep-lock-fingerprint" }) |pam| {
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path(b.fmt("data/pam/{s}", .{pam})), .{ .custom = sysconfdir }, b.fmt("pam.d/{s}", .{pam})).step);
    }

    // The panel's pictures: the fingerprint and the padlock.
    for ([_][]const u8{ "fingerprint.svg", "padlock.svg" }) |name| {
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path(b.fmt("data/{s}", .{name})), .{ .custom = datadir }, b.fmt("waystep-lock/{s}", .{name})).step);
    }

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Run waystep-lock").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}

const zon = @import("build.zig.zon");

/// A replacement for `subst`: fixed text, or a path under the deployed
/// prefix.
const Value = union(enum) { text: []const u8, path: std.Build.LazyPath };
const Replacement = struct { []const u8, Value };

fn deployed(b: *std.Build, sub_path: []const u8) Value {
    return .{ .path = b.graph.path(.deployed_prefix, sub_path) };
}

/// `sed -e s:PLACEHOLDER:VALUE:` over `source`, as WayStep's build fills
/// in its build options: a path has its "DIR/../" parts removed, so
/// -Dsysconfdir=../etc gives /etc rather than /usr/../etc.
fn subst(b: *std.Build, source: std.Build.LazyPath, basename: []const u8, replacements: []const Replacement) std.Build.LazyPath {
    const sed = b.addSystemCommand(&.{"sed"});
    for (replacements, 0..) |r, i| switch (r[1]) {
        .text => |text| sed.addArgs(&.{ "-e", b.fmt("s|{s}|{s}|", .{ r[0], text }) }),
        .path => |path| {
            sed.addArg("-e");
            sed.addDirectoryArg2(path, .{
                .prefix = b.fmt("/{s}/{{s|{s}|", .{ r[0], r[0] }),
                .suffix = b.fmt("|;:p{d};s|/[^/][^/]*/\\.\\./|/|;tp{d};}}", .{ i, i }),
                .make_absolute = true,
            });
        },
    };
    sed.addFileArg(source);
    return sed.captureStdOut(.{ .basename = basename });
}
