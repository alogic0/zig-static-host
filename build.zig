const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const server_dep = b.dependency("zig_http_server", .{
        .target = target,
        .optimize = optimize,
    });

    const http_helpers = b.addModule("http_helpers", .{
        .root_source_file = b.path("src/http_helpers.zig"),
        .target = target,
        .optimize = optimize,
    });

    const spool = b.addModule("spool", .{
        .root_source_file = b.path("src/spool.zig"),
        .target = target,
        .optimize = optimize,
    });

    const static_host = b.addModule("static_host", .{
        .root_source_file = b.path("src/static_host.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "http_helpers", .module = http_helpers },
            .{ .name = "http_server", .module = server_dep.module("http_server") },
        },
    });

    const check_step = b.step("check", "Compile all public modules for the selected target");
    b.default_step = check_step;

    const test_step = b.step("test", "Run unit tests for http_helpers, spool, and static_host");

    const modules = .{
        .{ "http_helpers", http_helpers, false },
        .{ "spool", spool, true },
        .{ "static_host", static_host, true },
    };

    inline for (modules) |entry| {
        const name = entry[0];
        const mod = entry[1];
        const has_side_effects = entry[2];

        const obj = b.addObject(.{
            .name = name,
            .root_module = mod,
        });
        check_step.dependOn(&obj.step);

        const tests = b.addTest(.{
            .name = name,
            .root_module = mod,
        });
        const run_tests = b.addRunArtifact(tests);
        run_tests.has_side_effects = has_side_effects;
        test_step.dependOn(&run_tests.step);
    }
}
