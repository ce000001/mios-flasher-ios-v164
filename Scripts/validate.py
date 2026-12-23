#!/usr/bin/env python3
"""Pure-stdlib firmware / theme validator for CI auto-sync.

Mirrors Packages/MiOSFlasherCore (FirmwareValidator + NtmPackage) so the
GitHub Actions sync job can run on ubuntu-latest without Swift.

Usage: validate.py <firmware.bin> [theme.ntm ...]
Output (space separated key=value, same format as `mios-validate`):
  FW size=<n> md5=<hex> parts=<n> ver=<label>
  PART name=<name> size=<n> md5=<hex>
  THEME slug=<slug> total=<n> crc=<dec> flags=<n> title=<title>
Exit code != 0 on any validation failure.
"""
import hashlib
import io
import struct
import sys
import zipfile
import zlib

D2X5_MAGIC = bytes([17, 34, 51, 68, 85, 102, 119, 0x88])
TFT215_FW_VERSION = 132367  # 0x0002050F
MAX_PACKAGE = 7_340_032
PARTS = [
    ("nuttx_ota.bin", 524_288),
    ("nuttx_ap.bin", 2_621_440),
    ("nuttx_a7.bin", 262_144),
    ("nuttx_a7_psram_xip.bin", 4_718_592),
]
BES_FOOTER_MAGIC = bytes([29, 52, 87, 190])


def i32be(b, off):
    return struct.unpack_from(">i", b, off)[0]


def i32le(b, off):
    return struct.unpack_from("<i", b, off)[0]


def u16le(b, off):
    return struct.unpack_from("<H", b, off)[0]


def u32le(b, off):
    return struct.unpack_from("<I", b, off)[0]


def validate_firmware(data):
    if len(data) < 256:
        raise ValueError("固件文件过小")
    if len(data) > MAX_PACKAGE:
        raise ValueError(f"固件超过 AP 7.0 MiB 上限 ({len(data)} B)")
    if data[0:4] != b"D2X5":
        raise ValueError("拒绝刷入非 D2X5 格式固件（缺少 D2X5 128 字节头部）")
    if data[4:12] != D2X5_MAGIC:
        raise ValueError("拒绝刷入加密或损坏的 D2X5 头（必须是明文 D2X5 头）")
    header_len = i32be(data, 16)
    fw_version = i32be(data, 20)
    if header_len != 128 or len(data) <= 132 or data[128:132] != b"PK\x03\x04":
        raise ValueError("D2X5 128 字节头之后不是有效的 ZIP 归档")
    if fw_version != TFT215_FW_VERSION:
        raise ValueError(f"拒绝刷入非 2.5.15 固件头 (D2X5 fwVer=0x{fw_version & 0xFFFFFFFF:08X} != 0x0002050F)")

    limits = {}
    for name, max_bytes in PARTS:
        limits[name] = max_bytes
        limits[name + ".md5"] = 16

    contents = {}
    try:
        zf = zipfile.ZipFile(io.BytesIO(data[128:]))
    except Exception as exc:
        raise ValueError(f"D2X5 ZIP 归档解析失败: {exc}")
    with zf:
        for info in zf.infolist():
            name = info.filename
            if name not in limits:
                raise ValueError(f"固件包包含额外文件: {name}")
            if name in contents:
                raise ValueError(f"固件包包含重复文件: {name}")
            if info.file_size > limits[name]:
                raise ValueError(f"{name} 解压尺寸越界 ({info.file_size} B > {limits[name]} B)")
            try:
                blob = zf.read(info)
            except Exception as exc:
                raise ValueError(f"{name} 解压失败: {exc}")
            if len(blob) != info.file_size:
                raise ValueError(f"{name} 解压长度不一致 ({len(blob)} != {info.file_size})")
            contents[name] = blob

    partitions = []
    for name, max_bytes in PARTS:
        binary = contents.get(name)
        digest = contents.get(name + ".md5")
        if binary is None or digest is None:
            raise ValueError(f"拒绝刷入不完整包：BES2003 A/B 切槽必须包含完整 4 分区及 .md5，缺少 {name}")
        if len(binary) < 1024 or len(binary) > max_bytes:
            raise ValueError(f"{name} 大小越界 ({len(binary)} B，Flash 分区上限 {max_bytes} B)")
        if len(digest) != 16:
            raise ValueError(f"{name}.md5 必须是 16 字节原始二进制摘要")
        if hashlib.md5(binary).digest() != digest:
            raise ValueError(f"{name} 内部 MD5 校验不匹配，固件包已损坏！")
        partitions.append((name, len(binary), digest))

    ota = contents["nuttx_ota.bin"]
    if ota[0:4] != bytes([28, 236, 87, 190]) or ota[-8:-4] != BES_FOOTER_MAGIC:
        raise ValueError("nuttx_ota.bin 启动头或 BES 尾部魔数无效")
    ap = contents["nuttx_ap.bin"]
    if ap[-8:-4] != BES_FOOTER_MAGIC:
        raise ValueError("nuttx_ap.bin BES 尾部魔数 (0xBE57341D) 无效")
    a7 = contents["nuttx_a7.bin"]
    a7_header_len = i32be(a7, 0)
    if a7_header_len + 4 != len(a7) or a7_header_len % 4 != 0:
        raise ValueError(f"nuttx_a7.bin 长度头或 4 字节对齐无效 ({a7_header_len}+4 != {len(a7)})")
    xip = contents["nuttx_a7_psram_xip.bin"]
    if len(xip) < 4_460_548:
        raise ValueError("A7 XIP 镜像不完整")
    xip_header_len = i32be(xip, 0)
    if xip_header_len + 4 != len(xip) or xip_header_len % 4 != 0:
        raise ValueError("nuttx_a7_psram_xip.bin 长度头或 GPDMA 4 字节对齐无效")
    image_end_va = 873_463_808 + xip_header_len
    mmu_rx_end_va = i32le(xip, 1_393_436)
    psram_heap_start_va = i32le(xip, 87_200)
    if mmu_rx_end_va % 4096 != 0 or mmu_rx_end_va < 877_924_352 or mmu_rx_end_va > image_end_va:
        raise ValueError(f"拒绝刷入：A7 MMU RX 边界异常 (0x{mmu_rx_end_va & 0xFFFFFFFF:08X})")
    if psram_heap_start_va < image_end_va or psram_heap_start_va >= 879_755_264:
        raise ValueError(f"拒绝刷入：A7 PSRAM 堆起点 (0x{psram_heap_start_va & 0xFFFFFFFF:08X}) 与代码/BSS 区间冲突")
    romfs_off = 3_429_580
    if romfs_off + 512 > len(xip):
        raise ValueError("拒绝刷入：A7 内置 NSHInitVol ROMFS 越界")
    if xip[romfs_off:romfs_off + 8] != b"-rom1fs-":
        raise ValueError("拒绝刷入：A7 内置 NSHInitVol (/etc) ROMFS 头部魔数损坏！")
    romfs_sum = 0
    for off in range(0, 512, 4):
        romfs_sum = (romfs_sum + i32be(xip, romfs_off + off)) & 0xFFFFFFFF
    if romfs_sum != 0:
        raise ValueError(f"拒绝刷入：A7 内置 NSHInitVol ROMFS 校验和损坏 (0x{romfs_sum:08X})")

    version_label = f"{(fw_version >> 16) & 0xFF}.{(fw_version >> 8) & 0xFF}.{fw_version & 0xFF}"
    return {
        "size": len(data),
        "md5": hashlib.md5(data).hexdigest(),
        "ver": version_label,
        "parts": partitions,
    }


