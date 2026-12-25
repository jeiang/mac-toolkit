//! A call's voice processor ducks the device it plays to: coreaudiod turns down
//! every client of that device but the call's own. `'nodk'`, an undocumented
//! device property, opts a client out, and only the process that sets it, so
//! nothing set here changes another app's level.
//!
//! Playing the other apps' audio from this process does. During a call a
//! process tap takes what they send to the device, from before the duck, and
//! mutes it there; an IOProc copies it to the same device from here, a client
//! that has opted out. The call's own processes stay out of the tap: they are
//! not ducked. One tap bound to the device covers every app and has the
//! device's format and clock, so nothing is mixed, resampled or scaled.
//!
//! Nothing polls. Every device says when a client starts on it and when its
//! last one stops (`gone`), and only then are the processes looked at. Their
//! device lists (`pdv#`) say who records and who plays; `piri` and `piro` say so
//! too, but coreaudiod works for over a millisecond on each answer.
//!
//! What ducks is macOS's voice processor, and it shows. To cancel echo it
//! listens to the output device (`tapd`), so that device is among its process's
//! inputs. A game with voice chat of its own has a microphone open and plays,
//! but listens to no output and ducks nothing. The voice processor leaves the
//! echo to a Bluetooth microphone that cancels it, and to nobody where a device
//! has no `tapd`: there, whatever records and plays is taken for a call.
//!
//! The aggregate device leaves out `tapautostart`, which holds IO until an app
//! plays: coreaudiod deadlocked, for every app, when a device changed its
//! sample rate under two routes that waited like that.
//!
//! A device that is a microphone too, as some USB headsets are, gets no route.
//! macOS asks for the microphone as soon as an aggregate device with one gets
//! an IOProc, whether or not that reads it, and this app is not to have it.
//!
//! Core Audio can hold its caller for tens of milliseconds, and for good if
//! coreaudiod hangs, so all of this runs on a queue of its own: the wheel's tap
//! is on the main thread.
const std = @import("std");
const assert = std.debug.assert;
const objc = @import("nanoui").objc;

/// A Core Audio object: the system, a device, a process or a tap.
const Object = u32;
const object_unknown: Object = 0;
const object_system: Object = 1;

/// A look at the processes follows a device's event by this long, so that a
/// call's burst of them costs one. An event just before a look can be ahead of
/// what the look reads, so another follows.
const look_ms = 300;
const looks_max = 2;
/// A call closes its microphone before its duck has ramped back up, which
/// FaceTime takes two seconds over: the route outlasts that.
const unduck_ms = 3000;

const devices_max = 64;
const processes_max = 512;
const callers_max = 16;

/// `noErr`.
const success: i32 = 0;

/// A Core Audio property address.
const Address = extern struct {
    selector: u32,
    scope: u32,
    /// The main one.
    element: u32 = 0,

    /// Core Audio's names are four ASCII bytes, big-endian.
    fn of(selector: *const [4]u8, scope: *const [4]u8) Address {
        return .{
            .selector = std.mem.readInt(u32, selector, .big),
            .scope = std.mem.readInt(u32, scope, .big),
        };
    }
};

const property = struct {
    const devices: Address = .of("dev#", "glob");
    const processes: Address = .of("prs#", "glob");
    const process_of_pid: Address = .of("id2p", "glob");
    /// coreaudiod has restarted, and every object and listener is gone.
    const restarted: Address = .of("srst", "glob");
    const uid: Address = .of("uid ", "glob");
    const sample_rate: Address = .of("nsrt", "glob");
    const input_streams: Address = .of("stm#", "inpt");
    const transport: Address = .of("tran", "glob");
    /// Whether what the device plays is one of its input streams.
    const output_as_input: Address = .of("tapd", "outp");
    /// Whether any process runs the device.
    const running: Address = .of("gone", "glob");
    const process_inputs: Address = .of("pdv#", "inpt");
    const process_outputs: Address = .of("pdv#", "outp");
    /// `kAudioDevicePropertyProcessDuckOptOut`.
    const duck_opt_out: Address = .of("nodk", "outp");
};

const Buffer = extern struct { channels: u32, byte_count: u32, data: ?[*]u8 };
/// `count` buffers follow each other in memory from `first` on.
const BufferList = extern struct { count: u32, first: Buffer };

