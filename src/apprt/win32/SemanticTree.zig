//! What UI Automation clients see of the tree that a program describes its
//! interface with (OSC 508, https://osc508.github.io/spec/): the nodes as
//! elements, which one has the focus, and what to tell clients when a new
//! tree comes. Accessibility.zig owns this and its lock, and the COM objects
//! of the nodes are in accessibility.cpp.
//!
//! Nothing here calls Windows or reads a clock. `update` takes the time and
//! returns the events to raise, so that they can go out without a lock.
//!
//! Sync with: `SemanticTreePresenter` in the macOS app and
//! `surface_semantic_tree.zig` in the GTK one. What screen readers on Windows
//! need was worked out in the Windows Terminal version of this.
const SemanticTree = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const osc508 = @import("../../terminal/main.zig").osc508;
const CoreSurface = @import("../../Surface.zig");
const semantic_moves = @import("semantic_moves.zig");
const Snapshot = CoreSurface.SemanticTreeSnapshot;
const Node = osc508.Node;

/// Names an element. A node keeps its instance for as long as it stays in
/// the tree as the same kind of control. A program can use an id again for
/// something else, which has to be another element for clients.
pub const Ref = extern struct {
    id: u32 = 0,
    instance: u32 = 0,
    /// One of the node's custom actions, or 0 for the node itself. Windows has
    /// no list of actions, so each of them is a button in the node, after its
    /// children.
    action: u32 = 0,

    /// The terminal pane, which the tree hangs under.
    pub const pane: Ref = .{};
    /// Speaks the announcements of programs that have no tree. NVDA ignores
    /// notifications from a terminal other than for its text.
    pub const speaker: Ref = .{ .id = 0, .instance = 1 };
    const first_instance = 2;

    fn at(node: Ref, action: osc508.CustomAction) Ref {
        return .{ .id = node.id, .instance = node.instance, .action = action.id };
    }

    pub fn eql(a: Ref, b: Ref) bool {
        return a.id == b.id and a.instance == b.instance and a.action == b.action;
    }
};

/// UI Automation's control types.
pub const ControlType = enum(i32) {
    button = 50000,
    checkbox = 50002,
    combobox = 50003,
    edit = 50004,
    hyperlink = 50005,
    image = 50006,
    list_item = 50007,
    list = 50008,
    menu = 50009,
    menu_bar = 50010,
    menu_item = 50011,
    progress_bar = 50012,
    radio_button = 50013,
    scroll_bar = 50014,
    slider = 50015,
    spinner = 50016,
    status_bar = 50017,
    tab = 50018,
    tab_item = 50019,
    text = 50020,
    tool_bar = 50021,
    tool_tip = 50022,
    tree = 50023,
    tree_item = 50024,
    group = 50026,
    data_grid = 50028,
    data_item = 50029,
    document = 50030,
    pane = 50033,
    table = 50036,
    separator = 50038,

    /// These follow the ARIA mappings that browsers use,
    /// https://www.w3.org/TR/core-aam/. But a tabpanel is a pane there, and
    /// NVDA leaves out what a pane is called.
    const roles = std.StaticStringMap(ControlType).initComptime(.{
        .{ "alertdialog", .pane },           .{ "button", .button },
        .{ "cell", .data_item },             .{ "checkbox", .checkbox },
        .{ "code", .text },                  .{ "columnheader", .data_item },
        .{ "combobox", .combobox },          .{ "dialog", .pane },
        .{ "document", .document },          .{ "grid", .data_grid },
        .{ "gridcell", .data_item },         .{ "heading", .text },
        .{ "image", .image },                .{ "link", .hyperlink },
        .{ "list", .list },                  .{ "listbox", .list },
        .{ "listitem", .list_item },         .{ "menu", .menu },
        .{ "menubar", .menu_bar },           .{ "menuitem", .menu_item },
        .{ "menuitemcheckbox", .menu_item }, .{ "menuitemradio", .menu_item },
        .{ "meter", .progress_bar },         .{ "option", .list_item },
        .{ "paragraph", .text },             .{ "progressbar", .progress_bar },
        .{ "radio", .radio_button },         .{ "row", .data_item },
        .{ "rowheader", .data_item },        .{ "scrollbar", .scroll_bar },
        .{ "searchbox", .edit },             .{ "separator", .separator },
        .{ "slider", .slider },              .{ "spinbutton", .spinner },
        .{ "status", .status_bar },          .{ "switch", .button },
        .{ "tab", .tab_item },               .{ "table", .table },
        .{ "tablist", .tab },                .{ "tabpanel", .group },
        .{ "terminal", .document },          .{ "text", .text },
        .{ "textbox", .edit },               .{ "toolbar", .tool_bar },
        .{ "tooltip", .tool_tip },           .{ "tree", .tree },
        .{ "treeitem", .tree_item },
    });

    fn of(node: *const Node) ControlType {
        // A combo box that takes typing is an edit control, as the one inside
        // a native combo box is. NVDA echoes typing in nothing else.
        if (eql(node.role, "combobox") and isTextField(node)) return .edit;
        // Narrator skips text elements inside another one, and only read the
        // links between them. As in Chromium, a paragraph that only holds
        // others is a group. Without a name it is left out, so what is in it
        // is read as if it were next to what is around it. One with words of
        // its own is still text, because the name of a group could be said
        // each time the focus comes into it.
        if (isParagraphOfNodes(node)) return .group;
        return roles.get(node.role) orelse .group;
    }
};

/// The properties and events of UI Automation that change.
pub const Property = enum(i32) {
    name = 30005,
    is_enabled = 30010,
    help_text = 30013,
    item_status = 30026,
    value = 30045,
    range_value = 30047,
    expand_state = 30070,
    is_selected = 30079,
    toggle_state = 30086,
    is_data_valid = 30103,
};
pub const EventId = enum(i32) {
    focus_changed = 20005,
    removed_from_selection = 20011,
    selected = 20012,
    text_selection_changed = 20014,
    text_changed = 20015,
};
pub const Processing = enum(c_int) { important_all, important_most_recent, all, most_recent };

/// Something to tell clients. Text belongs to `Events`.
pub const Event = union(enum) {
    structure_changed,
    plain: struct { ref: Ref, id: EventId },
    string: struct { ref: Ref, property: Property, old: []const u8, new: []const u8 },
    /// A boolean or an enum.
    integer: struct { ref: Ref, property: Property, old: i32, new: i32 },
    number: struct { ref: Ref, property: Property, old: f64, new: f64 },
    notification: struct { ref: Ref, processing: Processing, text: []const u8 },
};

pub const Events = struct {
    arena: ArenaAllocator,
    list: std.ArrayList(Event) = .empty,

    pub fn init(gpa: Allocator) Events {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Events) void {
        self.arena.deinit();
    }

    fn add(self: *Events, event: Event) Allocator.Error!void {
        const alloc = self.arena.allocator();
        var copy = event;
        switch (copy) {
            .string => |*v| {
                v.old = try alloc.dupe(u8, v.old);
                v.new = try alloc.dupe(u8, v.new);
            },
            .notification => |*v| v.text = try alloc.dupe(u8, v.text),
            else => {},
        }
        try self.list.append(alloc, copy);
    }
};

/// When to say something that keeps changing. What follows a key press is an
/// answer to it, so that is said at once. Anything else waits a second after
/// the last time, or it would never stop talking.
const Pace = struct {
    said_at: ?u64 = null,

    const gap_after_key = 100;
    const gap = 1000;

    /// How long to wait, in milliseconds.
    fn wait(self: Pace, now: u64, key_at: u64) u64 {
        const said_at = self.said_at orelse return 0;
        return (said_at + @as(u64, if (key_at > said_at) gap_after_key else gap)) -| now;
    }
};

/// How long what a program has to say waits after the focus has moved, because
/// a screen reader would cut it off to say what has the focus now. When the
/// focus leaves a menu, JAWS only starts on that after 250 to 300 ms.
const FocusGap = struct {
    until: u64 = 0,

    const gap = 150;
    const gap_after_menu = 500;

    /// An earlier wait still holds when the focus moves on during it.
    fn moved(self: *FocusGap, now: u64, leaves_menu: bool) void {
        self.until = @max(self.until, now + @as(u64, if (leaves_menu) gap_after_menu else gap));
    }

    /// How long to wait, in milliseconds.
    fn wait(self: FocusGap, now: u64) u64 {
        return self.until -| now;
    }
};

/// A tree as of an update. Everything in it is in `arena`.
const View = struct {
    arena: ArenaAllocator,
    snapshot: Snapshot,
    nodes: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
    /// What is shown, in the order of reading.
    order: std.ArrayList(*const Node) = .empty,
    /// The row of the viewport that bounds count from.
    top: i64,

    const Entry = struct {
        node: *const Node,
        type: ControlType,
        /// 0 until it is given one.
        instance: u32 = 0,
        /// 0 for the root.
        parent: u32 = 0,
    };

    fn get(self: *const View, id: u32) ?*const Node {
        return if (self.nodes.getPtr(id)) |entry| entry.node else null;
    }

    fn ref(self: *const View, id: u32) ?Ref {
        const entry = self.nodes.getPtr(id) orelse return null;
        return if (entry.instance == 0) null else .{ .id = id, .instance = entry.instance };
    }

    /// The custom actions that the program would do, which are elements too.
    fn customActions(self: *const View, id: u32) []const osc508.CustomAction {
        const node = self.get(id) orelse return &.{};
        return if (node.disabled or !self.snapshot.accepts.numeric) &.{} else node.custom_actions;
    }

    fn shown(self: *const View, id: u32) bool {
        return self.ref(id) != null;
    }

    fn replaces(self: *const View) bool {
        return self.snapshot.tree.presentation == .replace;
    }
};

gpa: Allocator,
/// Null without a tree.
view: ?View = null,
next_instance: u32 = Ref.first_instance,
/// Whether the speaker is needed, and so an element of the pane.
has_speaker: bool = false,
/// The element with the focus. The pane itself if that has it, or if nothing
/// in the pane does.
focus: Ref = .pane,
focus_gap: FocusGap = .{},
/// When it got there.
focus_at: u64 = 0,
/// The choice that the user made in a field last, which a screen reader says by itself.
choice: struct { hash: u64 = Said.no_text, at: u64 = 0 } = .{},
/// Whether that is a menu item. The view may have lost it by the time it moves.
focus_in_menu: bool = false,
/// The name of it that clients know.
focus_name: std.ArrayList(u8) = .empty,
focus_name_pace: Pace = .{},
/// The current item of a text field that keeps the focus, and what was said.
active: ?Said = null,
live: std.AutoHashMapUnmanaged(u32, Said) = .empty,
/// The moves of the caret in the text with the focus.
moves: semantic_moves.Watch = .{},
/// The text that clients were last told about, while a key that is held down
/// keeps its caret moving.
held: ?HeldText = null,
/// Until when only alerts are announced.
quiet_until: u64 = 0,
/// What waits to be announced, with the current item of a text field first.
news_item: std.ArrayList(u8) = .empty,
/// What a key changed about the focus that not every screen reader says by itself. Only the
/// latest counts, such as the last of the lines that a held key scrolls by.
news_answer: std.ArrayList(u8) = .empty,
news: std.ArrayList([]const u8) = .empty,
news_assertive: bool = false,
news_pace: Pace = .{},
/// What can be a choice whose field is yet to change waits until then.
news_hold: u64 = 0,

const Said = struct {
    id: u32,
    hash: u64 = no_text,
    pace: Pace = .{},

    const no_text = hashOf("");
    fn hashOf(text: []const u8) u64 {
        return std.hash.Wyhash.hash(0, text);
    }
};

const HeldText = struct {
    ref: Ref,
    /// Owned.
    value: ?[]const u8,
    sel: @FieldType(osc508.Node, "sel"),
};

pub fn init(gpa: Allocator) SemanticTree {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *SemanticTree) void {
    if (self.view) |*view| view.arena.deinit();
    self.focus_name.deinit(self.gpa);
    self.live.deinit(self.gpa);
    self.clearHeld();
    self.clearNews();
    self.news_item.deinit(self.gpa);
    self.news_answer.deinit(self.gpa);
    self.news.deinit(self.gpa);
    self.* = undefined;
}

pub const Input = struct {
    /// The tree, allocated with the arena that goes with it.
    snapshot: ?Snapshot = null,
    announcements: []const osc508.Announcement = &.{},
    now: u64,
    /// When the user last pressed a key, and whether that key moves through
    /// a list.
    key_at: u64 = 0,
    key_moves: bool = false,
    /// The last key that does something by itself, unlike Shift, and when that
    /// was.
    text_key: semantic_moves.Key = .moves,
    text_key_at: u64 = 0,
    pane_focused: bool = true,
    /// The pane got the focus since the last update, and clients were not
    /// told about it.
    pane_gained_focus: bool = false,
};

/// Take the latest tree, and append what to tell clients to `events`. Always
/// takes `arena`. Returns the milliseconds after which to update again, for
/// what has to wait, or null.
pub fn update(self: *SemanticTree, arena: ArenaAllocator, input: Input, events: *Events) Allocator.Error!?u64 {
    const next = try self.buildView(arena, input.snapshot);
    var old = self.view;
    self.view = next;
    defer if (old) |*view| view.arena.deinit();
    const before: ?*const View = if (old) |*view| view else null;
    const view: ?*const View = if (self.view) |*v| v else null;

    if (try structureChanged(events.arena.allocator(), before, view)) try events.add(.structure_changed);
    var wait: Wait = .{};
    const moved_to = try self.followCaret(before, view, input, events, &wait);
    if (before != null and view != null) {
        for (view.?.order.items) |node| {
            const ref = view.?.ref(node.id).?;
            if (!ref.eql(before.?.ref(node.id) orelse continue)) continue;
            const was = before.?.get(node.id).?;
            const answers = ref.eql(self.focus) and node.id == focusOf(view.?) and self.answersKey(input);
            const described = answers and try isOnlyDescribed(events.arena.allocator(), before.?, was, view.?, node);
            if (described) try self.setAnswer(try helpText(events.arena.allocator(), view.?, node));
            if (answers and input.key_moves and eql(node.role, "combobox") and isTextField(node)) {
                const value = node.value orelse "";
                if (!eql(was.value orelse "", value)) {
                    self.choice = .{ .hash = Said.hashOf(value), .at = input.now };
                    self.dropNews(value);
                }
            }
            const arrives = input.pane_focused and eql(node.role, "option") and node.id == focusOf(view.?) and !ref.eql(self.focus);
            try self.addTextChanges(events, ref, was, node, input.now);
            try addChanges(events, ref, before.?, was, view.?, node, .{ .described = described, .arrives = arrives });
        }
    }
    // The text went, or has become something else.
    if (self.held) |held| if (view == null or !held.ref.eql(view.?.ref(held.ref.id) orelse .pane)) self.clearHeld();

    if (view) |v| {
        try self.updateShown(before, v, input, events, &wait);
    } else {
        self.live.clearRetainingCapacity();
        self.active = null;
        const had_focus = self.focus.id != 0;
        try self.setFocus(.pane, input, events);
        if (!had_focus and input.pane_gained_focus and input.pane_focused)
            try events.add(.{ .plain = .{ .ref = .pane, .id = .focus_changed } });
    }
    if (moved_to) |text| try self.addNews(text, false);
    for (input.announcements) |a| {
        // Programs also announce a new choice, as not every terminal reads it. That can come
        // just before the field changes too, as in ncurses.
        const is_choice = input.now -| self.choice.at < 500 and Said.hashOf(a.text) == self.choice.hash;
        if (is_choice) continue;
        try self.addNews(a.text, a.assertive);
        if (self.canChoose(input)) self.news_hold = input.now + 60;
    }
    try self.announce(input, events, &wait);
    return wait.ms;
}

