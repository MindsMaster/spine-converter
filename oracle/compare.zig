const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;

const max_reported = 10;
/// Rig animations and trailing bones the converter adds, see helper_prefix
const helper_prefix = "spine-converter/";

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const all_args = try init.minimal.args.toSlice(arena);
    var args: std.ArrayList([]const u8) = .empty;
    var clip = true;
    var clip_region = false;
    var dark = true;
    var dropped = false;
    var common_skins = false;
    var excuse_path: ?[]const u8 = null;
    var next: usize = 0;
    while (next < all_args.len) : (next += 1) {
        const arg = all_args[next];
        if (std.mem.eql(u8, arg, "--no-clip")) {
            clip = false;
        } else if (std.mem.eql(u8, arg, "--clip-region")) {
            clip_region = true;
        } else if (std.mem.eql(u8, arg, "--no-dark")) {
            dark = false;
        } else if (std.mem.eql(u8, arg, "--no-dropped")) {
            dropped = true;
        } else if (std.mem.eql(u8, arg, "--common-skins")) {
            common_skins = true;
        } else if (std.mem.eql(u8, arg, "--excuse") and next + 1 < all_args.len) {
            next += 1;
            excuse_path = all_args[next];
        } else try args.append(arena, arg);
    }

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {};

    if (args.items.len < 3 or args.items.len > 6) {
        try out.writeAll("usage: pose-compare [--no-clip | --clip-region] [--no-dark] [--no-dropped] [--common-skins] [--excuse <scope>] <expected.dump> <actual.dump> [abs tolerance] [rel tolerance] [color tolerance]\n");
        return 2;
    }
    const expected: Dump = try .open(io, arena, args.items[1]);
    const actual: Dump = try .open(io, arena, args.items[2]);
    if (expected.frames.len == 0 or actual.frames.len == 0) {
        try out.writeAll("empty dump\n");
        return 1;
    }
    const names = expected.names;
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();

    var c: Comparison = .{
        .out = out,
        .gpa = arena,
        .abs_tolerance = if (args.items.len > 3) try std.fmt.parseFloat(f64, args.items[3]) else 1e-3,
        .rel_tolerance = if (args.items.len > 4) try std.fmt.parseFloat(f64, args.items[4]) else 1e-5,
        .color_tolerance = if (args.items.len > 5) try std.fmt.parseFloat(f64, args.items[5]) else 2e-3,
        .clip = clip,
        .clip_region = clip_region,
        .dark = dark,
        .dropped = dropped,
        .names = names,
    };
    const excuse: Excuse = if (excuse_path) |path| try .read(io, arena, path, names) else .{};
    try c.boneNames(names, actual.names);
    try c.exact(names, actual.names, "slots");
    if (!common_skins) try c.exact(names, actual.names, "skins");
    const actual_skins = actual.names.object.get("skins").?;
    // samples pair in order within a skin and animation, so a shorter animation shifts no other
    var groups: std.StringArrayHashMapUnmanaged([2]std.ArrayList(usize)) = .empty;
    for ([_]Dump{ expected, actual }, 0..) |dump, side| {
        for (dump.frames, 0..) |frame, i| {
            var cursor: Cursor = .{ .bytes = frame };
            const skin = try cursor.text() orelse return error.Malformed;
            const animation = try cursor.text() orelse return error.Malformed;
            if (common_skins and side == 0 and Excuse.find(actual_skins, skin) == null) continue;
            const key = try std.fmt.allocPrint(scratch.allocator(), "{s}\x00{s}", .{ skin, animation });
            defer _ = scratch.reset(.retain_capacity);
            const entry = try groups.getOrPut(arena, key);
            if (!entry.found_existing) {
                entry.key_ptr.* = try arena.dupe(u8, key);
                entry.value_ptr.* = .{ .empty, .empty };
            }
            try entry.value_ptr[side].append(arena, i);
        }
    }
    for (groups.keys(), groups.values()) |key, group| {
        const animation = key[std.mem.indexOfScalar(u8, key, 0).? + 1 ..];
        const es = group[0].items;
        const as = group[1].items;
        if (es.len == 0 and std.mem.startsWith(u8, animation, helper_prefix)) continue;
        const paired = @min(es.len, as.len);
        for (es[0..paired], as[0..paired]) |ei, ai| {
            defer _ = scratch.reset(.retain_capacity);
            c.line = ei + 1;
            const e: Sample = try .parse(scratch.allocator(), expected.frames[ei]);
            const a: Sample = try .parse(scratch.allocator(), actual.frames[ai]);
            try c.sample(&excuse, e, a);
        }
        c.context = animation;
        c.excusing = paired > 0 and excuse.duration(animation);
        for (es[paired..]) |ei| {
            c.line = ei + 1;
            try c.mismatch("{s} missing from actual", .{"sample"});
        }
        for (as[paired..]) |ai| {
            c.line = ai + 1;
            try c.mismatch("{s} missing from expected", .{"sample"});
        }
        c.context = "";
        c.excusing = false;
    }
    for (c.by_key.keys(), c.by_key.values()) |key, count| try out.print("  {s}: {d}\n", .{ key, count });
    try out.print("{d} samples, {d} mismatches, max deviation {e}\n", .{ expected.frames.len, c.mismatches, c.max_deviation });
    if (excuse_path != null) try out.print("excused {d}\n", .{c.excused});
    return if (c.mismatches == 0) 0 else 1;
}

