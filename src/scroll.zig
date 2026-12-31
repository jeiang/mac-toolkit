//! macOS applies one scroll direction to every pointing device. Before that, its
//! HID event system runs each mouse's wheel through an acceleration table: how
//! far to scroll for how fast the wheel turns. A mouse whose table has the same
//! distances below zero scrolls the other way with macOS's own feel, and the
//! trackpad, which has a table of its own, keeps the direction System Settings
//! chose. No event passes through this process, so macOS asks for no permission.
//!
//! None of this is documented. IOHIDFamily's IOHIDPointerScrollFilter.cpp and
//! IOHIDAccelerationAlgorithm.cpp show how macOS reads a table: when the mouse
//! connects, and whenever its scroll speed is set. So a table takes effect once
//! the mouse is set to the speed it already has. It stays with the mouse until
//! the mouse disconnects, whatever becomes of this process.
//!
//! The table turns the wheel around, so it assumes System Settings keeps
//! Natural Scrolling on for the trackpad: with it off the wheel arrives already
//! classic, and turning it around would make the mouse natural.
//!
//! Apple's mice scroll smoothly, by a table or a curve of their own, and are
//! left alone with the trackpad.
const std = @import("std");
const assert = std.debug.assert;
const objc = @import("nanoui").objc;

/// 1 in the table's 16.16 fixed point.
const one = 1 << 16;
/// The table holds the scroll speeds from 0 to 1 in this many steps. macOS
/// interpolates between two speeds from the greater distance to the lesser when
/// both are below zero, the wrong way round, so System Settings' speeds need to
/// be in the table themselves, and any other needs close neighbours.
const speed_steps = 16;

/// A look at the mice follows one that connects, and another follows by this
/// long: macOS can have read a mouse's table and not list the mouse yet, and
/// then nothing tells it of a new one.
const look_again_ns = std.time.ns_per_s;
const mice_max = 64;
const services_max = 1024;

const table_key = "HIDScrollAccelerationTable";
/// A mouse's scroll speed, and the name of the way a mouse scrolls.
const speed_key = "HIDMouseScrollAcceleration";

/// `KERN_SUCCESS`.
const success: i32 = 0;

/// How far macOS scrolls for a wheel that turned this fast, at speed 1. At speed
/// 0 it scrolls as far as the wheel turned. This is `defaultAccelTable`, which
/// macOS uses for a mouse without a table, and the point at 1 that its other
/// speed adds.
const Point = struct { turned: i32, scrolled: i32 };
const fastest = [_]Point{
    .{ .turned = 0x0000_713b, .scrolled = 0x0000_6000 },
    .{ .turned = 0x0001_0000, .scrolled = 0x0002_b395 },
    .{ .turned = 0x0004_4ec5, .scrolled = 0x0010_8000 },
    .{ .turned = 0x000c_0000, .scrolled = 0x005f_0000 },
    .{ .turned = 0x0016_ec4f, .scrolled = 0x008b_0000 },
    .{ .turned = 0x001d_3b14, .scrolled = 0x0094_8000 },
    .{ .turned = 0x0022_7627, .scrolled = 0x0096_0000 },
    .{ .turned = 0x0024_6276, .scrolled = 0x0096_0000 },
    .{ .turned = 0x0026_0000, .scrolled = 0x0096_0000 },
    .{ .turned = 0x0028_0000, .scrolled = 0x0096_0000 },
};

/// The table as macOS reads it: big-endian and without padding. The scale and
/// the signature are those of macOS's own.
const Table = extern struct {
    scale: [4]u8,
    signature: [4]u8,
    speed_count: [2]u8,
    speeds: [speed_steps + 1]Speed,

    const Speed = extern struct {
        speed: [4]u8,
        point_count: [2]u8,
        points: [fastest.len][2][4]u8,
    };

    /// macOS's distances, or with a `sign` of -1 the same ones the other way.
    fn init(sign: i32) Table {
        @setEvalBranchQuota(20_000);
        var table: Table = .{
            .scale = big(i32, one / 2),
            .signature = "@200".*,
            .speed_count = big(u16, speed_steps + 1),
            .speeds = undefined,
        };
        for (&table.speeds, 0..) |*speed, index| {
            const step: i32 = @intCast(index);
            speed.speed = big(i32, @divExact(step * one, speed_steps));
            speed.point_count = big(u16, fastest.len);
            for (&speed.points, fastest) |*point, at| {
                const low = @min(at.turned, at.scrolled);
                const high = @max(at.turned, at.scrolled);
                const scrolled = low + @divFloor((high - low) * step, speed_steps);
                point.* = .{ big(i32, at.turned), big(i32, sign * scrolled) };
            }
        }
        return table;
    }
};

