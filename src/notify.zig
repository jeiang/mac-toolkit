//! Notification Center, through UNUserNotificationCenter. It serves only an app
//! with a bundle identifier and throws for a bare executable, so `zig build run`
//! posts nothing.
const std = @import("std");
const assert = std.debug.assert;
const objc = @import("nanoui").objc;

/// UNAuthorizationOptionAlert: no sound in the middle of a call.
const authorization_options: objc.NSUInteger = 1 << 2;

pub const Notifier = struct {
    /// Called on the main thread when `refused` has changed.
    changed: *const fn (context: ?*anyopaque) callconv(.c) void,
    changed_context: *anyopaque,
    center: ?objc.Object = null,
    /// macOS drops what is posted.
    refused: std.atomic.Value(bool) = .init(false),

    /// Has macOS ask the user, once: it remembers the answer. The notifier must
    /// not move from here on.
    pub fn start(notifier: *Notifier) void {
        assert(notifier.center == null);
        const pool = objc.Pool.push();
        defer pool.pop();
        const bundle = objc.msg(objc.Object, objc.class("NSBundle"), "mainBundle", .{});
        if (objc.msg(?objc.Object, bundle, "bundleIdentifier", .{}) == null) return;
        const center = objc.msg(
            objc.Object,
            objc.class("UNUserNotificationCenter"),
            "currentNotificationCenter",
            .{},
        );
        const answer: objc.Block(Notifier, &.{ objc.BOOL, ?objc.Object }) =
            .init(notifier, answered);
        objc.msg(void, center, "requestAuthorizationWithOptions:completionHandler:", .{
            authorization_options,
            @as(*const anyopaque, @ptrCast(&answer)),
        });
        notifier.center = center;
    }

    /// On a queue of the center's own.
    fn answered(notifier: *Notifier, allowed: objc.BOOL, _: ?objc.Object) void {
        if (allowed) return;
        notifier.refused.store(true, .release);
        objc.dispatchMain(notifier.changed_context, notifier.changed);
    }

    /// A later notification with the same title replaces the earlier one.
    pub fn post(notifier: *const Notifier, title: []const u8, body: []const u8) void {
        assert(title.len > 0);
        const center = notifier.center orelse return;
        const pool = objc.Pool.push();
        defer pool.pop();
        const content = objc.new("UNMutableNotificationContent");
        defer objc.release(content);
        objc.msg(void, content, "setTitle:", .{objc.nsString(title)});
        objc.msg(void, content, "setBody:", .{objc.nsString(body)});
        const request = objc.msg(
            objc.Object,
            objc.class("UNNotificationRequest"),
            "requestWithIdentifier:content:trigger:",
            .{ objc.nsString(title), content, @as(?objc.Object, null) },
        );
        objc.msg(void, center, "addNotificationRequest:withCompletionHandler:", .{
            request,
            @as(?*anyopaque, null),
        });
    }
};
