//! What to say when a key such as j moves the caret of a text field (§11.2).
//! Screen readers read the text at the caret after the arrow keys and their
//! like, and take a letter for typing. Nothing here knows about Windows or
//! reads a clock. Offsets are in bytes unless they come from a program.
//!
//! Sync with: Moves.hpp in osc508/windows-terminal and `findMoved` in the GTK
//! apprt of osc508/ghostty.

const std = @import("std");
const Allocator = std.mem.Allocator;
const osc508 = @import("../../terminal/main.zig").osc508;
const Node = osc508.Node;

/// Where a caret has moved to without an edit. In the order of what is said
/// when several come together.
pub const Move = enum(u8) {
    none,
    character,
    word,
    line,
    /// To a line of another part of the same text.
    scrolled,
};

/// What a screen reader makes of a key.
pub const Key = enum {
    /// It reads where the caret is, or doesn't expect it to have moved.
    moves,
    /// Such as Enter, which can bring a new line and scroll the text.
    edits,
    other,
};

/// The program counts code points (§7.8).
fn byteOffset(text: []const u8, code_points: usize) usize {
    var i: usize = 0;
    var left = code_points;
    while (i < text.len and left > 0) : (left -= 1) {
        i += 1;
        while (i < text.len and text[i] & 0xc0 == 0x80) i += 1;
    }
    return i;
}

/// More lines than any window shows. It keeps comparing them from taking long.
const max_lines = 1000;

/// The lines of a text, or null if there are too many.
fn split(alloc: Allocator, text: []const u8) Allocator.Error!?[]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    // The end of the last line is not one more.
    const whole = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
    var it = std.mem.splitScalar(u8, whole, '\n');
    while (it.next()) |line| {
        if (lines.items.len == max_lines) return null;
        try lines.append(alloc, line);
    }
    return lines.items;
}

/// Whether `lower` starts with what `upper` ends with. Half of the lines have
/// to be the same, or two that aren't empty, as paging leaves little more.
/// Empty lines alone say nothing about where they are from.
fn overlaps(upper: []const []const u8, lower: []const []const u8) bool {
    const most = @max(upper.len, lower.len);
    next: for (1..@max(upper.len, 1)) |by| {
        const same = @min(upper.len - by, lower.len);
        var filled: usize = 0;
        for (upper[by..][0..same], lower[0..same]) |a, b| {
            if (!std.mem.eql(u8, a, b)) continue :next;
            filled += @intFromBool(a.len > 0);
        }
        if (filled >= @as(usize, if (same * 2 >= most) 1 else 2)) return true;
    }
    return false;
}

/// Whether `after` is another part of the text that `before` is a part of: the
/// same lines, further up or down, or none of them after a jump.
fn isScrolled(alloc: Allocator, before: []const u8, after: []const u8) Allocator.Error!bool {
    const a = try split(alloc, before) orelse return false;
    const b = try split(alloc, after) orelse return false;
    if (overlaps(a, b) or overlaps(b, a)) return true;

    // A jump further away leaves nothing in common but lines that a text has
    // many of, such as a closing bracket. An edit leaves most lines, if
    // perhaps in other places.
    if (a.len < 3 or b.len < 3) return false;
    var known: std.StringHashMapUnmanaged(void) = .empty;
    for (a) |line| try known.put(alloc, line, {});
    var filled: usize = 0;
    var same: usize = 0;
    for (b) |line| {
        if (line.len == 0) continue;
        filled += 1;
        same += @intFromBool(known.contains(line));
    }
    return same * 4 < filled;
}

fn sameEnd(a: []const u8, b: []const u8, most: usize) usize {
    var n: usize = 0;
    while (n < most and a[a.len - 1 - n] == b[b.len - 1 - n]) n += 1;
    return n;
}

/// Whether only one line is different, with as many lines as before. Typing
/// and deleting leave the caret where the change ends, so what is after
/// `caret` is compared first.
fn isEditInLine(before: []const u8, after: []const u8, caret: usize) bool {
    const shorter = @min(before.len, after.len);
    const after_caret = sameEnd(before, after, @min(shorter, after.len - @min(caret, after.len)));
    var start: usize = 0;
    while (start < shorter - after_caret and before[start] == after[start]) start += 1;
    const end = sameEnd(before, after, shorter - start);
    return std.mem.findScalar(u8, before[start .. before.len - end], '\n') == null and
        std.mem.findScalar(u8, after[start .. after.len - end], '\n') == null;
}

/// Programs with a long text only send the part of it that is shown, so a
/// caret that moves past the edge changes the text too.
fn findMove(alloc: Allocator, before: []const u8, old_caret: usize, after: []const u8, caret: usize) Allocator.Error!Move {
    if (!std.mem.eql(u8, before, after)) {
        // Typing among lines that are alike can look like scrolling, but it
        // stays within its line.
        if (isEditInLine(before, after, caret)) return .none;
        return if (try isScrolled(alloc, before, after)) .scrolled else .none;
    }
    const a = @min(old_caret, before.len);
    const b = @min(caret, after.len);
    if (a == b) return .none;
    const between = after[@min(a, b)..@max(a, b)];
    if (std.mem.findScalar(u8, between, '\n') != null) return .line;
    return if (byteOffset(between, 1) == between.len) .character else .word;
}