/// A JSON line of names, then frames written by oracle/dump.h and oracle/csharp/Output.cs
const Dump = struct {
    names: Value,
    frames: []const []const u8,

    fn open(io: Io, arena: std.mem.Allocator, path: []const u8) !Dump {
        const handle = try Io.Dir.cwd().openFile(io, path, .{});
        const length: usize = @intCast(try handle.length(io));
        if (length == 0) return .{ .names = .null, .frames = &.{} };
        const map = try handle.createMemoryMap(io, .{ .len = length, .protection = .{ .read = true, .write = false }, .populate = false });
        const end = std.mem.indexOfScalar(u8, map.memory, '\n') orelse return error.Malformed;
        var frames: std.ArrayList([]const u8) = .empty;
        var cursor: Cursor = .{ .bytes = map.memory[end + 1 ..] };
        while (cursor.bytes.len > 0) try frames.append(arena, try cursor.take(try cursor.count() orelse return error.Malformed));
        return .{ .names = try std.json.parseFromSliceLeaky(Value, arena, map.memory[0..end], .{}), .frames = frames.items };
    }
};

const Cursor = struct {
    bytes: []const u8,

    fn take(c: *Cursor, n: usize) ![]const u8 {
        if (n > c.bytes.len) return error.Malformed;
        defer c.bytes = c.bytes[n..];
        return c.bytes[0..n];
    }

    fn int(c: *Cursor) !i32 {
        return std.mem.readInt(i32, (try c.take(4))[0..4], .little);
    }

    fn float(c: *Cursor) !f32 {
        return @bitCast(try c.int());
    }

    /// Negative counts are null
    fn count(c: *Cursor) !?usize {
        return std.math.cast(usize, try c.int());
    }

    fn text(c: *Cursor) !?[]const u8 {
        return try c.take(try c.count() orelse return null);
    }

    fn list(c: *Cursor, T: type) !?[]align(1) const T {
        return @ptrCast(try c.take((try c.count() orelse return null) * @sizeOf(T)));
    }
};

const Floats = ?[]align(1) const f32;