/// What is at the caret now, if a key such as j moved it there and it is time
/// to say so.
fn followCaret(
    self: *SemanticTree,
    before: ?*const View,
    view: ?*const View,
    input: Input,
    events: *Events,
    wait: *Wait,
) Allocator.Error!?[]const u8 {
    self.moves.pressed(input.text_key, input.text_key_at);
    const node, const was = nodes: {
        const a = before orelse break :nodes null;
        const b = view orelse break :nodes null;
        // Only while it keeps the focus. What a screen reader says about that
        // has the line too.
        const id = b.snapshot.tree.focus;
        if (!input.pane_focused or id != self.focus.id or !self.focus.eql(b.ref(id) orelse .pane)) break :nodes null;
        const was = a.get(id) orelse break :nodes null;
        const node = b.get(id).?;
        break :nodes if (hasText(was) and hasText(node)) .{ node, was } else null;
    } orelse {
        self.moves.clear();
        return null;
    };
    try self.moves.changed(events.arena.allocator(), was, node, input.now);
    const ms = self.moves.wait(input.now) orelse return null;
    if (ms > 0) {
        wait.atMost(ms);
        return null;
    }
    return self.moves.take(node, input.now);
}

/// The shortest of the waits.
const Wait = struct {
    ms: ?u64 = null,

    fn atMost(self: *Wait, ms: u64) void {
        self.ms = @min(self.ms orelse ms, ms);
    }

    /// Whether it is time to say something again. If not, there will be
    /// another update when it is.
    fn may(self: *Wait, pace: *Pace, input: Input) bool {
        const ms = pace.wait(input.now, input.key_at);
        if (ms > 0) {
            self.atMost(ms);
            return false;
        }
        pace.said_at = input.now;
        return true;
    }
};

fn buildView(self: *SemanticTree, arena: ArenaAllocator, snapshot: ?Snapshot) Allocator.Error!?View {
    var view: View = .{ .arena = arena, .snapshot = undefined, .top = 0 };
    errdefer view.arena.deinit();
    view.snapshot = snapshot orelse {
        view.arena.deinit();
        return null;
    };
    const alloc = view.arena.allocator();
    const tree = &view.snapshot.tree;
    tree.nodes = try withGroupText(alloc, tree);
    if (tree.region) |region|
        view.top = @as(i64, view.snapshot.grid.cursor_row) - @as(i64, region.above());

    try view.nodes.ensureTotalCapacity(alloc, @intCast(tree.nodes.len));
    for (tree.nodes) |*node| view.nodes.putAssumeCapacity(node.id, .{ .node = node, .type = .of(node) });
    for (tree.nodes) |*node| for (node.children) |child| {
        if (view.nodes.getPtr(child)) |entry| entry.parent = node.id;
    };

    var todo: std.ArrayList(u32) = .empty;
    try todo.append(alloc, tree.root);
    while (todo.pop()) |id| {
        const entry = view.nodes.getPtr(id) orelse continue;
        if (entry.instance != 0) continue;
        entry.instance = instance: {
            if (self.view) |*old| if (old.nodes.getPtr(id)) |was| {
                if (was.instance != 0 and was.type == entry.type and eql(was.node.role, entry.node.role))
                    break :instance was.instance;
            };
            const new = self.next_instance;
            self.next_instance = if (new == std.math.maxInt(u32)) Ref.first_instance else new + 1;
            break :instance new;
        };
        try view.order.append(alloc, entry.node);
        try appendReversed(alloc, &todo, entry.node.children);
    }
    if (!view.shown(tree.root)) {
        view.arena.deinit();
        return null;
    }
    return view;
}

/// The id of the text inside the node with this id. Programs can use any id,
/// but hardly do such large ones.
fn groupTextId(id: u32) u32 {
    return id ^ (1 << 31);
}

/// The nodes, with the text of each alert, log, timer, note and figure moved
/// from its value to a text node inside it, as in a browser. They are groups,
/// and Narrator does not say the value of a group, or read one that has a name
/// and nothing in it.
///
/// What the user can move the focus to keeps it, because a screen reader says
/// the value of what has the focus, and what changes about it, but not the text
/// inside it. So does text with a caret.
fn withGroupText(alloc: Allocator, tree: *const osc508.Tree.Snapshot) Allocator.Error![]const Node {
    var ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var nodes: std.ArrayList(Node) = .empty;
    for (tree.nodes, 0..) |*node, i| {
        const is_group = isGroupWithValue(node) or (eql(node.role, "alert") and !isEmpty(node.value));
        if (!is_group or node.sel != null or node.actions.len > 0 or node.id == tree.focus) continue;
        if (nodes.items.len == 0) {
            try ids.ensureTotalCapacity(alloc, @intCast(tree.nodes.len));
            for (tree.nodes) |*other| ids.putAssumeCapacity(other.id, {});
            try nodes.appendSlice(alloc, tree.nodes);
        }
        const text: Node = .{
            .id = groupTextId(node.id),
            .role = "text",
            .value = node.value,
            .bounds = node.bounds,
        };
        if (ids.contains(text.id)) continue;
        const children = try alloc.alloc(u32, node.children.len + 1);
        children[0] = text.id;
        @memcpy(children[1..], node.children);
        nodes.items[i].value = null;
        nodes.items[i].children = children;
        try nodes.append(alloc, text);
    }
    return if (nodes.items.len > 0) nodes.items else tree.nodes;
}

/// The text inside a node that its value was moved to, or null. A program that
/// sends the same thing by itself means the same with it.
fn groupText(view: *const View, node: *const Node) ?[]const u8 {
    if (node.children.len == 0 or node.children[0] != groupTextId(node.id)) return null;
    if (!isAny(node.role, &.{ "alert", "log", "timer", "note", "figure" })) return null;
    const text = view.get(node.children[0]) orelse return null;
    return if (eql(text.role, "text")) text.value else null;
}

fn structureChanged(tmp: Allocator, before: ?*const View, now: ?*const View) Allocator.Error!bool {
    const a = before orelse return now != null;
    const b = now orelse return true;
    // Everything that is shown is reached from the roots, so comparing the
    // children on the way finds every difference.
    var todo: std.ArrayList(u32) = .empty;
    defer todo.deinit(tmp);
    if (a.snapshot.tree.root != b.snapshot.tree.root) return true;
    try todo.append(tmp, b.snapshot.tree.root);
    while (todo.pop()) |id| {
        const was = a.ref(id);
        const is = b.ref(id);
        if (was == null and is == null) continue;
        if (was == null or is == null or !was.?.eql(is.?)) return true;
        const children = b.get(id).?.children;
        if (!std.mem.eql(u32, a.get(id).?.children, children)) return true;
        const actions = b.customActions(id);
        const old = a.customActions(id);
        if (actions.len != old.len) return true;
        for (actions, old) |x, y| if (x.id != y.id or !eql(x.label, y.label)) return true;
        try todo.appendSlice(tmp, children);
    }
    return false;
}

/// Whether the user pressed a key since the focus came here, so that what
/// changes now is likely to come of it.
fn answersKey(self: *const SemanticTree, input: Input) bool {
    return input.pane_focused and input.key_at > self.focus_at and input.now -| input.key_at < 1000;
}

/// Whether the user may have just made a choice in a combo box that can be typed in.
fn canChoose(self: *const SemanticTree, input: Input) bool {
    if (!input.key_moves or self.focus.id == 0 or !self.answersKey(input)) return false;
    const view = if (self.view) |*view| view else return false;
    const node = view.get(focusOf(view)).?;
    return eql(node.role, "combobox") and isTextField(node);
}

/// Whether a node that the user isn't typing in has a new description and
/// nothing else, such as "lines 2 to 9 of 59" after scrolling. NVDA listens for
/// a new help text, but JAWS and Narrator do not, so it is announced.
fn isOnlyDescribed(tmp: Allocator, before: *const View, was: *const Node, now: *const View, is: *const Node) Allocator.Error!bool {
    if (isTextField(is) or is.sel != null or is.invalid or livenessOf(is) != .off) return false;
    const text = try helpText(tmp, now, is);
    return text.len > 0 and !eql(text, try helpText(tmp, before, was)) and
        eql(try nameOf(tmp, before, was), try nameOf(tmp, now, is)) and
        eql(was.value orelse "", is.value orelse "") and was.num == is.num and
        std.meta.eql(was.checked, is.checked) and std.meta.eql(was.pressed, is.pressed) and
        was.expanded == is.expanded and was.selected == is.selected;
}

/// What clients get to know in another way.
const Told = struct {
    /// The new description is announced.
    described: bool = false,
    /// It is an option that the focus moves to. A screen reader then says that it
    /// is selected, and NVDA and Narrator can say all of it again for the event.
    arrives: bool = false,
};

/// What is different about the value of a node, or the caret in it. This waits
/// while the caret keeps moving, and then goes from what was last told.
fn addTextChanges(self: *SemanticTree, events: *Events, ref: Ref, was: *const Node, is: *const Node, now: u64) Allocator.Error!void {
    const is_held = if (self.held) |held| held.ref.eql(ref) else false;
    if (ref.eql(self.focus) and (self.moves.wait(now) orelse 0) > 0) {
        if (is_held) return;
        const value = if (was.value) |v| try self.gpa.dupe(u8, v) else null;
        self.clearHeld();
        self.held = .{ .ref = ref, .value = value, .sel = was.sel };
        return;
    }
    const old = if (is_held) self.held.?.value else was.value;
    const sel = if (is_held) self.held.?.sel else was.sel;
    defer if (is_held) self.clearHeld();

    // Not for a spin button's number, because Narrator would say it twice, for
    // this and for the range value.
    if (old != null and is.value != null) try addString(events, ref, .value, old.?, is.value.?);
    if (!hasText(was) or !hasText(is)) return;
    const edited = !std.mem.eql(u8, old orelse "", is.value orelse "");
    if (edited) try events.add(.{ .plain = .{ .ref = ref, .id = .text_changed } });
    if (edited or !std.meta.eql(sel, is.sel))
        try events.add(.{ .plain = .{ .ref = ref, .id = .text_selection_changed } });
}

fn clearHeld(self: *SemanticTree) void {
    const held = self.held orelse return;
    if (held.value) |value| self.gpa.free(value);
    self.held = null;
}

/// What is different about a node, except for its name, its value and the
/// caret in it.
fn addChanges(
    events: *Events,
    ref: Ref,
    before: *const View,
    was: *const Node,
    now: *const View,
    is: *const Node,
    told: Told,
) Allocator.Error!void {
    const tmp = events.arena.allocator();
    // The description can be the text of another node, so it can change when
    // this one does not. It is not the full description as well, because JAWS
    // reads the whole field again whenever that changes.
    if (!told.described) try addString(events, ref, .help_text, try helpText(tmp, before, was), try helpText(tmp, now, is));
    try addString(events, ref, .item_status, busyWord(was), busyWord(is));
    const enabled = @intFromBool(!is.disabled);
    try addInteger(events, ref, .is_enabled, @intFromBool(!was.disabled), enabled);
    try addInteger(events, ref, .is_data_valid, @intFromBool(!was.invalid), @intFromBool(!is.invalid));
    // NVDA does not listen for that. It reads all of the states again when it
    // is told about this one.
    if (was.invalid != is.invalid and was.disabled == is.disabled)
        try events.add(.{ .integer = .{ .ref = ref, .property = .is_enabled, .old = enabled, .new = enabled } });
    if (was.num != null and is.num != null and was.num.? != is.num.?)
        try events.add(.{ .number = .{ .ref = ref, .property = .range_value, .old = was.num.?, .new = is.num.? } });
    if (toggleState(was)) |a| if (toggleState(is)) |b| try addInteger(events, ref, .toggle_state, a, b);
    if (was.expanded != null and is.expanded != null)
        try addInteger(events, ref, .expand_state, expandState(was), expandState(is));
    const selected = selectionState(is) orelse false;
    // A radio button that is no longer checked waits for addUnchecked.
    if ((selectionState(was) orelse false) != selected and (selected or !eql(is.role, "radio"))) {
        try addInteger(events, ref, .is_selected, @intFromBool(!selected), @intFromBool(selected));
        if (selected and !told.arrives) try events.add(.{ .plain = .{ .ref = ref, .id = .selected } });
    }
}

/// The radio buttons that are no longer checked. This goes after the focus,
/// because Narrator says "non-selected" about one that still has it.
fn addUnchecked(events: *Events, before: *const View, now: *const View) Allocator.Error!void {
    for (now.order.items) |is| {
        const ref = now.ref(is.id).?;
        if (!eql(is.role, "radio") or !ref.eql(before.ref(is.id) orelse continue)) continue;
        if (!(selectionState(before.get(is.id).?) orelse false) or (selectionState(is) orelse false)) continue;
        try addInteger(events, ref, .is_selected, 1, 0);
        try events.add(.{ .plain = .{ .ref = ref, .id = .removed_from_selection } });
    }
}

fn addString(events: *Events, ref: Ref, property: Property, old: []const u8, new: []const u8) Allocator.Error!void {
    if (std.mem.eql(u8, old, new)) return;
    try events.add(.{ .string = .{ .ref = ref, .property = property, .old = old, .new = new } });
}

fn addInteger(events: *Events, ref: Ref, property: Property, old: i32, new: i32) Allocator.Error!void {
    if (old == new) return;
    try events.add(.{ .integer = .{ .ref = ref, .property = property, .old = old, .new = new } });
}

/// The focused node, or the item that a list which keeps the focus says is current.
fn focusOf(view: *const View) u32 {
    const tree = &view.snapshot.tree;
    const focus = if (view.shown(tree.focus)) tree.focus else tree.root;
    const node = view.get(focus).?;
    if (isTextField(node)) return focus;
    const active = node.active orelse return focus;
    return if (view.shown(active)) active else focus;
}

/// The focus, names and live regions of a tree that is shown.
fn updateShown(
    self: *SemanticTree,
    before: ?*const View,
    view: *const View,
    input: Input,
    events: *Events,
    wait: *Wait,
) Allocator.Error!void {
    const tmp = events.arena.allocator();
    const tree = &view.snapshot.tree;

    const focus = focusOf(view);
    const focused = view.get(if (view.shown(tree.focus)) tree.focus else tree.root).?;
    const active: ?u32 = active: {
        const id = focused.active orelse break :active null;
        break :active if (view.shown(id)) id else null;
    };

    // Ticking an item often changes a count too, and opening something a
    // status. A screen reader says those first, or only those, unless they
    // come a little later.
    if (before) |b| if (focus == self.focus.id) if (b.get(focus)) |was| {
        const is = view.get(focus).?;
        if (was.checked != is.checked or was.expanded != is.expanded) self.quiet_until = @max(self.quiet_until, input.now + 150);
    };
    try self.setFocus(if (input.pane_focused) view.ref(focus).? else .pane, input, events);
    if (before) |b| try addUnchecked(events, b, view);

    // Names come after the focus, so that a screen reader does not say the
    // new name of something the user has just left.
    if (before) |b| for (view.order.items) |node| {
        const ref = view.ref(node.id).?;
        if (ref.eql(self.focus) or !ref.eql(b.ref(node.id) orelse continue)) continue;
        try addString(events, ref, .name, try nameOf(tmp, b, b.get(node.id).?), try nameOf(tmp, view, node));
    };
    // It does say that of what has the focus, but not all of fifty.
    if (self.focus.id != 0) {
        const latest = try nameOf(tmp, view, view.get(self.focus.id).?);
        if (!std.mem.eql(u8, latest, self.focus_name.items) and wait.may(&self.focus_name_pace, input)) {
            try addString(events, self.focus, .name, self.focus_name.items, latest);
            try self.setFocusName(latest);
        }
    }

    // The focus stays in a text field while the user moves through a list
    // that it filters, so they would not hear the current item without this.
    if (active != null and isTextField(focused)) {
        const text = try textOf(tmp, view, active.?);
        const hash = Said.hashOf(text);
        var said = self.active orelse Said{ .id = 0 };
        if ((said.id != active.? or said.hash != hash) and wait.may(&said.pace, input)) {
            self.news_item.clearRetainingCapacity();
            try self.news_item.appendSlice(self.gpa, text);
            said.id = active.?;
            said.hash = hash;
        }
        self.active = said;
    } else self.active = null;

    try self.updateLive(before == null, view, input, events, wait);
}

