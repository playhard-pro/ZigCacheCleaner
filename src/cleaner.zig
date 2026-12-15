const std = @import("std");

const Io = std.Io;

/// Name of the cache directory managed by Zig.
pub const cache_dir_name = ".zig-cache";

pub const Options = struct {
    /// Only report what would be removed without deleting anything.
    dry_run: bool = false,
};

pub const Report = struct {
    /// Number of `.zig-cache` directories that were found.
    caches_found: usize = 0,
    /// Number of top-level entries removed (or that would be removed in dry-run mode).
    entries_removed: usize = 0,
    /// Number of errors encountered while scanning or deleting.
    errors: usize = 0,
};

const Dir = Io.Dir;

/// Cleans `.zig-cache` directories under `root_path`.
///
/// If `root_path/.zig-cache` exists, only that cache is cleaned. Otherwise the
/// immediate child directories of `root_path` are checked for `.zig-cache`
/// directories. Symlinks are never followed while searching for caches.
///
/// The `.zig-cache` directory itself is kept, only its contents are removed.
/// Every found cache directory and its processing status is written to `out`;
/// errors are written to `err_out`.
pub fn clean(
    io: Io,
    allocator: std.mem.Allocator,
    root_path: []const u8,
    options: Options,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !Report {
    var root = Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch |err| {
        try err_out.print("Error: cannot open directory {s}: {s}\n", .{ root_path, @errorName(err) });
        try err_out.flush();
        return .{ .errors = 1 };
    };
    defer root.close(io);

    var report: Report = .{};

    // First look for `.zig-cache` directly in the root directory.
    var root_cache: ?Dir = root.openDir(io, cache_dir_name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => null,
        else => {
            const display_path = try cacheDisplayPath(allocator, root_path, null);
            defer allocator.free(display_path);
            try err_out.print("Error: cannot open {s}: {s}\n", .{ display_path, @errorName(err) });
            try err_out.flush();
            report.errors += 1;
            // The root cache may exist but be inaccessible, so do not descend
            // into child directories.
            return report;
        },
    };

    if (root_cache) |*cache| {
        const display_path = try cacheDisplayPath(allocator, root_path, null);
        defer allocator.free(display_path);
        defer cache.close(io);

        try cleanOneCache(io, allocator, cache, display_path, options, &report, out, err_out);
        return report;
    }

    // No root cache: check immediate child directories only.
    var it = root.iterate();
    while (true) {
        const maybe_entry = it.next(io) catch |err| {
            try err_out.print("Error: cannot read directory {s}: {s}\n", .{ root_path, @errorName(err) });
            try err_out.flush();
            report.errors += 1;
            break;
        };
        const entry = maybe_entry orelse break;

        if (entry.kind != .directory) continue;
        if (std.mem.eql(u8, entry.name, cache_dir_name)) continue;

        var child = root.openDir(io, entry.name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| {
            switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => {},
                else => {
                    const display_path = try cacheDisplayPath(allocator, root_path, entry.name);
                    defer allocator.free(display_path);
                    try err_out.print("Error: cannot open subdirectory {s}: {s}\n", .{ display_path, @errorName(err) });
                    try err_out.flush();
                    report.errors += 1;
                },
            }
            continue;
        };
        defer child.close(io);

        var cache = child.openDir(io, cache_dir_name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| {
            switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => {},
                else => {
                    const display_path = try cacheDisplayPath(allocator, root_path, entry.name);
                    defer allocator.free(display_path);
                    try err_out.print("Error: cannot open {s}: {s}\n", .{ display_path, @errorName(err) });
                    try err_out.flush();
                    report.errors += 1;
                },
            }
            continue;
        };
        defer cache.close(io);

        const display_path = try cacheDisplayPath(allocator, root_path, entry.name);
        defer allocator.free(display_path);

        try cleanOneCache(io, allocator, &cache, display_path, options, &report, out, err_out);
    }

    if (report.caches_found == 0 and report.errors == 0) {
        try out.print("No {s} directory found.\n", .{cache_dir_name});
        try out.flush();
    }

    return report;
}

fn cleanOneCache(
    io: Io,
    allocator: std.mem.Allocator,
    cache: *Dir,
    display_path: []const u8,
    options: Options,
    report: *Report,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    report.caches_found += 1;

    try out.print("Found: {s}\n", .{display_path});
    try out.flush();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Collect the top-level names first so deleting entries cannot disturb the
    // directory iterator (important on Windows).
    var names: std.ArrayList([]const u8) = .empty;
    var it = cache.iterate();
    var failed: usize = 0;
    while (true) {
        const maybe_entry = it.next(io) catch |err| {
            try err_out.print("Error: cannot read {s}: {s}\n", .{ display_path, @errorName(err) });
            try err_out.flush();
            failed += 1;
            report.errors += 1;
            break;
        };
        const entry = maybe_entry orelse break;

        const name = try arena.dupe(u8, entry.name);
        try names.append(arena, name);
    }

    var removed: usize = 0;
    for (names.items) |name| {
        if (options.dry_run) {
            removed += 1;
            report.entries_removed += 1;
            continue;
        }

        cache.deleteTree(io, name) catch |err| {
            failed += 1;
            report.errors += 1;
            const item_path = try std.fs.path.join(arena, &.{ display_path, name });
            try err_out.print("Error: cannot delete {s}: {s}\n", .{ item_path, @errorName(err) });
            try err_out.flush();
            continue;
        };

        removed += 1;
        report.entries_removed += 1;
    }

    if (options.dry_run) {
        try out.print("  Status: dry run ({d} {s} would be removed)\n", .{
            removed,
            if (removed == 1) "entry" else "entries",
        });
    } else if (failed == 0) {
        try out.print("  Status: cleaned ({d} {s} removed)\n", .{
            removed,
            if (removed == 1) "entry" else "entries",
        });
    } else {
        try out.print("  Status: partially failed ({d} {s} removed, {d} failed)\n", .{
            removed,
            if (removed == 1) "entry" else "entries",
            failed,
        });
    }
    try out.flush();
}

fn cacheDisplayPath(
    allocator: std.mem.Allocator,
    root_path: []const u8,
    child_name: ?[]const u8,
) ![]u8 {
    const root_is_cwd = std.mem.eql(u8, root_path, ".") or
        std.mem.eql(u8, root_path, "./") or
        std.mem.eql(u8, root_path, ".\\");

    if (child_name) |child| {
        if (root_is_cwd) {
            return std.fs.path.join(allocator, &.{ child, cache_dir_name });
        }
        return std.fs.path.join(allocator, &.{ root_path, child, cache_dir_name });
    }

    if (root_is_cwd) {
        return allocator.dupe(u8, cache_dir_name);
    }
    return std.fs.path.join(allocator, &.{ root_path, cache_dir_name });
}

const testing = std.testing;

fn writeFixture(dir: Dir, io: Io, sub_path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(sub_path)) |parent| {
        try dir.createDirPath(io, parent);
    }
    try dir.writeFile(io, .{ .sub_path = sub_path, .data = data });
}