const reversed: Table = .init(-1);
const as_set: Table = .init(1);

fn big(comptime Int: type, value: Int) [@sizeOf(Int)]u8 {
    var bytes: [@sizeOf(Int)]u8 = undefined;
    std.mem.writeInt(Int, &bytes, value, .big);
    return bytes;
}

const iokit = struct {
    /// Zero is none.
    const Object = u32;
    const Arrived = *const fn (context: ?*anyopaque, arrivals: Object) callconv(.c) void;

    extern "c" fn IONotificationPortCreate(main_port: u32) ?*anyopaque;
    extern "c" fn IONotificationPortSetDispatchQueue(
        port: *anyopaque,
        queue: objc.dispatch_queue_t,
    ) void;
    /// The dictionary is the caller's, and the two calls that match take it.
    extern "c" fn IOServiceMatching(class: [*:0]const u8) ?objc.Object;
    extern "c" fn IOServiceAddMatchingNotification(
        port: *anyopaque,
        kind: [*:0]const u8,
        matching: ?objc.Object,
        arrived: Arrived,
        context: ?*anyopaque,
        arrivals: *Object,
    ) i32;
    extern "c" fn IOServiceGetMatchingServices(
        main_port: u32,
        matching: ?objc.Object,
        services: *Object,
    ) i32;
    extern "c" fn IOIteratorNext(iterator: Object) Object;
    extern "c" fn IOObjectRelease(object: Object) i32;
    extern "c" fn IORegistryEntryGetRegistryEntryID(entry: Object, id: *u64) i32;
    extern "c" fn IORegistryEntryCreateCFProperty(
        entry: Object,
        key: objc.Object,
        allocator: ?*anyopaque,
        options: u32,
    ) ?objc.Object;
    extern "c" fn IORegistryEntrySetCFProperty(
        entry: Object,
        key: objc.Object,
        value: objc.Object,
    ) i32;
    extern "c" fn IOHIDEventSystemClientCreateSimpleClient(allocator: ?*anyopaque) ?objc.Object;
    extern "c" fn IOHIDEventSystemClientCopyServices(client: objc.Object) ?objc.Object;
    extern "c" fn IOHIDServiceClientGetRegistryID(service: objc.Object) ?objc.Object;
    extern "c" fn IOHIDServiceClientCopyProperty(
        service: objc.Object,
        key: objc.Object,
    ) ?objc.Object;
    extern "c" fn IOHIDServiceClientSetProperty(
        service: objc.Object,
        key: objc.Object,
        value: objc.Object,
    ) u8;
};

/// Reverses the wheel of every mouse, now and as each connects.
pub const Reverser = struct {
    enabled: bool,
    /// macOS did not take the table for a mouse.
    refused: bool = false,
    /// Called on the main thread when `refused` has changed.
    changed: *const fn (context: ?*anyopaque) callconv(.c) void,
    changed_context: ?*anyopaque,
    arrivals: iokit.Object = 0,

    /// Reverses the mice that are here, and watches for others from now on. The
    /// reverser must not move from here on.
    pub fn start(reverser: *Reverser) void {
        assert(reverser.arrivals == 0);
        const pool = objc.Pool.push();
        defer pool.pop();
        const port = iokit.IONotificationPortCreate(0) orelse return reverser.show(false);
        iokit.IONotificationPortSetDispatchQueue(port, objc.mainQueue());
        const status = iokit.IOServiceAddMatchingNotification(
            port,
            "IOServiceMatched",
            wheel_mice(),
            arrived,
            reverser,
            &reverser.arrivals,
        );
        if (status != success) return reverser.show(false);
        arrived(reverser, reverser.arrivals);
    }

    /// Turns the switch, for the mice that are here and those to come.
    pub fn turn(reverser: *Reverser, on: bool) void {
        reverser.enabled = on;
        const taken = give_all(if (on) &reversed else &as_set);
        reverser.show(taken or !on);
    }

    /// Gives the wheel back to macOS.
    pub fn stop(reverser: *Reverser) void {
        if (!reverser.enabled) return;
        if (!give_all(&as_set)) std.log.warn("a mouse stays reversed until it reconnects", .{});
    }

    fn arrived(context: ?*anyopaque, arrivals: iokit.Object) callconv(.c) void {
        const reverser: *Reverser = @ptrCast(@alignCast(context.?));
        // macOS tells of the next mouse only once these are off the list.
        for (0..mice_max) |_| {
            const mouse = iokit.IOIteratorNext(arrivals);
            if (mouse == 0) break;
            _ = iokit.IOObjectRelease(mouse);
        }
        look(reverser);
        objc.dispatchAfter(look_again_ns, reverser, look);
    }

    fn look(context: ?*anyopaque) callconv(.c) void {
        const reverser: *Reverser = @ptrCast(@alignCast(context.?));
        if (reverser.enabled) reverser.show(give_all(&reversed));
    }

    fn show(reverser: *Reverser, taken: bool) void {
        if (reverser.refused == !taken) return;
        reverser.refused = !taken;
        reverser.changed(reverser.changed_context);
    }
};