fn updateLive(
    self: *SemanticTree,
    first: bool,
    view: *const View,
    input: Input,
    events: *Events,
    wait: *Wait,
) Allocator.Error!void {
    var live: std.AutoHashMapUnmanaged(u32, Said) = .empty;
    errdefer live.deinit(self.gpa);
    for (view.order.items) |node| {
        const liveness = livenessOf(node);
        if (liveness == .off) continue;
        const old = self.live.get(node.id);
        var said = old orelse Said{ .id = node.id };
        const text = try liveTextOf(events.arena.allocator(), view, node.id);
        const hash = Said.hashOf(text);

        // A screen reader says by itself what changes about the focus, other
        // than text it can edit. And what is there when a program appears is
        // not news.
        const heard = node.id == self.focus.id and !hasText(node);
        if (heard or text.len == 0 or (old == null and first)) {
            said.hash = hash;
        } else if (said.hash != hash) {
            if (liveness != .assertive and input.now < self.quiet_until) {
                wait.atMost(self.quiet_until - input.now);
            } else if (wait.may(&said.pace, input)) {
                said.hash = hash;
                try self.addNews(text, liveness == .assertive);
            }
        }
        try live.put(self.gpa, node.id, said);
    }
    self.live.deinit(self.gpa);
    self.live = live;
}

fn setFocus(self: *SemanticTree, ref: Ref, input: Input, events: *Events) Allocator.Error!void {
    if (self.focus.eql(ref)) return;
    const leaves_menu = self.focus_in_menu;
    self.focus_in_menu = if (ref.id == 0) false else self.view.?.nodes.getPtr(ref.id).?.type == .menu_item;
    self.focus = ref;
    self.focus_at = input.now;
    self.news_answer.clearRetainingCapacity();
    self.focus_gap.moved(input.now, leaves_menu and !self.focus_in_menu);
    // Live regions are looked at again after the longer wait, so only what
    // they say by then is said.
    if (leaves_menu and !self.focus_in_menu) self.quiet_until = @max(self.quiet_until, self.focus_gap.until);
    self.focus_name_pace = .{};
    if (ref.id != 0) {
        const view = &self.view.?;
        try self.setFocusName(try nameOf(events.arena.allocator(), view, view.get(ref.id).?));
    } else if (!input.pane_focused) return;
    try events.add(.{ .plain = .{ .ref = ref, .id = .focus_changed } });
}

fn setFocusName(self: *SemanticTree, text: []const u8) Allocator.Error!void {
    try self.focus_name.ensureTotalCapacity(self.gpa, text.len);
    self.focus_name.clearRetainingCapacity();
    self.focus_name.appendSliceAssumeCapacity(text);
}

fn setAnswer(self: *SemanticTree, text: []const u8) Allocator.Error!void {
    self.news_answer.clearRetainingCapacity();
    try self.news_answer.appendSlice(self.gpa, text);
}

fn addNews(self: *SemanticTree, text: []const u8, assertive: bool) Allocator.Error!void {
    if (text.len == 0) return;
    const copy = try self.gpa.dupe(u8, text);
    errdefer self.gpa.free(copy);
    // Of a flood, the last few are enough.
    if (self.news.items.len == 4) self.gpa.free(self.news.orderedRemove(0));
    try self.news.append(self.gpa, copy);
    self.news_assertive = self.news_assertive or assertive;
}

/// Leave out what has not been announced yet and is now said in another way.
fn dropNews(self: *SemanticTree, text: []const u8) void {
    var i: usize = 0;
    while (i < self.news.items.len) {
        if (eql(self.news.items[i], text)) self.gpa.free(self.news.orderedRemove(i)) else i += 1;
    }
    if (self.news.items.len == 0) self.news_assertive = false;
}

fn clearNews(self: *SemanticTree) void {
    for (self.news.items) |text| self.gpa.free(text);
    self.news.clearRetainingCapacity();
    self.news_item.clearRetainingCapacity();
    self.news_answer.clearRetainingCapacity();
    self.news_assertive = false;
}

/// Only the pane in use gets to speak. It speaks through the node with the
/// focus, or through the speaker.
fn announce(self: *SemanticTree, input: Input, events: *Events, wait: *Wait) Allocator.Error!void {
    if (!input.pane_focused) self.clearNews();
    if (self.news_item.items.len == 0 and self.news_answer.items.len == 0 and self.news.items.len == 0) return;

    // Everything goes in one notification, and not right after another. Of
    // several at the same moment, UI Automation only passes the first on to
    // clients that let it coalesce events, as NVDA does. What comes with a
    // new focus is held back too.
    const ms = @max(self.news_pace.wait(input.now, input.now), self.focus_gap.wait(input.now), self.news_hold -| input.now);
    if (ms > 0) return wait.atMost(ms);
    self.news_pace.said_at = input.now;

    // NVDA reads the line of a text field again after an arrow key, in case
    // the caret moved to another. When the key was for the list, this cuts
    // that short. After typing, it would cut off the echo of the key.
    // A held key only leaves time for the last answer.
    const interrupts = (self.news_item.items.len > 0 or self.news_answer.items.len > 0) and input.key_moves;
    var text: std.ArrayList(u8) = .empty;
    const tmp = events.arena.allocator();
    try text.appendSlice(tmp, self.news_item.items);
    try appendPart(tmp, &text, self.news_answer.items, ", ");
    for (self.news.items) |news| try appendPart(tmp, &text, news, ", ");

    var ref = self.focus;
    if (ref.id == 0) {
        ref = .speaker;
        if (!self.has_speaker) {
            self.has_speaker = true;
            if (self.view == null) try events.add(.structure_changed);
        }
    }
    try events.add(.{ .notification = .{
        .ref = ref,
        .processing = if (interrupts)
            (if (self.news_assertive) .important_most_recent else .most_recent)
        else
            (if (self.news_assertive) .important_all else .all),
        .text = text.items,
    } });
    self.clearNews();
}

//---------------------------------------------------------------
// What clients ask

/// Whether the tree stands in for the text of the pane, which would say
/// everything twice.
pub fn replacesText(self: *const SemanticTree) bool {
    return if (self.view) |*view| view.replaces() else false;
}

pub const Direction = enum(c_int) { parent, next, previous, first_child, last_child };

/// The element next to another one, or null if there is none.
pub fn navigate(self: *const SemanticTree, from: Ref, direction: Direction) error{Closed}!?Ref {
    if (from.id == 0) {
        if (!from.eql(.pane)) return if (direction == .parent) .pane else null;
        if (direction != .first_child and direction != .last_child) return null;
        if (self.view) |*view| return view.ref(view.snapshot.tree.root);
        return if (self.has_speaker) .speaker else null;
    }
    const view, const entry = try self.find(from);
    const actions = view.customActions(from.id);
    if (from.action != 0) {
        const node: Ref = .{ .id = from.id, .instance = from.instance };
        const i = indexOfAction(actions, from.action) orelse return error.Closed;
        return switch (direction) {
            .parent => node,
            .next => for (i + 1..actions.len) |j| {
                if (indexOfAction(actions, actions[j].id) == j) break node.at(actions[j]);
            } else null,
            .previous => if (i > 0) lastAction(node, actions[0..i]) else lastChild(view, entry.node),
            .first_child, .last_child => null,
        };
    }
    switch (direction) {
        .parent => return if (entry.parent == 0 or from.id == view.snapshot.tree.root) .pane else view.ref(entry.parent),
        .first_child => {
            for (entry.node.children) |id| if (view.ref(id)) |ref| return ref;
            return if (actions.len > 0) from.at(actions[0]) else null;
        },
        .last_child => return lastAction(from, actions) orelse lastChild(view, entry.node),
        .next, .previous => {
            if (from.id == view.snapshot.tree.root) return null;
            const siblings = (view.get(entry.parent) orelse return null).children;
            var i = std.mem.findScalar(u32, siblings, from.id) orelse return null;
            if (direction == .next) {
                for (siblings[i + 1 ..]) |id| if (view.ref(id)) |ref| return ref;
                const around = view.customActions(entry.parent);
                if (around.len > 0) return (view.ref(entry.parent) orelse return null).at(around[0]);
            } else while (i > 0) {
                i -= 1;
                if (view.ref(siblings[i])) |ref| return ref;
            }
            return null;
        },
    }
}

fn lastChild(view: *const View, node: *const Node) ?Ref {
    var i = node.children.len;
    while (i > 0) {
        i -= 1;
        if (view.ref(node.children[i])) |ref| return ref;
    }
    return null;
}

/// A program can use an id twice, by mistake. Only the first one counts, or
/// going to the next element would never end.
fn lastAction(node: Ref, actions: []const osc508.CustomAction) ?Ref {
    var i = actions.len;
    while (i > 0) {
        i -= 1;
        if (indexOfAction(actions, actions[i].id) == i) return node.at(actions[i]);
    }
    return null;
}

fn indexOfAction(actions: []const osc508.CustomAction, id: u32) ?usize {
    for (actions, 0..) |action, i| if (action.id == id) return i;
    return null;
}

/// Whether the user types into the element with the focus.
pub fn focusTakesTyping(self: *const SemanticTree) bool {
    return isTextField(self.nodeOf(self.focus) catch return false);
}

fn find(self: *const SemanticTree, ref: Ref) error{Closed}!struct { *const View, *const View.Entry } {
    const view = if (self.view) |*view| view else return error.Closed;
    const entry = view.nodes.getPtr(ref.id) orelse return error.Closed;
    if (entry.instance == 0 or entry.instance != ref.instance) return error.Closed;
    if (ref.action != 0 and indexOfAction(view.customActions(ref.id), ref.action) == null) return error.Closed;
    return .{ view, entry };
}

pub fn nodeOf(self: *const SemanticTree, ref: Ref) error{Closed}!*const Node {
    return (try self.find(ref))[1].node;
}

/// What a client can ask about an element, other than text. The layout
/// matches accessibility.cpp.
/// What says which kind it is, for the roles that UI Automation has no control
/// type for, and for buttons that open something. accessibility.cpp has the
/// words.
pub const Word = enum(i32) {
    none,
    toggle_switch,
    region,
    alert,
    log,
    timer,
    note,
    figure,
    code,
    menu_button,
    listbox_button,
    tree_button,
    grid_button,
    dialog_button,

    fn of(node: *const Node, named: bool) Word {
        const role = node.role;
        if (eql(role, "button")) return switch (node.has_popup orelse return .none) {
            .menu => .menu_button,
            .listbox => .listbox_button,
            .tree => .tree_button,
            .grid => .grid_button,
            .dialog => .dialog_button,
        };
        if (eql(role, "switch")) return .toggle_switch;
        // Without a name it is only a group, and no place to jump to.
        if (eql(role, "region")) return if (named) .region else .none;
        if (!isAny(role, &.{ "alert", "log", "timer", "note", "figure", "code" })) return .none;
        return std.meta.stringToEnum(Word, role).?;
    }
};

/// Which way it goes, with the numbers of UI Automation. What the program does
/// not say is the usual way for the role, because UI Automation has tab controls
/// and scroll bars always say theirs, and browsers do so for the others.
pub const Orientation = enum(i32) {
    none,
    horizontal,
    vertical,

    fn of(node: *const Node) Orientation {
        if (node.orientation) |v| return switch (v) {
            .horizontal => .horizontal,
            .vertical => .vertical,
        };
        if (isAny(node.role, &.{ "slider", "tablist", "toolbar", "menubar", "separator" })) return .horizontal;
        if (isAny(node.role, &.{ "scrollbar", "listbox", "menu", "tree" })) return .vertical;
        return .none;
    }
};

pub const Info = extern struct {
    control_type: ControlType,
    flags: Flags,
    word: Word = .none,
    orientation: Orientation = .none,
    pos: i32 = 0,
    size: i32 = 0,
    level: i32 = 0,
    live: i32 = 0,
    toggle_state: i32 = 0,
    expand_state: i32 = expand_leaf,
    num: f64 = 0,
    min: f64 = 0,
    max: f64 = 100,
    step: f64 = 1,

    pub const Flags = packed struct(u32) {
        enabled: bool = true,
        focused: bool = false,
        focusable: bool = false,
        password: bool = false,
        required: bool = false,
        invalid: bool = false,
        dialog: bool = false,
        heading: bool = false,
        /// Whether it is more than something that holds others together.
        control: bool = true,
        invoke: bool = false,
        toggle: bool = false,
        selection_item: bool = false,
        selected: bool = false,
        selection: bool = false,
        multiselectable: bool = false,
        expandable: bool = false,
        scroll_item: bool = false,
        value: bool = false,
        text: bool = false,
        range_value: bool = false,
        /// The user cannot type in it.
        readonly: bool = true,
        /// The user cannot change its number.
        range_readonly: bool = true,
        dismissable: bool = false,
        scroll_up: bool = false,
        scroll_down: bool = false,
        busy: bool = false,
        _: u6 = 0,
    };
};

pub fn info(self: *const SemanticTree, tmp: Allocator, ref: Ref) error{ Closed, OutOfMemory }!Info {
    if (ref.eql(.speaker)) return .{ .control_type = .status_bar, .flags = .{} };
    const view, const entry = try self.find(ref);
    if (ref.action != 0) return .{ .control_type = .button, .flags = .{ .invoke = true } };
    const node = entry.node;
    const accepts = view.snapshot.accepts;
    const role = node.role;
    const text_field = isTextField(node);
    const range_readonly = !can(node, accepts, "set_value") and !can(node, accepts, "increment");
    const focused = ref.eql(self.focus);
    const named = (try self.name(tmp, ref)).len > 0;
    const toggle = toggleState(node);
    const selected = selectionState(node);
    return .{
        .control_type = entry.type,
        .flags = .{
            .enabled = !node.disabled,
            .focused = focused,
            .focusable = !node.disabled and
                (focused or node.actions.len > 0 or text_field or node.selected != null),
            .password = node.protected,
            .required = node.required,
            .invalid = node.invalid,
            .dialog = eql(role, "dialog") or eql(role, "alertdialog"),
            .heading = eql(role, "heading"),
            // So does a row.
            .control = (entry.type != .group and !eql(role, "row")) or named or isGroupWithValue(node) or groupText(view, node) != null,
            // A radio button is selected instead.
            .invoke = toggle == null and can(node, accepts, "click") and !(eql(role, "radio") and selected != null),
            .toggle = toggle != null,
            // Without this field nobody knows, and a screen reader would say
            // that it is not selected.
            .selection_item = selected != null,
            .selected = selected orelse false,
            .selection = isContainer(node),
            .multiselectable = node.multiselectable,
            .expandable = node.expanded != null,
            .scroll_item = can(node, accepts, "scroll_into_view"),
            // JAWS does not say the number of these fields when they only have a
            // range value. Chromium gives it both too.
            // A value that is the name already would be said twice.
            .value = text_field or isNumberInField(node) or
                (!hasText(node) and node.value != null and
                    (node.label != null or node.labelled_by.len > 0 or isGroupWithValue(node))),
            .text = hasText(node),
            .range_value = node.num != null,
            .readonly = if (isNumberInField(node)) range_readonly else node.readonly or !text_field,
            .range_readonly = range_readonly,
            .dismissable = can(node, accepts, "dismiss"),
            .scroll_up = can(node, accepts, "scroll_up"),
            .scroll_down = can(node, accepts, "scroll_down"),
            .busy = node.busy,
        },
        .word = .of(node, named),
        .orientation = .of(node),
        .pos = count(node.pos),
        .size = count(node.size),
        .level = count(node.level),
        // A log is marked polite, as in browsers, but that is only a mark. What
        // is announced depends on `livenessOf`, which is off for it, because
        // announcing a log would say all of it again for each new line.
        .live = @backingInt(if (eql(role, "log")) node.live orelse .polite else livenessOf(node)),
        .toggle_state = toggle orelse 0,
        .expand_state = expandState(node),
        .num = node.num orelse 0,
        .min = node.min orelse 0,
        .max = node.max orelse 100,
        .step = node.step orelse 1,
    };
}