/// The character, word or line at the caret, without the end of the line.
fn textAt(text: []const u8, caret_: usize, move: Move) []const u8 {
    const caret = @min(caret_, text.len);
    const start = if (std.mem.findScalarLast(u8, text[0..caret], '\n')) |i| i + 1 else 0;
    const end = std.mem.findScalarPos(u8, text, caret, '\n') orelse text.len;
    const line = text[start..end];
    const at = caret - start;
    return switch (move) {
        .character => line[at..][0..byteOffset(line[at..], 1)],
        .word => word: {
            if (at == line.len) break :word "";
            if (line[at] == ' ' or line[at] == '\t') break :word line[at..][0..1];
            const from = if (std.mem.findLastAny(u8, line[0..at], " \t")) |i| i + 1 else 0;
            break :word line[from .. std.mem.findAnyPos(u8, line, at, " \t") orelse line.len];
        },
        else => line,
    };
}

/// Decides what to say about the moves in the field with the focus, and when.
pub const Watch = struct {
    key: Key = .moves,
    key_at: u64 = 0,
    /// Nothing has changed since the key.
    key_pending: bool = false,
    move: Move = .none,
    moved_at: ?u64 = null,
    due: u64 = 0,

    /// In milliseconds. The first thing that a key does can take a while to
    /// get here over a slow connection. What comes long after that is the
    /// program's doing.
    const first_change = 5000;
    const later_change = 1000;
    /// Moves that are closer together than this are one, which is said when
    /// the caret has rested this long.
    const quick = 250;
    const rest = 150;

    /// The user pressed a key, or had pressed it when last asked.
    pub fn pressed(self: *Watch, key: Key, at: u64) void {
        if (at == self.key_at) return;
        self.key = key;
        self.key_at = at;
        self.key_pending = true;
        if (key == .moves) self.move = .none;
    }

    /// Another field has the focus, or none.
    pub fn clear(self: *Watch) void {
        self.move = .none;
    }

    /// The program sent the field again. Both have to be text that a caret can
    /// move through.
    pub fn changed(self: *Watch, tmp: Allocator, before: *const Node, node: *const Node, now: u64) Allocator.Error!void {
        const was = before.sel orelse return self.clear();
        const sel = node.sel orelse return self.clear();
        const old = before.value orelse "";
        const text = node.value orelse "";
        if (std.meta.eql(was, sel) and std.mem.eql(u8, old, text)) return;
        const waiting = self.move;
        self.move = .none;

        const limit: u64 = if (self.key_pending) first_change else later_change;
        self.key_pending = false;
        if (self.key == .moves or now -| self.key_at > limit) return;
        // Screen readers say what is selected by themselves.
        if (node.protected or sel.anchor != sel.focus) return;

        // A block cursor stands on the last character of what was selected.
        const old_caret = was.focus - @intFromBool(was.focus > was.anchor);
        const move = try findMove(tmp, old, byteOffset(old, old_caret), text, byteOffset(text, sel.focus));
        // A new line at the bottom looks like scrolling.
        if (move == .none or (move == .scrolled and self.key == .edits)) return;

        // The first move is said at once. When more follow quickly, such as
        // while j is held down, only the last one is, once the caret rests. Or
        // a screen reader would go on with all the lines in between, long
        // after the key was let go.
        const is_quick = waiting != .none or (if (self.moved_at) |at| now < at + quick else false);
        self.due = if (is_quick) now + rest else now;
        self.moved_at = now;
        self.move = if (@backingInt(waiting) > @backingInt(move)) waiting else move;
    }

    /// How long until `take` has something, in milliseconds, or null if it
    /// won't. While it is more than 0, events about the field can wait too.
    /// Narrator goes through each one, and would only get to the line where
    /// the caret stops seconds later.
    pub fn wait(self: *const Watch, now: u64) ?u64 {
        return if (self.move == .none) null else self.due -| now;
    }

    /// What to say about where the caret of the field with the focus is now.
    pub fn take(self: *Watch, node: *const Node, now: u64) ?[]const u8 {
        if ((self.wait(now) orelse 1) > 0) return null;
        const move = self.move;
        self.move = .none;
        const sel = node.sel orelse return null;
        const value = node.value orelse "";
        const text = textAt(value, byteOffset(value, sel.focus), move);
        if (std.mem.findNone(u8, text, " \t\r") != null) return text;
        return if (move == .character and std.mem.eql(u8, text, " ")) "space" else "blank";
    }
};

const testing = std.testing;

