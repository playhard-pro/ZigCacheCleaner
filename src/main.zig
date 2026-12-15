const std = @import("std");
const builtin = @import("builtin");
const cleaner = @import("cleaner.zig");

const Io = std.Io;
const windows = std.os.windows;

const version = "0.1.0";

// Declared here because std.os.windows.kernel32 does not expose these yet.
extern "kernel32" fn GetStdHandle(std_handle: windows.DWORD) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn GetConsoleMode(console_handle: windows.HANDLE, mode: *windows.DWORD) callconv(.winapi) windows.BOOL;

const usage =
    \\Usage: zig-cache-cleaner [options] [directory]
    \\
    \\Removes the contents of .zig-cache folders in the current directory or
    \\its immediate child directories, keeping the empty .zig-cache directory
    \\itself. If .zig-cache exists in the current directory, child directories
    \\are not scanned. Defaults to the current directory.
    \\
    \\Options:
    \\  -n, --dry-run    Show what would be removed without deleting anything
    \\      --pause      Always wait for Ctrl+C after processing
    \\      --no-pause   Exit immediately after processing
    \\  -h, --help       Show this help
    \\  -V, --version    Show version
    \\
    \\In an interactive terminal (for example, when started by double-clicking
    \\on Windows), the program prompts to press Ctrl+C when finished so the
    \\console window stays open. It does not wait when stdout is redirected.
    \\
;

const PauseMode = enum {
    auto,
    always,
    never,
};

const RunResult = struct {
    status: u8,
    did_cleanup: bool = false,
    pause_mode: PauseMode = .auto,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const err_out = &stderr_file_writer.interface;

    const result = run(io, allocator, args, out, err_out) catch |err| blk: {
        err_out.print("Error: {s}\n", .{@errorName(err)}) catch {};
        break :blk RunResult{ .status = 1, .did_cleanup = true, .pause_mode = .auto };
    };

    if (result.did_cleanup) {
        const should_pause = switch (result.pause_mode) {
            .always => true,
            .never => false,
            .auto => stdoutIsTerminal(io),
        };
        if (should_pause) {
            out.print("\nDone. Press Ctrl+C to exit...\n", .{}) catch {};
        }
        drainWriters(out, err_out);

        if (should_pause) {
            waitForCtrlC(io);
        }
    } else {
        drainWriters(out, err_out);
    }

    if (result.status != 0) {
        std.process.exit(result.status);
    }
}

fn stdoutIsTerminal(io: Io) bool {
    if (builtin.os.tag == .windows) {
        // std.Io.File.isTty checks the process console handle on Windows, which
        // is true even when stdout is redirected to a pipe or file. Check the
        // actual stdout handle so scripts and pipes do not block.
        const std_output_handle: windows.DWORD = 0xFFFFFFF5; // -11 as DWORD
        const handle = GetStdHandle(std_output_handle) orelse return false;
        if (handle == windows.INVALID_HANDLE_VALUE) return false;
        var mode: windows.DWORD = 0;
        return GetConsoleMode(handle, &mode).toBool();
    }
    return Io.File.stdout().isTty(io) catch false;
}

fn drainWriters(out: *Io.Writer, err_out: *Io.Writer) void {
    out.flush() catch {};
    err_out.flush() catch {};
}

fn waitForCtrlC(io: Io) noreturn {
    // Ctrl+C terminates the process via the operating system's default handler.
    // Sleep in a loop so the prompt stays visible until the user presses it.
    while (true) {
        io.sleep(.fromSeconds(3600), .awake) catch {};
    }
}

fn run(
    io: Io,
    allocator: std.mem.Allocator,
    args: []const [:0]const u8,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !RunResult {
    var dry_run = false;
    var pause_mode: PauseMode = .auto;
    var root_path: []const u8 = ".";
    var has_root_path = false;
    var options_ended = false;

    for (args[1..]) |arg| {
        if (!options_ended and std.mem.eql(u8, arg, "--")) {
            options_ended = true;
            continue;
        }

        if (!options_ended and arg.len > 1 and arg[0] == '-') {
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                try out.writeAll(usage);
                return .{ .status = 0 };
            } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
                try out.print("zig-cache-cleaner {s}\n", .{version});
                return .{ .status = 0 };
            } else if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--dry-run")) {
                dry_run = true;
            } else if (std.mem.eql(u8, arg, "--pause")) {
                pause_mode = .always;
            } else if (std.mem.eql(u8, arg, "--no-pause")) {
                pause_mode = .never;
            } else {
                try err_out.print("Error: unknown option: {s}\n\n", .{arg});
                try err_out.writeAll(usage);
                return .{ .status = 2 };
            }
            continue;
        }

        if (has_root_path) {
            try err_out.print("Error: only one directory may be specified; unexpected argument: {s}\n", .{arg});
            return .{ .status = 2 };
        }
        root_path = arg;
        has_root_path = true;
    }

    const report = try cleaner.clean(
        io,
        allocator,
        root_path,
        .{ .dry_run = dry_run },
        out,
        err_out,
    );

    if (report.caches_found > 0) {
        if (dry_run) {
            try out.print("Summary: found {d} .zig-cache {s}; {d} {s} would be removed.\n", .{
                report.caches_found,
                if (report.caches_found == 1) "directory" else "directories",
                report.entries_removed,
                if (report.entries_removed == 1) "entry" else "entries",
            });
        } else {
            try out.print("Summary: processed {d} .zig-cache {s}; removed {d} {s}.\n", .{
                report.caches_found,
                if (report.caches_found == 1) "directory" else "directories",
                report.entries_removed,
                if (report.entries_removed == 1) "entry" else "entries",
            });
        }
    }

    if (report.errors > 0) {
        try err_out.print("Processing finished with {d} {s}.\n", .{
            report.errors,
            if (report.errors == 1) "error" else "errors",
        });
        return .{ .status = 1, .did_cleanup = true, .pause_mode = pause_mode };
    }

    return .{ .status = 0, .did_cleanup = true, .pause_mode = pause_mode };
}
