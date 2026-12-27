//! Git status lookup for the listed directory.
//!
//! What: runs git once for the directory's prefix and once for its status, and
//!       answers getStatus(name) for entries in that directory.
//! Why:  keeps git's output format out of the listing and display code.
//! How:  reads `git status --porcelain=v2 -z`. Under -z paths are unquoted, so
//!       non-ASCII names match the filesystem, but they are relative to the
//!       repository root; the prefix is stripped to key them by directory entry.
//!       On macOS both sides are normalized to NFC before they are compared.
//! Dependencies: the `git` executable on PATH; types.zig; utf8proc (vendored).
//! Goal: every name git reports for this directory resolves to its status.
//!
//! Changelog:
//! - 2026-12-27: Read status with -z; fix non-ASCII and renamed file status.
//! - 2026-12-27: Match composed and decomposed names on macOS.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");

// Declared here rather than via @cImport, as in filesystem.zig.
extern fn utf8proc_NFC(str: [*:0]const u8) callconv(.c) ?[*:0]u8;
extern fn free(ptr: ?*anyopaque) callconv(.c) void;

/// macOS treats composed (NFC) and decomposed (NFD) names as the same file, and
/// git may report a different form than the directory listing returns. On other
/// systems they are distinct files, so names must be compared byte for byte.
const names_ignore_normalization = builtin.os.tag == .macos;

/// Return `path` in the form used for status keys. Caller owns the result.
fn statusKey(allocator: std.mem.Allocator, path: []const u8, normalize: bool) ![]u8 {
    if (normalize) {
        const path_z = try allocator.dupeSentinel(u8, path, 0);
        defer allocator.free(path_z);
        // Null means invalid UTF-8 or out of memory; fall back to the raw bytes.
        if (utf8proc_NFC(path_z.ptr)) |nfc| {
            defer free(nfc);
            return allocator.dupe(u8, std.mem.span(nfc));
        }
    }
    return allocator.dupe(u8, path);
}

pub const StatusSummary = struct {
    staged: u32 = 0,
    unstaged: u32 = 0,
    untracked: u32 = 0,
    ahead: u32 = 0,
    behind: u32 = 0,
    has_upstream: bool = false,
};

