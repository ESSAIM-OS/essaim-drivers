#!/usr/bin/env python3
"""Compile a small OpenCL program for common AMD chips, without any AMD card (offline devices).

Proves that the installed AMD OpenCL loads through the system loader and that its embedded compiler works.
"""
import ctypes as C
import sys

CHIPS = ("gfx906", "gfx1010", "gfx1030", "gfx1032", "gfx1100", "gfx1102")
SOURCE = b"""
__kernel void k(__global ulong *out, __global const uint *in, uint n) {
    size_t g = get_global_id(0);
    ulong4 a = (ulong4)(g, n, in[g], 7);
    for (int i = 0; i < 64; i++)
        a = rotate(a, (ulong4)(13, 17, 29, 43)) ^ (a.yzwx * (ulong)0x9E3779B97F4A7C15UL);
    out[g] = a.x ^ mul_hi(a.y, a.z) ^ popcount(a.w) ^ (ulong)(sqrt((float)g) * 1e3f);
    barrier(CLK_LOCAL_MEM_FENCE);
    atomic_inc((volatile __global uint *)out);
}
"""
PLATFORM_NAME, CONTEXT_PLATFORM, CONTEXT_DEVICES = 0x0902, 0x1084, 0x1081
OFFLINE_DEVICES_AMD, DEVICE_NAME, BUILD_LOG = 0x403F, 0x102B, 0x1183
ALL_DEVICES = 0xFFFFFFFF


def amd_platform(cl):
    count = C.c_uint()
    cl.clGetPlatformIDs(0, None, C.byref(count))
    platforms = (C.c_void_p * max(count.value, 1))()
    cl.clGetPlatformIDs(count, platforms, None)
    for p in platforms[:count.value]:
        name = C.create_string_buffer(256)
        cl.clGetPlatformInfo(C.c_void_p(p), PLATFORM_NAME, 256, name, None)
        if name.value.startswith(b"AMD"):
            return p
    sys.exit("AMD OpenCL platform not found")


def main():
    cl = C.CDLL("libOpenCL.so.1")
    cl.clCreateContextFromType.restype = C.c_void_p
    cl.clCreateProgramWithSource.restype = C.c_void_p
    err = C.c_int()
    props = (C.c_ssize_t * 5)(CONTEXT_PLATFORM, amd_platform(cl), OFFLINE_DEVICES_AMD, 1, 0)
    ctx = C.c_void_p(cl.clCreateContextFromType(props, C.c_ulong(ALL_DEVICES), None, None, C.byref(err)))
    if err.value:
        sys.exit(f"offline context refused ({err.value})")
    size = C.c_size_t()
    cl.clGetContextInfo(ctx, CONTEXT_DEVICES, 0, None, C.byref(size))
    devices = (C.c_void_p * (size.value // C.sizeof(C.c_void_p)))()
    cl.clGetContextInfo(ctx, CONTEXT_DEVICES, size, devices, None)
    text = C.c_char_p(SOURCE)
    done = []
    for d in devices:
        name = C.create_string_buffer(256)
        cl.clGetDeviceInfo(C.c_void_p(d), DEVICE_NAME, 256, name, None)
        chip = name.value.decode()
        if chip not in CHIPS:
            continue
        program = C.c_void_p(cl.clCreateProgramWithSource(ctx, 1, C.byref(text), None, C.byref(err)))
        code = cl.clBuildProgram(program, 1, (C.c_void_p * 1)(d), None, None, None)
        if code:
            log = C.create_string_buffer(4000)
            cl.clGetProgramBuildInfo(program, C.c_void_p(d), BUILD_LOG, 4000, log, None)
            sys.exit(f"{chip}: compilation failed ({code})\n{log.value.decode(errors='replace')}")
        done.append(chip)
    if len(done) < 4:
        sys.exit(f"too few AMD chips known by this OpenCL: {done}")
    print(f"   OpenCL program compiled for {', '.join(done)}")


if __name__ == "__main__":
    main()
