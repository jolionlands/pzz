//! The Windows Imaging Component: the picture decoder for Windows.
//!
//! WIC is part of Windows (`windowscodecs.dll`), so it is not a third-party
//! dependency: it reads every PNG Windows can read, with every colour type
//! and every bit depth, and it fails when the file is not a picture.
//!
//! The COM objects are reached through the vtable, exactly as the Windows
//! SDK declares them. Every call is checked: a decoder that cannot read the
//! file gives `null` and not half a picture.

const std = @import("std");
const builtin = @import("builtin");
const image_decode = @import("image_decode.zig");

/// A decoded picture: red, green, blue and alpha, one byte each.
pub const Image = image_decode.Image;

/// Decode the picture in the file at `path` with WIC.
///
/// Null when the file is not there, or is not a picture WIC can read.
pub fn decodeFile(alloc: std.mem.Allocator, path: []const u8) ?Image {
    if (builtin.os.tag == .windows) return decodeFileWindows(alloc, path);
    return null;
}

/// The COM interface ids, from the Windows SDK.
const GUID = extern struct {
    Data1: u32,
    Data2: u16,
    Data3: u16,
    Data4: [8]u8,
};

/// `CLSID_WICImagingFactory`.
const clsid_wic_imaging_factory = GUID{
    .Data1 = 0xcacaf262,
    .Data2 = 0x9370,
    .Data3 = 0x4615,
    .Data4 = .{ 0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0xa },
};
/// `IID_IWICImagingFactory`.
const iid_wic_imaging_factory = GUID{
    .Data1 = 0xec5ec8a9,
    .Data2 = 0xc395,
    .Data3 = 0x4314,
    .Data4 = .{ 0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70 },
};
/// `GUID_WICPixelFormat32bppBGRA`.
const wic_pixel_format_32bpp_bgra = GUID{
    .Data1 = 0x6fddc324,
    .Data2 = 0x4e03,
    .Data3 = 0x4bfe,
    .Data4 = .{ 0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0f },
};

const HRESULT = i32;
const S_OK: HRESULT = 0;
const S_FALSE: HRESULT = 1;
/// The thread is already in another apartment: `0x80010106`.
const RPC_E_CHANGED_MODE: HRESULT = @bitCast(@as(u32, 0x80010106));
const CLSCTX_INPROC_SERVER: u32 = 0x1;
const COINIT_APARTMENTTHREADED: u32 = 0x2;
const GENERIC_READ: u32 = 0x80000000;
const WIC_DECODE_METADATA_CACHE_ON_DEMAND: u32 = 0;
const WIC_BITMAP_DITHER_TYPE_NONE: i32 = 0;
const WIC_BITMAP_PALETTE_TYPE_CUSTOM: i32 = 0;

const HMODULE = *anyopaque;

extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?HMODULE;
extern "kernel32" fn FreeLibrary(module: HMODULE) callconv(.winapi) i32;
extern "kernel32" fn GetProcAddress(module: HMODULE, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;

/// The COM entry points, taken from `ole32.dll` when they are needed.
const Com = struct {
    CoInitializeEx: *const fn (?*anyopaque, u32) callconv(.winapi) HRESULT,
    CoCreateInstance: *const fn (*const GUID, ?*anyopaque, u32, *const GUID, **anyopaque) callconv(.winapi) HRESULT,
    CoUninitialize: *const fn () callconv(.winapi) void,
};

/// The vtable of `IWICImagingFactory`, up to the calls this module makes.
const FactoryVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const GUID, *anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
    CreateDecoderFromFilename: *const fn (*anyopaque, [*:0]const u16, ?*const GUID, u32, u32, **anyopaque) callconv(.winapi) HRESULT,
    CreateDecoderFromStream: *const fn (*anyopaque, *anyopaque, ?*const GUID, u32, u32, *anyopaque) callconv(.winapi) HRESULT,
    CreateDecoderFromFileHandle: *const fn (*anyopaque, *anyopaque, u32, u32, *anyopaque) callconv(.winapi) HRESULT,
    CreateComponentInfo: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    CreateDecoder: *const fn (*anyopaque, *anyopaque, *anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    CreateEncoder: *const fn (*anyopaque, *anyopaque, *anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    CreatePalette: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    CreateFormatConverter: *const fn (*anyopaque, **anyopaque) callconv(.winapi) HRESULT,
    CreateBitmapScaler: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
};

/// The vtable of `IWICBitmapDecoder`, up to `GetFrame`.
const DecoderVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const GUID, *anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
    QueryCapability: *const fn (*anyopaque, *anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    Initialize: *const fn (*anyopaque, *anyopaque, u32) callconv(.winapi) HRESULT,
    GetContainerFormat: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    GetDecoderInfo: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    CopyPalette: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    GetMetadataQueryReader: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    GetPreview: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    GetColorContexts: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    GetThumbnail: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    GetFrameCount: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    GetFrame: *const fn (*anyopaque, u32, **anyopaque) callconv(.winapi) HRESULT,
};

/// The vtable of `IWICBitmapFrameDecode`, up to `CopyPixels`.
const FrameVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const GUID, *anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
    GetSize: *const fn (*anyopaque, *u32, *u32) callconv(.winapi) HRESULT,
    GetPixelFormat: *const fn (*anyopaque, *GUID) callconv(.winapi) HRESULT,
    GetResolution: *const fn (*anyopaque, *f64, *f64) callconv(.winapi) HRESULT,
    CopyPalette: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    CopyPixels: *const fn (*anyopaque, ?*const anyopaque, u32, u32, [*]u8) callconv(.winapi) HRESULT,
};

/// The vtable of `IWICFormatConverter`, up to `Initialize`.
const ConverterVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const GUID, *anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
    GetSize: *const fn (*anyopaque, *u32, *u32) callconv(.winapi) HRESULT,
    GetPixelFormat: *const fn (*anyopaque, *GUID) callconv(.winapi) HRESULT,
    GetResolution: *const fn (*anyopaque, *f64, *f64) callconv(.winapi) HRESULT,
    CopyPalette: *const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT,
    CopyPixels: *const fn (*anyopaque, ?*const anyopaque, u32, u32, [*]u8) callconv(.winapi) HRESULT,
    Initialize: *const fn (*anyopaque, *anyopaque, *const GUID, i32, ?*anyopaque, f64, i32) callconv(.winapi) HRESULT,
};

/// The vtable of a COM object.
///
/// The first field of a COM object points at its vtable, and the vtable
/// holds the methods.
fn vtable(com: *anyopaque) *const anyopaque {
    const slot: *const *const anyopaque = @ptrCast(@alignCast(com));
    return @ptrCast(@alignCast(slot.*));
}

/// Take the COM entry points out of `ole32.dll`.
///
/// The library is not unloaded again: it is part of Windows, it stays
/// loaded for the life of the process, and the entry points below have to
/// stay valid for as long as they are called.
fn loadCom() ?Com {
    const ole32 = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, "ole32.dll") catch return null;
    defer std.heap.page_allocator.free(ole32);
    const module = LoadLibraryW(ole32.ptr) orelse return null;

    const init = GetProcAddress(module, "CoInitializeEx") orelse return null;
    const create = GetProcAddress(module, "CoCreateInstance") orelse return null;
    const uninit = GetProcAddress(module, "CoUninitialize") orelse return null;
    return .{
        .CoInitializeEx = @ptrCast(@alignCast(init)),
        .CoCreateInstance = @ptrCast(@alignCast(create)),
        .CoUninitialize = @ptrCast(@alignCast(uninit)),
    };
}