const core_audio = struct {
    const Listener = *const fn (
        object: Object,
        count: u32,
        addresses: [*]const Address,
        context: ?*anyopaque,
    ) callconv(.c) i32;
    const IoProc = *const fn (
        device: Object,
        now: ?*const anyopaque,
        input: ?*const BufferList,
        input_time: ?*const anyopaque,
        output: ?*const BufferList,
        output_time: ?*const anyopaque,
        context: ?*anyopaque,
    ) callconv(.c) i32;

    extern "c" fn AudioObjectGetPropertyData(
        object: Object,
        address: *const Address,
        qualifier_size: u32,
        qualifier: ?*const anyopaque,
        size: *u32,
        data: *anyopaque,
    ) i32;
    extern "c" fn AudioObjectSetPropertyData(
        object: Object,
        address: *const Address,
        qualifier_size: u32,
        qualifier: ?*const anyopaque,
        size: u32,
        data: *const anyopaque,
    ) i32;
    extern "c" fn AudioObjectAddPropertyListener(
        object: Object,
        address: *const Address,
        listener: Listener,
        context: ?*anyopaque,
    ) i32;
    extern "c" fn AudioObjectRemovePropertyListener(
        object: Object,
        address: *const Address,
        listener: Listener,
        context: ?*anyopaque,
    ) i32;
    extern "c" fn AudioHardwareCreateProcessTap(description: objc.Object, tap: *Object) i32;
    extern "c" fn AudioHardwareDestroyProcessTap(tap: Object) i32;
    extern "c" fn AudioHardwareCreateAggregateDevice(description: objc.Object, device: *Object) i32;
    extern "c" fn AudioHardwareDestroyAggregateDevice(device: Object) i32;
    extern "c" fn AudioDeviceCreateIOProcID(
        device: Object,
        io_proc: IoProc,
        context: ?*anyopaque,
        id: *?*anyopaque,
    ) i32;
    extern "c" fn AudioDeviceDestroyIOProcID(device: Object, id: *anyopaque) i32;
    extern "c" fn AudioDeviceStart(device: Object, id: *anyopaque) i32;
    extern "c" fn AudioDeviceStop(device: Object, id: *anyopaque) i32;
};

const dispatch = struct {
    const Queue = *opaque {};
    const Work = *const fn (context: ?*anyopaque) callconv(.c) void;

    extern "c" fn dispatch_queue_create(label: [*:0]const u8, attributes: ?*anyopaque) Queue;
    extern "c" fn dispatch_async_f(queue: Queue, context: ?*anyopaque, work: Work) void;
    extern "c" fn dispatch_after_f(when: u64, queue: Queue, context: ?*anyopaque, work: Work) void;
    extern "c" fn dispatch_time(base: u64, delta_ns: i64) u64;
};

/// System Audio Recording. macOS has no public call that reads this grant. A
/// tap without it hears silence, so apps muted for one would be silent too: no
/// route starts before the grant is known to be there.
const Grant = enum {
    given,
    refused,
    unasked,

    const library = "/System/Library/PrivateFrameworks/TCC.framework/TCC";
    const service = "kTCCServiceAudioCapture";
    const Preflight = *const fn (service: objc.Object, options: ?*anyopaque) callconv(.c) i32;
    const Answer = objc.Block(Router, &.{objc.BOOL});
    const Request = *const fn (
        service: objc.Object,
        options: ?*anyopaque,
        answer: *const Answer,
    ) callconv(.c) void;

    fn symbol(comptime Function: type, name: [:0]const u8) ?Function {
        const handle = std.c.dlopen(library, .{ .LAZY = true }) orelse return null;
        return @ptrCast(@alignCast(std.c.dlsym(handle, name) orelse return null));
    }

    fn read() Grant {
        const pool = objc.Pool.push();
        defer pool.pop();
        const preflight = symbol(Preflight, "TCCAccessPreflight") orelse return .refused;
        return switch (preflight(objc.nsString(service), null)) {
            0 => .given,
            1 => .refused,
            else => .unasked,
        };
    }

    /// Has macOS ask the user. The answer arrives on a thread of its own.
    fn ask(router: *Router) void {
        const pool = objc.Pool.push();
        defer pool.pop();
        const request = symbol(Request, "TCCAccessRequest") orelse return;
        const answer: Answer = .init(router, answered);
        request(objc.nsString(service), null, &answer);
    }

    fn answered(router: *Router, given: objc.BOOL) void {
        router.show(if (given) .loud else .not_granted);
        dispatch.dispatch_async_f(router.queue, router, Router.wake);
    }
};

