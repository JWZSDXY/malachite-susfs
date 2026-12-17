#!/usr/bin/env python3
"""把新编译的 arm64 Image 塞回原厂 boot.img（MTK / Android boot header v4 + LZ4 legacy 载荷）

用法:
    python repack_boot.py <原厂boot.img> <新Image> <输出boot.img>

原理:
- 原厂 boot.img 头 4KB 不动，只改 offset 8 的 kernel_size
- 内核载荷是 LZ4 legacy frame（magic 02 21 4C 18），8MB 一块
- 内核之后的内容（dtb / 签名等）按 4KB 对齐后原样搬过去
"""
import struct
import sys

import lz4.block

PAGE = 4096
BLOCK = 8 * 1024 * 1024
LZ4_LEGACY_MAGIC = b"\x02\x21\x4c\x18"


def parse_header(data):
    magic = data[0:8]
    if magic != b"ANDROID!":
        raise SystemExit("不是 Android boot 镜像")
    kernel_size = struct.unpack("<I", data[8:12])[0]
    ramdisk_size = struct.unpack("<I", data[16:20])[0]
    header_version = struct.unpack("<I", data[40:44])[0]
    return kernel_size, ramdisk_size, header_version


def lz4_legacy_decompress(blob):
    if not blob.startswith(LZ4_LEGACY_MAGIC):
        raise SystemExit("内核载荷不是 LZ4 legacy frame")
    pos = 4
    out = bytearray()
    while True:
        if pos + 4 > len(blob):
            break
        bsz = struct.unpack("<I", blob[pos:pos + 4])[0]
        pos += 4
        if bsz == 0:
            break
        raw = bsz & 0x80000000
        size = bsz & 0x7FFFFFFF
        block = blob[pos:pos + size]
        pos += size
        if raw:
            out += block
        else:
            out += lz4.block.decompress(block, uncompressed_size=BLOCK)
    return bytes(out)


def lz4_legacy_compress(payload):
    out = bytearray(LZ4_LEGACY_MAGIC)
    for off in range(0, len(payload), BLOCK):
        chunk = payload[off:off + BLOCK]
        comp = lz4.block.compress(chunk, store_size=False,
                                  mode='high_compression', compression=12)
        if len(comp) >= len(chunk):
            out += struct.pack("<I", len(chunk) | 0x80000000)
            out += chunk
        else:
            out += struct.pack("<I", len(comp))
            out += comp
    out += struct.pack("<I", 0)
    return bytes(out)


def main():
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    stock_path, image_path, out_path = sys.argv[1:4]

    stock = open(stock_path, "rb").read()
    kernel_size, ramdisk_size, hv = parse_header(stock)
    print(f"原厂: {len(stock)} 字节, kernel_size={kernel_size}, ramdisk_size={ramdisk_size}, header_version={hv}")

    kernel = stock[PAGE:PAGE + kernel_size]
    stock_image = lz4_legacy_decompress(kernel)
    print(f"原厂内核解压后 {len(stock_image)} 字节, magic={stock_image[0x38:0x3c]!r}")

    new_image = open(image_path, "rb").read()
    print(f"新内核 {len(new_image)} 字节, magic={new_image[0x38:0x3c]!r}")
    if new_image[0x38:0x3c] != b"ARMd":
        raise SystemExit("新内核不是 arm64 Image")

    new_kernel = lz4_legacy_compress(new_image)
    print(f"新内核 LZ4(HC12) 压缩后 {len(new_kernel)} 字节（原厂 {kernel_size}）")

    # 内核之后的剩余内容（对齐后），含 AVB vbmeta 与镜像尾部 footer，整段原样保留
    kernel_end = PAGE + kernel_size
    tail_start = (kernel_end + PAGE - 1) // PAGE * PAGE
    tail = stock[tail_start:]
    print(f"内核后剩余内容 {len(tail)} 字节 @ {tail_start:#x}")

    space = tail_start - PAGE
    if len(new_kernel) > space:
        raise SystemExit(f"内核太大：{len(new_kernel)} > {space}，需再瘦身")

    header = bytearray(stock[0:PAGE])
    struct.pack_into("<I", header, 8, len(new_kernel))

    # 用 0 填充到原厂 tail 起点，保证 vbmeta / footer 的绝对偏移不变
    body = new_kernel + b"\x00" * (space - len(new_kernel))
    out = bytes(header) + body + tail
    open(out_path, "wb").write(out)
    print(f"已写出 {out_path}: {len(out)} 字节")

    # 自检
    chk = open(out_path, "rb").read()
    ks, rs, hv2 = parse_header(chk)
    back = lz4_legacy_decompress(chk[PAGE:PAGE + ks])
    print(f"自检: kernel_size={ks}, 解压 {len(back)} 字节, 与原图一致={back == new_image}")


if __name__ == "__main__":
    main()
