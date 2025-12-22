const root = @import("root.zig");
const std = @import("std");

const vapoursynth = root.vapoursynth;
const vs = vapoursynth.vapoursynth4;
const ZAPI = vapoursynth.ZAPI;

var allocator = std.heap.c_allocator;

const MicsError = error {
    InvalidParametersClip,
    InvalidParametersBlockxy,
    InvalidParametersCThresh,
    InvalidParametersChroma,
    InvalidVideoFormat,
    OutOfMemory,
};

const Data = struct {
    node: *vs.Node,
    vi: *const vs.VideoInfo,
    chroma: bool,
    cthresh: i32,
    blockx: u32,
    blocky: u32,
};

fn ComputeMic(frame: ZAPI.ZFrame(*const vs.Frame), data: *const Data) u32 {
    _ = frame;
    _ = data;
    return 0;
}

fn MicsFree(instance_data: ?*anyopaque, _: ?*vs.Core, vsapi: ?*const vs.API) callconv(.c) void {
    const data: *Data = @ptrCast(@alignCast(instance_data));
    vsapi.?.freeNode.?(data.node);
    allocator.destroy(data);
}

fn MicsGetFrame(n: c_int, activation_reason: vs.ActivationReason, instance_data: ?*anyopaque, _: ?*?*anyopaque, frame_ctx: ?*vs.FrameContext, core: ?*vs.Core, vsapi: ?*const vs.API) callconv(.c) ?*const vs.Frame {
    const data: *const Data = @ptrCast(@alignCast(instance_data));
    const zapi = ZAPI.init(vsapi, core, frame_ctx);

    switch (activation_reason) {
        .Initial => {
            zapi.requestFrameFilter(n, data.node);
            return null;
        },
        .AllFramesReady => {
            const src = zapi.initZFrame(data.node, n);
            defer src.deinit();

            const dst = src.copyFrame();
            errdefer dst.deinit();

            const mic = ComputeMic(src, data);

            const props = dst.getPropertiesRW();
            props.setInt("ZMic", mic, .Replace);

            return dst.frame;
        },
        else => return null,
    }
}

fn DoMicsCreate(in: ZAPI.ZMap(*const vs.Map), out: ZAPI.ZMap(*vs.Map), zapi: ZAPI) MicsError!void {
    const node, const vi = in.getNodeVi("clip") orelse return MicsError.InvalidParametersClip;
    errdefer zapi.freeNode(node);

    const data: Data = .{
        .node = node,
        .vi = vi,
        .chroma = in.getBool("chroma") orelse true,
        .cthresh = in.getInt(i32, "cthresh") orelse 9,
        .blockx = in.getInt(u32, "blockx") orelse 16,
        .blocky = in.getInt(u32, "blockx") orelse 16,
    };

    if (data.cthresh < -1 or data.cthresh > 100) {
        return MicsError.InvalidParametersCThresh;
    }

    if (data.blockx < 4 or data.blockx > 512 or !std.math.isPowerOfTwo(data.blockx)) {
        return MicsError.InvalidParametersBlockxy;
    }

    if (data.blocky < 4 or data.blocky > 512 or !std.math.isPowerOfTwo(data.blocky)) {
        return MicsError.InvalidParametersBlockxy;
    }

    if (!vapoursynth.vshelper.isConstantVideoFormat(vi) or vi.format.bitsPerSample != 8 or vi.format.subSamplingH > 1 or vi.format.subSamplingW > 1) {
        return MicsError.InvalidVideoFormat;
    }

    if (data.chroma and vi.format.numPlanes == 1) {
        return MicsError.InvalidParametersChroma;
    } else if (data.chroma and vi.format.numPlanes != 3) {
        return MicsError.InvalidVideoFormat;
    }

    const dep = [_]vs.FilterDependency{
        .{ .source = data.node, .requestPattern = .StrictSpatial },
    };

    const datap: *Data = try allocator.create(Data);
    datap.* = data;

    zapi.createVideoFilter(out.map, "Mics", vi, MicsGetFrame, MicsFree, .Parallel, &dep, datap);
}

fn MicsCreate(in: ?*const vs.Map, out: ?*vs.Map, _: ?*anyopaque, core: ?*vs.Core, vsapi: ?*const vs.API) callconv(.c) void {
    const zapi = ZAPI.init(vsapi, core, null);
    const map_in = zapi.initZMap(in orelse return);
    const map_out = zapi.initZMap(out orelse return);

    DoMicsCreate(map_in, map_out, zapi) catch |err| {
        map_out.setError(switch (err) {
            MicsError.InvalidParametersClip => "Mics: Missing clip parameter",
            MicsError.InvalidParametersBlockxy => "Mics: Invalid blockx/y value: Must be a power of two in range 4-512",
            MicsError.InvalidParametersCThresh => "Mics: Invalid cthresh value: Must be in range -1-100",
            MicsError.InvalidParametersChroma => "Mics: Cannot check chroma in a one-plane clip",
            MicsError.InvalidVideoFormat => "Mics: Invalid video format",
            MicsError.OutOfMemory => "Mics: Out of memory",
        });
        return;
    };
}

pub fn MicsRegister(plugin: *vs.Plugin, vspapi: *const vs.PLUGINAPI) void {
    ZAPI.Plugin.function(
        "Mics",
        (
            "clip:vnode;"
            ++ "chroma:int:opt;"
            ++ "cthresh:int:opt;"
            ++ "blockx:int:opt;"
            ++ "blocky:int:opt;"
        ),
        "clip:vnode;",
        MicsCreate,
        plugin,
        vspapi,
    );
}