/// What the switch does while it is on, for the tooltip. What a call came to
/// stays until the next one.
pub const State = enum(u8) {
    /// Media keeps its level: routed around a call's duck, or not ducked.
    loud,
    /// macOS has not granted System Audio Recording.
    not_granted,
    /// The call's device is a microphone too, and gets no route.
    has_microphone,
    /// Core Audio would not build the route a call needs.
    failed,
};

/// Keeps media at its own level through calls. `turn`, `state` and `calling` are
/// the main thread's; the rest belongs to the queue.
pub const Router = struct {
    queue: dispatch.Queue,
    /// Called on the main thread when `state` or `calling` has changed.
    changed: dispatch.Work,
    changed_context: *anyopaque,
    on: std.atomic.Value(bool) = .init(false),
    state: std.atomic.Value(State) = .init(.loud),
    /// One is on its way while this is above zero.
    looks_left: u8 = 0,
    /// What the last look found, while the switch is on.
    calling: std.atomic.Value(bool) = .init(false),
    /// One is on its way for each time the call has gone.
    unducks_left: u8 = 0,
    route: ?Route = null,

    pub fn init(changed_context: *anyopaque, changed: dispatch.Work) Router {
        return .{
            .queue = dispatch.dispatch_queue_create("com.aidanp.mactoolkit.duck", null),
            .changed = changed,
            .changed_context = changed_context,
        };
    }

    /// Turns the switch. The router must not move from here on.
    pub fn turn(router: *Router, on: bool) void {
        router.on.store(on, .release);
        dispatch.dispatch_async_f(router.queue, router, turned);
    }

    fn turned(context: ?*anyopaque) callconv(.c) void {
        const router: *Router = @ptrCast(@alignCast(context.?));
        const on = router.on.load(.acquire);
        router.listen(on);
        if (!on) {
            router.show_call(false);
            return router.end_route();
        }
        const grant = Grant.read();
        router.show(if (grant == .given) .loud else .not_granted);
        if (grant == .unasked) Grant.ask(router);
        wake(router);
    }

    fn show(router: *Router, state: State) void {
        if (router.state.swap(state, .acq_rel) == state) return;
        objc.dispatchMain(router.changed_context, router.changed);
    }

    fn show_call(router: *Router, calling: bool) void {
        if (router.calling.swap(calling, .acq_rel) == calling) return;
        objc.dispatchMain(router.changed_context, router.changed);
    }

    fn listen(router: *Router, on: bool) void {
        router.listen_to(object_system, property.devices, on);
        router.listen_to(object_system, property.restarted, on);
        var buffer: [devices_max]Object = undefined;
        for (read_list(object_system, property.devices, &buffer)) |device| {
            router.listen_to(device, property.running, on);
            router.listen_to(device, property.sample_rate, on);
        }
    }

    /// Removes the listener before adding it, so a device can be listened to
    /// again without being told which ones already are.
    fn listen_to(router: *Router, object: Object, address: Address, on: bool) void {
        _ = core_audio.AudioObjectRemovePropertyListener(object, &address, notified, router);
        if (!on) return;
        const status =
            core_audio.AudioObjectAddPropertyListener(object, &address, notified, router);
        if (status == success) return;
        std.log.warn("no events from audio object {d}: {d}", .{ object, status });
    }

    /// Core Audio's own thread.
    fn notified(
        _: Object,
        count: u32,
        addresses: [*]const Address,
        context: ?*anyopaque,
    ) callconv(.c) i32 {
        const router: *Router = @ptrCast(@alignCast(context.?));
        for (addresses[0..count]) |address| {
            const work: dispatch.Work = if (address.selector == property.devices.selector)
                devices_changed
            else if (address.selector == property.restarted.selector)
                service_restarted
            else
                wake;
            dispatch.dispatch_async_f(router.queue, router, work);
        }
        return success;
    }

    /// A new device needs a listener; what it then does is an event of its own.
    fn devices_changed(context: ?*anyopaque) callconv(.c) void {
        const router: *Router = @ptrCast(@alignCast(context.?));
        router.listen(router.on.load(.acquire));
    }

    fn service_restarted(context: ?*anyopaque) callconv(.c) void {
        const router: *Router = @ptrCast(@alignCast(context.?));
        router.end_route();
        router.listen(router.on.load(.acquire));
        wake(router);
    }

    fn wake(context: ?*anyopaque) callconv(.c) void {
        const router: *Router = @ptrCast(@alignCast(context.?));
        const looking = router.looks_left > 0;
        router.looks_left = looks_max;
        if (!looking) router.later(look_ms, look);
    }

    fn later(router: *Router, delay_ms: i64, work: dispatch.Work) void {
        const when = dispatch.dispatch_time(0, delay_ms * std.time.ns_per_ms);
        dispatch.dispatch_after_f(when, router.queue, router, work);
    }

    /// Starts a route once a call and something to route are there.
    fn look(context: ?*anyopaque) callconv(.c) void {
        const router: *Router = @ptrCast(@alignCast(context.?));
        assert(router.looks_left > 0);
        const microphone = router.on.load(.acquire) and microphone_runs();
        const found = if (microphone) Call.find() else null;
        if (found) |call| {
            if (router.route != null or call.has_media()) router.route_around(call);
        } else if (router.calling.load(.acquire) and router.route != null) {
            router.unducks_left += 1;
            router.later(unduck_ms, unducked);
        }
        router.show_call(found != null);
        router.looks_left = if (microphone) router.looks_left - 1 else 0;
        if (router.looks_left > 0) router.later(look_ms, look);
    }

    /// Ends the route, unless the call is back or has gone again since.
    fn unducked(context: ?*anyopaque) callconv(.c) void {
        const router: *Router = @ptrCast(@alignCast(context.?));
        assert(router.unducks_left > 0);
        router.unducks_left -= 1;
        if (router.unducks_left == 0 and !router.calling.load(.acquire)) router.end_route();
    }

    fn route_around(router: *Router, call: Call) void {
        if (router.route) |route| {
            if (std.meta.eql(route.call, call)) return;
            router.end_route();
        }
        if (has_microphone(call.device)) return router.show(.has_microphone);
        if (Grant.read() != .given) return router.show(.not_granted);
        router.route = Route.start(call) catch return router.show(.failed);
        router.show(.loud);
    }

    fn end_route(router: *Router) void {
        if (router.route) |*route| route.stop();
        router.route = null;
    }
};

