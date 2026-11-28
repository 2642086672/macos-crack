import struct, base64, os
SERIAL = "FVFCD12BL411"
email  = b"crack@localhost"
lid    = b"PWRPACK-CRACK-1"
serial = SERIAL.encode()

def make(sig):
    return (struct.pack('<H', len(email)) + email +
            struct.pack('<H', len(lid)) + lid +
            bytes([1]) + bytes([1]) +
            struct.pack('<H', len(serial)) + serial + sig)

found = None
for n in range(16, 80):
    for seed in range(256):
        sig = bytes(((seed + i * 7) % 256) for i in range(n))
        b = make(sig)
        if len(b) % 3:            # 保证无 '=' 填充
            continue
        s = base64.b64encode(b).decode()
        if any(c in s for c in '+/='):
            continue
        found = (n, seed, b, s)
        break
    if found: break

assert found, "未找到合适参数"
n, seed, blob, b64 = found
print(f"blob={len(blob)}B sig={n}B seed={seed} b64={len(b64)} 字符（无 +=/）")
text = ("---- BEGIN ALFRED LICENSE ----\n" + b64 +
        "\n---- END ALFRED LICENSE ----\n")
path = os.path.expanduser(f"~/Library/Application Support/Alfred/powerpack6.{SERIAL}.dat")
import subprocess
subprocess.run(["chflags", "nouchg", path], capture_output=True)
open(path, "w").write(text)
print("写入:", path)
print(text)
