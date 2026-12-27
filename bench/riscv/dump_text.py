import struct, sys
p = sys.argv[1]
raw = open(p,"rb").read()
phoff = struct.unpack_from("<I", raw, 28)[0]
phentsize, phnum = struct.unpack_from("<HH", raw, 42)
print("phnum", phnum)
for n in range(phnum):
    off = phoff + n*phentsize
    t, off_, va, pa, fs, ms, fl, al = struct.unpack_from("<8I", raw, off)
    print(f"ph{n}: type={t} off={off_:#x} va={va:#x} filesz={fs} memsz={ms} flags={fl}")
    if t == 1 and fl & 1:
        open(p+".text.bin","wb").write(raw[off_:off_+fs])
        print("text bytes", fs)