/// Every process on a call, and the device the first of them ducks. Unused
/// callers are zero. The rate is here because a tap crackles once its device
/// leaves the one it was made at.
const Call = struct {
    device: Object = object_unknown,
    sample_rate: f64 = 0,
    callers: [callers_max]Object = @splat(object_unknown),

    fn find() ?Call {
        var call: Call = .{};
        var count: usize = 0;
        var processes: [processes_max]Object = undefined;
        for (read_list(object_system, property.processes, &processes)) |process| {
            var input_buffer: [devices_max]Object = undefined;
            const inputs = read_list(process, property.process_inputs, &input_buffer);
            if (inputs.len == 0) continue;
            var output_buffer: [devices_max]Object = undefined;
            const outputs = read_list(process, property.process_outputs, &output_buffer);
            const ducked = for (outputs) |output| {
                if (ducks(inputs, output)) break output;
            } else continue;
            if (count == callers_max) break;
            call.callers[count] = process;
            count += 1;
            if (call.device == object_unknown) call.device = ducked;
        }
        if (call.device == object_unknown) return null;
        var size: u32 = @sizeOf(f64);
        _ = core_audio.AudioObjectGetPropertyData(
            call.device,
            &property.sample_rate,
            0,
            null,
            &size,
            &call.sample_rate,
        );
        return call;
    }

    /// Whether anything outside the call plays to its device.
    fn has_media(call: *const Call) bool {
        var processes: [processes_max]Object = undefined;
        for (read_list(object_system, property.processes, &processes)) |process| {
            if (std.mem.findScalar(Object, &call.callers, process) != null) continue;
            var buffer: [devices_max]Object = undefined;
            const outputs = read_list(process, property.process_outputs, &buffer);
            if (std.mem.findScalar(Object, outputs, call.device) != null) return true;
        }
        return false;
    }
};