fn expectFileExists(dir: Dir, io: Io, sub_path: []const u8, expected: bool) !void {
    const exists = if (dir.statFile(io, sub_path, .{ .follow_symlinks = false })) |_| true else |err| switch (err) {
        error.FileNotFound, error.NotDir => false,
        else => return err,
    };
    try testing.expectEqual(expected, exists);
}

fn expectEmptyDir(dir: Dir, io: Io, sub_path: []const u8) !void {
    var sub = try dir.openDir(io, sub_path, .{ .iterate = true });
    defer sub.close(io);

    var it = sub.iterate();
    try testing.expect((try it.next(io)) == null);
}

test "cleans root cache and does not scan child directories" {
    const io = testing.io;
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFixture(tmp.dir, io, ".zig-cache/a.txt", "a");
    try writeFixture(tmp.dir, io, ".zig-cache/.hidden", "hidden");
    try writeFixture(tmp.dir, io, ".zig-cache/nested/deep/b.txt", "b");
    try tmp.dir.createDirPath(io, ".zig-cache/empty-dir");
    try writeFixture(tmp.dir, io, "child/.zig-cache/keep.txt", "keep");
    try writeFixture(tmp.dir, io, "keep.txt", "keep");

    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var err_out: Io.Writer.Allocating = .init(allocator);
    defer err_out.deinit();

    const report = try clean(io, allocator, &tmp.sub_path, .{}, &out.writer, &err_out.writer);
    try testing.expectEqual(@as(usize, 1), report.caches_found);
    try testing.expectEqual(@as(usize, 4), report.entries_removed);
    try testing.expectEqual(@as(usize, 0), report.errors);
    try testing.expectEqualStrings("", err_out.written());

    try expectEmptyDir(tmp.dir, io, ".zig-cache");
    try expectFileExists(tmp.dir, io, "child/.zig-cache/keep.txt", true);
    try expectFileExists(tmp.dir, io, "keep.txt", true);

    const output = out.written();
    try testing.expect(std.mem.indexOf(u8, output, "Found: ") != null);
    try testing.expect(std.mem.indexOf(u8, output, "Status: cleaned (4 entries removed)") != null);
}

