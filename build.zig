const std = @import("std");
const lambda = @import("aws_lambda");

const tigerbeetle_c_import_name = "tigerbeetle_c";
const tigerbeetle_import_name = "tigerbeetle";

fn add_tigerbeetle_c_module(
    b: *std.Build,
    tigerbeetle_assets: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) *std.Build.Module {
    const translated_c = b.addTranslateC(.{
        .root_source_file = tigerbeetle_assets.path(b, "tb_client.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const module = translated_c.createModule();
    std.debug.assert(module.link_libc == true);
    module.addObjectFile(tigerbeetle_assets.path(b, tigerbeetle_archive_path(target.result)));
    return module;
}

fn add_tigerbeetle_module(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    tigerbeetle_c: *std.Build.Module,
) *std.Build.Module {
    return b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/tigerbeetle.zig"),
        // TigerBeetle completes packets from its native client thread.
        .single_threaded = false,
        .imports = &.{
            .{ .name = tigerbeetle_c_import_name, .module = tigerbeetle_c },
        },
    });
}

fn tigerbeetle_archive_path(target: std.Target) []const u8 {
    if (target.cpu.arch != .aarch64) {
        tigerbeetle_target_unsupported(target);
    }

    return switch (target.os.tag) {
        .macos => "lib/aarch64-macos/libtb_client.a",
        .linux => if (target.isGnuLibC())
            "lib/aarch64-linux-gnu.2.27/libtb_client.a"
        else
            tigerbeetle_target_unsupported(target),
        else => tigerbeetle_target_unsupported(target),
    };
}

fn tigerbeetle_target_unsupported(target: std.Target) noreturn {
    std.debug.panic(
        "unsupported TigerBeetle C target {s}-{s}-{s}; " ++
            "expected aarch64-macos or glibc aarch64-linux",
        .{ @tagName(target.cpu.arch), @tagName(target.os.tag), @tagName(target.abi) },
    );
}

fn resolve_tiger_beetle_processor_target(
    b: *std.Build,
    arch: lambda.Arch,
) std.Build.ResolvedTarget {
    if (arch != .arm) {
        std.debug.panic("the TigerBeetle processor requires -Darch=arm", .{});
    }
    return b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.neoverse_n1 },
        .cpu_features_add = std.Target.aarch64.featureSet(&.{.crypto}),
        .os_tag = .linux,
        .abi = .gnu,
        .glibc_version = .{ .major = 2, .minor = 34, .patch = 0 },
    });
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .safe,
    });
    // Set this before any dependency resolves, including source-path discovery.
    if (b.graph.release_mode == .any) {
        std.debug.assert(optimize == .safe);
        b.graph.release_mode = .safe;
    }
    const dependency_paths = b.addSystemCommand(&.{ "printf", "%s\t%s\n" });
    for (b.available_deps) |dependency| {
        dependency_paths.addArg(dependency[0]);
        dependency_paths.addDirectoryArg(b.dependency(dependency[0], .{}).path(""));
    }
    b.step("dependency-paths", "Print named source roots for resolved direct dependencies")
        .dependOn(&dependency_paths.step);

    const fmt_check = b.addFmt(.{
        .paths = &.{
            b.path("build.zig"),
            b.path("build.zig.zon"),
            b.path("src"),
            b.path("tests"),
        },
        .check = true,
    });
    b.step("fmt-check", "Check formatting of project Zig sources and tests")
        .dependOn(&fmt_check.step);

    const tigerbeetle_assets = b.dependency("tigerbeetle_client", .{})
        .path("assets");
    const lambda_arch = b.option(
        lambda.Arch,
        "arch",
        "Lambda CPU architecture (defaults to arm)",
    ) orelse .arm;
    const lambda_target = lambda.resolveTargetQuery(b, lambda_arch);
    const tiger_beetle_processor_target = resolve_tiger_beetle_processor_target(b, lambda_arch);
    const lambda_aws_sdk = b.dependency("aws_sdk", .{
        .target = lambda_target,
        .optimize = optimize,
    });
    const lambda_aws = lambda_aws_sdk.module("aws");
    const lambda_dynamodb = lambda_aws_sdk.module("dynamodb");
    const lambda_sqs = lambda_aws_sdk.module("sqs");
    const lambda_runtime = b.dependency("aws_lambda", .{
        .target = lambda_target,
    }).module("lambda");
    const lambda_paseto_implementation = b.dependency("zig_paseto", .{
        .target = lambda_target,
    }).module("zig-paseto");
    const opaque_json = b.createModule(.{ .root_source_file = b.path("src/opaque_json.zig") });
    const ulid = b.createModule(.{ .root_source_file = b.path("src/ulid.zig") });
    const lambda_paseto = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/paseto.zig"),
        .imports = &.{
            .{ .name = "zig-paseto", .module = lambda_paseto_implementation },
            .{ .name = "opaque_json", .module = opaque_json },
        },
    });
    const lambda_http = b.createModule(.{
        .target = lambda_target,
        .root_source_file = b.path("src/http.zig"),
    });
    const lambda_aws_http = b.createModule(.{
        .target = lambda_target,
        .root_source_file = b.path("src/aws_http.zig"),
        .imports = &.{
            .{ .name = "http", .module = lambda_http },
            .{ .name = "aws-lambda", .module = lambda_runtime },
        },
    });
    const bearer_auth = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/bearer_auth.zig"),
        .imports = &.{
            .{ .name = "http", .module = lambda_http },
            .{ .name = "paseto", .module = lambda_paseto },
        },
    });
    const lambda_operation = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/operation.zig"),
    });
    const lambda_processor_message = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/processor_message.zig"),
        .imports = &.{
            .{ .name = "operation", .module = lambda_operation },
            .{ .name = "ulid", .module = ulid },
            .{ .name = "opaque_json", .module = opaque_json },
        },
    });
    const lambda_operation_persistence = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/operation_persistence.zig"),
        .imports = &.{
            .{ .name = "aws", .module = lambda_aws },
            .{ .name = "dynamodb", .module = lambda_dynamodb },
            .{ .name = "operation", .module = lambda_operation },
            .{ .name = "ulid", .module = ulid },
        },
    });
    const lambda_sqs_queue = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/sqs_queue.zig"),
        .imports = &.{
            .{ .name = "processor_message", .module = lambda_processor_message },
            .{ .name = "aws-lambda", .module = lambda_runtime },
            .{ .name = "aws", .module = lambda_aws },
            .{ .name = "sqs", .module = lambda_sqs },
        },
    });
    const tiger_beetle_processor_aws_sdk = b.dependency("aws_sdk", .{
        .target = tiger_beetle_processor_target,
        .optimize = optimize,
    });
    const tiger_beetle_processor_aws = tiger_beetle_processor_aws_sdk.module("aws");
    const tiger_beetle_processor_sqs = tiger_beetle_processor_aws_sdk.module("sqs");
    const tiger_beetle_processor_runtime = b.dependency("aws_lambda", .{
        .target = tiger_beetle_processor_target,
    }).module("lambda");
    const tiger_beetle_processor_operation = b.createModule(.{
        .target = tiger_beetle_processor_target,
        .optimize = optimize,
        .root_source_file = b.path("src/operation.zig"),
    });
    const tiger_beetle_processor_message = b.createModule(.{
        .target = tiger_beetle_processor_target,
        .optimize = optimize,
        .root_source_file = b.path("src/processor_message.zig"),
        .imports = &.{
            .{ .name = "operation", .module = tiger_beetle_processor_operation },
            .{ .name = "ulid", .module = ulid },
            .{ .name = "opaque_json", .module = opaque_json },
        },
    });
    const tiger_beetle_processor_sqs_queue = b.createModule(.{
        .target = tiger_beetle_processor_target,
        .optimize = optimize,
        .root_source_file = b.path("src/sqs_queue.zig"),
        .imports = &.{
            .{ .name = "processor_message", .module = tiger_beetle_processor_message },
            .{ .name = "aws-lambda", .module = tiger_beetle_processor_runtime },
            .{ .name = "aws", .module = tiger_beetle_processor_aws },
            .{ .name = "sqs", .module = tiger_beetle_processor_sqs },
        },
    });
    const tigerbeetle_c_lambda = add_tigerbeetle_c_module(
        b,
        tigerbeetle_assets,
        tiger_beetle_processor_target,
        optimize,
    );
    const tigerbeetle_lambda = add_tigerbeetle_module(
        b,
        tiger_beetle_processor_target,
        optimize,
        tigerbeetle_c_lambda,
    );

    const intake_lambda_mod = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/intake_lambda.zig"),
        .strip = true,
        .single_threaded = true,
        .imports = &.{
            .{ .name = "http", .module = lambda_http },
            .{ .name = "aws_http", .module = lambda_aws_http },
            .{ .name = "aws", .module = lambda_aws },
            .{ .name = "aws-lambda", .module = lambda_runtime },
            .{ .name = "bearer_auth", .module = bearer_auth },
            .{ .name = "operation", .module = lambda_operation },
            .{ .name = "ulid", .module = ulid },
            .{ .name = "processor_message", .module = lambda_processor_message },
            .{ .name = "operation_persistence", .module = lambda_operation_persistence },
            .{ .name = "sqs_queue", .module = lambda_sqs_queue },
        },
    });

    const intake_lambda_exe = b.addExecutable(.{
        .name = "intake-bootstrap",
        .root_module = intake_lambda_mod,
    });
    const install_intake_lambda = b.addInstallArtifact(intake_lambda_exe, .{
        .dest_dir = .{ .override = .{ .custom = "bin/intake" } },
        .dest_sub_path = "bootstrap",
    });
    b.getInstallStep().dependOn(&install_intake_lambda.step);

    const query_lambda_mod = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/query_lambda.zig"),
        .strip = true,
        .single_threaded = true,
        .imports = &.{
            .{ .name = "http", .module = lambda_http },
            .{ .name = "aws_http", .module = lambda_aws_http },
            .{ .name = "aws", .module = lambda_aws },
            .{ .name = "aws-lambda", .module = lambda_runtime },
            .{ .name = "bearer_auth", .module = bearer_auth },
            .{ .name = "operation", .module = lambda_operation },
            .{ .name = "operation_persistence", .module = lambda_operation_persistence },
        },
    });
    const query_lambda_exe = b.addExecutable(.{
        .name = "query-bootstrap",
        .root_module = query_lambda_mod,
    });
    const install_query_lambda = b.addInstallArtifact(query_lambda_exe, .{
        .dest_dir = .{ .override = .{ .custom = "bin/query" } },
        .dest_sub_path = "bootstrap",
    });
    b.getInstallStep().dependOn(&install_query_lambda.step);

    const lambda_github_identity = b.createModule(.{
        .target = lambda_target,
        .root_source_file = b.path("src/github_identity.zig"),
        .imports = &.{.{ .name = "http", .module = lambda_http }},
    });
    const lambda_pending_sign_in = b.createModule(.{
        .target = lambda_target,
        .root_source_file = b.path("src/pending_sign_in.zig"),
        .imports = &.{
            .{ .name = "aws", .module = lambda_aws },
            .{ .name = "dynamodb", .module = lambda_dynamodb },
            .{ .name = "github_identity", .module = lambda_github_identity },
        },
    });
    const authentication_lambda_mod = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/authentication_lambda.zig"),
        .strip = true,
        // A cancellable worker bounds sign-in requests before the invocation deadline.
        .single_threaded = false,
        .imports = &.{
            .{ .name = "http", .module = lambda_http },
            .{ .name = "aws_http", .module = lambda_aws_http },
            .{ .name = "aws-lambda", .module = lambda_runtime },
            .{ .name = "bearer_auth", .module = bearer_auth },
            .{ .name = "paseto", .module = lambda_paseto },
            .{ .name = "aws", .module = lambda_aws },
            .{ .name = "secretsmanager", .module = lambda_aws_sdk.module("secretsmanager") },
            .{ .name = "github_identity", .module = lambda_github_identity },
            .{ .name = "pending_sign_in", .module = lambda_pending_sign_in },
        },
    });
    const authentication_lambda_exe = b.addExecutable(.{
        .name = "authentication-bootstrap",
        .root_module = authentication_lambda_mod,
    });
    const install_authentication_lambda = b.addInstallArtifact(authentication_lambda_exe, .{
        .dest_dir = .{ .override = .{ .custom = "bin/authentication" } },
        .dest_sub_path = "bootstrap",
    });
    b.getInstallStep().dependOn(&install_authentication_lambda.step);

    const tiger_beetle_completion_processor_mod = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/tiger_beetle_completion_processor.zig"),
        .strip = true,
        .single_threaded = true,
        .imports = &.{
            .{ .name = "aws", .module = lambda_aws },
            .{ .name = "aws-lambda", .module = lambda_runtime },
            .{ .name = "processor_message", .module = lambda_processor_message },
            .{ .name = "operation", .module = lambda_operation },
            .{ .name = "operation_persistence", .module = lambda_operation_persistence },
            .{ .name = "sqs_queue", .module = lambda_sqs_queue },
        },
    });
    const tiger_beetle_completion_processor_exe = b.addExecutable(.{
        .name = "tiger-beetle-completion-processor-bootstrap",
        .root_module = tiger_beetle_completion_processor_mod,
    });
    const install_tiger_beetle_completion_processor = b.addInstallArtifact(tiger_beetle_completion_processor_exe, .{
        .dest_dir = .{ .override = .{ .custom = "bin/tiger_beetle_completion_processor" } },
        .dest_sub_path = "bootstrap",
    });
    b.getInstallStep().dependOn(&install_tiger_beetle_completion_processor.step);

    const lambda_seat = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/seat_reservation.zig"),
        .imports = &.{
            .{ .name = "operation", .module = lambda_operation },
            .{ .name = "processor_message", .module = lambda_processor_message },
        },
    });
    const lambda_seat_persistence = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/seat_reservation_persistence.zig"),
        .imports = &.{
            .{ .name = "aws", .module = lambda_aws },
            .{ .name = "dynamodb", .module = lambda_dynamodb },
            .{ .name = "operation", .module = lambda_operation },
            .{ .name = "operation_persistence", .module = lambda_operation_persistence },
            .{ .name = "seat_reservation", .module = lambda_seat },
        },
    });
    const lambda_ledger_counter = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/ledger_counter.zig"),
        .imports = &.{
            .{ .name = "aws", .module = lambda_aws },
            .{ .name = "dynamodb", .module = lambda_dynamodb },
        },
    });
    const lambda_seat_submission = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .strip = true,
        .single_threaded = true,
        .root_source_file = b.path("src/seat_reservation_processor.zig"),
        .imports = &.{
            .{ .name = "aws", .module = lambda_aws },
            .{ .name = "dynamodb", .module = lambda_dynamodb },
            .{ .name = "aws-lambda", .module = lambda_runtime },
            .{ .name = "operation", .module = lambda_operation },
            .{ .name = "ulid", .module = ulid },
            .{ .name = "processor_message", .module = lambda_processor_message },
            .{ .name = "seat_reservation", .module = lambda_seat },
            .{ .name = "seat_reservation_persistence", .module = lambda_seat_persistence },
            .{ .name = "ledger_counter", .module = lambda_ledger_counter },
            .{ .name = "sqs_queue", .module = lambda_sqs_queue },
        },
    });
    const lambda_seat_completion = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .strip = true,
        .single_threaded = true,
        .root_source_file = b.path("src/seat_reservation_completion_processor.zig"),
        .imports = &.{
            .{ .name = "aws", .module = lambda_aws },
            .{ .name = "dynamodb", .module = lambda_dynamodb },
            .{ .name = "aws-lambda", .module = lambda_runtime },
            .{ .name = "operation", .module = lambda_operation },
            .{ .name = "operation_persistence", .module = lambda_operation_persistence },
            .{ .name = "processor_message", .module = lambda_processor_message },
            .{ .name = "seat_reservation", .module = lambda_seat },
            .{ .name = "seat_reservation_persistence", .module = lambda_seat_persistence },
            .{ .name = "seat_reservation_processor", .module = lambda_seat_submission },
            .{ .name = "sqs_queue", .module = lambda_sqs_queue },
        },
    });
    const seat_submission_lambda = b.addExecutable(.{
        .name = "seat-reservation-processor-bootstrap",
        .root_module = lambda_seat_submission,
    });
    const seat_completion_lambda = b.addExecutable(.{
        .name = "seat-reservation-completion-processor-bootstrap",
        .root_module = lambda_seat_completion,
    });
    const install_seat_submission = b.addInstallArtifact(seat_submission_lambda, .{
        .dest_dir = .{ .override = .{ .custom = "bin/seat_reservation_processor" } },
        .dest_sub_path = "bootstrap",
    });
    const install_seat_completion = b.addInstallArtifact(seat_completion_lambda, .{
        .dest_dir = .{ .override = .{ .custom = "bin/seat_reservation_completion_processor" } },
        .dest_sub_path = "bootstrap",
    });
    b.getInstallStep().dependOn(&install_seat_submission.step);
    b.getInstallStep().dependOn(&install_seat_completion.step);

    const tiger_beetle_processor_mod = b.createModule(.{
        .target = tiger_beetle_processor_target,
        .optimize = optimize,
        .root_source_file = b.path("src/tiger_beetle_processor.zig"),
        .strip = true,
        // TigerBeetle completes requests from its native client thread.
        .single_threaded = false,
        .imports = &.{
            .{ .name = "aws", .module = tiger_beetle_processor_aws },
            .{ .name = "aws-lambda", .module = tiger_beetle_processor_runtime },
            .{ .name = "processor_message", .module = tiger_beetle_processor_message },
            .{ .name = "operation", .module = tiger_beetle_processor_operation },
            .{ .name = "sqs_queue", .module = tiger_beetle_processor_sqs_queue },
            .{ .name = tigerbeetle_import_name, .module = tigerbeetle_lambda },
        },
    });
    const tiger_beetle_processor_exe = b.addExecutable(.{
        .name = "tiger-beetle-processor-bootstrap",
        .root_module = tiger_beetle_processor_mod,
        // Temporary workaround for the Zig stdlib hostname-connect stall.
        .zig_lib_dir = .{ .cwd_relative = "../zig/lib" },
    });
    const install_tiger_beetle_processor = b.addInstallArtifact(tiger_beetle_processor_exe, .{
        .dest_dir = .{ .override = .{ .custom = "bin/tiger_beetle_processor" } },
        .dest_sub_path = "bootstrap",
    });
    b.getInstallStep().dependOn(&install_tiger_beetle_processor.step);

    const package = b.step("package", "Install executables and package all seven Lambda archives");
    package.dependOn(b.getInstallStep());
    const lambda_packages = .{
        .{ intake_lambda_exe, "intake-lambda.zip" },
        .{ query_lambda_exe, "query-lambda.zip" },
        .{ authentication_lambda_exe, "authentication-lambda.zip" },
        .{ tiger_beetle_processor_exe, "tiger-beetle-processor.zip" },
        .{ tiger_beetle_completion_processor_exe, "tiger-beetle-completion-processor.zip" },
        .{ seat_submission_lambda, "seat-reservation-processor.zip" },
        .{ seat_completion_lambda, "seat-reservation-completion-processor.zip" },
    };
    inline for (lambda_packages) |entry| {
        const archive = lambda.addPackageStep(b, entry[0]);
        const install_archive = b.addInstallFile(archive, "packages/" ++ entry[1]);
        package.dependOn(&install_archive.step);
    }

    const host_aws_sdk = b.dependency("aws_sdk", .{
        .target = b.graph.host,
        .optimize = optimize,
    });
    const host_aws = host_aws_sdk.module("aws");
    const host_dynamodb = host_aws_sdk.module("dynamodb");
    const host_sqs = host_aws_sdk.module("sqs");
    const tigerbeetle_c_host = add_tigerbeetle_c_module(
        b,
        tigerbeetle_assets,
        b.graph.host,
        .debug,
    );
    const tigerbeetle_host = add_tigerbeetle_module(
        b,
        b.graph.host,
        .debug,
        tigerbeetle_c_host,
    );
    const host_operation = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/operation.zig"),
    });
    const host_processor_message = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/processor_message.zig"),
        .imports = &.{
            .{ .name = "operation", .module = host_operation },
            .{ .name = "ulid", .module = ulid },
            .{ .name = "opaque_json", .module = opaque_json },
        },
    });
    const host_seat_reservation = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/seat_reservation.zig"),
        .imports = &.{
            .{ .name = "operation", .module = host_operation },
            .{ .name = "processor_message", .module = host_processor_message },
        },
    });
    const seat_reservation_tests = b.addTest(.{ .root_module = host_seat_reservation });
    const run_seat_reservation_tests = b.addRunArtifact(seat_reservation_tests);
    b.step("test-seat-reservation", "Run pure Seat Reservation contract tests")
        .dependOn(&run_seat_reservation_tests.step);
    const host_seat_persistence = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/seat_reservation_persistence.zig"),
        .imports = &.{
            .{ .name = "aws", .module = host_aws },
            .{ .name = "dynamodb", .module = host_dynamodb },
            .{ .name = "seat_reservation", .module = host_seat_reservation },
        },
    });
    const seat_persistence_tests = b.addTest(.{ .root_module = host_seat_persistence });
    const run_seat_persistence_tests = b.addRunArtifact(seat_persistence_tests);
    b.step("test-seat-persistence", "Run Seat Event persistence tests")
        .dependOn(&run_seat_persistence_tests.step);
    const events_cli_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/seat_events_cli.zig"),
        .imports = &.{
            .{ .name = "aws", .module = host_aws },
            .{ .name = "seat_reservation", .module = host_seat_reservation },
            .{ .name = "seat_reservation_persistence", .module = host_seat_persistence },
        },
    });
    const events_exe = b.addExecutable(.{ .name = "events", .root_module = events_cli_mod });
    const install_events = b.addInstallArtifact(events_exe, .{});
    b.getInstallStep().dependOn(&install_events.step);
    b.step("build-events", "Build the host Events utility").dependOn(&install_events.step);
    const events_cli_tests = b.addTest(.{ .root_module = events_cli_mod });
    const run_events_cli_tests = b.addRunArtifact(events_cli_tests);
    b.step("test-events-cli", "Run Events utility tests").dependOn(&run_events_cli_tests.step);
    const host_ledger_counter = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/ledger_counter.zig"),
        .imports = &.{
            .{ .name = "aws", .module = host_aws },
            .{ .name = "dynamodb", .module = host_dynamodb },
        },
    });
    const ledger_counter_tests = b.addTest(.{ .root_module = host_ledger_counter });
    const run_ledger_counter_tests = b.addRunArtifact(ledger_counter_tests);
    b.step("test-ledger-counter", "Run global ledger counter tests")
        .dependOn(&run_ledger_counter_tests.step);
    const ledger_counter_cli_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/ledger_counter_cli.zig"),
        .imports = &.{
            .{ .name = "aws", .module = host_aws },
            .{ .name = "ledger_counter", .module = host_ledger_counter },
        },
    });
    const ledger_counter_exe = b.addExecutable(.{
        .name = "ledger-counter",
        .root_module = ledger_counter_cli_mod,
    });
    const install_ledger_counter = b.addInstallArtifact(ledger_counter_exe, .{});
    b.getInstallStep().dependOn(&install_ledger_counter.step);
    b.step("build-ledger-counter", "Build the host global ledger counter utility")
        .dependOn(&install_ledger_counter.step);
    const ledger_counter_cli_tests = b.addTest(.{ .root_module = ledger_counter_cli_mod });
    const run_ledger_counter_cli_tests = b.addRunArtifact(ledger_counter_cli_tests);
    b.step("test-ledger-counter-cli", "Run ledger counter utility tests")
        .dependOn(&run_ledger_counter_cli_tests.step);
    const host_operation_persistence = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/operation_persistence.zig"),
        .imports = &.{
            .{ .name = "aws", .module = host_aws },
            .{ .name = "dynamodb", .module = host_dynamodb },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "ulid", .module = ulid },
        },
    });
    host_seat_persistence.addImport("operation", host_operation);
    host_seat_persistence.addImport("operation_persistence", host_operation_persistence);
    const test_runtime = b.dependency("aws_lambda", .{
        .target = b.graph.host,
    }).module("lambda");
    const host_sqs_queue = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/sqs_queue.zig"),
        .imports = &.{
            .{ .name = "processor_message", .module = host_processor_message },
            .{ .name = "aws-lambda", .module = test_runtime },
            .{ .name = "aws", .module = host_aws },
            .{ .name = "sqs", .module = host_sqs },
        },
    });
    const host_paseto_implementation = b.dependency("zig_paseto", .{
        .target = b.graph.host,
    }).module("zig-paseto");
    const host_paseto = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/paseto.zig"),
        .imports = &.{
            .{ .name = "zig-paseto", .module = host_paseto_implementation },
            .{ .name = "opaque_json", .module = opaque_json },
        },
    });
    const host_http = b.createModule(.{
        .target = b.graph.host,
        .root_source_file = b.path("src/http.zig"),
    });
    const host_aws_http = b.createModule(.{
        .target = b.graph.host,
        .root_source_file = b.path("src/aws_http.zig"),
        .imports = &.{
            .{ .name = "http", .module = host_http },
            .{ .name = "aws-lambda", .module = test_runtime },
        },
    });
    const host_bearer_auth = b.createModule(.{
        .target = b.graph.host,
        .optimize = .debug,
        .root_source_file = b.path("src/bearer_auth.zig"),
        .imports = &.{
            .{ .name = "http", .module = host_http },
            .{ .name = "paseto", .module = host_paseto },
        },
    });
    const cli_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/paseto_cli.zig"),
        .imports = &.{
            .{ .name = "paseto", .module = host_paseto },
        },
    });
    const cli_exe = b.addExecutable(.{
        .name = "paseto",
        .root_module = cli_mod,
    });

    const install_paseto = b.addInstallArtifact(cli_exe, .{});
    b.getInstallStep().dependOn(&install_paseto.step);
    b.step("build-paseto", "Build the host PASETO utility").dependOn(&install_paseto.step);

    const persistence_cli_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/persistence_cli.zig"),
        .imports = &.{
            .{ .name = "aws", .module = host_aws },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "ulid", .module = ulid },
            .{ .name = "operation_persistence", .module = host_operation_persistence },
        },
    });
    const persistence_cli_exe = b.addExecutable(.{
        .name = "dynamodb",
        .root_module = persistence_cli_mod,
    });

    b.installArtifact(persistence_cli_exe);

    const queue_cli_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/queue_cli.zig"),
        .imports = &.{
            .{ .name = "aws", .module = host_aws },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "processor_message", .module = host_processor_message },
            .{ .name = "sqs_queue", .module = host_sqs_queue },
        },
    });
    const queue_cli_exe = b.addExecutable(.{
        .name = "sqs",
        .root_module = queue_cli_mod,
    });

    b.installArtifact(queue_cli_exe);

    const http_test_support = b.createModule(.{
        .target = b.graph.host,
        .root_source_file = b.path("src/http_test_support.zig"),
        .imports = &.{.{ .name = "http", .module = host_http }},
    });
    host_aws_http.addImport("http_test_support", http_test_support);
    const aws_http_tests = b.addTest(.{ .root_module = host_aws_http });
    const run_aws_http_tests = b.addRunArtifact(aws_http_tests);

    const host_github_identity = b.createModule(.{
        .target = b.graph.host,
        .root_source_file = b.path("src/github_identity.zig"),
        .imports = &.{.{ .name = "http", .module = host_http }},
    });
    const host_pending_sign_in = b.createModule(.{
        .target = b.graph.host,
        .root_source_file = b.path("src/pending_sign_in.zig"),
        .imports = &.{
            .{ .name = "aws", .module = host_aws },
            .{ .name = "dynamodb", .module = host_dynamodb },
            .{ .name = "github_identity", .module = host_github_identity },
        },
    });
    const authentication_test_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .debug,
        .root_source_file = b.path("src/authentication_lambda.zig"),
        .imports = &.{
            .{ .name = "http", .module = host_http },
            .{ .name = "aws_http", .module = host_aws_http },
            .{ .name = "aws-lambda", .module = test_runtime },
            .{ .name = "bearer_auth", .module = host_bearer_auth },
            .{ .name = "paseto", .module = host_paseto },
            .{ .name = "aws", .module = host_aws },
            .{ .name = "secretsmanager", .module = host_aws_sdk.module("secretsmanager") },
            .{ .name = "github_identity", .module = host_github_identity },
            .{ .name = "pending_sign_in", .module = host_pending_sign_in },
        },
    });
    const authentication_tests = b.addTest(.{ .root_module = authentication_test_mod });
    const run_authentication_tests = b.addRunArtifact(authentication_tests);
    const lambda_test_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .debug,
        .root_source_file = b.path("src/intake_lambda.zig"),
        .imports = &.{
            .{ .name = "http_test_support", .module = http_test_support },
            .{ .name = "http", .module = host_http },
            .{ .name = "aws_http", .module = host_aws_http },
            .{ .name = "aws", .module = host_aws },
            .{ .name = "aws-lambda", .module = test_runtime },
            .{ .name = "bearer_auth", .module = host_bearer_auth },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "ulid", .module = ulid },
            .{ .name = "processor_message", .module = host_processor_message },
            .{ .name = "operation_persistence", .module = host_operation_persistence },
            .{ .name = "sqs_queue", .module = host_sqs_queue },
        },
    });
    const lambda_tests = b.addTest(.{
        .root_module = lambda_test_mod,
    });
    const run_lambda_tests = b.addRunArtifact(lambda_tests);
    b.step("test-intake", "Run intake tests").dependOn(&run_lambda_tests.step);

    const query_test_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .debug,
        .root_source_file = b.path("src/query_lambda.zig"),
        .imports = &.{
            .{ .name = "http_test_support", .module = http_test_support },
            .{ .name = "http", .module = host_http },
            .{ .name = "aws_http", .module = host_aws_http },
            .{ .name = "aws", .module = host_aws },
            .{ .name = "aws-lambda", .module = test_runtime },
            .{ .name = "bearer_auth", .module = host_bearer_auth },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "operation_persistence", .module = host_operation_persistence },
        },
    });
    const query_tests = b.addTest(.{
        .root_module = query_test_mod,
    });
    const run_query_tests = b.addRunArtifact(query_tests);

    const tiger_beetle_completion_processor_test_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .safe,
        .root_source_file = b.path("src/tiger_beetle_completion_processor.zig"),
        .single_threaded = true,
        .imports = &.{
            .{ .name = "aws", .module = host_aws },
            .{ .name = "aws-lambda", .module = test_runtime },
            .{ .name = "processor_message", .module = host_processor_message },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "operation_persistence", .module = host_operation_persistence },
            .{ .name = "sqs_queue", .module = host_sqs_queue },
        },
    });
    const tiger_beetle_completion_processor_tests = b.addTest(.{
        .root_module = tiger_beetle_completion_processor_test_mod,
    });
    const run_tiger_beetle_completion_processor_tests = b.addRunArtifact(tiger_beetle_completion_processor_tests);
    b.step("test-tigerbeetle-completion-processor", "Run tigerbeetle-completion-processor tests").dependOn(&run_tiger_beetle_completion_processor_tests.step);

    const tiger_beetle_processor_test_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .safe,
        .root_source_file = b.path("src/tiger_beetle_processor.zig"),
        .single_threaded = false,
        .imports = &.{
            .{ .name = "aws", .module = host_aws },
            .{ .name = "aws-lambda", .module = test_runtime },
            .{ .name = "processor_message", .module = host_processor_message },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "sqs_queue", .module = host_sqs_queue },
            .{ .name = tigerbeetle_import_name, .module = tigerbeetle_host },
            .{ .name = "tiger_beetle_completion_processor", .module = tiger_beetle_completion_processor_test_mod },
            .{ .name = "operation_persistence", .module = host_operation_persistence },
            .{ .name = "query_lambda", .module = query_test_mod },
            .{ .name = "intake_lambda", .module = lambda_test_mod },
            .{ .name = "sqs", .module = host_sqs },
        },
    });
    const tiger_beetle_processor_tests = b.addTest(.{
        .root_module = tiger_beetle_processor_test_mod,
    });
    const run_tiger_beetle_processor_tests = b.addRunArtifact(tiger_beetle_processor_tests);
    b.step("test-tigerbeetle-processor", "Run processor parsing and invocation tests").dependOn(&run_tiger_beetle_processor_tests.step);

    const seat_submission_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .debug,
        .single_threaded = true,
        .root_source_file = b.path("src/seat_reservation_processor.zig"),
        .imports = &.{
            .{ .name = "aws", .module = host_aws },
            .{ .name = "dynamodb", .module = host_dynamodb },
            .{ .name = "aws-lambda", .module = test_runtime },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "ulid", .module = ulid },
            .{ .name = "processor_message", .module = host_processor_message },
            .{ .name = "seat_reservation", .module = host_seat_reservation },
            .{ .name = "seat_reservation_persistence", .module = host_seat_persistence },
            .{ .name = "ledger_counter", .module = host_ledger_counter },
            .{ .name = "sqs_queue", .module = host_sqs_queue },
        },
    });
    const seat_completion_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .debug,
        .single_threaded = true,
        .root_source_file = b.path("src/seat_reservation_completion_processor.zig"),
        .imports = &.{
            .{ .name = "aws", .module = host_aws },
            .{ .name = "dynamodb", .module = host_dynamodb },
            .{ .name = "aws-lambda", .module = test_runtime },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "operation_persistence", .module = host_operation_persistence },
            .{ .name = "processor_message", .module = host_processor_message },
            .{ .name = "seat_reservation", .module = host_seat_reservation },
            .{ .name = "seat_reservation_persistence", .module = host_seat_persistence },
            .{ .name = "seat_reservation_processor", .module = seat_submission_mod },
            .{ .name = "sqs_queue", .module = host_sqs_queue },
        },
    });
    const seat_submission_exe = b.addExecutable(.{
        .name = "seat-reservation-processor",
        .root_module = seat_submission_mod,
    });
    const seat_completion_exe = b.addExecutable(.{
        .name = "seat-reservation-completion-processor",
        .root_module = seat_completion_mod,
    });
    const seat_processors_build = b.step("build-seat-processors", "Compile host seat invocation adapters");
    seat_processors_build.dependOn(&seat_submission_exe.step);
    seat_processors_build.dependOn(&seat_completion_exe.step);
    const seat_submission_tests = b.addTest(.{ .root_module = seat_submission_mod });
    const run_seat_submission_tests = b.addRunArtifact(seat_submission_tests);
    const seat_processor_tests = b.addTest(.{ .root_module = seat_completion_mod });
    const run_seat_processor_tests = b.addRunArtifact(seat_processor_tests);
    const seat_processors_test = b.step("test-seat-processors", "Run seat submission and completion tests");
    seat_processors_test.dependOn(&run_seat_submission_tests.step);
    seat_processors_test.dependOn(&run_seat_processor_tests.step);

    const bearer_auth_tests = b.addTest(.{
        .root_module = host_bearer_auth,
    });
    const run_bearer_auth_tests = b.addRunArtifact(bearer_auth_tests);

    const operation_tests = b.addTest(.{
        .root_module = host_operation,
    });
    const run_operation_tests = b.addRunArtifact(operation_tests);

    const ulid_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .target = b.graph.host,
            .optimize = optimize,
            .root_source_file = ulid.root_source_file,
        }),
    });
    const run_ulid_tests = b.addRunArtifact(ulid_tests);

    const processor_message_tests = b.addTest(.{
        .root_module = host_processor_message,
    });
    const run_processor_message_tests = b.addRunArtifact(processor_message_tests);
    b.step("test-processor-message", "Run processor-message tests").dependOn(&run_processor_message_tests.step);

    const operation_persistence_tests = b.addTest(.{
        .root_module = host_operation_persistence,
    });
    const run_operation_persistence_tests = b.addRunArtifact(operation_persistence_tests);

    const sqs_queue_tests = b.addTest(.{
        .root_module = host_sqs_queue,
    });
    const run_sqs_queue_tests = b.addRunArtifact(sqs_queue_tests);
    const test_sqs = b.step("test-sqs", "Run SQS adapter and delivery invariant tests");
    test_sqs.dependOn(&run_sqs_queue_tests.step);
    // Run each assertion in isolation so a bad delivery cannot terminate the test runner.
    const delivery_probe = b.addExecutable(.{
        .name = "sqs-delivery-assert",
        .root_module = b.createModule(.{
            .target = b.graph.host,
            .optimize = .Debug,
            .root_source_file = b.path("tests/sqs_delivery_assert.zig"),
            .imports = &.{.{ .name = "sqs_queue", .module = host_sqs_queue }},
        }),
    });
    const deferred = comptime prefix: {
        var records: []const u8 = "{\"Records\":[";
        for (0..20) |index| {
            records = records ++ std.fmt.comptimePrint("{{\"messageId\":\"{d}\"}},", .{index});
        }
        break :prefix records;
    };
    for ([_][]const u8{
        "{}",
        "{\"Records\":[]}",
        "{\"Records\":[{}]}",
        "{\"Records\":[{\"messageId\":\"\"}]}",
        deferred ++ "{}]}",
        deferred ++ "{\"messageId\":\"\"}]}",
    }) |input| {
        const probe = b.addRunArtifact(delivery_probe);
        probe.addArg(input);
        probe.expectStdErrMatch("reached unreachable code");
        probe.addCheck(.{ .expect_term = .{ .signal = .ABRT } });
        test_sqs.dependOn(&probe.step);
    }

    const paseto_test_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .debug,
        .root_source_file = b.path("src/paseto.zig"),
        .imports = &.{
            .{ .name = "zig-paseto", .module = host_paseto_implementation },
            .{ .name = "opaque_json", .module = opaque_json },
        },
    });
    const paseto_tests = b.addTest(.{
        .root_module = paseto_test_mod,
    });
    const run_paseto_tests = b.addRunArtifact(paseto_tests);

    const cli_test_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .debug,
        .root_source_file = b.path("src/paseto_cli.zig"),
        .imports = &.{
            .{ .name = "paseto", .module = paseto_test_mod },
        },
    });
    const cli_tests = b.addTest(.{
        .root_module = cli_test_mod,
    });
    const run_cli_tests = b.addRunArtifact(cli_tests);
    const cli_test_step = b.step("test-paseto-cli", "Compile the host PASETO CLI and run its tests");
    cli_test_step.dependOn(&cli_exe.step);
    cli_test_step.dependOn(&run_cli_tests.step);

    const persistence_cli_tests = b.addTest(.{
        .root_module = persistence_cli_mod,
    });
    const run_persistence_cli_tests = b.addRunArtifact(persistence_cli_tests);

    const queue_cli_tests = b.addTest(.{
        .root_module = queue_cli_mod,
    });
    const run_queue_cli_tests = b.addRunArtifact(queue_cli_tests);
    b.step("test-queue-cli", "Run queue-cli tests").dependOn(&run_queue_cli_tests.step);

    const tigerbeetle_c_abi_host_test_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .debug,
        .root_source_file = b.path("tests/tigerbeetle_c_abi.zig"),
        .imports = &.{
            .{ .name = tigerbeetle_c_import_name, .module = tigerbeetle_c_host },
        },
    });
    const tigerbeetle_c_abi_host_test = b.addTest(.{
        .root_module = tigerbeetle_c_abi_host_test_mod,
    });
    const run_tigerbeetle_c_abi_host_test = b.addRunArtifact(
        tigerbeetle_c_abi_host_test,
    );
    const tigerbeetle_c_abi_host_step = b.step(
        "test-tigerbeetle-c-abi",
        "Run the native TigerBeetle C ABI smoke test",
    );
    tigerbeetle_c_abi_host_step.dependOn(&run_tigerbeetle_c_abi_host_test.step);

    const tigerbeetle_tests = b.addTest(.{
        .name = tigerbeetle_import_name,
        .root_module = tigerbeetle_host,
    });
    const run_tigerbeetle_tests = b.addRunArtifact(tigerbeetle_tests);
    const tigerbeetle_test_step = b.step(
        "test-tigerbeetle-wrapper",
        "Run the offline TigerBeetle Zig wrapper tests",
    );
    tigerbeetle_test_step.dependOn(&run_tigerbeetle_tests.step);

    const tigerbeetle_integration_test_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .debug,
        .root_source_file = b.path("tests/tigerbeetle_integration.zig"),
        .imports = &.{
            .{ .name = tigerbeetle_import_name, .module = tigerbeetle_host },
            .{ .name = tigerbeetle_c_import_name, .module = tigerbeetle_c_host },
            .{ .name = "seat_reservation", .module = host_seat_reservation },
            .{ .name = "processor_message", .module = host_processor_message },
            .{ .name = "tiger_beetle_processor", .module = tiger_beetle_processor_test_mod },
        },
    });
    const tigerbeetle_integration_tests = b.addTest(.{
        .name = "tigerbeetle-integration",
        .root_module = tigerbeetle_integration_test_mod,
    });
    const run_tigerbeetle_integration_tests = b.addRunArtifact(
        tigerbeetle_integration_tests,
    );
    // Always run against the live replica; its state is outside the build cache.
    run_tigerbeetle_integration_tests.has_side_effects = true;
    const tigerbeetle_integration_test_step = b.step(
        "test-tigerbeetle",
        "Run live TigerBeetle integration tests against TIGERBEETLE_ADDRESSES or 127.0.0.1:3000",
    );
    tigerbeetle_integration_test_step.dependOn(
        &run_tigerbeetle_integration_tests.step,
    );

    const tigerbeetle_linux_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
        .abi = .gnu,
        .glibc_version = .{ .major = 2, .minor = 27, .patch = 0 },
    });
    const tigerbeetle_c_linux = add_tigerbeetle_c_module(
        b,
        tigerbeetle_assets,
        tigerbeetle_linux_target,
        .debug,
    );
    const tigerbeetle_c_abi_linux_test_mod = b.createModule(.{
        .target = tigerbeetle_linux_target,
        .optimize = .debug,
        .root_source_file = b.path("tests/tigerbeetle_c_abi.zig"),
        .imports = &.{
            .{ .name = tigerbeetle_c_import_name, .module = tigerbeetle_c_linux },
        },
    });
    const tigerbeetle_c_abi_linux_test = b.addTest(.{
        .root_module = tigerbeetle_c_abi_linux_test_mod,
    });
    const tigerbeetle_c_abi_linux_output = b.addWriteFiles();
    _ = tigerbeetle_c_abi_linux_output.addCopyFile(
        tigerbeetle_c_abi_linux_test.getEmittedBin(),
        "tigerbeetle-c-abi-linux",
    );
    const tigerbeetle_c_abi_linux_step = b.step(
        "test-tigerbeetle-c-abi-linux",
        "Compile the TigerBeetle C ABI smoke test for glibc ARM64 Linux",
    );
    tigerbeetle_c_abi_linux_step.dependOn(&tigerbeetle_c_abi_linux_output.step);

    const tigerbeetle_linux = add_tigerbeetle_module(
        b,
        tigerbeetle_linux_target,
        .debug,
        tigerbeetle_c_linux,
    );
    const tigerbeetle_linux_test = b.addTest(.{
        .name = tigerbeetle_import_name,
        .root_module = tigerbeetle_linux,
    });
    const tigerbeetle_linux_output = b.addWriteFiles();
    _ = tigerbeetle_linux_output.addCopyFile(
        tigerbeetle_linux_test.getEmittedBin(),
        "tigerbeetle-wrapper-linux",
    );
    const tigerbeetle_linux_step = b.step(
        "test-tigerbeetle-wrapper-linux",
        "Compile the TigerBeetle Zig wrapper tests for glibc ARM64 Linux",
    );
    tigerbeetle_linux_step.dependOn(&tigerbeetle_linux_output.step);

    const lambda_outcome_log = b.createModule(.{
        .target = lambda_target,
        .optimize = optimize,
        .root_source_file = b.path("src/outcome_log.zig"),
        .imports = &.{.{ .name = "aws", .module = lambda_aws }},
    });
    for ([_]*std.Build.Module{
        lambda_ledger_counter,
        lambda_operation_persistence,
        lambda_sqs_queue,
        intake_lambda_mod,
        query_lambda_mod,
        authentication_lambda_mod,
        tiger_beetle_completion_processor_mod,
        lambda_seat_submission,
        lambda_seat_completion,
    }) |module| {
        module.addImport("outcome_log", lambda_outcome_log);
    }
    const lambda_seat_metrics = seat_metrics_module(b, lambda_target, optimize, lambda_outcome_log);
    intake_lambda_mod.addImport("operation_observability", lambda_seat_metrics);
    tiger_beetle_completion_processor_mod.addImport("operation_observability", lambda_seat_metrics);
    lambda_seat_submission.addImport("seat_metrics", lambda_seat_metrics);
    lambda_seat_completion.addImport("seat_metrics", lambda_seat_metrics);
    const native_outcome_log = b.createModule(.{
        .target = tiger_beetle_processor_target,
        .optimize = optimize,
        .root_source_file = b.path("src/outcome_log.zig"),
        .imports = &.{.{ .name = "aws", .module = tiger_beetle_processor_aws }},
    });
    for ([_]*std.Build.Module{
        tiger_beetle_processor_sqs_queue,
        tiger_beetle_processor_mod,
    }) |module| {
        module.addImport("outcome_log", native_outcome_log);
    }
    const native_seat_metrics = seat_metrics_module(
        b,
        tiger_beetle_processor_target,
        optimize,
        native_outcome_log,
    );
    tiger_beetle_processor_mod.addImport("operation_observability", native_seat_metrics);
    const host_outcome_log = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .root_source_file = b.path("src/outcome_log.zig"),
        .imports = &.{.{ .name = "aws", .module = host_aws }},
    });
    for ([_]*std.Build.Module{
        host_ledger_counter,
        host_operation_persistence,
        host_sqs_queue,
        lambda_test_mod,
        query_test_mod,
        authentication_test_mod,
        tiger_beetle_completion_processor_test_mod,
        tiger_beetle_processor_test_mod,
        seat_submission_mod,
        seat_completion_mod,
    }) |module| {
        module.addImport("outcome_log", host_outcome_log);
    }
    const host_seat_metrics = seat_metrics_module(b, b.graph.host, optimize, host_outcome_log);
    for ([_]*std.Build.Module{
        lambda_test_mod,
        tiger_beetle_processor_test_mod,
        tiger_beetle_completion_processor_test_mod,
    }) |module| {
        module.addImport("operation_observability", host_seat_metrics);
    }
    seat_submission_mod.addImport("seat_metrics", host_seat_metrics);
    seat_completion_mod.addImport("seat_metrics", host_seat_metrics);
    const seat_metrics_tests = b.addTest(.{ .root_module = host_seat_metrics });
    const run_seat_metrics_tests = b.addRunArtifact(seat_metrics_tests);
    b.step("test-seat-metrics", "Run Seat Reservation metrics policy tests")
        .dependOn(&run_seat_metrics_tests.step);
    const runtime_test_modules = [_]*std.Build.Module{
        lambda_test_mod,
        query_test_mod,
        authentication_test_mod,
        host_pending_sign_in,
        tiger_beetle_processor_test_mod,
        tiger_beetle_completion_processor_test_mod,
        seat_submission_mod,
        seat_completion_mod,
    };
    const ordinary_test_options = b.addOptions();
    ordinary_test_options.addOption(bool, "enabled", false);
    const ordinary_test_options_module = ordinary_test_options.createModule();
    const runtime_test_options = b.addOptions();
    runtime_test_options.addOption(bool, "enabled", true);
    const runtime_test_options_module = runtime_test_options.createModule();
    const runtime_test_support = b.createModule(.{
        .target = b.graph.host,
        .root_source_file = b.path("src/runtime_test_support.zig"),
        .imports = &.{
            .{ .name = "aws-lambda", .module = test_runtime },
        },
    });
    const runtime_test_step = b.step(
        "test-runtime",
        "Run loopback Lambda, PASETO CLI and load HTTP integration tests",
    );
    const login_http_tests = b.addTest(.{ .root_module = b.createModule(.{
        .target = b.graph.host,
        .optimize = .safe,
        .root_source_file = b.path("tests/paseto_device_login_http.zig"),
        .imports = &.{
            .{ .name = "device_login", .module = b.createModule(.{
                .target = b.graph.host,
                .optimize = .safe,
                .root_source_file = b.path("src/paseto_device_login.zig"),
                .imports = &.{.{ .name = "paseto", .module = host_paseto }},
            }) },
        },
    }) });
    const run_login_http_tests = b.addRunArtifact(login_http_tests);
    run_login_http_tests.has_side_effects = true;
    runtime_test_step.dependOn(&run_login_http_tests.step);
    const seat_test_support = b.createModule(.{
        .target = b.graph.host,
        .root_source_file = b.path("tests/seat_test_support.zig"),
        .imports = &.{
            .{ .name = "dynamodb", .module = host_dynamodb },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "operation_persistence", .module = host_operation_persistence },
            .{ .name = "processor_message", .module = host_processor_message },
            .{ .name = "seat_reservation", .module = host_seat_reservation },
            .{ .name = "seat_reservation_persistence", .module = host_seat_persistence },
            .{ .name = "outcome_log", .module = host_outcome_log },
            .{ .name = "runtime_test_support", .module = runtime_test_support },
        },
    });
    seat_submission_mod.addImport("seat_test_support", seat_test_support);
    seat_completion_mod.addImport("seat_test_support", seat_test_support);
    tiger_beetle_processor_test_mod.addImport("seat_test_support", seat_test_support);
    tiger_beetle_processor_test_mod.addImport("seat_submission", seat_submission_mod);
    tiger_beetle_processor_test_mod.addImport("seat_completion", seat_completion_mod);
    for (runtime_test_modules) |source| {
        source.addImport("runtime_test_options", ordinary_test_options_module);
        source.addImport("runtime_test_support", runtime_test_support);
        const module = b.createModule(.{
            .target = b.graph.host,
            .optimize = .safe,
            .root_source_file = source.root_source_file,
            .single_threaded = false,
        });
        var imports = source.import_table.iterator();
        while (imports.next()) |entry| {
            module.addImport(entry.key_ptr.*, entry.value_ptr.*);
        }
        module.addImport("runtime_test_options", runtime_test_options_module);
        const runtime_tests = b.addTest(.{
            .root_module = module,
            .filters = &.{"runtime integration:"},
        });
        const run_runtime_tests = b.addRunArtifact(runtime_tests);
        // Socket tests must execute even when their compiled artifacts are cached.
        run_runtime_tests.has_side_effects = true;
        runtime_test_step.dependOn(&run_runtime_tests.step);
    }

    const log_tests = b.addTest(.{ .root_module = host_outcome_log });
    const run_log_tests = b.addRunArtifact(log_tests);
    const http_test_step = b.step(
        "test-http",
        "Run HTTP handler, adapter, and authentication tests",
    );
    http_test_step.dependOn(&run_lambda_tests.step);
    http_test_step.dependOn(&run_query_tests.step);
    http_test_step.dependOn(&run_aws_http_tests.step);
    http_test_step.dependOn(&run_bearer_auth_tests.step);
    http_test_step.dependOn(&run_authentication_tests.step);
    const test_step = b.step("test", "Run offline Zig unit and integration tests");
    const load_http = b.createModule(.{
        .target = b.graph.host,
        .optimize = .safe,
        .root_source_file = b.path("src/load_http.zig"),
    });
    for ([_]bool{ false, true }) |runtime| {
        const source = if (runtime) "tests/load_http_runtime.zig" else "tests/load_http.zig";
        const suite = b.addTest(.{ .root_module = b.createModule(.{
            .target = b.graph.host,
            .optimize = .safe,
            .root_source_file = b.path(source),
            .imports = &.{.{ .name = "load_http", .module = load_http }},
        }) });
        const run = b.addRunArtifact(suite);
        run.has_side_effects = runtime;
        const step = if (runtime) runtime_test_step else test_step;
        step.dependOn(&run.step);
    }
    const load_operation = b.createModule(.{
        .target = b.graph.host,
        .optimize = .safe,
        .root_source_file = b.path("src/load_operation.zig"),
        .imports = &.{
            .{ .name = "load_http", .module = load_http },
            .{ .name = "operation", .module = host_operation },
        },
    });
    const load_operation_tests = b.addTest(.{ .root_module = b.createModule(.{
        .target = b.graph.host,
        .optimize = .safe,
        .root_source_file = b.path("tests/load_operation.zig"),
        .imports = &.{
            .{ .name = "load_http", .module = load_http },
            .{ .name = "load_operation", .module = load_operation },
        },
    }) });
    const run_load_operation_tests = b.addRunArtifact(load_operation_tests);
    const load_operation_test_step = b.step(
        "test-load-operation",
        "Run scripted Operation lifecycles",
    );
    load_operation_test_step.dependOn(&run_load_operation_tests.step);
    test_step.dependOn(load_operation_test_step);
    const seat_simulator = b.createModule(.{
        .target = b.graph.host,
        .optimize = .safe,
        .root_source_file = b.path("src/seat_simulator.zig"),
        .imports = &.{
            .{ .name = "load_http", .module = load_http },
            .{ .name = "load_operation", .module = load_operation },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "seat_reservation", .module = host_seat_reservation },
        },
    });
    const seat_simulator_test_step = b.step(
        "test-seat-simulator",
        "Run scripted Seat Reservation visits and CLI tests",
    );
    const seat_simulator_test = b.addTest(.{ .root_module = b.createModule(.{
        .target = b.graph.host,
        .optimize = .safe,
        .root_source_file = b.path("tests/seat_simulator.zig"),
        .imports = &.{
            .{ .name = "load_http", .module = load_http },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "seat_reservation", .module = host_seat_reservation },
            .{ .name = "seat_simulator", .module = seat_simulator },
        },
    }) });
    const run_seat_simulator_test = b.addRunArtifact(seat_simulator_test);
    seat_simulator_test_step.dependOn(&run_seat_simulator_test.step);
    const seat_simulator_cli = b.createModule(.{
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
        .root_source_file = b.path("src/seat_simulator_cli.zig"),
        .imports = &.{
            .{ .name = "load_http", .module = load_http },
            .{ .name = "load_operation", .module = load_operation },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "paseto", .module = host_paseto },
            .{ .name = "seat_reservation", .module = host_seat_reservation },
            .{ .name = "seat_simulator", .module = seat_simulator },
        },
    });
    const seat_simulator_exe = b.addExecutable(.{
        .name = "seat-simulator",
        .root_module = seat_simulator_cli,
    });
    const install_seat_simulator = b.addInstallArtifact(seat_simulator_exe, .{});
    b.getInstallStep().dependOn(&install_seat_simulator.step);
    b.step("build-seat-simulator", "Build the host Seat Reservation simulator")
        .dependOn(&install_seat_simulator.step);
    const seat_simulator_cli_tests = b.addTest(.{ .root_module = b.createModule(.{
        .target = b.graph.host,
        .optimize = .safe,
        .root_source_file = b.path("tests/seat_simulator_cli.zig"),
        .imports = &.{
            .{ .name = "seat_simulator_cli", .module = seat_simulator_cli },
            .{ .name = "load_http", .module = load_http },
            .{ .name = "operation", .module = host_operation },
            .{ .name = "paseto", .module = host_paseto },
        },
    }) });
    const run_seat_simulator_cli_tests = b.addRunArtifact(seat_simulator_cli_tests);
    seat_simulator_test_step.dependOn(&run_seat_simulator_cli_tests.step);
    test_step.dependOn(seat_simulator_test_step);
    const seat_simulator_interrupt = b.addExecutable(.{
        .name = "seat-simulator-interrupt-test",
        .root_module = b.createModule(.{
            .target = b.graph.host,
            .optimize = .safe,
            .root_source_file = b.path("tests/seat_simulator_interrupt.zig"),
            .imports = &.{
                .{ .name = "seat_simulator_cli", .module = seat_simulator_cli },
                .{ .name = "load_http", .module = load_http },
            },
        }),
    });
    const run_seat_simulator_interrupt = b.addRunArtifact(seat_simulator_interrupt);
    run_seat_simulator_interrupt.has_side_effects = true;
    runtime_test_step.dependOn(&run_seat_simulator_interrupt.step);
    const seat_simulator_live = b.addExecutable(.{
        .name = "seat-simulator-live-test",
        .root_module = b.createModule(.{
            .target = b.graph.host,
            .optimize = .safe,
            .root_source_file = b.path("tests/seat_simulator.zig"),
            .imports = &.{
                .{ .name = "seat_simulator_cli", .module = seat_simulator_cli },
                .{ .name = "load_http", .module = load_http },
                .{ .name = "operation", .module = host_operation },
                .{ .name = "paseto", .module = host_paseto },
                .{ .name = "seat_reservation", .module = host_seat_reservation },
                .{ .name = "seat_simulator", .module = seat_simulator },
            },
        }),
    });
    const run_seat_simulator_live = b.addRunArtifact(seat_simulator_live);
    run_seat_simulator_live.has_side_effects = true;
    runtime_test_step.dependOn(&run_seat_simulator_live.step);
    test_step.dependOn(&run_log_tests.step);
    test_step.dependOn(&run_seat_metrics_tests.step);
    test_step.dependOn(&run_seat_reservation_tests.step);
    test_step.dependOn(seat_processors_test);
    test_step.dependOn(&run_seat_persistence_tests.step);
    test_step.dependOn(&run_events_cli_tests.step);
    test_step.dependOn(&run_ledger_counter_tests.step);
    test_step.dependOn(&run_ledger_counter_cli_tests.step);
    test_step.dependOn(&run_aws_http_tests.step);
    test_step.dependOn(&run_bearer_auth_tests.step);
    test_step.dependOn(&run_authentication_tests.step);
    test_step.dependOn(&run_query_tests.step);
    test_step.dependOn(&run_tiger_beetle_processor_tests.step);
    test_step.dependOn(&run_tiger_beetle_completion_processor_tests.step);
    test_step.dependOn(&run_lambda_tests.step);
    test_step.dependOn(&run_processor_message_tests.step);
    test_step.dependOn(&run_operation_tests.step);
    test_step.dependOn(&run_ulid_tests.step);
    test_step.dependOn(&run_operation_persistence_tests.step);
    test_step.dependOn(test_sqs);
    test_step.dependOn(&run_paseto_tests.step);
    test_step.dependOn(cli_test_step);
    test_step.dependOn(&run_persistence_cli_tests.step);
    test_step.dependOn(&run_queue_cli_tests.step);
    test_step.dependOn(&run_tigerbeetle_tests.step);
    test_step.dependOn(&run_tigerbeetle_c_abi_host_test.step);
    const check_step = b.step("check", "Run offline and loopback runtime Zig tests");
    check_step.dependOn(test_step);
    check_step.dependOn(runtime_test_step);
}

fn seat_metrics_module(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    outcome_log: *std.Build.Module,
) *std.Build.Module {
    return b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/seat_metrics.zig"),
        .imports = &.{.{ .name = "outcome_log", .module = outcome_log }},
    });
}