/// What the value is in words. A spin button is a field with a number in it, so
/// without words of its own it is the number. The text may point into the tree.
pub fn valueOf(self: *const SemanticTree, tmp: Allocator, ref: Ref) error{ Closed, OutOfMemory }![]const u8 {
    const node = try self.nodeOf(ref);
    if (ref.action != 0) return "";
    if (node.value) |value| return value;
    return if (isNumberInField(node)) plainNumber(tmp, node.num.?) else "";
}

/// 7 rather than 7.0 and 0.3 rather than 0.30000000000000004, in any language:
/// 15 digits, without the zeros at the end.
fn plainNumber(tmp: Allocator, number: f64) Allocator.Error![]const u8 {
    if (number == 0 or !std.math.isFinite(number)) return "0";
    const magnitude: i32 = @intFromFloat(@floor(@log10(@abs(number))));
    const decimals: usize = @intCast(std.math.clamp(14 - magnitude, 0, 330));
    const text = try std.fmt.allocPrint(tmp, "{d:.[1]}", .{ number, decimals });
    if (decimals == 0) return text;
    return std.mem.trimEnd(u8, std.mem.trimEnd(u8, text, "0"), ".");
}

/// The other way around, or null if there is anything else in the text.
pub fn parseNumber(text: []const u8) ?f64 {
    if (std.mem.findNone(u8, text, "0123456789.-+eE") != null) return null;
    const number = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(number)) number else null;
}

fn count(value: ?u32) i32 {
    return std.math.cast(i32, value orelse 0) orelse std.math.maxInt(i32);
}

/// The text may point into the tree.
pub fn name(self: *const SemanticTree, tmp: Allocator, ref: Ref) error{ Closed, OutOfMemory }![]const u8 {
    if (ref.eql(.speaker)) return "";
    const view, const entry = try self.find(ref);
    if (ref.action != 0) {
        const actions = view.customActions(ref.id);
        return actions[indexOfAction(actions, ref.action).?].label;
    }
    return nameOf(tmp, view, entry.node);
}

pub fn help(self: *const SemanticTree, tmp: Allocator, ref: Ref) error{ Closed, OutOfMemory }![]const u8 {
    if (ref.eql(.speaker)) return "";
    const view, const entry = try self.find(ref);
    if (ref.action != 0) return "";
    return helpText(tmp, view, entry.node);
}

/// The language that it says it is in, or that what it is in does. Empty if
/// none of them say.
pub fn language(self: *const SemanticTree, ref: Ref) error{Closed}![]const u8 {
    if (ref.eql(.speaker)) return "";
    const view, _ = try self.find(ref);
    var id = ref.id;
    while (view.nodes.getPtr(id)) |entry| : (id = entry.parent)
        if (entry.node.lang) |lang| if (lang.len > 0) return lang;
    return "";
}

/// The elements that it controls, such as the list of a search field. Only for
/// fields: Narrator says "suggestions available" for anything that has these, so
/// also for a splitter with the pane that it resizes. Clients
/// are not told when these change: Narrator and NVDA would take that for new
/// suggestions, which the program already says something about.
pub fn controls(self: *const SemanticTree, tmp: Allocator, ref: Ref) error{ Closed, OutOfMemory }![]const Ref {
    if (ref.eql(.speaker)) return &.{};
    const view, const entry = try self.find(ref);
    if (ref.action != 0 or !(isTextField(entry.node) or eql(entry.node.role, "combobox"))) return &.{};
    var result: std.ArrayList(Ref) = .empty;
    for (entry.node.controls) |id| try result.append(tmp, view.ref(id) orelse continue);
    return result.items;
}

/// The nearest element around this one that selects among others.
pub fn container(self: *const SemanticTree, ref: Ref) error{Closed}!?Ref {
    const view, const entry = try self.find(ref);
    if (ref.action != 0) return null;
    var id = entry.parent;
    while (view.nodes.getPtr(id)) |parent| : (id = parent.parent)
        if (isContainer(parent.node) and belongs(entry.node, parent.node)) return view.ref(id);
    return null;
}

/// The selected elements below this one, in the order of the tree.
pub fn selection(self: *const SemanticTree, tmp: Allocator, ref: Ref) error{ Closed, OutOfMemory }![]const Ref {
    const view, const entry = try self.find(ref);
    if (ref.action != 0) return &.{};
    var result: std.ArrayList(Ref) = .empty;
    var todo: std.ArrayList(u32) = .empty;
    try appendReversed(tmp, &todo, entry.node.children);
    while (todo.pop()) |id| {
        const child = view.ref(id) orelse continue;
        const node = view.get(id).?;
        if (belongs(node, entry.node) and selectionState(node) orelse false) try result.append(tmp, child);
        try appendReversed(tmp, &todo, node.children);
    }
    return result.items;
}

/// Which cell of a table is where. Programs say so with `row` and `col`, which
/// count from 0. Where they do not, a cell comes after the one before it. A
/// column header heads every cell in its column, and a row header every cell
/// in its row. The protocol has no cells that span several of either.
const Table = struct {
    cells: std.ArrayList(Cell) = .empty,
    rows: u32 = 0,
    cols: u32 = 0,
    next_row: u32 = 0,

    const Cell = struct {
        id: u32,
        row: u32,
        col: u32,
        heads: enum { nothing, column, row },
    };

    fn of(tmp: Allocator, view: *const View, node: *const Node) Allocator.Error!Table {
        var table: Table = .{};
        try table.addRows(tmp, view, node);
        // Long tables say how big they are, because they do not send every row.
        table.rows = @max(table.rows, node.rows orelse 0);
        table.cols = @max(table.cols, node.cols orelse 0);
        return table;
    }

    fn find(self: *const Table, id: u32) ?*const Cell {
        for (self.cells.items) |*cell| if (cell.id == id) return cell;
        return null;
    }

    /// Rows can be in groups. What is inside a cell, such as another table, is
    /// not part of this one.
    fn addRows(self: *Table, tmp: Allocator, view: *const View, node: *const Node) Allocator.Error!void {
        for (node.children) |id| {
            if (!view.shown(id)) continue;
            const child = view.get(id).?;
            if (eql(child.role, "row")) {
                try self.addRow(tmp, view, child);
            } else if (isAny(child.role, &.{ "rowgroup", "group", "generic" })) {
                try self.addRows(tmp, view, child);
            }
        }
    }

    fn addRow(self: *Table, tmp: Allocator, view: *const View, node: *const Node) Allocator.Error!void {
        var found: std.ArrayList(*const Node) = .empty;
        defer found.deinit(tmp);
        try findCells(tmp, view, node, &found);
        const row = node.row orelse for (found.items) |cell| {
            if (cell.row) |row| break row;
        } else self.next_row;
        self.next_row = row +| 1;
        self.rows = @max(self.rows, self.next_row);
        var next_col: u32 = 0;
        for (found.items) |cell| {
            const at_row = cell.row orelse row;
            const col = cell.col orelse next_col;
            next_col = col +| 1;
            self.rows = @max(self.rows, at_row +| 1);
            self.cols = @max(self.cols, next_col);
            try self.cells.append(tmp, .{
                .id = cell.id,
                .row = at_row,
                .col = col,
                .heads = if (eql(cell.role, "columnheader")) .column else if (eql(cell.role, "rowheader")) .row else .nothing,
            });
        }
    }

    fn findCells(tmp: Allocator, view: *const View, node: *const Node, found: *std.ArrayList(*const Node)) Allocator.Error!void {
        for (node.children) |id| {
            if (!view.shown(id)) continue;
            const child = view.get(id).?;
            if (isCell(child)) {
                try found.append(tmp, child);
            } else if (isAny(child.role, &.{ "group", "generic" })) {
                try findCells(tmp, view, child, found);
            }
        }
    }
};

/// The table that an element is, or is a cell of, and that table's element.
fn tableOf(self: *const SemanticTree, tmp: Allocator, ref: Ref) error{ Closed, OutOfMemory }!?struct { Ref, Table } {
    if (ref.eql(.speaker)) return null;
    const view, const entry = try self.find(ref);
    if (ref.action != 0) return null;
    if (isTable(entry.node)) return .{ ref, try .of(tmp, view, entry.node) };
    if (!isCell(entry.node)) return null;
    var id = entry.parent;
    while (view.nodes.getPtr(id)) |parent| : (id = parent.parent) {
        if (isCell(parent.node)) return null;
        if (isTable(parent.node)) return .{ view.ref(id) orelse return null, try .of(tmp, view, parent.node) };
    }
    return null;
}

/// What a client can ask about a table, or about where a cell is in one. The
/// layout matches accessibility.cpp.
pub const Place = extern struct {
    table: Ref,
    rows: i32,
    cols: i32,
    /// 0 for the table itself.
    row: i32 = 0,
    col: i32 = 0,
    is_table: i32,
    has_headers: i32,
};

/// Null for what is neither a table nor a cell of one.
pub fn place(self: *const SemanticTree, tmp: Allocator, ref: Ref) error{ Closed, OutOfMemory }!?Place {
    const table_ref, const table = try self.tableOf(tmp, ref) orelse return null;
    var result: Place = .{
        .table = table_ref,
        .rows = count(table.rows),
        .cols = count(table.cols),
        .is_table = @intFromBool(table_ref.eql(ref)),
        .has_headers = 0,
    };
    for (table.cells.items) |cell| if (cell.heads != .nothing) {
        result.has_headers = 1;
    };
    if (result.is_table == 0) {
        const cell = table.find(ref.id) orelse return null;
        result.row = count(cell.row);
        result.col = count(cell.col);
    }
    return result;
}

pub const Axis = enum(c_int) { column, row };

/// All column or row headers of a table, or those of one cell, in the order of
/// the tree. A header is not its own.
pub fn headers(self: *const SemanticTree, tmp: Allocator, ref: Ref, axis: Axis) error{ Closed, OutOfMemory }![]const Ref {
    const table_ref, const table = try self.tableOf(tmp, ref) orelse return &.{};
    const cell: ?*const Table.Cell = if (table_ref.eql(ref)) null else table.find(ref.id) orelse return &.{};
    var result: std.ArrayList(Ref) = .empty;
    for (table.cells.items) |other| {
        if (switch (axis) {
            .column => other.heads != .column,
            .row => other.heads != .row,
        }) continue;
        if (cell) |c| if (c.heads == other.heads or switch (axis) {
            .column => c.col != other.col,
            .row => c.row != other.row,
        }) continue;
        try result.append(tmp, self.view.?.ref(other.id).?);
    }
    return result.items;
}

/// The cell at a place, or null if the program has not sent it, as in a long
/// table that has scrolled.
pub fn cellAt(self: *const SemanticTree, tmp: Allocator, ref: Ref, row: u32, col: u32) error{ Closed, OutOfMemory }!?Ref {
    _, const table = try self.tableOf(tmp, ref) orelse return null;
    for (table.cells.items) |cell|
        if (cell.row == row and cell.col == col) return self.view.?.ref(cell.id);
    return null;
}

fn appendReversed(alloc: Allocator, list: *std.ArrayList(u32), ids: []const u32) Allocator.Error!void {
    try list.appendSlice(alloc, ids);
    std.mem.reverse(u32, list.items[list.items.len - ids.len ..]);
}

/// Cells from the top left of the viewport: the columns and rows where it
/// starts and ends.
pub const Cells = struct {
    left: i64,
    top: i64,
    right: i64,
    bottom: i64,

    fn join(a: ?Cells, b: Cells) Cells {
        const v = a orelse return b;
        return .{
            .left = @min(v.left, b.left),
            .top = @min(v.top, b.top),
            .right = @max(v.right, b.right),
            .bottom = @max(v.bottom, b.bottom),
        };
    }
};

/// Where an element is: its bounds, or else what the elements in it cover.
/// Null if none of them say.
pub fn cells(self: *const SemanticTree, tmp: Allocator, ref: Ref) error{ Closed, OutOfMemory }!?Cells {
    if (ref.eql(.speaker)) return null;
    const view, _ = try self.find(ref);
    var result: ?Cells = null;
    var todo: std.ArrayList(u32) = .empty;
    defer todo.deinit(tmp);
    try todo.append(tmp, ref.id);
    while (todo.pop()) |id| {
        if (!view.shown(id)) continue;
        const node = view.get(id).?;
        const bounds = node.bounds orelse {
            try todo.appendSlice(tmp, node.children);
            continue;
        };
        const top = view.top + bounds[1];
        result = .join(result, .{
            .left = bounds[0],
            .top = top,
            .right = @as(i64, bounds[0]) + bounds[2],
            .bottom = top + bounds[3],
        });
    }
    return result;
}

/// Where to show that an element is: its own place, or else that of the nearest
/// element around it that has bounds. A table's row often does when its cells do
/// not, and a highlight around the row says more than one around the whole pane.
/// Not for finding what is at a point, or a cell would hide its row.
pub fn highlight(self: *const SemanticTree, tmp: Allocator, ref: Ref) error{ Closed, OutOfMemory }!?Cells {
    if (try self.cells(tmp, ref)) |own| return own;
    if (ref.eql(.speaker)) return null;
    const view, const entry = try self.find(ref);
    var id = entry.parent;
    while (view.nodes.getPtr(id)) |around| : (id = around.parent) {
        if (around.node.bounds == null) continue;
        return try self.cells(tmp, view.ref(id) orelse return null);
    }
    return null;
}

/// The innermost element at a cell, or null if there is only the pane.
pub fn at(self: *const SemanticTree, tmp: Allocator, col: i64, row: i64) error{ Closed, OutOfMemory }!?Ref {
    const view = if (self.view) |*view| view else return null;
    var found: ?Ref = null;
    var next = view.ref(view.snapshot.tree.root);
    while (next) |ref| {
        const area = try self.cells(tmp, ref) orelse break;
        if (col < area.left or col >= area.right or row < area.top or row >= area.bottom) break;
        found = ref;
        next = null;
        // What comes later is on top.
        for (view.get(ref.id).?.children) |id| {
            const child = view.ref(id) orelse continue;
            const inside = try self.cells(tmp, child) orelse continue;
            if (col >= inside.left and col < inside.right and row >= inside.top and row < inside.bottom) next = child;
        }
    }
    return found;
}

//---------------------------------------------------------------
// Nodes

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isAny(role: []const u8, comptime roles: []const []const u8) bool {
    inline for (roles) |r| if (eql(role, r)) return true;
    return false;
}

fn isTextField(node: *const Node) bool {
    return isAny(node.role, &.{ "textbox", "searchbox" }) or
        (eql(node.role, "combobox") and (node.value != null or node.sel != null) and !node.readonly);
}

/// Whether it is a paragraph that only holds others together, such as a
/// sentence with a link in it.
fn isParagraphOfNodes(node: *const Node) bool {
    return eql(node.role, "paragraph") and node.children.len > 0 and node.labelled_by.len == 0 and
        isEmpty(node.label) and isEmpty(node.value);
}

fn isEmpty(text: ?[]const u8) bool {
    return if (text) |t| t.len == 0 else true;
}

/// Whether its value is something to read even without a name, such as the
/// time of a timer. Otherwise it would be left out like an empty group.
fn isGroupWithValue(node: *const Node) bool {
    return !isEmpty(node.value) and isAny(node.role, &.{ "log", "timer", "note", "figure" });
}