/// Decode the picture in the file at `path` with WIC.
fn decodeFileWindows(alloc: std.mem.Allocator, path: []const u8) ?Image {
    const com = loadCom() orelse return null;

    // COM has to be up before any COM object is made. A thread that is
    // already in another apartment keeps its apartment: the objects are
    // still good, the apartment is just not ours to close.
    const hr = com.CoInitializeEx(null, COINIT_APARTMENTTHREADED);
    if (hr < 0 and hr != RPC_E_CHANGED_MODE) return null;
    const close_com = hr == S_OK or hr == S_FALSE;
    defer if (close_com) com.CoUninitialize();

    const wide = std.unicode.utf8ToUtf16LeAllocZ(alloc, path) catch return null;
    defer alloc.free(wide);

    var factory: *anyopaque = undefined;
    if (com.CoCreateInstance(
        &clsid_wic_imaging_factory,
        null,
        CLSCTX_INPROC_SERVER,
        &iid_wic_imaging_factory,
        &factory,
    ) < 0) return null;
    defer {
        const vtbl: *const FactoryVtbl = @ptrCast(@alignCast(vtable(factory)));
        _ = vtbl.Release(factory);
    }

    var decoder: *anyopaque = undefined;
    {
        const vtbl: *const FactoryVtbl = @ptrCast(@alignCast(vtable(factory)));
        if (vtbl.CreateDecoderFromFilename(
            factory,
            wide.ptr,
            null,
            GENERIC_READ,
            WIC_DECODE_METADATA_CACHE_ON_DEMAND,
            &decoder,
        ) < 0) return null;
    }
    defer {
        const vtbl: *const DecoderVtbl = @ptrCast(@alignCast(vtable(decoder)));
        _ = vtbl.Release(decoder);
    }

    var frame: *anyopaque = undefined;
    {
        const vtbl: *const DecoderVtbl = @ptrCast(@alignCast(vtable(decoder)));
        if (vtbl.GetFrame(decoder, 0, &frame) < 0) return null;
    }
    defer {
        const vtbl: *const FrameVtbl = @ptrCast(@alignCast(vtable(frame)));
        _ = vtbl.Release(frame);
    }

    var width: u32 = 0;
    var height: u32 = 0;
    {
        const vtbl: *const FrameVtbl = @ptrCast(@alignCast(vtable(frame)));
        if (vtbl.GetSize(frame, &width, &height) < 0) return null;
    }
    if (width == 0 or height == 0) return null;
    if (@as(u64, width) * height > 64 * 1024 * 1024) return null;

    // A format converter turns every picture into the same thing: blue,
    // green, red and alpha, one byte each.
    var converter: *anyopaque = undefined;
    {
        const vtbl: *const FactoryVtbl = @ptrCast(@alignCast(vtable(factory)));
        if (vtbl.CreateFormatConverter(factory, &converter) < 0) return null;
    }
    defer {
        const vtbl: *const ConverterVtbl = @ptrCast(@alignCast(vtable(converter)));
        _ = vtbl.Release(converter);
    }

    {
        const vtbl: *const ConverterVtbl = @ptrCast(@alignCast(vtable(converter)));
        if (vtbl.Initialize(
            converter,
            frame,
            &wic_pixel_format_32bpp_bgra,
            WIC_BITMAP_DITHER_TYPE_NONE,
            null,
            0.0,
            WIC_BITMAP_PALETTE_TYPE_CUSTOM,
        ) < 0) return null;
    }

    const stride = width * 4;
    const pixels = alloc.alloc(u8, @as(usize, stride) * height) catch return null;
    errdefer alloc.free(pixels);

    {
        const vtbl: *const ConverterVtbl = @ptrCast(@alignCast(vtable(converter)));
        if (vtbl.CopyPixels(converter, null, stride, @intCast(pixels.len), pixels.ptr) < 0) return null;
    }

    // Windows hands the pixels over blue first.
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        const blue = pixels[i];
        pixels[i] = pixels[i + 2];
        pixels[i + 2] = blue;
    }

    return .{ .width = width, .height = height, .rgba = pixels };
}