const Sample = struct {
    skin: []const u8,
    animation: []const u8,
    time: f32,
    events: ?[]const Event,
    bones: []const Floats,
    slots: []const Slot,
    draw_order: []align(1) const i32,

    const Event = struct { name: []const u8, int: i32, float: f32, string: []const u8, volume: f32, balance: f32, time: f32, audio: []const u8 };
    const Slot = struct { attachment: ?[]const u8, color: Floats, dark: Floats, sequence: ?i32, vertices: Floats, clip: Floats };

    fn parse(arena: std.mem.Allocator, frame: []const u8) !Sample {
        var c: Cursor = .{ .bytes = frame };
        const skin = try c.text() orelse return error.Malformed;
        const animation = try c.text() orelse return error.Malformed;
        const time = try c.float();
        var events: ?[]Event = null;
        if (try c.count()) |n| {
            events = try arena.alloc(Event, n);
            for (events.?) |*e| e.* = .{
                .name = try c.text() orelse return error.Malformed,
                .int = try c.int(),
                .float = try c.float(),
                .string = try c.text() orelse return error.Malformed,
                .volume = try c.float(),
                .balance = try c.float(),
                .time = try c.float(),
                .audio = try c.text() orelse return error.Malformed,
            };
        }
        const bones = try arena.alloc(Floats, try c.count() orelse return error.Malformed);
        for (bones) |*b| b.* = try c.list(f32);
        const slots = try arena.alloc(Slot, try c.count() orelse return error.Malformed);
        for (slots) |*s| {
            s.attachment = try c.text();
            s.color = try c.list(f32);
            s.dark = try c.list(f32);
            const sequence = try c.int();
            s.sequence = if (sequence == std.math.minInt(i32)) null else sequence;
            s.vertices = try c.list(f32);
            s.clip = try c.list(f32);
        }
        return .{
            .skin = skin,
            .animation = animation,
            .time = time,
            .events = events,
            .bones = bones,
            .slots = slots,
            .draw_order = try c.list(i32) orelse return error.Malformed,
        };
    }
};

