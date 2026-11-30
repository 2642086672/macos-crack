#!/usr/bin/env python3
"""从 2352 字节/扇区的裸 CD 镜像（.mdf / .bin / 老式 Alcohol 镜像）里直接读 ISO9660，
不用先转 ISO、不落盘。老光盘镜像尤其常见这种布局：每扇区 2352 字节，前 16 字节是同步头，
真正数据在后面 2048 字节里——直接 `hdiutil attach` 或 `mount` 会认不出来。

用法：
    iso9660_raw.py list    IMAGE [depth]                 # 列目录树
    iso9660_raw.py extract IMAGE OUTDIR NAME [NAME ...]  # 按文件名抽取（不分大小写，全树搜）
    iso9660_raw.py cat     IMAGE NAME                    # 输出到 stdout（适合小文件）

示例（红警2 台湾版光盘）：
    iso9660_raw.py extract RA2.mdf out GAME1.CAB
"""
import os
import struct
import sys

CANDIDATES = ((2352, 16, 2048), (2352, 24, 2048), (2048, 0, 2048))


class RawImage:
    def __init__(self, path):
        self.f = open(path, "rb")
        self.f.seek(0, 2)
        self.size = self.f.tell()
        self.sector, self.udoff, self.udlen = CANDIDATES[0]

    def read_user(self, lba, count=1):
        self.f.seek(lba * self.sector + self.udoff)
        return self.f.read(count * self.udlen)

    def read_file(self, lba, size, chunk=256):
        out = bytearray()
        left, cur = size, lba
        while left > 0:
            n = min(chunk, (left + self.udlen - 1) // self.udlen)
            self.f.seek(cur * self.sector)
            raw = self.f.read(n * self.sector)
            for s in range(n):
                base = s * self.sector + self.udoff
                out += raw[base:base + self.udlen]
            left -= n * self.udlen
            cur += n
        return bytes(out[:size])

    def detect(self):
        """按候选布局逐个试第 16 扇区，能读出 CD001 的就是它。"""
        for sector, udoff, udlen in CANDIDATES:
            self.sector, self.udoff, self.udlen = sector, udoff, udlen
            try:
                d = self.read_user(16, 1)
            except OSError:
                continue
            if len(d) > 6 and d[1:6] == b"CD001":
                return True
        return False


def _le32(b):
    return struct.unpack("<I", b)[0]


def parse_dir(img, lba, size):
    data = img.read_user(lba, (size + img.udlen - 1) // img.udlen)
    out, i = [], 0
    while i < len(data):
        length = data[i]
        if length < 33 or i + length > len(data):
            # 0 长度 = 本扇区剩余是填充；越界 = 记录跨扇区（ISO9660 不允许，直接跳下一扇区）
            i = (i // img.udlen + 1) * img.udlen
            continue
        rec = data[i:i + length]
        ex_lba, ex_size = _le32(rec[2:6]), _le32(rec[10:14])
        flags, nlen = rec[25], rec[32]
        name = rec[33:33 + nlen]
        if name not in (b"\x00", b"\x01"):
            try:
                nm = name.decode("ascii")
            except UnicodeDecodeError:
                nm = name.decode("latin-1")
            out.append((nm.split(";")[0], ex_lba, ex_size, flags))
        i += length
    return out


def root_entry(img):
    pvd = img.read_user(16, 1)
    root = pvd[156:156 + 34]
    return _le32(root[2:6]), _le32(root[10:14])


def walk(img, depth_max=3):
    stack = [("", *root_entry(img), 0)]
    seen = set()
    while stack:
        prefix, lba, size, depth = stack.pop()
        if (lba, size) in seen:
            continue
        seen.add((lba, size))
        for nm, ex_lba, ex_size, flags in parse_dir(img, lba, size):
            path = f"{prefix}/{nm}" if prefix else nm
            if flags & 2:
                print(f"DIR  {path}/")
                if depth + 1 < depth_max:
                    stack.append((path, ex_lba, ex_size, depth + 1))
            else:
                print(f"     {path}  {ex_size}")


def find_all(img, want):
    want = {w.lower() for w in want}
    stack = [("", *root_entry(img))]
    seen, found = set(), {}
    while stack:
        prefix, lba, size = stack.pop()
        if (lba, size) in seen:
            continue
        seen.add((lba, size))
        for nm, ex_lba, ex_size, flags in parse_dir(img, lba, size):
            path = f"{prefix}/{nm}" if prefix else nm
            if flags & 2:
                stack.append((path, ex_lba, ex_size))
            elif nm.lower() in want:
                found[path] = (ex_lba, ex_size)
    return found


def main(argv):
    if len(argv) < 3:
        print(__doc__)
        return 2
    img = RawImage(argv[2])
    if not img.detect():
        print(f"[!] {argv[2]} 不是可识别的 ISO9660 镜像（试过 2352/16、2352/24、2048/0）")
        return 1
    cmd = argv[1]
    if cmd == "list":
        depth = int(argv[3]) if len(argv) > 3 else 3
        walk(img, depth)
    elif cmd == "extract":
        outdir = argv[3]
        names = argv[4:]
        if not names:
            print("需要至少一个文件名")
            return 2
        found = find_all(img, names)
        if not found:
            print("[!] 没找到：" + ", ".join(names))
            return 1
        os.makedirs(outdir, exist_ok=True)
        for path, (lba, size) in sorted(found.items()):
            dst = os.path.join(outdir, os.path.basename(path))
            with open(dst, "wb") as fh:
                fh.write(img.read_file(lba, size))
            print(f"{path}  {size} 字节 -> {dst}")
    elif cmd == "cat":
        found = find_all(img, [argv[3]])
        if not found:
            print("[!] 没找到")
            return 1
        path, (lba, size) = sorted(found.items())[0]
        sys.stdout.buffer.write(img.read_file(lba, size))
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))