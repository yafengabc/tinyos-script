/* Minimal C library for the rv32 test gate.
 *
 * The tests print with `printf`/`puts`/`putchar`, so the gate needs just enough
 * of a libc to make that work on the bare-metal emulator. Output goes through
 * `sys_write`, which `crt.s` implements with an `ecall` (the emulator turns it
 * into stdout bytes).
 *
 * `printf` is declared with a fixed tail of six integer arguments instead of
 * `...`: the backend has no varargs support yet, but the call convention puts
 * the first eight arguments in a0..a7, so a named parameter list picks the
 * varargs up from exactly the registers the caller filled.
 */

extern int sys_write(int fd, char *buf, int len);

static int outc(int c) {
    char b;
    b = (char)c;
    sys_write(1, &b, 1);
    return c;
}

static int outnum(unsigned v, int base) {
    char buf[36];
    int n;
    n = 0;
    if (v == 0) {
        return outc('0');
    }
    while (v != 0) {
        int d;
        d = v % (unsigned)base;
        buf[n] = (char)(d < 10 ? '0' + d : 'a' + d - 10);
        n = n + 1;
        v = v / (unsigned)base;
    }
    while (n > 0) {
        n = n - 1;
        outc(buf[n]);
    }
    return 0;
}

static int outstr(char *s) {
    if (s == 0) {
        s = "(null)";
    }
    while (*s != 0) {
        outc(*s);
        s = s + 1;
    }
    return 0;
}

int putchar(int c) {
    return outc(c);
}

int puts(char *s) {
    outstr(s);
    outc('\n');
    return 0;
}

int printf(char *fmt, int v0, int v1, int v2, int v3, int v4, int v5) {
    int vs[6];
    int vi;
    vi = 0;
    vs[0] = v0;
    vs[1] = v1;
    vs[2] = v2;
    vs[3] = v3;
    vs[4] = v4;
    vs[5] = v5;
    while (*fmt != 0) {
        int c;
        c = *fmt;
        fmt = fmt + 1;
        if (c != '%') {
            outc(c);
            continue;
        }
        c = *fmt;
        fmt = fmt + 1;
        if (c == 'd' || c == 'i') {
            int x;
            x = vs[vi];
            vi = vi + 1;
            if (x < 0) {
                outc('-');
                outnum((unsigned)(0 - x), 10);
            } else {
                outnum((unsigned)x, 10);
            }
        } else if (c == 'u') {
            outnum((unsigned)vs[vi], 10);
            vi = vi + 1;
        } else if (c == 'x' || c == 'X') {
            outnum((unsigned)vs[vi], 16);
            vi = vi + 1;
        } else if (c == 'c') {
            outc(vs[vi]);
            vi = vi + 1;
        } else if (c == 's') {
            outstr((char *)vs[vi]);
            vi = vi + 1;
        } else if (c == '%') {
            outc('%');
        } else if (c == 0) {
            break;
        } else {
            outc('%');
            outc(c);
        }
    }
    return 0;
}

unsigned strlen(char *s) {
    unsigned n;
    n = 0;
    while (s[n] != 0) {
        n = n + 1;
    }
    return n;
}