/// Whether its number is its value in text too. JAWS does not say the number of
/// these otherwise. It does for a slider or a progress bar.
pub fn isNumberInField(node: *const Node) bool {
    return isAny(node.role, &.{ "spinbutton", "separator", "scrollbar" }) and node.num != null;
}

fn isTable(node: *const Node) bool {
    return isAny(node.role, &.{ "table", "grid" });
}

fn isCell(node: *const Node) bool {
    return isAny(node.role, &.{ "cell", "gridcell", "columnheader", "rowheader" });
}

fn isContainer(node: *const Node) bool {
    return isAny(node.role, &.{ "listbox", "tablist", "tree", "grid", "radiogroup" });
}

/// Radio buttons only belong to a radio group, and nothing else does.
fn belongs(node: *const Node, in: *const Node) bool {
    return eql(node.role, "radio") == eql(in.role, "radiogroup");
}

/// Whether it is selected, or null if nobody knows. A radio button's `checked`
/// is this too, because UI Automation never lets one be toggled: pressing it
/// again does not uncheck it.
fn selectionState(node: *const Node) ?bool {
    if (eql(node.role, "radio")) if (node.checked) |checked| return checked == .true;
    return node.selected;
}

/// Whether it has text that a client can move through. Without a caret there
/// is nothing to follow, and reading the value is all that is left.
fn hasText(node: *const Node) bool {
    return node.sel != null and
        (isTextField(node) or (node.value != null and isAny(node.role, &.{ "document", "code", "log" })));
}

fn livenessOf(node: *const Node) osc508.Live {
    if (node.live) |live| return live;
    if (eql(node.role, "alert")) return .assertive;
    if (eql(node.role, "status")) return .polite;
    return .off;
}

/// Whether the program can be asked to do this. The session checks again
/// when it is.
fn can(node: *const Node, accepts: osc508.Accepts, action: []const u8) bool {
    if (node.disabled or !node.accepts(action)) return false;
    return if (eql(action, "set_value") or eql(action, "set_selection")) accepts.text else accepts.numeric;
}

/// UI Automation's ToggleState, or null for what cannot be toggled.
fn toggleState(node: *const Node) ?i32 {
    if (eql(node.role, "radio")) return null;
    if (node.checked) |checked| return switch (checked) {
        .false => 0,
        .true => 1,
        .mixed => 2,
    };
    return @intFromBool(node.pressed orelse return null);
}

const expand_leaf = 3;

/// UI Automation's ExpandCollapseState.
fn expandState(node: *const Node) i32 {
    return @intFromBool(node.expanded orelse return expand_leaf);
}

/// What UI Automation calls the status of an item. It has no property for
/// something that is still loading or changing. accessibility.cpp leaves it
/// out where Windows is not in English.
fn busyWord(node: *const Node) []const u8 {
    return if (node.busy) "busy" else "";
}

/// The label, what the nodes that label it say, or for things that are only
/// text, the text.
fn nameOf(tmp: Allocator, view: *const View, node: *const Node) Allocator.Error![]const u8 {
    const own = try ownNameOf(tmp, view, node);
    if (node.id != view.snapshot.tree.root) return own;
    // The root says whose interface this is, so that a program can't pass its
    // own controls off as the terminal's.
    const program = view.snapshot.tree.name;
    if (own.len == 0 or eql(own, program)) return program;
    if (program.len == 0) return own;
    return std.fmt.allocPrint(tmp, "{s}, {s}", .{ program, own });
}

/// The same without the name of the program.
fn ownNameOf(tmp: Allocator, view: *const View, node: *const Node) Allocator.Error![]const u8 {
    if (node.label) |label| return label;
    const names = try textOfAll(tmp, view, node.labelled_by);
    if (names.len > 0) return names;
    if (livenessOf(node) != .off or
        isAny(node.role, &.{ "text", "option", "listitem", "paragraph", "heading", "cell", "gridcell" }) or
        (eql(node.role, "code") and !hasText(node)))
        return node.value orelse "";
    return "";
}

/// The description in the program's own words, or what the nodes that
/// describe it say, as in browsers. An empty field has its placeholder.
fn helpText(tmp: Allocator, view: *const View, node: *const Node) Allocator.Error![]const u8 {
    if (node.description) |description| return description;
    const text = try textOfAll(tmp, view, node.described_by);
    if (text.len > 0) return text;
    if (node.value) |value| if (value.len > 0) return "";
    return node.placeholder orelse "";
}

/// What nodes that another one refers to say. Many nodes can refer to the
/// same long texts, so there's a limit to what each copies.
fn textOfAll(tmp: Allocator, view: *const View, ids: []const u32) Allocator.Error![]const u8 {
    var all: std.ArrayList(u8) = .empty;
    for (ids) |id| {
        const node = view.get(id) orelse continue;
        const text = node.label orelse groupText(view, node) orelse node.value orelse "";
        try appendPart(tmp, &all, osc508.clip(text, osc508.max_related_text_bytes -| all.items.len), " ");
        if (all.items.len >= osc508.max_related_text_bytes) break;
    }
    return all.items;
}

/// What a node and everything shown below it says.
fn textOf(tmp: Allocator, view: *const View, id: u32) Allocator.Error![]const u8 {
    return textBelow(tmp, view, id, false);
}

/// The same without the live regions inside it, which speak for themselves.
fn liveTextOf(tmp: Allocator, view: *const View, id: u32) Allocator.Error![]const u8 {
    return textBelow(tmp, view, id, true);
}

fn textBelow(tmp: Allocator, view: *const View, id: u32, skip_live: bool) Allocator.Error![]const u8 {
    var all: std.ArrayList(u8) = .empty;
    var todo: std.ArrayList(u32) = .empty;
    try todo.append(tmp, id);
    while (todo.pop()) |next| {
        if (!view.shown(next)) continue;
        const node = view.get(next).?;
        if (skip_live and next != id and livenessOf(node) != .off) continue;
        try appendPart(tmp, &all, node.label orelse "", ", ");
        try appendPart(tmp, &all, node.value orelse "", ", ");
        try appendReversed(tmp, &todo, node.children);
    }
    return all.items;
}

fn appendPart(tmp: Allocator, all: *std.ArrayList(u8), text: []const u8, separator: []const u8) Allocator.Error!void {
    if (text.len == 0) return;
    if (all.items.len > 0) try all.appendSlice(tmp, separator);
    try all.appendSlice(tmp, text);
}

//---------------------------------------------------------------
// Tests

const testing = std.testing;

/// A tree that a program updates, as clients see it.
const TestTree = struct {
    source: ?osc508.Tree = null,
    tree: SemanticTree = .init(testing.allocator),
    now: u64 = 10_000,
    text_key_at: u64 = 0,
    accepts: osc508.Accepts = .{ .numeric = true, .text = true },
    wait: ?u64 = null,

    fn deinit(self: *TestTree) void {
        if (self.source) |*source| source.deinit();
        self.tree.deinit();
    }

    const Options = struct {
        /// Milliseconds since the last update.
        after: u64 = 5000,
        /// The user pressed a key just before it.
        key: enum { none, other, moves, edits } = .none,
        focused: bool = true,
        gained_focus: bool = false,
        announcements: []const osc508.Announcement = &.{},
    };

    /// Apply an update, or only let time pass if it is empty, and expect
    /// these events, one on each line.
    fn expect(self: *TestTree, json: []const u8, options: Options, expected: []const u8) !void {
        if (json.len > 0) {
            var arena: ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const change: osc508.Update = try .parse(arena.allocator(), json);
            const next: osc508.Tree = try .apply(testing.allocator, if (self.source) |*v| v else null, &change);
            if (self.source) |*source| source.deinit();
            self.source = next;
        }
        self.now += options.after;

        var arena: ArenaAllocator = .init(testing.allocator);
        const snapshot: ?Snapshot = if (self.source) |*source| .{
            .tree = source.snapshot(arena.allocator()) catch |err| {
                arena.deinit();
                return err;
            },
            .accepts = self.accepts,
            .grid = .{ .x = 0, .y = 0, .cell_width = 10, .cell_height = 20, .cursor_row = 9 },
        } else null;
        if (options.key != .none) self.text_key_at = self.now;
        var events: Events = .init(testing.allocator);
        defer events.deinit();
        self.wait = try self.tree.update(arena, .{
            .snapshot = snapshot,
            .announcements = options.announcements,
            .now = self.now,
            .key_at = if (options.key == .none) 0 else self.now,
            .key_moves = options.key == .moves,
            .text_key = switch (options.key) {
                .none, .moves => .moves,
                .edits => .edits,
                .other => .other,
            },
            .text_key_at = if (options.key == .none) self.text_key_at else self.now,
            .pane_focused = options.focused,
            .pane_gained_focus = options.gained_focus,
        }, &events);

        var actual: std.Io.Writer.Allocating = .init(testing.allocator);
        defer actual.deinit();
        const w = &actual.writer;
        for (events.list.items) |event| {
            if (actual.written().len > 0) try w.writeByte('\n');
            switch (event) {
                .structure_changed => try w.writeAll("structure"),
                .plain => |v| try w.print("{d} {t}", .{ v.ref.id, v.id }),
                .string => |v| try w.print("{d} {t} '{s}' '{s}'", .{ v.ref.id, v.property, v.old, v.new }),
                .integer => |v| try w.print("{d} {t} {d} {d}", .{ v.ref.id, v.property, v.old, v.new }),
                .number => |v| try w.print("{d} {t} {d} {d}", .{ v.ref.id, v.property, v.old, v.new }),
                .notification => |v| try w.print("{d} {t} '{s}'", .{ v.ref.id, v.processing, v.text }),
            }
        }
        try testing.expectEqualStrings(expected, actual.written());
    }

    fn ref(self: *TestTree, id: u32) Ref {
        return self.tree.view.?.ref(id).?;
    }

    fn expectName(self: *TestTree, id: u32, expected: []const u8) !void {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectEqualStrings(expected, try self.tree.name(arena.allocator(), self.ref(id)));
    }

    fn infoOf(self: *TestTree, id: u32) !Info {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        return self.tree.info(arena.allocator(), self.ref(id));
    }

    fn expectValue(self: *TestTree, id: u32, expected: []const u8) !void {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectEqualStrings(expected, try self.tree.valueOf(arena.allocator(), self.ref(id)));
    }

    fn expectPlace(self: *TestTree, id: u32, expected: ?[2]i32) !void {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const actual = try self.tree.place(arena.allocator(), self.ref(id));
        try testing.expectEqual(expected, if (actual) |v| [2]i32{ v.row, v.col } else null);
    }

    fn expectHeaders(self: *TestTree, id: u32, axis: Axis, expected: []const u32) !void {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var ids: std.ArrayList(u32) = .empty;
        for (try self.tree.headers(arena.allocator(), self.ref(id), axis)) |found| try ids.append(arena.allocator(), found.id);
        try testing.expectEqualSlices(u32, expected, ids.items);
    }
};

const test_menu =
    \\{"full":true,"seq":1,"root":1,"focus":2,"name":"Menu","nodes":[
    \\{"id":1,"role":"group","children":[2,5]},
    \\{"id":2,"role":"listbox","label":"Fruit","active":3,"children":[3,4]},
    \\{"id":3,"role":"option","label":"Apple","selected":true,"actions":["click"]},
    \\{"id":4,"role":"option","label":"Banana","selected":false,"actions":["click"]},
    \\{"id":5,"role":"status","value":"2 items"}]}
;

test "semantic tree: the focus is the current item of a list" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect("", .{}, "");
    // What a status bar says at the start is not news.
    try t.expect(test_menu, .{},
        \\structure
        \\3 focus_changed
    );
    try testing.expect(t.tree.replacesText());
    try t.expect("", .{}, "");
    try t.expect(
        \\{"seq":2,"nodes":[
        \\{"id":2,"role":"listbox","label":"Fruit","active":4,"children":[3,4]},
        \\{"id":3,"role":"option","label":"Apple","selected":false},
        \\{"id":4,"role":"option","label":"Banana","selected":true}]}
    , .{ .key = .moves },
        \\3 is_selected 1 0
        \\4 is_selected 0 1
        \\4 focus_changed
    );
    // The program ends.
    t.source.?.deinit();
    t.source = null;
    try t.expect("", .{},
        \\structure
        \\0 focus_changed
    );
}

test "semantic tree: a pane without the focus is silent" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(test_menu, .{ .focused = false }, "structure");
    try testing.expect(t.tree.focus.eql(.pane));
    try t.expect(
        \\{"seq":2,"nodes":[{"id":5,"role":"status","value":"3 items"}]}
    , .{ .focused = false }, "5 value '2 items' '3 items'\n5 name '2 items' '3 items'");
    // The node gets the focus together with the pane.
    try t.expect("", .{ .gained_focus = true }, "3 focus_changed");
    try t.expect("", .{ .focused = false }, "");
}

test "semantic tree: a status waits longer when the focus leaves a menu" {
    var gap: FocusGap = .{};
    try testing.expectEqual(0, gap.wait(5000));
    gap.moved(5000, false);
    try testing.expectEqual(150, gap.wait(5000));
    gap.moved(6000, true);
    try testing.expectEqual(500, gap.wait(6000));
    // Another move does not shorten it.
    gap.moved(6010, false);
    try testing.expectEqual(490, gap.wait(6010));
    try testing.expectEqual(0, gap.wait(6500));

    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":4,"name":"Files","nodes":[
        \\{"id":1,"role":"group","children":[2,3,5]},
        \\{"id":2,"role":"button","label":"New"},
        \\{"id":3,"role":"menu","label":"New","children":[4]},
        \\{"id":4,"role":"menuitem","label":"Folder"},
        \\{"id":5,"role":"status","label":"Ready"}]}
    , .{}, "structure\n4 focus_changed");
    // The menu closes and the status changes twice. Only the latest is said.
    try t.expect(
        \\{"seq":2,"focus":2,"removed":[3],"nodes":[
        \\{"id":1,"role":"group","children":[2,5]},
        \\{"id":5,"role":"status","label":"Creating"}]}
    , .{ .key = .other }, "structure\n2 focus_changed\n5 name 'Ready' 'Creating'");
    try testing.expectEqual(500, t.wait);
    try t.expect(
        \\{"seq":3,"nodes":[{"id":5,"role":"status","label":"Folder created"}]}
    , .{ .after = 200 }, "5 name 'Creating' 'Folder created'");
    try testing.expectEqual(300, t.wait);
    try t.expect("", .{ .after = 300 }, "2 all 'Folder created'");
    try testing.expectEqual(null, t.wait);
}

test "semantic tree: a status waits when the focus opens or closes" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"Agent","nodes":[
        \\{"id":1,"role":"group","children":[2,3]},
        \\{"id":2,"role":"button","label":"Output","expanded":false},
        \\{"id":3,"role":"status","label":"Ready"}]}
    , .{}, "structure\n2 focus_changed");
    try t.expect(
        \\{"seq":2,"nodes":[{"id":2,"role":"button","label":"Output","expanded":true},
        \\{"id":3,"role":"status","label":"Showing 2 lines"}]}
    , .{ .key = .other }, "2 expand_state 0 1\n3 name 'Ready' 'Showing 2 lines'");
    try testing.expectEqual(150, t.wait);
    try t.expect("", .{ .after = 150 }, "2 all 'Showing 2 lines'");
}

