//! The caffeinate process: started, stopped, and noticed once it has ended
//! on its own (its `-t` ran out, or it was killed). Main thread only: it
//! starts, signals and reaps its child itself, so a process id it holds is
//! never one the system has given to another process.
const std = @import("std");
const assert = std.debug.assert;
const fdwatch = @import("nanoui").fdwatch;
const caffeinate = @import("caffeinate.zig");

/// waitpid calls retried when a signal interrupts them.
const interrupted_max = 16;

pub const Keeper = struct {
    io: std.Io,
    pid: ?std.c.pid_t = null,
    watch: ?fdwatch.Watch = null,

    pub fn running(keeper: *const Keeper) bool {
        return keeper.pid != null;
    }

    /// Calls `ended(context)` on the main thread when caffeinate ends on its
    /// own, for `stop` to reap it.
    pub fn start(
        keeper: *Keeper,
        settings: caffeinate.Settings,
        context: *anyopaque,
        ended: fdwatch.Handler,
    ) !void {
        assert(keeper.pid == null);
        const own_pid = std.c.getpid();
        assert(own_pid > 0);
        var command: caffeinate.Command = undefined;
        command.init(settings, @intCast(own_pid));
        const child = try std.process.spawn(keeper.io, .{
            .argv = command.argv(),
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        keeper.pid = child.id.?;
        assert(keeper.pid.? > 0);
        errdefer keeper.stop();
        keeper.watch = try fdwatch.exited(keeper.pid.?, context, ended);
    }

    /// Ends caffeinate, which then releases its assertions, and reaps it.
    pub fn stop(keeper: *Keeper) void {
        const pid = keeper.pid orelse return;
        if (keeper.watch) |watch| watch.cancel();
        // Fails only when the process is gone already: waitpid still reaps it.
        _ = std.c.kill(pid, .TERM);
        reap(pid);
        keeper.pid = null;
        keeper.watch = null;
    }
};

fn reap(pid: std.c.pid_t) void {
    assert(pid > 0);
    var status: c_int = 0;
    for (0..interrupted_max) |_| {
        const result = std.c.waitpid(pid, &status, 0);
        if (result != -1 or std.posix.errno(result) != .INTR) return;
    }
}