test "cleans caches in immediate child directories only" {
    const io = testing.io;
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFixture(tmp.dir, io, "a/.zig-cache/file.txt", "a");
    try writeFixture(tmp.dir, io, "a/.zig-cache/nested/deep.txt", "a");
    try writeFixture(tmp.dir, io, "a/keep.txt", "keep");
    try writeFixture(tmp.dir, io, "b/.zig-cache/file.txt", "b");
    try writeFixture(tmp.dir, io, ".hidden/.zig-cache/file.txt", "hidden");
    try writeFixture(tmp.dir, io, "a/grand/.zig-cache/keep.txt", "keep");

    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var err_out: Io.Writer.Allocating = .init(allocator);
    defer err_out.deinit();

    const report = try clean(io, allocator, &tmp.sub_path, .{}, &out.writer, &err_out.writer);
    try testing.expectEqual(@as(usize, 3), report.caches_found);
    try testing.expectEqual(@as(usize, 3), report.entries_removed);
    try testing.expectEqual(@as(usize, 0), report.errors);
    try testing.expectEqualStrings("", err_out.written());

    try expectEmptyDir(tmp.dir, io, "a/.zig-cache");
    try expectEmptyDir(tmp.dir, io, "b/.zig-cache");
    try expectEmptyDir(tmp.dir, io, ".hidden/.zig-cache");
    try expectFileExists(tmp.dir, io, "a/keep.txt", true);
    try expectFileExists(tmp.dir, io, "a/grand/.zig-cache/keep.txt", true);
    try expectFileExists(tmp.dir, io, "a/.zig-cache/file.txt", false);
}

test "does not scan grandchildren when there is no root cache" {
    const io = testing.io;
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Only a cache two levels down exists; it must be left untouched.
    try writeFixture(tmp.dir, io, "a/b/.zig-cache/keep.txt", "keep");
    try writeFixture(tmp.dir, io, "keep.txt", "keep");

    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var err_out: Io.Writer.Allocating = .init(allocator);
    defer err_out.deinit();

    const report = try clean(io, allocator, &tmp.sub_path, .{}, &out.writer, &err_out.writer);
    try testing.expectEqual(@as(usize, 0), report.caches_found);
    try testing.expectEqual(@as(usize, 0), report.entries_removed);
    try testing.expectEqual(@as(usize, 0), report.errors);

    try expectFileExists(tmp.dir, io, "a/b/.zig-cache/keep.txt", true);
    try testing.expect(std.mem.indexOf(u8, out.written(), "No .zig-cache directory found.") != null);
}

test "dry run reports entries without deleting them" {
    const io = testing.io;
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFixture(tmp.dir, io, ".zig-cache/a.txt", "a");
    try writeFixture(tmp.dir, io, ".zig-cache/nested/b.txt", "b");

    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var err_out: Io.Writer.Allocating = .init(allocator);
    defer err_out.deinit();

    const report = try clean(io, allocator, &tmp.sub_path, .{ .dry_run = true }, &out.writer, &err_out.writer);
    try testing.expectEqual(@as(usize, 1), report.caches_found);
    try testing.expectEqual(@as(usize, 2), report.entries_removed);
    try testing.expectEqual(@as(usize, 0), report.errors);

    try expectFileExists(tmp.dir, io, ".zig-cache/a.txt", true);
    try expectFileExists(tmp.dir, io, ".zig-cache/nested/b.txt", true);
    try testing.expect(std.mem.indexOf(u8, out.written(), "Status: dry run (2 entries would be removed)") != null);
}

test "a regular file named .zig-cache is not treated as a cache directory" {
    const io = testing.io;
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFixture(tmp.dir, io, ".zig-cache", "not a directory");
    try writeFixture(tmp.dir, io, "child/.zig-cache/file.txt", "child");

    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var err_out: Io.Writer.Allocating = .init(allocator);
    defer err_out.deinit();

    const report = try clean(io, allocator, &tmp.sub_path, .{}, &out.writer, &err_out.writer);
    try testing.expectEqual(@as(usize, 1), report.caches_found);
    try testing.expectEqual(@as(usize, 1), report.entries_removed);
    try testing.expectEqual(@as(usize, 0), report.errors);

    try expectFileExists(tmp.dir, io, ".zig-cache", true);
    try expectEmptyDir(tmp.dir, io, "child/.zig-cache");
}