test "semantic tree: status messages wait for the focus and for each other" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(test_menu, .{}, "structure\n3 focus_changed");
    try testing.expect(!t.tree.focusTakesTyping());
    try t.expect(
        \\{"seq":2,"nodes":[
        \\{"id":2,"role":"listbox","label":"Fruit","active":4,"children":[3,4]},
        \\{"id":5,"role":"status","label":"1 chosen"}]}
    , .{},
        \\4 focus_changed
        \\5 name '2 items' '1 chosen'
    );
    try testing.expectEqual(150, t.wait);
    try t.expect("", .{ .after = 150 }, "4 all '1 chosen'");
    try testing.expectEqual(null, t.wait);
    // An alert comes at once.
    try t.expect(
        \\{"seq":3,"nodes":[{"id":5,"role":"status","label":"Failed","live":"assertive"}]}
    , .{},
        \\5 name '1 chosen' 'Failed'
        \\4 important_all 'Failed'
    );
    // What changes all the time does not.
    try t.expect(
        \\{"seq":4,"nodes":[{"id":5,"role":"status","label":"1%"}]}
    , .{ .after = 400 }, "5 name 'Failed' '1%'");
    try testing.expectEqual(600, t.wait);
    try t.expect(
        \\{"seq":5,"nodes":[{"id":5,"role":"status","label":"2%"}]}
    , .{ .after = 600 },
        \\5 name '1%' '2%'
        \\4 all '2%'
    );
}

test "semantic tree: a text field keeps the focus while the user moves through its list" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3]},
        \\{"id":2,"role":"combobox","label":"Search","value":"a","sel":{"anchor":1,"focus":1}},
        \\{"id":3,"role":"listbox","children":[4,5]},
        \\{"id":4,"role":"option","label":"alpha","selected":true},
        \\{"id":5,"role":"option","label":"beta","selected":false}]}
    , .{},
        \\structure
        \\2 focus_changed
    );
    // NVDA echoes typing in edit controls.
    try testing.expect(t.tree.focusTakesTyping());
    try testing.expectEqual(ControlType.edit, (try t.infoOf(2)).control_type);
    try t.expect(
        \\{"seq":2,"nodes":[{"id":2,"role":"combobox","label":"Search","value":"a","active":4,"sel":{"anchor":1,"focus":1}}]}
    , .{ .key = .moves }, "2 most_recent 'alpha'");
    try t.expect(
        \\{"seq":3,"nodes":[{"id":2,"role":"combobox","label":"Search","value":"ab","active":5,"sel":{"anchor":2,"focus":2}}]}
    , .{ .key = .other },
        \\2 value 'a' 'ab'
        \\2 text_changed
        \\2 text_selection_changed
        \\2 all 'beta'
    );
}

test "semantic tree: a new description answers a key" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3]},
        \\{"id":2,"role":"group","label":"Log","description":"line 1"},
        \\{"id":3,"role":"button","label":"Close"}]}
    , .{},
        \\structure
        \\2 focus_changed
    );
    try t.expect(
        \\{"seq":2,"nodes":[{"id":2,"role":"group","label":"Log","description":"line 2"}]}
    , .{ .key = .moves }, "2 most_recent 'line 2'");
    try t.expect(
        \\{"seq":3,"nodes":[{"id":2,"role":"group","label":"Log","description":"line 9"}]}
    , .{ .key = .other }, "2 all 'line 9'");
    // Of a held key, only the last one is said.
    try t.expect(
        \\{"seq":4,"nodes":[{"id":2,"role":"group","label":"Log","description":"line 10"}]}
    , .{ .key = .moves, .after = 30 }, "");
    try t.expect(
        \\{"seq":5,"nodes":[{"id":2,"role":"group","label":"Log","description":"line 11"}]}
    , .{ .key = .moves, .after = 30 }, "");
    try t.expect("", .{ .key = .moves, .after = t.wait.? }, "2 most_recent 'line 11'");
    // One that changes by itself is left to the screen reader, and so is one that comes with
    // something else.
    try t.expect(
        \\{"seq":6,"nodes":[{"id":2,"role":"group","label":"Log","description":"line 12"}]}
    , .{}, "2 help_text 'line 11' 'line 12'");
    try t.expect(
        \\{"seq":7,"nodes":[{"id":2,"role":"group","label":"Log","description":"line 13","num":5}]}
    , .{ .key = .moves }, "2 help_text 'line 12' 'line 13'");
    // The focus moves on in the same update.
    try t.expect(
        \\{"seq":8,"focus":3,"nodes":[{"id":2,"role":"group","label":"Log","description":"line 14","num":5}]}
    , .{ .key = .moves },
        \\2 help_text 'line 13' 'line 14'
        \\3 focus_changed
    );
}

test "semantic tree: a choice in a field is not said twice" {
    var t: TestTree = .{};
    defer t.deinit();
    const green: []const osc508.Announcement = &.{.{ .text = "green", .assertive = false }};
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2]},
        \\{"id":2,"role":"combobox","label":"Color","value":"red","sel":{"anchor":0,"focus":0}}]}
    , .{},
        \\structure
        \\2 focus_changed
    );
    try t.expect(
        \\{"seq":2,"nodes":[{"id":2,"role":"combobox","label":"Color","value":"green","sel":{"anchor":0,"focus":0}}]}
    , .{ .key = .moves, .announcements = green },
        \\2 value 'red' 'green'
        \\2 text_changed
        \\2 text_selection_changed
    );
    // It can come a little later. Much later, it's something else.
    try t.expect("", .{ .after = 50, .announcements = green }, "");
    try t.expect("", .{ .announcements = green }, "2 all 'green'");
    // It can also come just before the new value.
    const red: []const osc508.Announcement = &.{.{ .text = "red", .assertive = false }};
    try t.expect("", .{ .key = .moves, .announcements = red }, "");
    try testing.expect(t.wait.? <= 60);
    try t.expect(
        \\{"seq":3,"nodes":[{"id":2,"role":"combobox","label":"Color","value":"red","sel":{"anchor":0,"focus":0}}]}
    , .{ .key = .moves, .after = 5 },
        \\2 value 'green' 'red'
        \\2 text_changed
        \\2 text_selection_changed
    );
    try t.expect("", .{ .after = 60 }, "");
    // Something else only waits for a moment.
    const last: []const osc508.Announcement = &.{.{ .text = "last color", .assertive = false }};
    try t.expect("", .{ .key = .moves, .announcements = last }, "");
    try t.expect("", .{ .key = .moves, .after = t.wait.? }, "2 all 'last color'");
}

test "semantic tree: a switch is a button that says that it is a switch" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3,4]},
        \\{"id":2,"role":"switch","label":"Line numbers","checked":true,"actions":["click"]},
        \\{"id":3,"role":"switch","label":"Word wrap","checked":false,"actions":["click"]},
        \\{"id":4,"role":"button","label":"Bold","pressed":true,"actions":["click"]}]}
    , .{},
        \\structure
        \\2 focus_changed
    );
    for ([_]u32{ 2, 3, 4 }, [_]bool{ true, true, false }, [_]i32{ 1, 0, 1 }) |id, is_switch, state| {
        const found = try t.infoOf(id);
        try testing.expectEqual(ControlType.button, found.control_type);
        try testing.expectEqual(if (is_switch) Word.toggle_switch else .none, found.word);
        try testing.expect(found.flags.toggle);
        try testing.expectEqual(state, found.toggle_state);
    }
}

test "semantic tree: what an element opens" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3,4,5]},
        \\{"id":2,"role":"button","label":"Sort","expanded":false,"has_popup":"menu"},
        \\{"id":3,"role":"button","label":"Rename","has_popup":"dialog"},
        \\{"id":4,"role":"menuitem","label":"Recent","has_popup":"menu"},
        \\{"id":5,"role":"button","label":"Save"}]}
    , .{},
        \\structure
        \\2 focus_changed
    );
    const Case = struct { u32, ControlType, Word, bool };
    for ([_]Case{
        .{ 2, .button, .menu_button, true },
        .{ 3, .button, .dialog_button, false },
        // Only a button has other words for what it is.
        .{ 4, .menu_item, .none, false },
        .{ 5, .button, .none, false },
    }) |case| {
        const id, const control_type, const word, const expandable = case;
        const found = try t.infoOf(id);
        try testing.expectEqual(control_type, found.control_type);
        try testing.expectEqual(word, found.word);
        try testing.expectEqual(expandable, found.flags.expandable);
    }
}

test "semantic tree: which way an element goes" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3,4,5,6,7,8,9]},
        \\{"id":2,"role":"slider","label":"Volume","orientation":"vertical"},
        \\{"id":3,"role":"slider","label":"Balance"},
        \\{"id":4,"role":"tablist","orientation":"vertical"},
        \\{"id":5,"role":"tablist"},
        \\{"id":6,"role":"listbox","orientation":"horizontal"},
        \\{"id":7,"role":"scrollbar"},
        \\{"id":8,"role":"radiogroup"},
        \\{"id":9,"role":"button","label":"Save","orientation":"vertical"}]}
    , .{}, "structure\n2 focus_changed");
    for ([_]Orientation{ .vertical, .horizontal, .vertical, .horizontal, .horizontal, .vertical, .none, .none }, 2..) |want, id|
        try testing.expectEqual(want, (try t.infoOf(@intCast(id))).orientation);
}

test "semantic tree: what a program starts with is not announced" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3,4]},
        \\{"id":2,"role":"button","label":"Retry"},
        \\{"id":3,"role":"alert","label":"Offline"},
        \\{"id":4,"role":"status","label":"12 results"}]}
    , .{}, "structure\n2 focus_changed");
    try testing.expectEqual(null, t.wait);
    try t.expect("", .{ .after = 1000 }, "");
    try t.expect(
        \\{"seq":2,"nodes":[{"id":3,"role":"alert","label":"Online"}]}
    , .{ .after = 1000 },
        \\3 name 'Offline' 'Online'
        \\2 important_all 'Online'
    );
}

test "semantic tree: an alert waits for the focus too" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3,4]},
        \\{"id":2,"role":"button","label":"Birch"},
        \\{"id":3,"role":"button","label":"Cedar"},
        \\{"id":4,"role":"alert","label":"Ready"}]}
    , .{}, "structure\n2 focus_changed");
    try t.expect(
        \\{"seq":2,"focus":3,"nodes":[{"id":4,"role":"alert","label":"Deleted birch"}]}
    , .{ .after = 1000 },
        \\3 focus_changed
        \\4 name 'Ready' 'Deleted birch'
    );
    try testing.expectEqual(150, t.wait);
    try t.expect("", .{ .after = 150 }, "3 important_all 'Deleted birch'");
}

test "semantic tree: a change inside two live regions is announced once" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3]},
        \\{"id":2,"role":"button","label":"Cancel"},
        \\{"id":3,"role":"log","live":"polite","children":[4,5]},
        \\{"id":4,"role":"text","label":"Started"},
        \\{"id":5,"role":"text","live":"assertive","label":"Upload 40%"}]}
    , .{}, "structure\n2 focus_changed");
    // For the innermost one, and with how urgent that is.
    try t.expect(
        \\{"seq":2,"nodes":[{"id":5,"role":"text","live":"assertive","label":"Upload 50%"}]}
    , .{ .after = 1000 },
        \\5 name 'Upload 40%' 'Upload 50%'
        \\2 important_all 'Upload 50%'
    );
    // Other text belongs to the outer one.
    try t.expect(
        \\{"seq":3,"nodes":[{"id":4,"role":"text","label":"Nearly done"}]}
    , .{ .after = 1000 },
        \\4 name 'Started' 'Nearly done'
        \\2 all 'Nearly done'
    );
}

test "semantic tree: a tab panel is a group, whose name NVDA says" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":3,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2]},
        \\{"id":2,"role":"tabpanel","label":"Editor","children":[3]},
        \\{"id":3,"role":"button","label":"Tab size"}]}
    , .{}, "structure\n3 focus_changed");
    try testing.expectEqual(ControlType.group, (try t.infoOf(2)).control_type);
    try t.expectName(2, "Editor");
}

test "semantic tree: roles without a control type have a word" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3,4,5,6,7,8,9,10,11,12,13,14]},
        \\{"id":2,"role":"button","label":"Stop"},
        \\{"id":3,"role":"region","label":"Builds"},
        \\{"id":4,"role":"region"},
        \\{"id":5,"role":"region","labelled_by":[2]},
        \\{"id":6,"role":"log","label":"Output","value":"one"},
        \\{"id":7,"role":"timer","value":"1:00"},
        \\{"id":8,"role":"note","label":"Tip"},
        \\{"id":9,"role":"figure"},
        \\{"id":10,"role":"code","value":"make"},
        \\{"id":11,"role":"code","value":"make","sel":{"anchor":0,"focus":0}},
        \\{"id":12,"role":"log","live":"off","value":"one"},
        \\{"id":13,"role":"group","label":"Panel","value":"x"},
        \\{"id":14,"role":"group","value":"x"}]}
    , .{},
        \\structure
        \\2 focus_changed
    );
    const Case = struct { u32, Word, ControlType, bool, osc508.Live, []const u8 };
    for ([_]Case{
        .{ 3, .region, .group, true, .off, "Builds" },
        .{ 4, .none, .group, false, .off, "" },
        .{ 5, .region, .group, true, .off, "Stop" },
        .{ 6, .log, .group, true, .polite, "Output" },
        // The time is there to read.
        .{ 7, .timer, .group, true, .off, "" },
        .{ 8, .note, .group, true, .off, "Tip" },
        .{ 9, .figure, .group, false, .off, "" },
        .{ 10, .code, .text, true, .off, "make" },
        // Its text can be moved through, so it isn't also the name.
        .{ 11, .code, .text, true, .off, "" },
        .{ 12, .log, .group, true, .off, "" },
        .{ 13, .none, .group, true, .off, "Panel" },
        .{ 14, .none, .group, false, .off, "" },
    }) |case| {
        const id, const word, const control_type, const control, const live, const label = case;
        const found = try t.infoOf(id);
        try testing.expectEqual(word, found.word);
        try testing.expectEqual(control_type, found.control_type);
        try testing.expectEqual(control, found.flags.control);
        try testing.expectEqual(@backingInt(live), found.live);
        try t.expectName(id, label);
    }
    for ([_]u32{ 6, 7, 12 }, [_][]const u8{ "one", "1:00", "one" }) |id, text| {
        // It would be said twice if the group had it too.
        try testing.expect(!(try t.infoOf(id)).flags.value);
        const inside = t.ref(groupTextId(id));
        try testing.expect((try t.tree.navigate(t.ref(id), .first_child)).?.eql(inside));
        try testing.expect((try t.tree.navigate(inside, .parent)).?.eql(t.ref(id)));
        try testing.expectEqual(null, try t.tree.navigate(inside, .next));
        const found = try t.infoOf(inside.id);
        try testing.expect(found.control_type == .text and found.flags.control and !found.flags.value and !found.flags.focusable);
        try t.expectName(inside.id, text);
    }
    try testing.expect(!(try t.infoOf(10)).flags.value and !(try t.infoOf(11)).flags.value);
}

test "semantic tree: the text of a group is in it, unless the focus can be on the group" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3,4,5,6,7,8]},
        \\{"id":2,"role":"log","label":"Focused","value":"one"},
        \\{"id":3,"role":"note","label":"Tip","value":"x","actions":["focus"]},
        \\{"id":4,"role":"log","label":"Text","value":"x","sel":{"anchor":0,"focus":0}},
        \\{"id":5,"role":"note","value":"x"},
        \\{"id":2147483653,"role":"button","label":"In the way"},
        \\{"id":6,"role":"log","label":"Output","value":"one","children":[9],"bounds":[0,1,20,2]},
        \\{"id":7,"role":"button","labelled_by":[8]},
        \\{"id":8,"role":"timer","value":"1:00","children":[2147483653]},
        \\{"id":9,"role":"link","label":"More"}]}
    , .{},
        \\structure
        \\2 focus_changed
    );
    for ([_]u32{ 2, 3, 4, 5 }) |id| try testing.expectEqual(null, try t.tree.navigate(t.ref(id), .first_child));
    for ([_]u32{ 2, 3, 5 }) |id| try testing.expect((try t.infoOf(id)).flags.value);
    // It comes before what the program put into the log, and is where the log is.
    const inside = t.ref(groupTextId(6));
    try testing.expect((try t.tree.navigate(t.ref(6), .first_child)).?.eql(inside));
    try testing.expect((try t.tree.navigate(inside, .next)).?.eql(t.ref(9)));
    try testing.expectEqual(try t.tree.cells(testing.allocator, t.ref(6)), try t.tree.cells(testing.allocator, inside));
    // What refers to a timer still gets the time.
    try t.expectName(7, "1:00");

    // A screen reader says the new value of what has the focus.
    try t.expect(
        \\{"seq":2,"nodes":[{"id":2,"role":"log","label":"Focused","value":"two"}]}
    , .{}, "2 value 'one' 'two'");
    // It moves when the focus does.
    try t.expect(
        \\{"seq":3,"focus":7,"nodes":[{"id":7,"role":"button","labelled_by":[8]}]}
    , .{},
        \\structure
        \\7 focus_changed
    );
    try t.expectName(groupTextId(2), "two");
}

