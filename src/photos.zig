//! Notices that FaceTime's Live Photos have stopped arriving. The other phone
//! records a photo taken here and reports it over the call, then sends the file
//! through Apple's messaging service. In a long call the files stop while the
//! reports go on, so FaceTime shows a photo taken that never comes. Only a new
//! call brings them back.
//!
//! macOS has no event for either, but its photo service logs both, and
//! `/usr/bin/log` streams them. The names and identifiers in them are private,
//! so a file cannot be matched to its photo: both are counted, in the order they
//! come. The words are undocumented, and a macOS that changes them leaves this
//! with nothing to see.
//!
//! Main thread only.
const std = @import("std");
const assert = std.debug.assert;
const nanoui = @import("nanoui");
const fdwatch = nanoui.fdwatch;

const program = "/usr/bin/log";
const service = "com.apple.FTLivePhotoService";

/// The slowest of the 85 files that arrived in two recorded evenings came 8.8 s
/// after its report. A false alarm costs a call, so the limit is far above that.
const arrival_ms_max = 30 * std.time.ms_per_s;
const read_bytes_max = 4096;
/// The words come within the first 200 bytes.
const line_bytes_max = 512;

const Event = enum {
    /// The other phone has the photo.
    reported,
    /// Its file is here.
    arrived,

    fn words(event: Event) []const u8 {
        return switch (event) {
            .reported => "vcMomentsRequestDidSucceed = 1",
            .arrived => "incomingResourceURL",
        };
    }

    /// `log` starts with a line that quotes the predicate, words and all, and
    /// one report comes with a list that has them too. Only an event's own line
    /// has the service's name before a bracket.
    fn of(line: []const u8) ?Event {
        const start = std.mem.find(u8, line, service ++ "[") orelse return null;
        return for (std.enums.values(Event)) |event| {
            if (std.mem.find(u8, line[start..], event.words()) != null) break event;
        } else null;
    }
};

const predicate = "process == \"" ++ service ++ "\" AND (composedMessage CONTAINS \"" ++
    Event.words(.reported) ++ "\" OR composedMessage CONTAINS \"" ++ Event.words(.arrived) ++ "\")";

/// The timeout ends a stream that a crash of this app leaves behind.
const arguments = [_][]const u8{
    program, "stream", "--style", "compact", "--timeout", "1d", "--predicate", predicate,
};

pub const State = enum {
    /// No call, or none of its photos is missing.
    fine,
    /// A photo of this call has not arrived.
    stopped,
    /// `log` did not start or has ended: a missing photo goes unnoticed.
    unwatched,
};

