const std = @import("std");
const zon = @import("build.zig.zon");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const options = b.addOptions();
    const version = try std.SemanticVersion.parse(zon.version);
    options.addOption(std.SemanticVersion, "version", version);
    lib_mod.addOptions("zon", options);

    const vapoursynth_dep = b.dependency("vapoursynth", .{
        .target = target,
        .optimize = optimize,
    });

    lib_mod.addImport("vapoursynth", vapoursynth_dep.module("vapoursynth"));

    if (lib_mod.optimize == .ReleaseFast) {
        lib_mod.strip = true;
    }

    const lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "zivtc",
        .root_module = lib_mod,
    });

    lib.linkLibC();

    b.installArtifact(lib);
}