def validate_theme(data):
    if len(data) < 128:
        raise ValueError("文件过小，不是有效 .ntm 主题包")
    if len(data) > 1_048_576:
        raise ValueError("主题包超过 1024 KB (1 MB) 上限")
    if u32le(data, 0) != 0x314D544E:
        raise ValueError("魔数不匹配 (非 NTM1 主题包)")
    header_size = u16le(data, 4)
    abi = u16le(data, 6)
    declared = u32le(data, 8)
    payload_crc = u32le(data, 12)
    header_crc = u32le(data, 16)
    canvas_w = u16le(data, 20)
    canvas_h = u16le(data, 22)
    flags = i32le(data, 24)
    if header_size != 128 or abi != 1:
        raise ValueError(f"不支持的 NTM 版本: abi={abi}")
    if declared != len(data):
        raise ValueError(f"文件长度不匹配 ({len(data)} vs {declared})")
    if canvas_w != 854 or canvas_h != 480:
        raise ValueError(f"分辨率不匹配 ({canvas_w}x{canvas_h}，需要 854x480)")
    hdr = bytearray(data[0:128])
    hdr[16:20] = b"\x00\x00\x00\x00"
    if zlib.crc32(bytes(hdr)) & 0xFFFFFFFF != header_crc:
        raise ValueError("主题包头 CRC32 校验失败")
    if zlib.crc32(data[128:]) & 0xFFFFFFFF != payload_crc:
        raise ValueError("主题包数据载荷 CRC32 校验失败")

    def bounded_cstr(raw, required):
        end = raw.find(b"\x00")
        if end < 0:
            return None
        text = raw[:end].decode("utf-8", "replace").strip()
        if required and not text:
            return None
        return text

    slug = bounded_cstr(data[28:48], True)
    if slug is None:
        raise ValueError("主题 slug 缺失 NUL 结束符或为空")
    title = bounded_cstr(data[48:80], False)
    if not title:
        title = slug
    return {
        "slug": slug,
        "title": title,
        "total": len(data),
        "flags": flags,
        "crc": zlib.crc32(data) & 0xFFFFFFFF,
    }


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: validate.py <firmware.bin> [theme.ntm ...]\n")
        return 2
    try:
        fw = validate_firmware(open(argv[1], "rb").read())
    except Exception as exc:
        print(f"ERR firmware {argv[1]}: {exc}")
        return 1
    print(f"FW size={fw['size']} md5={fw['md5']} parts={len(fw['parts'])} ver={fw['ver']}")
    for name, size, digest in fw["parts"]:
        print(f"PART name={name} size={size} md5={digest.hex()}")
    for path in argv[2:]:
        try:
            th = validate_theme(open(path, "rb").read())
        except Exception as exc:
            print(f"ERR theme {path}: {exc}")
            return 1
        title = th["title"].replace(" ", "_")
        print(f"THEME slug={th['slug']} total={th['total']} crc={th['crc']} flags={th['flags']} title={title}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
