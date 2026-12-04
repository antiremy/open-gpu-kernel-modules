#!/usr/bin/env python3
import ctypes
import itertools
import os
import sys
import time

SIZE = 64 << 20
PATTERN = 0x5A5AC3C3
REPEATS = 10

cuda = ctypes.CDLL("libcuda.so.1")
CUdevice = ctypes.c_int
CUcontext = ctypes.c_void_p
CUdeviceptr = ctypes.c_uint64


class CudaError(Exception):
    pass


def check(name, *args):
    code = getattr(cuda, name)(*args)
    if code != 0:
        msg = ctypes.c_char_p()
        cuda.cuGetErrorName(code, ctypes.byref(msg))
        raise CudaError(f"{name} failed: {code} {msg.value.decode() if msg.value else ''}")


def device_info(ordinal):
    dev = CUdevice()
    check("cuDeviceGet", ctypes.byref(dev), ordinal)
    name = ctypes.create_string_buffer(256)
    check("cuDeviceGetName", name, 256, dev)
    bus = ctypes.create_string_buffer(32)
    check("cuDeviceGetPCIBusId", bus, 32, dev)
    ctx = CUcontext()
    check("cuDevicePrimaryCtxRetain", ctypes.byref(ctx), dev)
    return {"ordinal": ordinal, "dev": dev, "ctx": ctx,
            "name": name.value.decode(), "bus": bus.value.decode()}


def alloc(gpu):
    check("cuCtxSetCurrent", gpu["ctx"])
    ptr = CUdeviceptr()
    check("cuMemAlloc_v2", ctypes.byref(ptr), SIZE)
    return ptr


def free(gpu, ptr):
    check("cuCtxSetCurrent", gpu["ctx"])
    check("cuMemFree_v2", ptr)


def enable_peer(src, dst):
    check("cuCtxSetCurrent", src["ctx"])
    code = cuda.cuCtxEnablePeerAccess(dst["ctx"], 0)
    if code not in (0, 704):
        raise CudaError(f"cuCtxEnablePeerAccess {src['ordinal']}->{dst['ordinal']} failed: {code}")


def can_access(a, b):
    flag = ctypes.c_int()
    check("cuDeviceCanAccessPeer", ctypes.byref(flag), a["dev"], b["dev"])
    return flag.value == 1


def copy_and_verify(src, dst):
    s = alloc(src)
    d = alloc(dst)
    try:
        check("cuCtxSetCurrent", src["ctx"])
        check("cuMemsetD32_v2", s, PATTERN, SIZE // 4)
        check("cuCtxSynchronize")
        check("cuCtxSetCurrent", dst["ctx"])
        check("cuMemsetD32_v2", d, 0, SIZE // 4)
        check("cuCtxSynchronize")
        start = time.perf_counter()
        for _ in range(REPEATS):
            check("cuMemcpyPeer", d, dst["ctx"], s, src["ctx"], SIZE)
        check("cuCtxSynchronize")
        elapsed = time.perf_counter() - start
        host = (ctypes.c_uint32 * (SIZE // 4))()
        check("cuMemcpyDtoH_v2", host, d, SIZE)
        bad = sum(1 for i in range(0, SIZE // 4, 4099) if host[i] != PATTERN)
        if host[SIZE // 4 - 1] != PATTERN:
            bad += 1
        return bad == 0, SIZE * REPEATS / elapsed / 1e9
    finally:
        free(src, s)
        free(dst, d)


def test_pair(a, b):
    if not (can_access(a, b) and can_access(b, a)):
        return False, "cuDeviceCanAccessPeer=0"
    enable_peer(a, b)
    enable_peer(b, a)
    ok_ab, bw_ab = copy_and_verify(a, b)
    ok_ba, bw_ba = copy_and_verify(b, a)
    if not (ok_ab and ok_ba):
        return False, "data mismatch"
    return True, f"{bw_ab:.1f} / {bw_ba:.1f} GB/s"


def load_baseline(path):
    if not path or not os.path.exists(path):
        return None
    with open(path) as f:
        return {line.strip() for line in f if line.strip()}


def save_baseline(path, passed):
    with open(path, "w") as f:
        f.writelines(f"{key}\n" for key in sorted(passed))


def main():
    baseline_path = sys.argv[1] if len(sys.argv) > 1 else None
    baseline = load_baseline(baseline_path)
    check("cuInit", 0)
    version = ctypes.c_int()
    check("cuDriverGetVersion", ctypes.byref(version))
    count = ctypes.c_int()
    check("cuDeviceGetCount", ctypes.byref(count))
    gpus = [device_info(i) for i in range(count.value)]
    print(f"CUDA driver API {version.value}, {len(gpus)} GPUs")
    for g in gpus:
        print(f"  [{g['ordinal']}] {g['name']} {g['bus']}")
    if len(gpus) < 2:
        print("FAIL: need at least 2 GPUs")
        return 1

    passed = set()
    regressions = 0
    print("\n| GPU A | GPU B | Result | Bandwidth A→B / B→A |")
    print("|---|---|---|---|")
    for a, b in itertools.combinations(gpus, 2):
        key = f"{a['bus']} {b['bus']}"
        label = f"| {a['ordinal']} {a['name']} | {b['ordinal']} {b['name']} |"
        try:
            ok, detail = test_pair(a, b)
        except CudaError as e:
            ok, detail = False, str(e)
        if ok:
            passed.add(key)
            result = "PASS"
        elif baseline is not None and key not in baseline:
            result = "FAIL (also fails on baseline)"
        else:
            result = "FAIL"
            regressions += 1
        print(f"{label} {result} | {detail} |")

    if baseline_path and baseline is None:
        if not passed:
            print("\nFAIL: no pair passed, not saving an empty baseline")
            return 1
        save_baseline(baseline_path, passed)
        print(f"\nSaved baseline of {len(passed)} passing pair(s) to {baseline_path}")
        return 0

    print(f"\n{'PASS' if regressions == 0 else 'FAIL'}: {regressions} pair(s) regressed")
    return 0 if regressions == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