const Comparison = struct {
    out: *Io.Writer,
    line: usize = 0,
    context: []const u8 = "",
    abs_tolerance: f64,
    rel_tolerance: f64,
    /// Default is half an 8-bit channel step
    color_tolerance: f64,
    mismatches: usize = 0,
    excusing: bool = false,
    excused: usize = 0,
    max_deviation: f64 = 0,
    gpa: std.mem.Allocator,
    by_key: std.StringArrayHashMapUnmanaged(usize) = .empty,
    clip: bool,
    clip_region: bool,
    dark: bool,
    dropped: bool,
    /// First line of the expected dump
    names: Value,
    /// Trailing helper bones of the actual skeleton
    helpers: usize = 0,

    fn sample(c: *Comparison, excuse: *const Excuse, e: Sample, a: Sample) !void {
        const animation = e.animation;
        c.excusing = excuse.all(animation);
        try c.events(e.events, a.events);
        c.excusing = false;
        try c.number(e.time, a.time, "time");
        const ab = a.bones[0..a.bones.len -| c.helpers];
        if (e.bones.len != ab.len) try c.mismatch("bone count {d} vs {d}", .{ e.bones.len, ab.len });
        const bone_names = c.names.object.get("bones").?.array.items;
        const bones = @min(e.bones.len, ab.len);
        for (e.bones[0..bones], ab[0..bones], 0..) |bone_e, bone_a, i| {
            c.context = if (i < bone_names.len) bone_names[i].string else "";
            c.excusing = excuse.bone(animation, i);
            try c.numbers(bone_e, bone_a, "bones");
        }
        c.context = "";
        c.excusing = excuse.order(animation);
        if (!std.mem.eql(u8, @ptrCast(e.draw_order), @ptrCast(a.draw_order))) try c.mismatch("{s} differs", .{"drawOrder"});
        c.excusing = false;
        if (e.slots.len != a.slots.len) return c.mismatch("slot count {d} vs {d}", .{ e.slots.len, a.slots.len });
        const slot_names = c.names.object.get("slots").?.array.items;
        for (e.slots, a.slots, 0..) |slot_e, slot_a, i| {
            c.context = if (i < slot_names.len) slot_names[i].string else "";
            c.excusing = excuse.slot(animation, e.skin, i);
            // Dropped attachments draw nothing in the target
            if (c.dropped and slot_a.attachment == null and slot_e.attachment != null) continue;
            if (!same(slot_e.attachment, slot_a.attachment)) try c.mismatch("{s} differs", .{"attachment"});
            if (slot_e.sequence != null and slot_a.sequence != null and slot_e.sequence.? != slot_a.sequence.?) try c.mismatch("{s} differs", .{"sequence"});
            try c.numbers(slot_e.color, slot_a.color, "color");
            if (c.dark) try c.numbers(slot_e.dark, slot_a.dark, "dark");
            if (!c.clip_region or slot_e.clip == null) try c.numbers(slot_e.vertices, slot_a.vertices, "vertices");
            if (c.clip) try c.numbers(slot_e.clip, slot_a.clip, "clip");
        }
        c.context = "";
        c.excusing = false;
    }

    fn mismatch(c: *Comparison, comptime fmt: []const u8, args: anytype) !void {
        if (c.excusing) {
            c.excused += 1;
            return;
        }
        c.mismatches += 1;
        if (@hasField(@TypeOf(args), "0") and @TypeOf(args[0]) == []const u8) {
            const entry = try c.by_key.getOrPutValue(c.gpa, args[0], 0);
            entry.value_ptr.* += 1;
        }
        if (c.mismatches > max_reported) return;
        try c.out.print("sample {d} {s}: " ++ fmt ++ "\n", .{ c.line, c.context } ++ args);
    }

    fn boneNames(c: *Comparison, e: Value, a: Value) !void {
        const expected = e.object.get("bones").?.array.items;
        const actual = a.object.get("bones").?.array.items;
        var n = actual.len;
        while (n > expected.len and std.mem.startsWith(u8, actual[n - 1].string, helper_prefix)) n -= 1;
        c.helpers = actual.len - n;
        if (n != expected.len) return c.mismatch("{s} differs", .{"bones"});
        for (expected, actual[0..n]) |x, y| if (!equal(x, y)) return c.mismatch("{s} differs", .{"bones"});
    }

    fn exact(c: *Comparison, e: Value, a: Value, key: []const u8) !void {
        const ev = e.object.get(key) orelse Value.null;
        const av = a.object.get(key) orelse Value.null;
        if (!equal(ev, av)) try c.mismatch("{s} differs", .{key});
    }

    /// Volume and balance only load with audio
    fn events(c: *Comparison, expected: ?[]const Sample.Event, actual: ?[]const Sample.Event) !void {
        const es = expected orelse return if (actual != null) c.mismatch("{s} differ", .{"events"});
        const as = actual orelse return c.mismatch("{s} differ", .{"events"});
        if (es.len != as.len) return c.mismatch("{s} count differs", .{"events"});
        for (es, as) |e, a| {
            if (!std.mem.eql(u8, e.name, a.name) or e.int != a.int or !std.mem.eql(u8, e.string, a.string) or !std.mem.eql(u8, e.audio, a.audio)) {
                try c.mismatch("{s} differ", .{"events"});
            }
            try c.number(e.float, a.float, "events");
            try c.number(e.time, a.time, "events");
            if (e.audio.len == 0) continue;
            try c.number(e.volume, a.volume, "events");
            try c.number(e.balance, a.balance, "events");
        }
    }

    fn numbers(c: *Comparison, expected: Floats, actual: Floats, key: []const u8) !void {
        const es = expected orelse return if (actual != null) c.mismatch("{s} null differs", .{key});
        const as = actual orelse return c.mismatch("{s} length differs", .{key});
        if (es.len != as.len) return c.mismatch("{s} length differs", .{key});
        for (es, as) |e, a| try c.number(e, a, key);
    }

    fn number(c: *Comparison, expected: f32, actual: f32, key: []const u8) !void {
        if (!std.math.isFinite(expected) or !std.math.isFinite(actual)) {
            if (std.math.isFinite(expected) or std.math.isFinite(actual)) try c.mismatch("{s} {d} vs {d}", .{ key, expected, actual });
            return;
        }
        const x: f64 = expected;
        const y: f64 = actual;
        const deviation = @abs(x - y);
        if (!c.excusing) c.max_deviation = @max(c.max_deviation, deviation);
        const color = std.mem.eql(u8, key, "color") or std.mem.eql(u8, key, "dark");
        const allowed = if (color) @min(c.abs_tolerance, c.color_tolerance) else c.abs_tolerance + c.rel_tolerance * @max(@abs(x), @abs(y));
        if (deviation > allowed) try c.mismatch("{s} {d} vs {d}", .{ key, x, y });
    }
};