/// What matches the services that scroll the way a mouse does.
fn wheel_mice() ?objc.Object {
    const matching = iokit.IOServiceMatching("IOHIDEventService") orelse return null;
    const scrolls_as_mouse = objc.msg(
        objc.Object,
        objc.class("NSDictionary"),
        "dictionaryWithObject:forKey:",
        .{ objc.nsString(speed_key), objc.nsString("HIDScrollAccelerationType") },
    );
    objc.msg(
        void,
        matching,
        "setObject:forKey:",
        .{ scrolls_as_mouse, objc.nsString("IOPropertyMatch") },
    );
    return matching;
}

/// Gives every mouse the table. False when macOS did not take it for one.
fn give_all(table: *const Table) bool {
    const pool = objc.Pool.push();
    defer pool.pop();
    var mice: iokit.Object = 0;
    const status = iokit.IOServiceGetMatchingServices(0, wheel_mice(), &mice);
    if (status != success) return false;
    defer _ = iokit.IOObjectRelease(mice);
    var taken = true;
    for (0..mice_max) |_| {
        const mouse = iokit.IOIteratorNext(mice);
        if (mouse == 0) break;
        defer _ = iokit.IOObjectRelease(mouse);
        taken = give(mouse, table) and taken;
    }
    return taken;
}

fn give(mouse: iokit.Object, table: *const Table) bool {
    assert(mouse != 0);
    const key = objc.nsString(table_key);
    if (iokit.IORegistryEntryCreateCFProperty(mouse, key, null, 0)) |own| {
        // One of Apple's. What is written below is kept apart from this.
        objc.release(own);
        return true;
    }
    const data = objc.msg(
        objc.Object,
        objc.class("NSData"),
        "dataWithBytes:length:",
        .{ @as(*const anyopaque, table), @as(objc.NSUInteger, @sizeOf(Table)) },
    );
    if (iokit.IORegistryEntrySetCFProperty(mouse, key, data) != success) return false;
    var id: u64 = 0;
    if (iokit.IORegistryEntryGetRegistryEntryID(mouse, &id) != success) return false;
    return apply(id);
}

/// Has macOS read the table of the mouse with this registry identifier.
fn apply(id: u64) bool {
    const client = iokit.IOHIDEventSystemClientCreateSimpleClient(null) orelse return false;
    defer objc.release(client);
    const services = iokit.IOHIDEventSystemClientCopyServices(client) orelse return false;
    defer objc.release(services);
    const count = objc.msg(objc.NSUInteger, services, "count", .{});
    for (0..@min(count, services_max)) |index| {
        const service = objc.msg(objc.Object, services, "objectAtIndex:", .{index});
        const service_id = iokit.IOHIDServiceClientGetRegistryID(service) orelse continue;
        if (objc.msg(u64, service_id, "unsignedLongLongValue", .{}) != id) continue;
        const key = objc.nsString(speed_key);
        const speed = iokit.IOHIDServiceClientCopyProperty(service, key) orelse return false;
        defer objc.release(speed);
        // Below zero, scroll acceleration is off and macOS reads no table.
        if (objc.msg(c_int, speed, "intValue", .{}) < 0) return false;
        return iokit.IOHIDServiceClientSetProperty(service, key, speed) != 0;
    }
    // macOS has yet to take the mouse in, and reads the table when it does.
    return true;
}

const testing = std.testing;

test "the table scrolls macOS's distances the other way" {
    // At macOS's default speed, 5/16, a wheel that turned 12 scrolls 37.9375.
    const default = reversed.speeds[5];
    try testing.expectEqual(big(i32, 0x5000), default.speed);
    try testing.expectEqual(
        [2][4]u8{ big(i32, 12 * one), big(i32, -0x25_f000) },
        default.points[3],
    );
    for (reversed.speeds, as_set.speeds) |away, back| {
        for (away.points, back.points) |there, here| {
            try testing.expectEqual(here[0], there[0]);
            const scrolled = std.mem.readInt(i32, &here[1], .big);
            try testing.expectEqual(-scrolled, std.mem.readInt(i32, &there[1], .big));
        }
    }
}