/// The other apps' audio, taken from the call's device and played back to it.
/// It ends with this process whatever happens to it: coreaudiod then removes
/// the tap, and the apps are heard directly again.
const Route = struct {
    call: Call,
    tap: Object = object_unknown,
    aggregate: Object = object_unknown,
    io_proc: ?*anyopaque = null,

    fn start(call: Call) error{CoreAudio}!Route {
        assert(call.device != object_unknown);
        const pool = objc.Pool.push();
        defer pool.pop();
        const own = own_process();
        // A tap that did not leave this process out would play itself back.
        if (own == object_unknown) return error.CoreAudio;
        var route: Route = .{ .call = call };
        errdefer route.stop();
        const opted_out: u32 = 1;
        try check("the duck opt-out", core_audio.AudioObjectSetPropertyData(
            call.device,
            &property.duck_opt_out,
            0,
            null,
            @sizeOf(u32),
            &opted_out,
        ));
        const device_uid = try read_uid(call.device);
        defer objc.release(device_uid);
        const description = describe_tap(own, &call, device_uid);
        defer objc.release(description);
        try check("the tap", core_audio.AudioHardwareCreateProcessTap(description, &route.tap));
        try check("the aggregate device", core_audio.AudioHardwareCreateAggregateDevice(
            describe_aggregate(device_uid, description),
            &route.aggregate,
        ));
        try check("the IOProc", core_audio.AudioDeviceCreateIOProcID(
            route.aggregate,
            copy,
            null,
            &route.io_proc,
        ));
        try check("the start", core_audio.AudioDeviceStart(route.aggregate, route.io_proc.?));
        return route;
    }

    fn stop(route: *Route) void {
        if (route.io_proc) |io_proc| {
            _ = core_audio.AudioDeviceStop(route.aggregate, io_proc);
            _ = core_audio.AudioDeviceDestroyIOProcID(route.aggregate, io_proc);
        }
        if (route.aggregate != object_unknown) {
            _ = core_audio.AudioHardwareDestroyAggregateDevice(route.aggregate);
        }
        if (route.tap != object_unknown) _ = core_audio.AudioHardwareDestroyProcessTap(route.tap);
        route.* = undefined;
    }

    fn check(comptime step: []const u8, status: i32) error{CoreAudio}!void {
        if (status == success) return;
        std.log.err("media ducks: Core Audio refused " ++ step ++ ": {d}", .{status});
        return error.CoreAudio;
    }
};

/// A `CATapDescription` of the device's first stream, from every process but the
/// call's and this one, which are muted there while the tap is read.
fn describe_tap(own: Object, call: *const Call, device_uid: objc.Object) objc.Object {
    assert(own != object_unknown);
    const muted_when_tapped: objc.NSInteger = 2;
    const excluded = objc.msg(objc.Object, objc.class("NSMutableArray"), "array", .{});
    for ([_]Object{own} ++ call.callers) |process| {
        if (process == object_unknown) continue;
        const number =
            objc.msg(objc.Object, objc.class("NSNumber"), "numberWithUnsignedInt:", .{process});
        objc.msg(void, excluded, "addObject:", .{number});
    }
    const description = objc.msg(
        objc.Object,
        objc.alloc("CATapDescription"),
        "initExcludingProcesses:andDeviceUID:withStream:",
        .{ excluded, device_uid, @as(objc.NSInteger, 0) },
    );
    objc.msg(void, description, "setName:", .{objc.nsString("mac-toolkit")});
    objc.msg(void, description, "setPrivate:", .{objc.YES});
    objc.msg(void, description, "setMuteBehavior:", .{muted_when_tapped});
    return description;
}

/// The device with the tap as its one input stream, seen by this process only.
fn describe_aggregate(device_uid: objc.Object, tap_description: objc.Object) objc.Object {
    const uuid = objc.msg(objc.Object, tap_description, "UUID", .{});
    const tap_uid = objc.msg(objc.Object, uuid, "UUIDString", .{});
    const yes = objc.msg(objc.Object, objc.class("NSNumber"), "numberWithInt:", .{@as(c_int, 1)});
    const description = objc.msg(objc.Object, objc.class("NSMutableDictionary"), "dictionary", .{});
    // A tap's identifier is unique, so it serves its aggregate too.
    set(description, "uid", tap_uid);
    set(description, "name", objc.nsString("mac-toolkit"));
    set(description, "private", yes);
    set(description, "master", device_uid);
    set(description, "subdevices", list_of_uid(device_uid));
    set(description, "taps", list_of_uid(tap_uid));
    return description;
}

fn list_of_uid(uid: objc.Object) objc.Object {
    const entry = objc.msg(objc.Object, objc.class("NSMutableDictionary"), "dictionary", .{});
    set(entry, "uid", uid);
    return objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{entry});
}

fn set(dictionary: objc.Object, key: []const u8, value: objc.Object) void {
    objc.msg(void, dictionary, "setObject:forKey:", .{ value, objc.nsString(key) });
}