test "semantic tree: a timer and a log are quiet, and an alert is not" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3,4,5]},
        \\{"id":2,"role":"button","label":"Stop"},
        \\{"id":3,"role":"timer","value":"1:00"},
        \\{"id":4,"role":"log","value":"one"},
        \\{"id":5,"role":"alert"}]}
    , .{},
        \\structure
        \\2 focus_changed
    );
    const quiet = [_][]const u8{
        \\{"seq":2,"nodes":[{"id":3,"role":"timer","value":"0:59"}]}
        ,
        \\{"seq":3,"nodes":[{"id":4,"role":"log","value":"one\ntwo"}]}
        ,
    };
    // The elements that change are the texts in them, 1 << 31 further.
    const expected = [_][]const u8{
        "2147483651 value '1:00' '0:59'\n2147483651 name '1:00' '0:59'",
        "2147483652 value 'one' 'one\ntwo'\n2147483652 name 'one' 'one\ntwo'",
    };
    for (quiet, expected) |json, events| try t.expect(json, .{}, events);
    try t.expect(
        \\{"seq":4,"nodes":[{"id":5,"role":"alert","value":"Disk full"}]}
    , .{},
        \\structure
        \\2 important_all 'Disk full'
    );
    try t.expectName(5, "");
    try t.expectName(groupTextId(5), "Disk full");
}

test "semantic tree: a field that becomes invalid says so" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2]},
        \\{"id":2,"role":"textbox","label":"Name","value":"x"}]}
    , .{},
        \\structure
        \\2 focus_changed
    );
    try testing.expect(!(try t.infoOf(2)).flags.invalid);
    // The second one has not changed, but makes NVDA look at the first.
    try t.expect(
        \\{"seq":2,"nodes":[{"id":2,"role":"textbox","label":"Name","value":"x","invalid":true,"description":"Too short"}]}
    , .{ .key = .other },
        \\2 help_text '' 'Too short'
        \\2 is_data_valid 1 0
        \\2 is_enabled 1 1
    );
    try testing.expect((try t.infoOf(2)).flags.invalid);
    // Once is enough when it has changed.
    try t.expect(
        \\{"seq":3,"nodes":[{"id":2,"role":"textbox","label":"Name","value":"x","disabled":true,"description":"Too short"}]}
    , .{},
        \\2 is_enabled 1 0
        \\2 is_data_valid 0 1
    );
}

test "semantic tree: a radio button is selected, not toggled" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":4,"name":"t","nodes":[
        \\{"id":1,"role":"listbox","children":[2,6]},
        \\{"id":2,"role":"radiogroup","label":"Theme","children":[3,4,5]},
        \\{"id":3,"role":"radio","label":"Light","checked":false,"actions":["click"]},
        \\{"id":4,"role":"radio","label":"Dark","checked":true,"actions":["click"]},
        \\{"id":5,"role":"radio","label":"Custom","actions":["click"]},
        \\{"id":6,"role":"option","label":"Other","selected":true,"actions":["click"]}]}
    , .{},
        \\structure
        \\4 focus_changed
    );
    for ([_]u32{ 3, 4 }, [_]bool{ false, true }) |id, selected| {
        const found = try t.infoOf(id);
        try testing.expectEqual(ControlType.radio_button, found.control_type);
        try testing.expect(found.flags.selection_item and !found.flags.toggle and !found.flags.invoke);
        try testing.expectEqual(selected, found.flags.selected);
        try testing.expect((try t.tree.container(t.ref(id))).?.eql(t.ref(2)));
    }
    // Nobody knows whether this one is checked.
    const unknown = (try t.infoOf(5)).flags;
    try testing.expect(!unknown.selection_item and !unknown.toggle and unknown.invoke);
    // The group has its own, and the list around it only what is no radio button.
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]u32{ 2, 1 }, [_]u32{ 4, 6 }) |id, expected| {
        const found = try t.tree.selection(arena.allocator(), t.ref(id));
        try testing.expectEqual(1, found.len);
        try testing.expect(found[0].eql(t.ref(expected)));
    }
    try testing.expect((try t.tree.container(t.ref(6))).?.eql(t.ref(1)));
    try t.expect(
        \\{"seq":2,"focus":3,"nodes":[
        \\{"id":3,"role":"radio","label":"Light","checked":true,"actions":["click"]},
        \\{"id":4,"role":"radio","label":"Dark","checked":false,"actions":["click"]}]}
    , .{ .key = .moves },
        \\3 is_selected 0 1
        \\3 selected
        \\3 focus_changed
        \\4 is_selected 1 0
        \\4 removed_from_selection
    );
    // Also if the focus stays.
    try t.expect(
        \\{"seq":3,"nodes":[
        \\{"id":3,"role":"radio","label":"Light","checked":false,"actions":["click"]},
        \\{"id":4,"role":"radio","label":"Dark","checked":true,"actions":["click"]}]}
    , .{},
        \\4 is_selected 0 1
        \\4 selected
        \\3 is_selected 1 0
        \\3 removed_from_selection
    );
}

test "semantic tree: a program without a tree speaks through an element of its own" {
    var t: TestTree = .{};
    defer t.deinit();
    try testing.expectEqual(null, try t.tree.navigate(.pane, .first_child));
    try t.expect("", .{ .announcements = &.{
        .{ .text = "one", .assertive = false },
        .{ .text = "two", .assertive = false },
    } },
        \\structure
        \\0 all 'one, two'
    );
    try testing.expect((try t.tree.navigate(.pane, .first_child)).?.eql(.speaker));
    try testing.expect((try t.tree.navigate(.speaker, .parent)).?.eql(.pane));
}

test "semantic tree: an id that is used again is another element" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(test_menu, .{}, "structure\n3 focus_changed");
    const old = t.ref(5);
    try t.expect(
        \\{"seq":2,"nodes":[{"id":5,"role":"status","value":"2 items","description":"d"}]}
    , .{}, "5 help_text '' 'd'");
    try testing.expect(old.eql(t.ref(5)));
    try t.expect(
        \\{"seq":3,"nodes":[{"id":5,"role":"button","label":"OK"}]}
    , .{}, "structure");
    try testing.expect(!old.eql(t.ref(5)));
    try testing.expectError(error.Closed, t.tree.nodeOf(old));
}

test "semantic tree: a node can label another" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":1,"name":"t","nodes":[
        \\{"id":1,"role":"dialog","label":"Settings","children":[2,3]},
        \\{"id":2,"role":"text","value":"Volume"},
        \\{"id":3,"role":"slider","labelled_by":[2],"num":5,"min":0,"max":10,"actions":["increment"]}]}
    , .{},
        \\structure
        \\1 focus_changed
    );
    try t.expectName(3, "Volume");
    const root = t.ref(1);
    const slider = t.ref(3);
    try testing.expect((try t.tree.navigate(.pane, .last_child)).?.eql(root));
    try testing.expect((try t.tree.navigate(root, .first_child)).?.eql(t.ref(2)));
    try testing.expect((try t.tree.navigate(root, .last_child)).?.eql(slider));
    try testing.expectEqual(null, try t.tree.navigate(slider, .next));
    try testing.expect((try t.tree.navigate(slider, .previous)).?.eql(t.ref(2)));
    try testing.expect((try t.tree.navigate(slider, .parent)).?.eql(root));
    try testing.expect((try t.tree.navigate(root, .parent)).?.eql(.pane));

    const about = try t.infoOf(3);
    try testing.expect(about.flags.range_value and !about.flags.range_readonly and !about.flags.value);
    try testing.expectEqual(5, about.num);
    try testing.expect((try t.infoOf(1)).flags.dialog);
    try t.expect(
        \\{"seq":2,"nodes":[{"id":3,"role":"slider","labelled_by":[2],"num":6,"min":0,"max":10}]}
    , .{ .key = .other }, "3 range_value 5 6");
}

test "semantic tree: a spin button's number is its value too" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3,4,5,6]},
        \\{"id":2,"role":"spinbutton","label":"Hours","num":7,"actions":["increment","decrement"]},
        \\{"id":3,"role":"spinbutton","label":"Speed","num":0.2},
        \\{"id":4,"role":"spinbutton","label":"Day","num":1,"value":"Monday"},
        \\{"id":5,"role":"slider","label":"Volume","num":50},
        \\{"id":6,"role":"spinbutton","label":"Year"}]}
    , .{}, "structure\n2 focus_changed");
    try t.expectValue(2, "7");
    try t.expectValue(3, "0.2");
    try t.expectValue(4, "Monday");
    try t.expectValue(5, "");
    try t.expectValue(6, "");
    const hours = (try t.infoOf(2)).flags;
    try testing.expect(hours.value and hours.range_value and !hours.readonly and !hours.range_readonly);
    const speed = (try t.infoOf(3)).flags;
    try testing.expect(speed.value and speed.range_value and speed.readonly and speed.range_readonly);
    try testing.expect(!(try t.infoOf(5)).flags.value);
    try testing.expect(!(try t.infoOf(6)).flags.value);
    // Only one event for each number, and one more for a program's own words.
    try t.expect(
        \\{"seq":2,"nodes":[{"id":2,"role":"spinbutton","label":"Hours","num":8,"actions":["increment","decrement"]}]}
    , .{ .key = .other }, "2 range_value 7 8");
    try t.expect(
        \\{"seq":3,"nodes":[{"id":4,"role":"spinbutton","label":"Day","num":2,"value":"Tuesday"}]}
    , .{ .key = .other }, "4 value 'Monday' 'Tuesday'\n4 range_value 1 2");
}

test "semantic tree: the number of a splitter or scroll bar is its value too" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3,4]},
        \\{"id":2,"role":"separator","label":"Files","num":40,"min":20,"max":80,"actions":["increment","decrement"]},
        \\{"id":3,"role":"scrollbar","label":"Rules","num":0,"max":7},
        \\{"id":4,"role":"separator"}]}
    , .{}, "structure\n2 focus_changed");
    try t.expectValue(2, "40");
    try t.expectValue(3, "0");
    const splitter = (try t.infoOf(2)).flags;
    try testing.expect(splitter.value and splitter.range_value and !splitter.readonly);
    try testing.expect((try t.infoOf(3)).flags.value and (try t.infoOf(3)).flags.readonly);
    try testing.expect(!(try t.infoOf(4)).flags.value and !(try t.infoOf(4)).flags.range_value);
    try t.expect(
        \\{"seq":2,"nodes":[{"id":2,"role":"separator","label":"Files","num":50,"min":20,"max":80,"actions":["increment","decrement"]}]}
    , .{ .key = .other }, "2 range_value 40 50");
}

test "semantic tree: custom actions are buttons" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"Files","nodes":[
        \\{"id":1,"role":"list","children":[2,3]},
        \\{"id":2,"role":"listitem","label":"main.zig","custom_actions":[{"id":7,"label":"Stage"},{"id":7,"label":"Again"},{"id":3,"label":"Discard"}]},
        \\{"id":3,"role":"listitem","label":"build.zig","children":[4],"custom_actions":[{"id":7,"label":"Stage"}]},
        \\{"id":4,"role":"text","label":"changed"}]}
    , .{},
        \\structure
        \\2 focus_changed
    );
    const file = t.ref(2);
    const stage = (try t.tree.navigate(file, .first_child)).?;
    const discard = (try t.tree.navigate(file, .last_child)).?;
    try testing.expectEqual(7, stage.action);
    try testing.expectEqual(3, discard.action);
    try testing.expectEqual(discard, (try t.tree.navigate(stage, .next)).?);
    try testing.expectEqual(null, try t.tree.navigate(discard, .next));
    try testing.expectEqual(stage, (try t.tree.navigate(discard, .previous)).?);
    try testing.expectEqual(null, try t.tree.navigate(stage, .previous));
    try testing.expectEqual(file, (try t.tree.navigate(stage, .parent)).?);
    try testing.expectEqual(null, try t.tree.navigate(stage, .first_child));

    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("Stage", try t.tree.name(arena.allocator(), stage));
    const info_ = try t.tree.info(arena.allocator(), stage);
    try testing.expect(info_.control_type == .button and info_.flags.invoke and !info_.flags.focusable);

    // They come after the children.
    const changed = (try t.tree.navigate(t.ref(3), .first_child)).?;
    try testing.expectEqual(t.ref(4), changed);
    const other = (try t.tree.navigate(changed, .next)).?;
    try testing.expectEqual(Ref{ .id = 3, .instance = t.ref(3).instance, .action = 7 }, other);
    try testing.expectEqual(changed, (try t.tree.navigate(other, .previous)).?);

    // Without the first, the second one is still the same element.
    try t.expect(
        \\{"seq":2,"nodes":[{"id":2,"role":"listitem","label":"main.zig","custom_actions":[{"id":3,"label":"Discard"}]}]}
    , .{}, "structure");
    try testing.expectError(error.Closed, t.tree.nodeOf(stage));
    try testing.expectEqual(discard, (try t.tree.navigate(file, .first_child)).?);

    // The program can no longer be asked.
    t.accepts.numeric = false;
    try t.expect("", .{}, "structure");
    try testing.expectError(error.Closed, t.tree.nodeOf(discard));
    try testing.expectEqual(null, try t.tree.navigate(file, .first_child));
}

test "semantic tree: the root says whose interface it is" {
    // The label, the name of the program, and what is heard.
    for ([_][3][]const u8{
        .{ "Files", "fm", "fm, Files" },
        .{ "", "fm", "fm" },
        .{ "fm", "fm", "fm" },
        .{ "Files", "", "Files" },
    }) |case| {
        var t: TestTree = .{};
        defer t.deinit();
        var buf: [200]u8 = undefined;
        try t.expect(try std.fmt.bufPrint(&buf,
            \\{{"full":true,"seq":1,"root":1,"focus":2,"name":"{s}","nodes":[
            \\{{"id":1,"role":"group","label":"{s}","children":[2]}},
            \\{{"id":2,"role":"button","label":"Open"}}]}}
        , .{ case[1], case[0] }), .{}, "structure\n2 focus_changed");
        try t.expectName(1, case[2]);
        try t.expectName(2, "Open");
    }
}

test "semantic tree: what is busy, what it controls and its language" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","lang":"sv","children":[2,3,5,6]},
        \\{"id":6,"role":"separator","label":"Results","num":40,"controls":[3]},
        \\{"id":2,"role":"combobox","label":"Find","value":"","controls":[3,9],"custom_actions":[{"id":1,"label":"Clear"}]},
        \\{"id":3,"role":"list","label":"Results","busy":true,"children":[4]},
        \\{"id":4,"role":"listitem","label":"Bonjour","lang":"fr"},
        \\{"id":5,"role":"note","value":"Hallo","lang":"de"}]}
    , .{}, "structure\n2 focus_changed");
    try testing.expect((try t.infoOf(3)).flags.busy and !(try t.infoOf(2)).flags.busy);

    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const field = t.ref(2);
    try testing.expectEqualSlices(Ref, &.{t.ref(3)}, try t.tree.controls(arena.allocator(), field));
    try testing.expectEqual(0, (try t.tree.controls(arena.allocator(), t.ref(3))).len);
    // Narrator would say that the splitter has suggestions.
    try testing.expectEqual(0, (try t.tree.controls(arena.allocator(), t.ref(6))).len);

    // The text of the note is an element of its own.
    for ([_]u32{ 1, 2, 3, 4, 5, groupTextId(5) }, [_][]const u8{ "sv", "sv", "sv", "fr", "de", "de" }) |id, lang|
        try testing.expectEqualStrings(lang, try t.tree.language(t.ref(id)));
    try testing.expectEqualStrings("sv", try t.tree.language((try t.tree.navigate(field, .first_child)).?));

    try t.expect(
        \\{"seq":2,"nodes":[{"id":3,"role":"list","label":"Results","children":[4]}]}
    , .{}, "3 item_status 'busy' ''");
}