pub const GitContext = struct {
    allocator: std.mem.Allocator,
    statuses: std.StringHashMap(types.FileInfo.GitStatus),
    rel_prefix: []const u8,
    summary: StatusSummary = .{},

    /// Initialize GitContext by loading git status for the given directory.
    /// Returns error if not a git repository or git command fails.
    pub fn init(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) !GitContext {
        var self = GitContext{
            .allocator = allocator,
            .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
            .rel_prefix = &.{},
        };

        errdefer self.deinit();

        // Load git status - git itself will handle if not a repo
        try self.load(io, dir_path);
        return self;
    }

    pub fn deinit(self: *GitContext) void {
        // Free all keys in the hashmap (they are duplicated strings)
        var it = self.statuses.keyIterator();
        while (it.next()) |key| {
            self.allocator.free(key.*);
        }
        self.statuses.deinit();
        self.allocator.free(self.rel_prefix);
    }

    /// Run git in `dir_path` and return its stdout. Caller owns the result.
    fn runGit(self: *GitContext, io: std.Io, dir_path: []const u8, argv: []const []const u8) ![]u8 {
        const result = try std.process.run(self.allocator, io, .{
            .argv = argv,
            .cwd = .{ .path = dir_path },
            .stdout_limit = .limited(types.GIT_STATUS_MAX_OUTPUT),
        });
        defer self.allocator.free(result.stderr);
        errdefer self.allocator.free(result.stdout);

        switch (result.term) {
            .exited => |code| if (code != 0) return error.GitCommandFailed,
            else => return error.GitCommandFailed,
        }
        return result.stdout;
    }

    /// Load the directory's prefix and git status into the hash map
    fn load(self: *GitContext, io: std.Io, dir_path: []const u8) !void {
        // TODO: Add environment variable isolation for security
        // (requires inheriting current env + adding security vars)
        const prefix_out = try self.runGit(io, dir_path, &.{ "git", "rev-parse", "--show-prefix" });
        defer self.allocator.free(prefix_out);
        // Strip only the line terminator: directory names may end in whitespace.
        self.rel_prefix = try statusKey(self.allocator, std.mem.trimEnd(u8, prefix_out, "\r\n"), names_ignore_normalization);

        const stdout = try self.runGit(io, dir_path, &.{ "git", "status", "--porcelain=v2", "--branch", "-z" });
        defer self.allocator.free(stdout);
        try self.parseStatus(stdout);
    }

    /// Parse NUL-separated porcelain v2 output.
    fn parseStatus(self: *GitContext, output: []const u8) !void {
        var entries = std.mem.splitScalar(u8, output, 0);
        while (entries.next()) |entry| {
            if (entry.len == 0) continue;

            if (entry[0] == '1' or entry[0] == '2') {
                try self.parseTrackedFile(entry);
                // Renames and copies carry the original path in the next field.
                // Consume it, or it would be parsed as an entry of its own.
                if (entry[0] == '2') _ = entries.next() orelse return error.InvalidFormat;
            } else if (entry[0] == '?') {
                try self.parseUntrackedFile(entry);
            } else if (std.mem.startsWith(u8, entry, "# branch.ab ")) {
                // e.g. "# branch.ab +2 -1" (ahead 2, behind 1)
                self.parseBranchAb(entry["# branch.ab ".len..]);
            }
            // Ignore other entries (e.g., '# branch.oid ...', '# branch.head ...')
        }
    }

    /// Store status for a root-relative path, keyed relative to rel_prefix.
    /// Paths outside the listed directory are never looked up and are skipped.
    fn putStatus(self: *GitContext, reported_path: []const u8, status: types.FileInfo.GitStatus) !void {
        const root_path = try statusKey(self.allocator, reported_path, names_ignore_normalization);
        defer self.allocator.free(root_path);

        const key = if (std.mem.endsWith(u8, root_path, "/") and std.mem.startsWith(u8, self.rel_prefix, root_path))
            "./" // The listed directory, or a parent of it, is itself the entry
        else if (std.mem.startsWith(u8, root_path, self.rel_prefix))
            root_path[self.rel_prefix.len..]
        else
            return;

        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        try self.statuses.put(owned_key, status);
    }

    /// Parse tracked file entry: "1 XY sub <mH> <mI> <mW> <hH> <hI> <path>"
    /// or rename/copy entry:     "2 XY sub <mH> <mI> <mW> <hH> <hI> <Xscore> <path>"
    fn parseTrackedFile(self: *GitContext, line: []const u8) !void {
        var iter = std.mem.splitScalar(u8, line, ' ');
        _ = iter.next(); // Skip "1" or "2"

        const xy = iter.next() orelse return error.InvalidFormat;
        if (xy.len < 2) return error.InvalidFormat;

        // Skip sub, mH, mI, mW, hH, hI and, for renames/copies, Xscore.
        // Then everything remaining is the path (which may contain spaces)
        const fields_before_path: usize = if (line[0] == '2') 7 else 6;
        var i: usize = 0;
        while (i < fields_before_path) : (i += 1) {
            _ = iter.next() orelse return error.InvalidFormat;
        }

        // Get index where path starts
        const path_start = iter.index orelse return error.InvalidFormat;
        const final_path = line[path_start..];

        const status = parseStatusChars(xy[0], xy[1]);

        // Summary counts XY independently: a file can be both staged and
        // unstaged at once, and both must count.
        if (xy[0] != '.' and xy[0] != ' ') self.summary.staged += 1;
        if (xy[1] != '.' and xy[1] != ' ') self.summary.unstaged += 1;

        try self.putStatus(final_path, status);
    }

    /// Parse untracked file line: "? <path>"
    fn parseUntrackedFile(self: *GitContext, line: []const u8) !void {
        const marker = "? ";
        if (!std.mem.startsWith(u8, line, marker) or line.len == marker.len) return error.InvalidFormat;

        self.summary.untracked += 1;
        try self.putStatus(line[marker.len..], .untracked);
    }

    /// Parse the "# branch.ab +<ahead> -<behind>" header line (porcelain v2 --branch).
    fn parseBranchAb(self: *GitContext, payload: []const u8) void {
        var iter = std.mem.tokenizeScalar(u8, payload, ' ');
        const ahead_tok = iter.next() orelse return;
        const behind_tok = iter.next() orelse return;
        if (ahead_tok.len < 2 or ahead_tok[0] != '+') return;
        if (behind_tok.len < 2 or behind_tok[0] != '-') return;
        self.summary.ahead = std.fmt.parseInt(u32, ahead_tok[1..], 10) catch return;
        self.summary.behind = std.fmt.parseInt(u32, behind_tok[1..], 10) catch return;
        self.summary.has_upstream = true;
    }

    /// Convert git status XY codes to our GitStatus enum
    fn parseStatusChars(staged: u8, unstaged: u8) types.FileInfo.GitStatus {
        // Prioritize unstaged over staged - unstaged changes are more urgent/visible
        // Users should see what needs attention first
        if (unstaged != '.' and unstaged != ' ') {
            return switch (unstaged) {
                'M' => .unstaged_modified,
                'A' => .unstaged_added,
                'D' => .unstaged_deleted,
                'R' => .unstaged_renamed,
                'C' => .unstaged_copied,
                else => .clean,
            };
        }

        if (staged != '.' and staged != ' ') {
            return switch (staged) {
                'M' => .staged_modified,
                'A' => .staged_added,
                'D' => .staged_deleted,
                'R' => .staged_renamed,
                'C' => .staged_copied,
                else => .clean,
            };
        }

        return .clean;
    }

    /// Get git status for a specific filename.
    /// Returns .clean if file not found in git status.
    /// For directories, checks if any files inside have changes.
    pub fn getStatus(self: *const GitContext, listed_name: []const u8, is_dir: bool) types.FileInfo.GitStatus {
        const filename = statusKey(self.allocator, listed_name, names_ignore_normalization) catch return .clean;
        defer self.allocator.free(filename);

        // Try exact match first
        if (self.statuses.get(filename)) |status| {
            return status;
        }

        // For directories, check for trailing slash variant
        if (is_dir) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const with_slash = std.fmt.bufPrint(&buf, "{s}/", .{filename}) catch return .clean;

            if (self.statuses.get(with_slash)) |status| {
                return status;
            }

            // Check if any files inside the directory have changes
            return self.checkDirForChanges(filename);
        }

        // Check if current directory itself is untracked (./)
        // When git runs from inside an untracked directory, it reports "./" as untracked
        // All files within should inherit that status
        if (self.statuses.get("./")) |status| {
            if (status == .untracked) {
                return .untracked;
            }
        }

        return .clean;
    }

    /// Check if a directory contains any files with git changes
    /// Returns the most "urgent" status found (unstaged > staged > untracked)
    fn checkDirForChanges(self: *const GitContext, dir_path: []const u8) types.FileInfo.GitStatus {
        var best_status: types.FileInfo.GitStatus = .clean;
        var priority: u8 = 0; // 0=none, 1=staged, 2=untracked, 3=unstaged

        // Create prefix to match files in this directory
        var prefix_buf: [std.fs.max_path_bytes]u8 = undefined;
        const prefix = std.fmt.bufPrint(&prefix_buf, "{s}/", .{dir_path}) catch return .clean;

        // Iterate through all git entries to find matches
        var iter = self.statuses.iterator();
        while (iter.next()) |entry| {
            if (std.mem.startsWith(u8, entry.key_ptr.*, prefix)) {
                const status = entry.value_ptr.*;

                // Determine priority of this status (unstaged > staged > untracked)
                const current_priority: u8 = switch (status) {
                    .unstaged_modified, .unstaged_added, .unstaged_deleted, .unstaged_renamed, .unstaged_copied => 3,
                    .staged_modified, .staged_added, .staged_deleted, .staged_renamed, .staged_copied => 2,
                    .untracked => 1,
                    else => 0,
                };

                if (current_priority > priority) {
                    best_status = status;
                    priority = current_priority;
                }
            }
        }

        return best_status;
    }
};