fn same(a: ?[]const u8, b: ?[]const u8) bool {
    return std.mem.eql(u8, a orelse return b == null, b orelse return false);
}

fn equal(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .integer => |i| i == b.integer,
        .string => |s| std.mem.eql(u8, s, b.string),
        .array => |arr| arr.items.len == b.array.items.len and for (arr.items, b.array.items) |x, y| {
            if (!equal(x, y)) break false;
        } else true,
        else => false,
    };
}

/// Lines written by oracle/scope.zig, animation * matches every sample
const Excuse = struct {
    groups: std.StringHashMapUnmanaged(Group) = .empty,

    const Group = struct {
        bones: std.AutoHashMapUnmanaged(usize, void) = .empty,
        slots: std.AutoHashMapUnmanaged(usize, void) = .empty,
        skin_slots: std.ArrayList(struct { slot: usize, skin: []const u8 }) = .empty,
        order: bool = false,
        all: bool = false,
        duration: bool = false,
    };

    fn read(io: Io, arena: std.mem.Allocator, path: []const u8, names: Value) !Excuse {
        const data = try Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
        var x: Excuse = .{};
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var fields: [4][]const u8 = .{ "", "", "", "" };
            var count: usize = 0;
            var it = std.mem.splitScalar(u8, line, '\t');
            while (it.next()) |field| : (count += 1) {
                if (count < fields.len) fields[count] = field;
            }
            const kind = fields[0];
            const animation = if (std.mem.eql(u8, kind, "order") or std.mem.eql(u8, kind, "all") or std.mem.eql(u8, kind, "duration")) fields[1] else fields[2];
            const entry = try x.groups.getOrPutValue(arena, animation, .{});
            const g = entry.value_ptr;
            if (std.mem.eql(u8, kind, "all")) {
                g.all = true;
            } else if (std.mem.eql(u8, kind, "order")) {
                g.order = true;
            } else if (std.mem.eql(u8, kind, "duration")) {
                g.duration = true;
            } else if (std.mem.eql(u8, kind, "bone")) {
                if (find(names.object.get("bones").?, fields[1])) |i| try g.bones.put(arena, i, {});
            } else if (std.mem.eql(u8, kind, "slot")) {
                const i = find(names.object.get("slots").?, fields[1]) orelse continue;
                if (count > 3) try g.skin_slots.append(arena, .{ .slot = i, .skin = fields[3] }) else try g.slots.put(arena, i, {});
            }
        }
        return x;
    }

    fn find(list: Value, name: []const u8) ?usize {
        for (list.array.items, 0..) |item, i| {
            if (std.mem.eql(u8, item.string, name)) return i;
        }
        return null;
    }

    fn lookup(x: *const Excuse, animation: []const u8) [2]?*Group {
        return .{ x.groups.getPtr(animation), x.groups.getPtr("*") };
    }

    fn all(x: *const Excuse, animation: []const u8) bool {
        for (x.lookup(animation)) |g| if (g != null and g.?.all) return true;
        return false;
    }

    fn order(x: *const Excuse, animation: []const u8) bool {
        for (x.lookup(animation)) |g| if (g != null and (g.?.all or g.?.order)) return true;
        return false;
    }

    /// Samples past the shorter end of the animation, never through *
    fn duration(x: *const Excuse, animation: []const u8) bool {
        const g = x.groups.getPtr(animation) orelse return false;
        return g.duration;
    }

    fn bone(x: *const Excuse, animation: []const u8, i: usize) bool {
        for (x.lookup(animation)) |g| if (g != null and (g.?.all or g.?.bones.contains(i))) return true;
        return false;
    }

    fn slot(x: *const Excuse, animation: []const u8, skin: []const u8, i: usize) bool {
        for (x.lookup(animation)) |group| {
            const g = group orelse continue;
            if (g.all or g.slots.contains(i)) return true;
            for (g.skin_slots.items) |s| {
                if (s.slot == i and std.mem.eql(u8, s.skin, skin)) return true;
            }
        }
        return false;
    }
};
