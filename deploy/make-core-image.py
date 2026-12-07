#!/usr/bin/env python3
"""在主机侧生成 ShellCrash 持久内核镜像（core-image.xz + core-image.md5）。

设备上的 busybox xz 只有解码器（`xz -d [-cf]`），没有编码器，
所以压缩必须在主机侧做。生成后把两个文件放到设备的 $CRASHDIR/ 下，
打过补丁的 core_find() 会在开机时流式解压，不再联网下载内核。

用法:
    python make-core-image.py CrashCore.bin [输出目录]

关键参数说明:
    dict_size=4MiB —— 必须显式指定。默认 `xz -9` 用 64MiB 字典，
    解码需要约 65MB 内存，而目标设备只有 ~60MB 可用，会 OOM。
    4MiB 字典解码约需 5MB，实测比 16MiB 字典只大 1.5%，性价比最高。
"""
import hashlib
import lzma
import os
import sys
import time

DICT = 4 << 20


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    src = sys.argv[1]
    outdir = sys.argv[2] if len(sys.argv) > 2 else "."
    raw = open(src, "rb").read()
    md5 = hashlib.md5(raw).hexdigest()
    print("input  %s  %d B  md5=%s" % (src, len(raw), md5))

    filters = [{"id": lzma.FILTER_LZMA2, "dict_size": DICT,
                "preset": 9 | lzma.PRESET_EXTREME}]
    t0 = time.time()
    out = lzma.compress(raw, format=lzma.FORMAT_XZ, filters=filters)
    el = time.time() - t0

    # 回环校验：确保压缩结果能还原出完全相同的字节
    if hashlib.md5(lzma.decompress(out)).hexdigest() != md5:
        print("FAIL: roundtrip mismatch")
        return 1

    os.makedirs(outdir, exist_ok=True)
    xp = os.path.join(outdir, "core-image.xz")
    mp = os.path.join(outdir, "core-image.md5")
    open(xp, "wb").write(out)
    open(mp, "w", newline="\n").write(md5 + "\n")
    print("output %s  %d B (%.2f MB)  ratio=%.2fx  %.1fs"
          % (xp, len(out), len(out) / 1048576, len(raw) / len(out), el))
    print("output %s  %s" % (mp, md5))
    print("roundtrip OK; deploy both files to $CRASHDIR/ on the device")
    return 0


if __name__ == "__main__":
    sys.exit(main())