test "semantic tree: what can be scrolled and closed" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":3,"name":"Help","nodes":[
        \\{"id":1,"role":"dialog","label":"Help","children":[2,3],"actions":["dismiss"]},
        \\{"id":2,"role":"document","value":"Keys","actions":["scroll_down"]},
        \\{"id":3,"role":"button","label":"OK","actions":["click"]}]}
    , .{},
        \\structure
        \\3 focus_changed
    );
    const dialog = (try t.infoOf(1)).flags;
    try testing.expect(dialog.dismissable and !dialog.scroll_up and !dialog.scroll_down);
    const page = (try t.infoOf(2)).flags;
    try testing.expect(!page.dismissable and !page.scroll_up and page.scroll_down);
}

test "semantic tree: a paragraph that only holds others is left out" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":4,"name":"t","nodes":[
        \\{"id":1,"role":"region","label":"Help","children":[2,6,7,9,11]},
        \\{"id":2,"role":"paragraph","children":[3,4,5]},
        \\{"id":3,"role":"text","label":"You can "},
        \\{"id":4,"role":"link","label":"work offline","actions":["click"]},
        \\{"id":5,"role":"text","label":" in between."},
        \\{"id":6,"role":"paragraph","value":"Only text."},
        \\{"id":7,"role":"paragraph","label":"Both stay.","children":[8]},
        \\{"id":8,"role":"link","label":"both"},
        \\{"id":9,"role":"paragraph","labelled_by":[3],"children":[10]},
        \\{"id":10,"role":"link","label":"it"},
        \\{"id":11,"role":"paragraph"}]}
    , .{}, "structure\n4 focus_changed");
    const paragraph = try t.infoOf(2);
    try testing.expectEqual(ControlType.group, paragraph.control_type);
    try testing.expect(!paragraph.flags.control);
    for ([_]u32{ 3, 5, 6, 7, 9, 11 }) |id| {
        const found = try t.infoOf(id);
        try testing.expectEqual(ControlType.text, found.control_type);
        try testing.expect(found.flags.control);
    }
}

test "semantic tree: numbers as text" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tmp = arena.allocator();
    for ([_]struct { f64, []const u8 }{
        .{ 7, "7" },         .{ 0, "0" },            .{ -0.0, "0" },
        .{ -5, "-5" },       .{ 30, "30" },          .{ 100, "100" },
        .{ 2.5, "2.5" },     .{ 0.05, "0.05" },      .{ 0.30000000000000004, "0.3" },
        .{ 12000, "12000" }, .{ 1e-7, "0.0000001" }, .{ 1e16, "10000000000000000" },
    }) |case| {
        const text = try plainNumber(tmp, case[0]);
        try testing.expectEqualStrings(case[1], text);
        try testing.expectApproxEqAbs(case[0], parseNumber(text).?, 1e-9);
    }
    try testing.expectEqual(309, (try plainNumber(tmp, std.math.floatMax(f64))).len);
    for ([_][]const u8{ "", "7 o'clock", " 7", "inf", "nan", "0x7", "1_000", "1e999" }) |text|
        try testing.expectEqual(null, parseNumber(text));
}

test "semantic tree: the headers of a cell" {
    var t: TestTree = .{};
    defer t.deinit();
    // The same with and without saying where each cell is.
    for ([_][]const u8{
        \\{"full":true,"seq":1,"root":1,"focus":1,"name":"t","nodes":[
        \\{"id":1,"role":"grid","label":"People","rows":3,"children":[10,20,30]},
        \\{"id":10,"role":"row","children":[11,12]},
        \\{"id":11,"role":"columnheader","label":"Name"},{"id":12,"role":"columnheader","label":"City"},
        \\{"id":20,"role":"row","children":[21,22]},
        \\{"id":21,"role":"rowheader","label":"Ada Berg"},{"id":22,"role":"gridcell","label":"Oslo"},
        \\{"id":30,"role":"row","children":[31,32]},
        \\{"id":31,"role":"rowheader","label":"Bo Dahl"},{"id":32,"role":"gridcell","label":"Lund"}]}
        ,
        \\{"full":true,"seq":2,"root":1,"focus":1,"name":"t","nodes":[
        \\{"id":1,"role":"grid","label":"People","children":[10,20,30]},
        \\{"id":10,"role":"row","row":0,"children":[11,12]},
        \\{"id":11,"role":"columnheader","label":"Name","col":0},{"id":12,"role":"columnheader","label":"City","col":1},
        \\{"id":20,"role":"row","children":[21,22]},
        \\{"id":21,"role":"rowheader","label":"Ada Berg","row":1,"col":0},{"id":22,"role":"gridcell","label":"Oslo","row":1,"col":1},
        \\{"id":30,"role":"row","children":[31,32]},
        \\{"id":31,"role":"rowheader","label":"Bo Dahl","row":2,"col":0},{"id":32,"role":"gridcell","label":"Lund","row":2,"col":1}]}
    }, 0..) |json, i| {
        try t.expect(json, .{}, if (i == 0) "structure\n1 focus_changed" else "");
        try t.expectHeaders(1, .column, &.{ 11, 12 });
        try t.expectHeaders(1, .row, &.{ 21, 31 });
        try t.expectHeaders(32, .column, &.{12});
        try t.expectHeaders(32, .row, &.{31});
        // No header is its own, and rows have none.
        try t.expectHeaders(31, .column, &.{11});
        try t.expectHeaders(31, .row, &.{});
        try t.expectHeaders(12, .column, &.{});
        try t.expectHeaders(12, .row, &.{});
        try t.expectHeaders(30, .column, &.{});
        try t.expectPlace(32, .{ 2, 1 });
        try t.expectPlace(30, null);

        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        const table = (try t.tree.place(alloc, t.ref(1))).?;
        try testing.expectEqual(Place{ .table = t.ref(1), .rows = 3, .cols = 2, .is_table = 1, .has_headers = 1 }, table);
        try testing.expect((try t.tree.place(alloc, t.ref(32))).?.table.eql(t.ref(1)));
        try testing.expect((try t.tree.cellAt(alloc, t.ref(1), 2, 1)).?.eql(t.ref(32)));
        try testing.expectEqual(null, try t.tree.cellAt(alloc, t.ref(1), 2, 2));
        // A row without a name still is not a control.
        try testing.expect(!(try t.infoOf(30)).flags.control);
    }
}

test "semantic tree: tables that are not so simple" {
    var t: TestTree = .{};
    defer t.deinit();
    // Two header rows, one of them shorter, far above the rows that are there,
    // and a table in a cell.
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":1,"name":"t","nodes":[
        \\{"id":1,"role":"table","rows":50001,"children":[2,30]},{"id":2,"role":"rowgroup","children":[10,20]},
        \\{"id":10,"role":"row","children":[11,12]},{"id":11,"role":"columnheader"},{"id":12,"role":"columnheader"},
        \\{"id":20,"role":"row","children":[21]},{"id":21,"role":"columnheader"},
        \\{"id":30,"role":"row","row":900,"children":[31,32]},{"id":31,"role":"cell"},{"id":32,"role":"cell","children":[40]},
        \\{"id":40,"role":"table","children":[41]},{"id":41,"role":"row","children":[42]},{"id":42,"role":"cell"}]}
    , .{}, "structure\n1 focus_changed");
    try t.expectHeaders(31, .column, &.{ 11, 21 });
    try t.expectHeaders(32, .column, &.{12});
    try t.expectHeaders(32, .row, &.{});
    try t.expectPlace(32, .{ 900, 1 });
    try t.expectPlace(42, .{ 0, 0 });
    try t.expectHeaders(42, .column, &.{});

    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const inner = (try t.tree.place(arena.allocator(), t.ref(42))).?;
    try testing.expect(inner.table.eql(t.ref(40)) and inner.has_headers == 0);
    try testing.expectEqual(50001, (try t.tree.place(arena.allocator(), t.ref(1))).?.rows);
}

test "semantic tree: where the elements are" {
    var t: TestTree = .{};
    defer t.deinit();
    // The cursor is in row 9, the last of the region's three.
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":1,"name":"t","region":{"rows":3},"nodes":[
        \\{"id":1,"role":"group","children":[2,3]},
        \\{"id":2,"role":"button","label":"A","bounds":[0,0,5,1]},
        \\{"id":3,"role":"button","label":"B","bounds":[6,2,5,1]}]}
    , .{}, "structure\n1 focus_changed");
    const alloc = testing.allocator;
    try testing.expectEqual(Cells{ .left = 0, .top = 7, .right = 5, .bottom = 8 }, try t.tree.cells(alloc, t.ref(2)));
    try testing.expectEqual(Cells{ .left = 0, .top = 7, .right = 11, .bottom = 10 }, try t.tree.cells(alloc, t.ref(1)));
    try testing.expect((try t.tree.at(alloc, 7, 9)).?.eql(t.ref(3)));
    try testing.expect((try t.tree.at(alloc, 7, 8)).?.eql(t.ref(1)));
    try testing.expectEqual(null, try t.tree.at(alloc, 7, 5));
}

test "semantic tree: an element without bounds is shown where the one around it is" {
    var t: TestTree = .{};
    defer t.deinit();
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":1,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,7]},
        \\{"id":2,"role":"grid","children":[3]},
        \\{"id":3,"role":"row","bounds":[0,1,20,1],"children":[4,5]},
        \\{"id":4,"role":"gridcell","label":"node"},
        \\{"id":5,"role":"gridcell","label":"4812","children":[6]},
        \\{"id":6,"role":"link","label":"4812","bounds":[5,1,2,1]},
        \\{"id":7,"role":"status","label":"ready"}]}
    , .{}, "structure\n1 focus_changed");
    const alloc = testing.allocator;
    const row = (try t.tree.cells(alloc, t.ref(3))).?;
    try testing.expectEqual(null, try t.tree.cells(alloc, t.ref(4)));
    try testing.expectEqual(row, (try t.tree.highlight(alloc, t.ref(4))).?);
    // What is inside comes first.
    try testing.expectEqual(try t.tree.cells(alloc, t.ref(6)), try t.tree.highlight(alloc, t.ref(5)));
    try testing.expectEqual(null, try t.tree.highlight(alloc, t.ref(7)));
    // The pointer still finds the row.
    try testing.expect((try t.tree.at(alloc, 1, row.top)).?.eql(t.ref(3)));
}

test "semantic tree: keys such as j have the line said that they move to" {
    var t: TestTree = .{};
    defer t.deinit();
    const field = struct {
        fn f(comptime seq: u32, comptime value: []const u8, comptime caret: u32) []const u8 {
            return std.fmt.comptimePrint(
                \\{{"seq":{d},"nodes":[{{"id":2,"role":"textbox","multiline":true,"value":"{s}","sel":{{"anchor":{d},"focus":{d}}}}}]}}
            , .{ seq, value, caret, caret });
        }
    }.f;
    const text = "one\\ntwo six\\n\\nfour\\n";
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2]},
        \\{"id":2,"role":"textbox","multiline":true,"value":"one\ntwo six\n\nfour\n","sel":{"anchor":0,"focus":0}}]}
    , .{}, "structure\n2 focus_changed");
    try t.expect(field(2, text, 4), .{ .key = .other }, "2 text_selection_changed\n2 all 'two six'");
    try testing.expectEqual(null, t.wait);
    // On the same line, the word or the character.
    try t.expect(field(3, text, 8), .{ .key = .other }, "2 text_selection_changed\n2 all 'six'");
    try t.expect(field(4, text, 7), .{ .key = .other }, "2 text_selection_changed\n2 all 'space'");
    try t.expect(field(5, text, 12), .{ .key = .other }, "2 text_selection_changed\n2 all 'blank'");
    // A screen reader reads it by itself after an arrow key, and nobody
    // pressed anything for the next one.
    try t.expect(field(6, text, 13), .{ .key = .moves }, "2 text_selection_changed");
    try t.expect(field(7, text, 0), .{}, "2 text_selection_changed");
    // Typing
    try t.expect(field(8, "xone\\ntwo six\\n\\nfour\\n", 1), .{ .key = .other },
        \\2 value 'one
        \\two six
        \\
        \\four
        \\' 'xone
        \\two six
        \\
        \\four
        \\'
        \\2 text_changed
        \\2 text_selection_changed
    );
}

test "semantic tree: while a key is held, only the first line and the last are told" {
    var t: TestTree = .{};
    defer t.deinit();
    const lines = struct {
        /// Three lines from the one with this number, and the caret in one.
        fn f(comptime seq: u32, comptime first: u32, comptime line: u32) []const u8 {
            return std.fmt.comptimePrint(
                \\{{"seq":{d},"nodes":[{{"id":2,"role":"textbox","multiline":true,"value":"l{d}\nl{d}\nl{d}\n","sel":{{"anchor":{d},"focus":{d}}}}}]}}
            , .{ seq, first, first + 1, first + 2, line * 3, line * 3 });
        }
    }.f;
    try t.expect(
        \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3]},
        \\{"id":2,"role":"textbox","multiline":true,"value":"l1\nl2\nl3\n","sel":{"anchor":0,"focus":0}},
        \\{"id":3,"role":"button","label":"Save"}]}
    , .{}, "structure\n2 focus_changed");
    try t.expect(lines(2, 1, 1), .{ .key = .other }, "2 text_selection_changed\n2 all 'l2'");
    try t.expect(lines(3, 1, 2), .{ .key = .other, .after = 30 }, "");
    try testing.expectEqual(150, t.wait);
    try t.expect(lines(4, 2, 2), .{ .key = .other, .after = 30 }, "");
    try t.expect(lines(5, 3, 2), .{ .key = .other, .after = 30 }, "");
    try t.expect("", .{ .after = 100 }, "");
    try testing.expectEqual(50, t.wait);
    try t.expect("", .{ .after = 50 },
        \\2 value 'l1
        \\l2
        \\l3
        \\' 'l3
        \\l4
        \\l5
        \\'
        \\2 text_changed
        \\2 text_selection_changed
        \\2 all 'l5'
    );
    try testing.expectEqual(null, t.wait);

    // An arrow key ends the wait, and so does another focus.
    try t.expect(lines(6, 4, 2), .{ .key = .other, .after = 30 }, "");
    try t.expect(lines(7, 4, 1), .{ .key = .moves, .after = 30 },
        \\2 value 'l3
        \\l4
        \\l5
        \\' 'l4
        \\l5
        \\l6
        \\'
        \\2 text_changed
        \\2 text_selection_changed
    );
    try t.expect(lines(8, 4, 2), .{ .key = .other }, "2 text_selection_changed\n2 all 'l6'");
    try t.expect(
        \\{"seq":9,"nodes":[{"id":2,"role":"textbox","multiline":true,"value":"l4\nl5\nl6\n","sel":{"anchor":0,"focus":0}}]}
    , .{ .key = .other, .after = 30 }, "");
    try t.expect(
        \\{"seq":10,"focus":3}
    , .{ .key = .other, .after = 30 }, "2 text_selection_changed\n3 focus_changed");
}