/// It must not move once it follows a call.
pub const Watcher = struct {
    io: std.Io,
    /// Called when `state` has changed within a call.
    changed: fdwatch.Handler,
    changed_context: *anyopaque,
    state: State = .fine,
    calling: bool = false,
    child: ?std.process.Child = null,
    watch: ?fdwatch.Watch = null,
    line: [line_bytes_max]u8 = undefined,
    line_length: u32 = 0,
    reported: u32 = 0,
    arrived: u32 = 0,
    /// Photos whose time to arrive is over.
    judged: u32 = 0,

    /// Starts with a call and ends with it.
    pub fn follow(watcher: *Watcher, calling: bool) void {
        if (watcher.calling == calling) return;
        watcher.calling = calling;
        watcher.state = .fine;
        if (!calling) return watcher.close();
        watcher.open() catch |err| {
            std.log.err("{s} did not start: {t}", .{ program, err });
            watcher.state = .unwatched;
        };
    }

    fn open(watcher: *Watcher) !void {
        assert(watcher.child == null);
        watcher.child = try std.process.spawn(watcher.io, .{
            .argv = &arguments,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        errdefer watcher.close();
        watcher.watch = try fdwatch.readable(watcher.child.?.stdout.?.handle, watcher, readable);
    }

    fn close(watcher: *Watcher) void {
        if (watcher.watch) |watch| watch.cancel();
        if (watcher.child) |*child| {
            // `log` loses the TERM that `Child.kill` sends when it is still starting,
            // and the wait for its end would hold the main thread.
            _ = std.c.kill(child.id.?, .KILL);
            child.kill(watcher.io);
        }
        watcher.watch = null;
        watcher.child = null;
        watcher.line_length = 0;
        // Files still on their way arrive unseen.
        watcher.arrived = watcher.reported;
    }

    /// Ends the watch before the call does.
    fn end(watcher: *Watcher, state: State) void {
        assert(watcher.calling);
        assert(state != .fine);
        watcher.close();
        watcher.state = state;
        watcher.changed(watcher.changed_context);
    }

    fn readable(context: ?*anyopaque) callconv(.c) void {
        const watcher: *Watcher = @ptrCast(@alignCast(context.?));
        var buffer: [read_bytes_max]u8 = undefined;
        const length = std.c.read(watcher.child.?.stdout.?.handle, &buffer, buffer.len);
        if (length <= 0) return watcher.end(.unwatched);
        watcher.take(buffer[0..@intCast(length)]);
    }

    fn take(watcher: *Watcher, bytes: []const u8) void {
        for (bytes) |byte| {
            if (byte == '\n') {
                const event = Event.of(watcher.line[0..watcher.line_length]);
                watcher.line_length = 0;
                if (event) |found| watcher.count(found);
            } else if (watcher.line_length < line_bytes_max) {
                watcher.line[watcher.line_length] = byte;
                watcher.line_length += 1;
            }
        }
    }

    fn count(watcher: *Watcher, event: Event) void {
        switch (event) {
            .reported => {
                watcher.reported += 1;
                nanoui.App.after(arrival_ms_max, watcher, due);
            },
            // A photo from before the watch has a file but no report here.
            .arrived => watcher.arrived = @min(watcher.arrived + 1, watcher.reported),
        }
    }

    /// Every photo gets the same time, so they are judged in the order of their
    /// reports.
    fn due(context: ?*anyopaque) callconv(.c) void {
        const watcher: *Watcher = @ptrCast(@alignCast(context.?));
        watcher.judged += 1;
        assert(watcher.judged <= watcher.reported);
        if (watcher.arrived < watcher.judged) watcher.end(.stopped);
    }
};

const testing = std.testing;

fn count_change(context: ?*anyopaque) callconv(.c) void {
    const changes: *u32 = @ptrCast(@alignCast(context.?));
    changes.* += 1;
}

test "a report whose file has not come in time ends the watch, once, and nothing else does" {
    const head = "2026-11-30 19:01:57.529 Df " ++ service ++ "[42730:6c0784] ";
    const report = head ++ "[com.apple.AVConference:ViceroyTrace]  [NOTICE] -[AVCMoments " ++
        "didFinishRequestHelperWithResult:]:371      vcMomentsRequestDidSucceed = 1;\n";
    const file = head ++ "[com.apple.calls.ftlivephotoservice:Default] incomingResourceURL: " ++
        "<private> metadata: <private> fromID: <private>\n";
    var changes: u32 = 0;
    var watcher: Watcher = .{
        .io = testing.io,
        .changed = count_change,
        .changed_context = &changes,
        .calling = true,
    };
    // The words in what is no event, and an event in a line too long to keep.
    watcher.take("Filtering the log data using \"" ++ predicate ++ "\"\n");
    watcher.take("    vcMomentsRequestDidSucceed = 1;\n");
    const long: [line_bytes_max]u8 = @splat(' ');
    watcher.take(&long);
    watcher.take(report);
    try testing.expectEqual(0, watcher.reported);
    // The file of a photo from before the watch, then two photos, cut as a pipe may.
    watcher.take(file ++ report[0..80]);
    watcher.take(report[80..] ++ report ++ file ++ file);
    for (0..2) |_| Watcher.due(&watcher);
    try testing.expectEqual(.fine, watcher.state);
    // Three photos and one file.
    watcher.take(report ++ file ++ report ++ report);
    Watcher.due(&watcher);
    try testing.expectEqual(.fine, watcher.state);
    for (0..2) |_| Watcher.due(&watcher);
    try testing.expectEqual(.stopped, watcher.state);
    try testing.expectEqual(1, changes);
}