// ═══════════════════════════════════════════════════════════
// TESTS
// ═══════════════════════════════════════════════════════════

test "GitContext parseStatusChars - staged modifications" {
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_modified, GitContext.parseStatusChars('M', '.'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_added, GitContext.parseStatusChars('A', '.'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_deleted, GitContext.parseStatusChars('D', '.'));
}

test "GitContext parseStatusChars - unstaged modifications" {
    try std.testing.expectEqual(types.FileInfo.GitStatus.unstaged_modified, GitContext.parseStatusChars('.', 'M'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.unstaged_added, GitContext.parseStatusChars('.', 'A'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.unstaged_deleted, GitContext.parseStatusChars('.', 'D'));
}

test "GitContext parseStatusChars - unstaged takes priority" {
    // When both staged and unstaged exist, unstaged wins (more urgent to see uncommitted changes)
    try std.testing.expectEqual(types.FileInfo.GitStatus.unstaged_deleted, GitContext.parseStatusChars('M', 'D'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.unstaged_modified, GitContext.parseStatusChars('A', 'M'));
}

test "GitContext parseStatusChars - clean state" {
    try std.testing.expectEqual(types.FileInfo.GitStatus.clean, GitContext.parseStatusChars('.', '.'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.clean, GitContext.parseStatusChars(' ', ' '));
    try std.testing.expectEqual(types.FileInfo.GitStatus.clean, GitContext.parseStatusChars('.', ' '));
}

test "GitContext parseStatusChars - all staged status codes" {
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_modified, GitContext.parseStatusChars('M', '.'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_added, GitContext.parseStatusChars('A', '.'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_deleted, GitContext.parseStatusChars('D', '.'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_renamed, GitContext.parseStatusChars('R', '.'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_copied, GitContext.parseStatusChars('C', '.'));
}

test "GitContext parseStatusChars - all unstaged status codes" {
    try std.testing.expectEqual(types.FileInfo.GitStatus.unstaged_modified, GitContext.parseStatusChars('.', 'M'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.unstaged_added, GitContext.parseStatusChars('.', 'A'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.unstaged_deleted, GitContext.parseStatusChars('.', 'D'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.unstaged_renamed, GitContext.parseStatusChars('.', 'R'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.unstaged_copied, GitContext.parseStatusChars('.', 'C'));
}

test "GitContext parseStatusChars - unknown codes default to clean" {
    try std.testing.expectEqual(types.FileInfo.GitStatus.clean, GitContext.parseStatusChars('X', '.'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.clean, GitContext.parseStatusChars('.', 'Y'));
    try std.testing.expectEqual(types.FileInfo.GitStatus.clean, GitContext.parseStatusChars('?', '!'));
}

test "GitContext parseTrackedFile - valid format" {
    const allocator = std.testing.allocator;
    var ctx = GitContext{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = &.{},
    };
    defer {
        var it = ctx.statuses.keyIterator();
        while (it.next()) |key| {
            allocator.free(key.*);
        }
        ctx.statuses.deinit();
    }

    // Format: "1 XY sub <mH> <mI> <mW> <hH> <hI> <path>"
    try ctx.parseTrackedFile("1 M. N... 100644 100644 100644 abc123 def456 src/main.zig");

    const status = ctx.statuses.get("src/main.zig");
    try std.testing.expect(status != null);
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_modified, status.?);
}

test "GitContext parseTrackedFile - unstaged modification" {
    const allocator = std.testing.allocator;
    var ctx = GitContext{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = &.{},
    };
    defer {
        var it = ctx.statuses.keyIterator();
        while (it.next()) |key| {
            allocator.free(key.*);
        }
        ctx.statuses.deinit();
    }

    try ctx.parseTrackedFile("1 .M N... 100644 100644 100644 abc123 def456 test/file.txt");

    const status = ctx.statuses.get("test/file.txt");
    try std.testing.expect(status != null);
    try std.testing.expectEqual(types.FileInfo.GitStatus.unstaged_modified, status.?);
}

test "GitContext parseTrackedFile - path with spaces" {
    const allocator = std.testing.allocator;
    var ctx = GitContext{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = &.{},
    };
    defer {
        var it = ctx.statuses.keyIterator();
        while (it.next()) |key| {
            allocator.free(key.*);
        }
        ctx.statuses.deinit();
    }

    try ctx.parseTrackedFile("1 A. N... 100644 100644 100644 abc123 def456 my file.txt");

    const status = ctx.statuses.get("my file.txt");
    try std.testing.expect(status != null);
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_added, status.?);
}

test "GitContext parseUntrackedFile - valid format" {
    const allocator = std.testing.allocator;
    var ctx = GitContext{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = &.{},
    };
    defer {
        var it = ctx.statuses.keyIterator();
        while (it.next()) |key| {
            allocator.free(key.*);
        }
        ctx.statuses.deinit();
    }

    try ctx.parseUntrackedFile("? untracked.txt");

    const status = ctx.statuses.get("untracked.txt");
    try std.testing.expect(status != null);
    try std.testing.expectEqual(types.FileInfo.GitStatus.untracked, status.?);
}

test "GitContext parseUntrackedFile - directory" {
    const allocator = std.testing.allocator;
    var ctx = GitContext{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = &.{},
    };
    defer {
        var it = ctx.statuses.keyIterator();
        while (it.next()) |key| {
            allocator.free(key.*);
        }
        ctx.statuses.deinit();
    }

    try ctx.parseUntrackedFile("? build/");

    const status = ctx.statuses.get("build/");
    try std.testing.expect(status != null);
    try std.testing.expectEqual(types.FileInfo.GitStatus.untracked, status.?);
}

test "GitContext getStatus - exact match" {
    const allocator = std.testing.allocator;
    var ctx = GitContext{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = &.{},
    };
    defer {
        var it = ctx.statuses.keyIterator();
        while (it.next()) |key| {
            allocator.free(key.*);
        }
        ctx.statuses.deinit();
    }

    const owned_path = try allocator.dupe(u8, "test.txt");
    try ctx.statuses.put(owned_path, .unstaged_modified);

    const status = ctx.getStatus("test.txt", false);
    try std.testing.expectEqual(types.FileInfo.GitStatus.unstaged_modified, status);
}

test "GitContext getStatus - not found returns clean" {
    const allocator = std.testing.allocator;
    var ctx = GitContext{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = &.{},
    };
    defer ctx.statuses.deinit();

    const status = ctx.getStatus("nonexistent.txt", false);
    try std.testing.expectEqual(types.FileInfo.GitStatus.clean, status);
}

test "GitContext getStatus - directory with trailing slash" {
    const allocator = std.testing.allocator;
    var ctx = GitContext{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = &.{},
    };
    defer {
        var it = ctx.statuses.keyIterator();
        while (it.next()) |key| {
            allocator.free(key.*);
        }
        ctx.statuses.deinit();
    }

    const owned_path = try allocator.dupe(u8, "src/");
    try ctx.statuses.put(owned_path, .untracked);

    // Query without trailing slash
    const status = ctx.getStatus("src", true);
    try std.testing.expectEqual(types.FileInfo.GitStatus.untracked, status);
}

test "GitContext getStatus - directory exact match without slash" {
    const allocator = std.testing.allocator;
    var ctx = GitContext{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = &.{},
    };
    defer {
        var it = ctx.statuses.keyIterator();
        while (it.next()) |key| {
            allocator.free(key.*);
        }
        ctx.statuses.deinit();
    }

    const owned_path = try allocator.dupe(u8, "build");
    try ctx.statuses.put(owned_path, .untracked);

    const status = ctx.getStatus("build", true);
    try std.testing.expectEqual(types.FileInfo.GitStatus.untracked, status);
}

test "GitContext parseTrackedFile - staged added" {
    const allocator = std.testing.allocator;
    var ctx = GitContext{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = &.{},
    };
    defer {
        var it = ctx.statuses.keyIterator();
        while (it.next()) |key| {
            allocator.free(key.*);
        }
        ctx.statuses.deinit();
    }

    try ctx.parseTrackedFile("1 A. N... 000000 100644 100644 000000 abc123 new_file.zig");

    const status = ctx.statuses.get("new_file.zig");
    try std.testing.expect(status != null);
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_added, status.?);
}

test "GitContext parseTrackedFile - staged deleted" {
    const allocator = std.testing.allocator;
    var ctx = GitContext{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = &.{},
    };
    defer {
        var it = ctx.statuses.keyIterator();
        while (it.next()) |key| {
            allocator.free(key.*);
        }
        ctx.statuses.deinit();
    }

    try ctx.parseTrackedFile("1 D. N... 100644 000000 000000 abc123 000000 deleted.zig");

    const status = ctx.statuses.get("deleted.zig");
    try std.testing.expect(status != null);
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_deleted, status.?);
}

test "GitContext init and deinit - memory safety" {
    const allocator = std.testing.allocator;

    // This test verifies that init/deinit properly manage memory
    // We'll skip actual git execution since it may fail in test environment
    // Instead we test the structure creation and cleanup

    var ctx = GitContext{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = &.{},
    };

    // Manually add some entries to test cleanup
    const path1 = try allocator.dupe(u8, "test1.zig");
    const path2 = try allocator.dupe(u8, "test2.zig");

    try ctx.statuses.put(path1, .unstaged_modified);
    try ctx.statuses.put(path2, .staged_added);

    // deinit should free all keys
    ctx.deinit();
}

test "GitContext getStatus - files inherit untracked from current directory" {
    // When git runs from inside an untracked directory, it reports "./" as untracked.
    // All files within should inherit that untracked status.
    const allocator = std.testing.allocator;
    var ctx = GitContext{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = &.{},
    };
    defer {
        var it = ctx.statuses.keyIterator();
        while (it.next()) |key| {
            allocator.free(key.*);
        }
        ctx.statuses.deinit();
    }

    // Simulate git status from an untracked directory: "? ./"
    const owned_path = try allocator.dupe(u8, "./");
    try ctx.statuses.put(owned_path, .untracked);

    // Any file lookup should return untracked (not clean)
    const status = ctx.getStatus("some_file.txt", false);
    try std.testing.expectEqual(types.FileInfo.GitStatus.untracked, status);
}

/// Context for parser tests; `prefix` is the listed directory within the repo.
fn testContext(prefix: []const u8) !GitContext {
    const allocator = std.testing.allocator;
    return .{
        .allocator = allocator,
        .statuses = std.StringHashMap(types.FileInfo.GitStatus).init(allocator),
        .rel_prefix = try allocator.dupe(u8, prefix),
    };
}

test "GitContext parseStatus - names git would quote without -z" {
    const names = [_][]const u8{ "blåbær.txt", "北京.txt", "👨‍👩‍👧‍👦.txt", "cafe\u{301}.txt", "a\"b.txt", "a\tb.txt", "a\nb.txt", " a " };
    inline for (names) |name| {
        var ctx = try testContext("");
        defer ctx.deinit();
        try ctx.parseStatus("1 A. N... 000000 100644 100644 000000 abc123 " ++ name ++ "\x00? u" ++ name ++ "\x00");
        try std.testing.expectEqual(types.FileInfo.GitStatus.staged_added, ctx.getStatus(name, false));
        try std.testing.expectEqual(types.FileInfo.GitStatus.untracked, ctx.getStatus("u" ++ name, false));
    }
}

test "GitContext parseStatus - rename consumes original path" {
    var ctx = try testContext("");
    defer ctx.deinit();
    // The original path starts with "? " so that leaking it is observable.
    try ctx.parseStatus("2 R. N... 100644 100644 100644 abc123 abc123 R100 ny fil.txt\x00? old.txt\x00? after.txt\x00");
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_renamed, ctx.getStatus("ny fil.txt", false));
    try std.testing.expectEqual(types.FileInfo.GitStatus.untracked, ctx.getStatus("after.txt", false));
    try std.testing.expectEqual(@as(u32, 2), ctx.statuses.count());
    try std.testing.expectEqual(@as(u32, 1), ctx.summary.untracked);
}

test "GitContext parseStatus - rename without original path is invalid" {
    var ctx = try testContext("");
    defer ctx.deinit();
    try std.testing.expectError(error.InvalidFormat, ctx.parseStatus("2 R. N... 100644 100644 100644 abc123 abc123 R100 new.txt"));
}

test "GitContext parseStatus - paths are keyed relative to the listed directory" {
    var ctx = try testContext("sub/");
    defer ctx.deinit();
    try ctx.parseStatus("? sub/a.txt\x00? root.txt\x00? sub/dir/\x00");
    try std.testing.expectEqual(types.FileInfo.GitStatus.untracked, ctx.getStatus("a.txt", false));
    try std.testing.expectEqual(types.FileInfo.GitStatus.untracked, ctx.getStatus("dir", true));
    // A same-named file outside the listed directory must not match.
    try std.testing.expectEqual(types.FileInfo.GitStatus.clean, ctx.getStatus("root.txt", false));
    // The summary covers the whole repository.
    try std.testing.expectEqual(@as(u32, 3), ctx.summary.untracked);
}

test "GitContext parseStatus - listed directory inside an untracked directory" {
    var ctx = try testContext("new/deep/");
    defer ctx.deinit();
    try ctx.parseStatus("? new/\x00");
    try std.testing.expectEqual(types.FileInfo.GitStatus.untracked, ctx.getStatus("file.txt", false));
}

test "GitContext init - statuses from a real repository" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(repo);
    const sub = try std.fmt.allocPrint(allocator, "{s}/sub", .{repo});
    defer allocator.free(sub);

    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/old.txt", .data = "content kept across the rename\n" });

    var git = try testContext("");
    defer git.deinit();
    const setup = [_][]const []const u8{
        &.{ "git", "init", "-q" },
        // Pin the settings the assertions depend on, whatever the user's config.
        &.{ "git", "config", "core.quotepath", "true" },
        &.{ "git", "config", "status.renames", "true" },
        &.{ "git", "add", "." },
        &.{ "git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "init" },
        &.{ "git", "mv", "sub/old.txt", "sub/blå bær.txt" },
    };
    for (setup) |argv| allocator.free(try git.runGit(io, repo, argv));
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/北京.txt", .data = "x" });

    var in_sub = try GitContext.init(io, allocator, sub);
    defer in_sub.deinit();
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_renamed, in_sub.getStatus("blå bær.txt", false));
    try std.testing.expectEqual(types.FileInfo.GitStatus.untracked, in_sub.getStatus("北京.txt", false));

    var in_root = try GitContext.init(io, allocator, repo);
    defer in_root.deinit();
    try std.testing.expectEqual(types.FileInfo.GitStatus.staged_renamed, in_root.getStatus("sub", true));
}

/// Expect every entry in `dir` except .git to have a status, looked up by the
/// name the filesystem returns. Returns the number of entries checked.
fn expectNoneClean(io: std.Io, ctx: *const GitContext, dir: std.Io.Dir) !usize {
    var checked: usize = 0;
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".git")) continue;
        errdefer std.debug.print("entry={x}\n", .{entry.name});
        try std.testing.expect(ctx.getStatus(entry.name, entry.kind == .directory) != .clean);
        checked += 1;
    }
    return checked;
}

test "GitContext init - decomposed (NFD) names on disk" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const nfd_dir = "me\u{301}";
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const repo = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(repo);
    const sub = try std.fmt.allocPrint(allocator, "{s}/" ++ nfd_dir, .{repo});
    defer allocator.free(sub);

    try tmp.dir.createDirPath(io, nfd_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "cafe\u{301}.txt", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = nfd_dir ++ "/bla\u{30a}.txt", .data = "x" });

    var git = try testContext("");
    defer git.deinit();
    // On macOS, `git init` enables core.precomposeunicode when it applies.
    for ([_][]const []const u8{ &.{ "git", "init", "-q" }, &.{ "git", "add", "." } }) |argv| {
        allocator.free(try git.runGit(io, repo, argv));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "u\u{308}.txt", .data = "x" });

    var in_root = try GitContext.init(io, allocator, repo);
    defer in_root.deinit();
    try std.testing.expectEqual(@as(usize, 3), try expectNoneClean(io, &in_root, tmp.dir));

    var dir = try tmp.dir.openDir(io, nfd_dir, .{ .iterate = true });
    defer dir.close(io);
    var in_sub = try GitContext.init(io, allocator, sub);
    defer in_sub.deinit();
    try std.testing.expectEqual(@as(usize, 1), try expectNoneClean(io, &in_sub, dir));
}

test "statusKey - composed and decomposed names share a key only when normalizing" {
    const allocator = std.testing.allocator;
    const nfd = "me\u{301}/cafe\u{301}.txt";
    const nfc = "m\u{e9}/caf\u{e9}.txt";

    const normalized = try statusKey(allocator, nfd, true);
    defer allocator.free(normalized);
    try std.testing.expectEqualStrings(nfc, normalized);

    const raw = try statusKey(allocator, nfd, false);
    defer allocator.free(raw);
    try std.testing.expectEqualStrings(nfd, raw);
}

test "statusKey - invalid UTF-8 is kept as is" {
    const allocator = std.testing.allocator;
    const key = try statusKey(allocator, "bad\xff.txt", true);
    defer allocator.free(key);
    try std.testing.expectEqualStrings("bad\xff.txt", key);
}