/// The audio thread: nothing here may wait or allocate. The tap is the one
/// input. A device in the middle of a change can hand over buffers that are
/// missing, empty or of another size; the output is silent until written.
fn copy(
    _: Object,
    _: ?*const anyopaque,
    input: ?*const BufferList,
    _: ?*const anyopaque,
    output: ?*const BufferList,
    _: ?*const anyopaque,
    _: ?*anyopaque,
) callconv(.c) i32 {
    const inputs = input orelse return success;
    const outputs = output orelse return success;
    if (inputs.count == 0 or outputs.count == 0) return success;
    const from = inputs.first;
    const to = outputs.first;
    if (from.channels != to.channels) return success;
    const count = @min(from.byte_count, to.byte_count);
    @memcpy((to.data orelse return success)[0..count], (from.data orelse return success)[0..count]);
    return success;
}

/// Whether a process that records from `inputs` ducks `output`, which it plays to.
fn ducks(inputs: []const Object, output: Object) bool {
    if (std.mem.findScalar(Object, inputs, output) != null) return true;
    var value: [1]u32 = undefined;
    if (read_list(output, property.output_as_input, &value).len == 0) return true;
    for (inputs) |input| {
        const transport = read_list(input, property.transport, &value);
        if (transport.len == 1 and is_bluetooth(transport[0])) return true;
    }
    return false;
}

fn is_bluetooth(transport: u32) bool {
    const classic = comptime std.mem.readInt(u32, "blue", .big);
    const low_energy = comptime std.mem.readInt(u32, "blea", .big);
    return transport == classic or transport == low_energy;
}

fn microphone_runs() bool {
    var devices: [devices_max]Object = undefined;
    for (read_list(object_system, property.devices, &devices)) |device| {
        if (!has_microphone(device)) continue;
        var running: [1]u32 = undefined;
        const values = read_list(device, property.running, &running);
        if (values.len == 1 and values[0] != 0) return true;
    }
    return false;
}

fn has_microphone(device: Object) bool {
    var stream: [1]Object = undefined;
    return read_list(device, property.input_streams, &stream).len > 0;
}

fn own_process() Object {
    const pid = std.c.getpid();
    var process: Object = object_unknown;
    var size: u32 = @sizeOf(Object);
    _ = core_audio.AudioObjectGetPropertyData(
        object_system,
        &property.process_of_pid,
        @sizeOf(@TypeOf(pid)),
        &pid,
        &size,
        &process,
    );
    return process;
}

/// The property's 32-bit values, as many as fit; none when it cannot be read.
fn read_list(object: Object, address: Address, buffer: []u32) []const u32 {
    var size: u32 = @intCast(buffer.len * @sizeOf(u32));
    const status =
        core_audio.AudioObjectGetPropertyData(object, &address, 0, null, &size, buffer.ptr);
    if (status != success) return buffer[0..0];
    return buffer[0 .. size / @sizeOf(u32)];
}

/// The device's identifier, an NSString for the caller to release.
fn read_uid(device: Object) error{CoreAudio}!objc.Object {
    var uid: ?objc.Object = null;
    var size: u32 = @sizeOf(?objc.Object);
    try Route.check("the device's name", core_audio.AudioObjectGetPropertyData(
        device,
        &property.uid,
        0,
        null,
        &size,
        @ptrCast(&uid),
    ));
    return uid orelse error.CoreAudio;
}

const testing = std.testing;

test "the audio thread never copies past either buffer, or from or to a missing one" {
    var tap: [8]u8 = @splat(1);
    var speaker: [8]u8 = @splat(0);
    var input: BufferList = .{
        .count = 1,
        .first = .{ .channels = 2, .byte_count = tap.len, .data = &tap },
    };
    var output: BufferList = .{
        .count = 1,
        .first = .{ .channels = 2, .byte_count = 4, .data = &speaker },
    };
    _ = copy(0, null, &input, null, &output, null, null);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1, 0, 0, 0, 0 }, &speaker);
    input.first.byte_count = 2;
    output.first.byte_count = speaker.len;
    speaker = @splat(0);
    _ = copy(0, null, &input, null, &output, null, null);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 0, 0, 0, 0, 0, 0 }, &speaker);
    output.first.data = null;
    _ = copy(0, null, &input, null, &output, null, null);
    input.count = 0;
    _ = copy(0, null, &input, null, &output, null, null);
    _ = copy(0, null, null, null, &output, null, null);
}
