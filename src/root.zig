const std = @import("std");
const zon = @import("zon");

const vapoursynth = @import("vapoursynth");
const vs = vapoursynth.vapoursynth4;
const ZAPI = vapoursynth.ZAPI;

export fn VapourSynthPluginInit2(plugin: *vs.Plugin, vspapi: *const vs.PLUGINAPI) void {
    ZAPI.Plugin.config("com.arch1t3cht.zivtc", "zivtc", "Zig Inverse Telecine", zon.version, plugin, vspapi);
}