test "semantic moves: where the caret went" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = "use a;\nmod b;\n\nfn c() {}";
    const Case = struct { []const u8, usize, []const u8, usize, Move };
    for ([_]Case{
        .{ text, 0, text, 0, .none },
        .{ text, 0, text, 7, .line },
        .{ text, 7, text, 0, .line },
        .{ text, 6, text, 7, .line },
        .{ text, 14, text, 15, .line },
        .{ text, 0, text, 1, .character },
        .{ text, 0, text, 4, .word },
        // Carets past the end
        .{ text, 0, text, 99, .line },
        .{ text, 99, text, text.len, .none },
        // Characters, not bytes
        .{ "\u{1F600}åb", 0, "\u{1F600}åb", 4, .character },
        .{ "日本\n語", 3, "日本\n語", 7, .line },
        // The window moved over the text, also if the last line ends too.
        .{ "aaa\nbbb\nccc", 8, "bbb\nccc\nddd", 8, .scrolled },
        .{ "bbb\nccc\nddd", 0, "aaa\nbbb\nccc", 0, .scrolled },
        .{ "a\nb\nc\nd", 6, "c\nd\ne\nf", 6, .scrolled },
        .{ "a\nb\nc\nd\n", 6, "b\nc\nd\ne\n", 6, .scrolled },
        .{ "b\nc\nd\n\n", 0, "a\nb\nc\nd\n", 0, .scrolled },
        // By a page, with two lines left, and by more
        .{ "a\nb\nc\nd\ne\nf", 0, "e\nf\ng\nh\ni\nj", 0, .scrolled },
        .{ "e\nf\ng\nh\ni\nj", 0, "a\nb\nc\nd\ne\nf", 0, .scrolled },
        .{ "a\nb\nc\nd\n\nf", 0, "\nf\ng\nh\ni\nj", 0, .scrolled },
        .{ "a\nb\nc\n}\n", 0, "d\n}\n\ne\nf\ng\nh\n", 0, .scrolled },
        .{ "a\nb\nc\nd", 6, "d\ne\nf\ng", 6, .none },
        // Too short to tell
        .{ "a\nb", 0, "c\nd", 0, .none },
        .{ "a\nb\nc", 0, "", 0, .none },
        // Edits
        .{ text, 0, "X" ++ text, 1, .none },
        .{ "abc", 2, "abd", 3, .none },
        .{ "a\n\n", 0, "\n\nb", 0, .none },
        .{ "", 0, "a", 1, .none },
        // Among lines that are alike
        .{ "foo\nfoo", 3, "foox\nfoo", 4, .none },
        .{ "}\n}\n}", 0, " }\n}\n}", 1, .none },
        .{ "x}\n}\n}", 1, "}\n}\n}", 0, .none },
        // A line more or less in the middle, or near the top of a window
        .{ "a\nb\nc\nd", 2, "a\nc\nd\ne", 2, .none },
        .{ "a\nb\nc", 1, "a\n\nb\nc", 2, .none },
        .{ "a\nb\nc\nd\ne\nf\ng\nh", 2, "a\nc\nd\ne\nf\ng\nh\ni", 2, .none },
    }) |case| {
        const before, const old_caret, const after, const caret, const want = case;
        errdefer std.debug.print("{s} {d} -> {s} {d}\n", .{ before, old_caret, after, caret });
        try testing.expectEqual(want, try findMove(arena.allocator(), before, old_caret, after, caret));
    }

    // Too many lines to look through
    const lines: [4000][2]u8 = @splat("a\n".*);
    const many: []const u8 = @ptrCast(&lines);
    const before = try std.mem.concat(arena.allocator(), u8, &.{ many, "b" });
    const after = try std.mem.concat(arena.allocator(), u8, &.{ "b\n", many });
    try testing.expectEqual(.none, try findMove(arena.allocator(), before, 0, after, 0));
}

test "semantic moves: what is at the caret" {
    for ([_]struct { []const u8, usize, Move, []const u8 }{
        .{ "ab\ncd e\n", 4, .line, "cd e" },
        .{ "ab\ncd", 0, .scrolled, "ab" },
        // The end of a line is still in it.
        .{ "ab\ncd", 2, .line, "ab" },
        .{ "ab\ncd", 3, .line, "cd" },
        .{ "a\n\nb", 2, .line, "" },
        .{ "a\n", 2, .line, "" },
        .{ "", 9, .line, "" },
        .{ "use a::b; x", 6, .word, "a::b;" },
        .{ "use a", 0, .word, "use" },
        .{ "use a", 3, .word, " " },
        .{ "use a", 5, .word, "" },
        .{ "aåb", 1, .character, "å" },
        .{ "a\nb", 1, .character, "" },
    }) |case| try testing.expectEqualStrings(case[3], textAt(case[0], case[1], case[2]));
    try testing.expectEqual(6, byteOffset("\u{1F680}åb", 2));
    try testing.expectEqual(2, byteOffset("å", 9));
}
