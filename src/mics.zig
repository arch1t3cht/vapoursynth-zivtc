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

const MicsFrameError = error {
    FrameAllocationFailed,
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


fn ComputeMic(src: ZAPI.ZFrame(*const vs.Frame), cmask: ZAPI.ZFrame(*vs.Frame), data: *const Data) MicsFrameError!u32 {
    // Implements "Metric 0" from TFM.
    // TFM's comment describing metric 0 is:
    //
    // Assume 5 neighboring pixels (a,b,c,d,e) positioned vertically.
    //
    //       a
    //       b
    //       c
    //       d
    //       e
    //
    // Then:  d1 = c - b;
    //        d2 = c - d;
    //        if ((d1 > cthresh && d2 > cthresh) || (d1 < -cthresh && d2 < -cthresh))
    //        {
    //           if (abs(a+4*c+e-3*(b+d)) > cthresh*6) it's combed;
    //        }

    const cthresh = data.cthresh;

    // Build cmask, containing all pixels that are combed by the above metric
    for (0..(if (data.chroma) 3 else 1)) |plane| {
        const cmkp = cmask.getWriteSlice(plane);

        if (cthresh < 0) {
            @memset(cmkp, 0xFF);
            continue;
        }

        @memset(cmkp, 0);

        const srcp = src.getReadSlice(plane);

        const w, const h, const srcstride = src.getDimensions(plane);
        const cmkstride = cmask.getDimensions3(plane).stride;

        rowcmask(0, false, cthresh, srcp, cmkp, w, h, srcstride, cmkstride);
        rowcmask(1, false, cthresh, srcp, cmkp, w, h, srcstride, cmkstride);

        var y: u32 = 2;
        while (y < h - 2) : (y += 1) {
            rowcmask(y, true, cthresh, srcp, cmkp, w, h, srcstride, cmkstride);
        }

        rowcmask(h - 2, false, cthresh, srcp, cmkp, w, h, srcstride, cmkstride);
        rowcmask(h - 1, false, cthresh, srcp, cmkp, w, h, srcstride, cmkstride);
    }

    const cmkp = cmask.getWriteSlice(0);
    const cmkstride = cmask.getDimensions3(0).stride;

    // Move chroma results to luma plane
    if (data.chroma) {
        const cmkpU = cmask.getWriteSlice(1);
        const cmkpV = cmask.getWriteSlice(2);

        const wUV, const hUV, const cmkstrideUV = cmask.getDimensions(2);

        const ssh: u5 = @intCast(data.vi.format.subSamplingH);
        const ssw: u5 = @intCast(data.vi.format.subSamplingW);

        var y: u32 = 1;
        while (y < hUV - 2) : (y += 1) {  // Go through all chroma rows (except top and bottom row)
            const cmkpp = cmkp[((y << ssh) - 1) * cmkstride..];
            const cmkpc = cmkp[((y << ssh)) * cmkstride..];     // First row corresponding to chroma row y
            const cmkpn = cmkp[((y << ssh) + 1) * cmkstride..];
            const cmkpnn = cmkp[((y << ssh) + 2) * cmkstride..];

            const cmkpUm1 = cmkpU[(y - 1) * cmkstrideUV..];  // Chroma rows y - 1    (since we cannot use negative slice indices)
            const cmkpVm1 = cmkpV[(y - 1) * cmkstrideUV..];  // Chroma rows y - 1    (since we cannot use negative slice indices)

            for (1..wUV - 1) |x| {
                // Check if, in either U or V, pixel (x, y) as well as any adjacent pixel (including diagonally) is combed
                if ((cmkpUm1[x + cmkstrideUV] != 0 and (
                        cmkpUm1[x - 1] != 0 or cmkpUm1[x] != 0 or cmkpUm1[x + 1] != 0
                        or cmkpUm1[x - 1 + cmkstrideUV] != 0 or cmkpUm1[x + 1 + cmkstrideUV] != 0
                        or cmkpUm1[x - 1 + 2 * cmkstrideUV] != 0 or cmkpUm1[x + 2 * cmkstrideUV] != 0 or cmkpUm1[x + 1 + 2 * cmkstrideUV] != 0
                    ))
                    or
                    (cmkpVm1[x + cmkstrideUV] != 0 and (
                        cmkpVm1[x - 1] != 0 or cmkpVm1[x] != 0 or cmkpVm1[x + 1] != 0
                        or cmkpVm1[x - 1 + cmkstrideUV] != 0 or cmkpVm1[x + 1 + cmkstrideUV] != 0
                        or cmkpVm1[x - 1 + 2 * cmkstrideUV] != 0 or cmkpVm1[x + 2 * cmkstrideUV] != 0 or cmkpVm1[x + 1 + 2 * cmkstrideUV] != 0
                    ))
                ) {
                    const xx = x << ssw;

                    // Mark all corresponding luma pixels as combed
                    markCombed(cmkpc, xx, ssw);

                    if (ssh != 0) {
                        markCombed(cmkpn, xx, ssw);
                        markCombed(if (y % 2 == 0) cmkpnn else cmkpp, xx, ssw);
                    }
                }
            }
        }
    }

    const w, const h, _ = src.getDimensions(0);

    const xhalf = data.blockx / 2;
    const yhalf = data.blocky / 2;

    const xblocks = (w + xhalf) / data.blockx + 1;
    const yblocks = (h + yhalf) / data.blocky + 1;
    const xblocks4 = 4 * xblocks;

    const carray: []u32 = try allocator.alloc(u32, xblocks4 * yblocks);
    defer allocator.free(carray);
    @memset(carray, 0);

    // Look for columns of three "combed" luma pixels on top of one another.
    // For each block of size blockx x blocky, shifted horizontally and verticle by some multiple of xhalf and yhalf respectively,
    // count the number of such columns in that block.
    //
    // The frame's mic is the maximum count across all these blocks.
    //
    // The following code is a simplified version of VIVTC's.
    // It should be equivalent and much shorter, but likely a bit slower.
    for (1..h - 1) |y| {
        const cmkpp = cmkp[(y - 1) * cmkstride..];
        const cmkpc = cmkp[y * cmkstride..];
        const cmkpn = cmkp[(y + 1) * cmkstride..];

        const carrayrow1 = carray[(y / data.blocky) * xblocks4..];
        const carrayrow2 = carray[((y + yhalf) / data.blocky) * xblocks4..];

        for (0..w) |x| {
            if (cmkpp[x] != 0 and cmkpc[x] != 0 and cmkpn[x] != 0) {
                const xoff1 = (x / data.blockx) * 4;
                const xoff2 = ((x + xhalf) / data.blockx) * 4;

                carrayrow1[xoff1 + 0] += 1;
                carrayrow1[xoff2 + 1] += 1;
                carrayrow2[xoff1 + 2] += 1;
                carrayrow2[xoff2 + 3] += 1;
            }
        }
    }

    return std.mem.max(u32, carray);
}

inline fn rowcmask(y: u32, unchecked: bool, cthresh: i32, srcp: []const u8, cmaskp: [] u8, w: u32, h: u32, srcstride: u32, cmkstride: u32) void {
    const aa = if (unchecked or y >= 2)    srcp[(y - 2) * srcstride..] else srcp[(y + 2) * srcstride..];
    const bb = if (unchecked or y >= 1)    srcp[(y - 1) * srcstride..] else srcp[(y + 1) * srcstride..];
    const cc = srcp[y * srcstride..];
    const dd = if (unchecked or y < h - 1) srcp[(y + 1) * srcstride..] else if (y < 1) { unreachable; } else srcp[(y - 1) * srcstride..];
    const ee = if (unchecked or y < h - 2) srcp[(y + 2) * srcstride..] else if (y < 2) { unreachable; } else srcp[(y - 2) * srcstride..];

    const cmk = cmaskp[y * cmkstride..];

    for (0..w) |x| {
        const a: i32 = aa[x];
        const b: i32 = bb[x];
        const c: i32 = cc[x];
        const d: i32 = dd[x];
        const e: i32 = ee[x];

        const sfirst = c - b;
        const ssecond = c - d;
        if ((sfirst > cthresh and ssecond > cthresh) or (sfirst < -cthresh and ssecond < -cthresh)) {
            if (@abs(a + 4 * c + e - 3 * (b + d)) > 6 * cthresh) {
                cmk[x] = 0xFF;
            }
        }
    }
}

inline fn markCombed(cmkp: []u8, x: usize, ssw: u5) void {
    cmkp[x] = 0xFF;
    if (ssw != 0) {
        // We assure in MicsCreate that the subsampling factors will be at most 2 in each direction.
        cmkp[x + 1] = 0xFF;
    }
}

fn MicsFree(instance_data: ?*anyopaque, _: ?*vs.Core, vsapi: ?*const vs.API) callconv(.c) void {
    const data: *Data = @ptrCast(@alignCast(instance_data));
    vsapi.?.freeNode.?(data.node);
    allocator.destroy(data);
}

fn MicsProcessFrame(src: ZAPI.ZFrame(*const vs.Frame), data: *const Data, zapi: ZAPI) MicsFrameError!*const vs.Frame {
    const dst = src.copyFrame();
    errdefer dst.deinit();

    const cmask = ZAPI.ZFrame(*vs.Frame).init(&zapi, zapi.newVideoFrame(&data.vi.format, data.vi.width, data.vi.height, null) orelse return MicsFrameError.FrameAllocationFailed);
    defer cmask.deinit();

    const mic = try ComputeMic(src, cmask, data);

    const props = dst.getPropertiesRW();
    props.setInt("ZMic", mic, .Replace);

    return dst.frame;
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

            return MicsProcessFrame(src, data, zapi) catch |err| {
                switch (err) {
                    MicsFrameError.FrameAllocationFailed => return null,
                    MicsFrameError.OutOfMemory => return null,
                }
            };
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
