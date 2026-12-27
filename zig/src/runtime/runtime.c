/* zsc runtime: minimal C library implemented from scratch.
 *
 * Compiled by zsc itself into a COFF object and linked by zsc's own linker.
 * The only OS dependency is a handful of kernel32 imports (console output,
 * virtual memory, process exit) resolved through the PE import table.
 *
 * Supported: printf/sprintf/puts/putchar, <string.h> core, malloc family,
 * atoi/strtol/strtoul/abs, rand/srand (MSVC-compatible LCG), qsort, atexit,
 * exit, and the <math.h> functions the front end does not inline.
 */

/* ---------------- kernel32 imports ---------------- */

void *GetStdHandle(unsigned int n);
int WriteFile(void *h, const void *buf, unsigned int n, unsigned int *written, void *ov);
void ExitProcess(unsigned int code);
void *VirtualAlloc(void *addr, unsigned long long size, unsigned int typ, unsigned int prot);
int VirtualFree(void *addr, unsigned long long size, unsigned int typ);

/* ---------------- console output ---------------- */

/* The output buffer is allocated on first use instead of living in .data:
   4 KB of zeros used to be stored in *every* linked executable (results.md
   8.17).  One predictable branch per output byte buys 4 KB of file size. */
static char *obuf;
static int olen;
static void *hout;

#define OBUF_CAP 4096

static void os_flush(void) {
    unsigned int wrote;
    if (olen <= 0) return;
    if (hout == 0) hout = GetStdHandle(0xFFFFFFF5u); /* STD_OUTPUT_HANDLE = -11 */
    WriteFile(hout, obuf, (unsigned int)olen, &wrote, 0);
    olen = 0;
}

static void out_ch(int c) {
    if (obuf == 0) {
        obuf = VirtualAlloc(0, OBUF_CAP, 0x3000, 0x04); /* MEM_COMMIT|RESERVE, RW */
        if (obuf == 0) { /* cannot buffer: write the single byte through */
            unsigned int wrote;
            if (hout == 0) hout = GetStdHandle(0xFFFFFFF5u);
            WriteFile(hout, &c, 1, &wrote, 0); /* little endian: c's low byte */
            return;
        }
    }
    obuf[olen] = (char)c;
    olen += 1;
    if (c == 10 || olen >= OBUF_CAP) os_flush();
}

static void out_mem(const char *p, int n) {
    int i;
    for (i = 0; i < n; i++) out_ch(p[i]);
}

/* ---------------- writer ---------------- */

struct W {
    char *dst;
    unsigned long long cap;
    unsigned long long len;
};

static void w_ch(struct W *w, int c) {
    if (w->dst != 0) {
        if (w->len + 1 < w->cap) w->dst[w->len] = (char)c;
    } else {
        out_ch(c);
    }
    w->len += 1;
}

static void w_str(struct W *w, const char *s) {
    if (s == 0) s = "(null)";
    while (*s != 0) {
        w_ch(w, (int)(unsigned char)*s);
        s = s + 1;
    }
}

static void w_rep(struct W *w, int c, int n) {
    int i;
    for (i = 0; i < n; i++) w_ch(w, c);
}

/* ---------------- string / memory ---------------- */

unsigned long long strlen(const char *s) {
    unsigned long long n = 0;
    while (s[n] != 0) n = n + 1;
    return n;
}

int strcmp(const char *a, const char *b) {
    while (*a != 0 && *a == *b) {
        a = a + 1;
        b = b + 1;
    }
    return (int)(unsigned char)*a - (int)(unsigned char)*b;
}

int strncmp(const char *a, const char *b, unsigned long long n) {
    unsigned long long i = 0;
    while (i < n) {
        if (a[i] != b[i]) return (int)(unsigned char)a[i] - (int)(unsigned char)b[i];
        if (a[i] == 0) return 0;
        i = i + 1;
    }
    return 0;
}

char *strcpy(char *d, const char *s) {
    char *r = d;
    while (*s != 0) {
        *d = *s;
        d = d + 1;
        s = s + 1;
    }
    *d = 0;
    return r;
}

char *strncpy(char *d, const char *s, unsigned long long n) {
    char *r = d;
    unsigned long long i = 0;
    while (i < n && s[i] != 0) {
        d[i] = s[i];
        i = i + 1;
    }
    while (i < n) {
        d[i] = 0;
        i = i + 1;
    }
    return r;
}

char *strcat(char *d, const char *s) {
    char *r = d;
    while (*d != 0) d = d + 1;
    while (*s != 0) {
        *d = *s;
        d = d + 1;
        s = s + 1;
    }
    *d = 0;
    return r;
}

char *strncat(char *d, const char *s, unsigned long long n) {
    char *r = d;
    unsigned long long i = 0;
    while (*d != 0) d = d + 1;
    while (i < n && s[i] != 0) {
        d[i] = s[i];
        i = i + 1;
    }
    d[i] = 0;
    return r;
}

char *strchr(const char *s, int c) {
    while (*s != 0) {
        if ((int)(unsigned char)*s == (c & 255)) return (char *)s;
        s = s + 1;
    }
    if ((c & 255) == 0) return (char *)s;
    return 0;
}

char *strrchr(const char *s, int c) {
    const char *last = 0;
    while (*s != 0) {
        if ((int)(unsigned char)*s == (c & 255)) last = s;
        s = s + 1;
    }
    if ((c & 255) == 0) return (char *)s;
    return (char *)last;
}

char *strstr(const char *h, const char *n) {
    unsigned long long nl;
    if (*n == 0) return (char *)h;
    nl = strlen(n);
    while (*h != 0) {
        if (strncmp(h, n, nl) == 0) return (char *)h;
        h = h + 1;
    }
    return 0;
}

unsigned long long strspn(const char *s, const char *set) {
    unsigned long long n = 0;
    while (s[n] != 0) {
        if (strchr(set, s[n]) == 0) break;
        n = n + 1;
    }
    return n;
}

unsigned long long strcspn(const char *s, const char *set) {
    unsigned long long n = 0;
    while (s[n] != 0) {
        if (strchr(set, s[n]) != 0) break;
        n = n + 1;
    }
    return n;
}

char *strpbrk(const char *s, const char *set) {
    while (*s != 0) {
        if (strchr(set, *s) != 0) return (char *)s;
        s = s + 1;
    }
    return 0;
}

void *memchr(const void *p, int c, unsigned long long n) {
    const char *s = (const char *)p;
    unsigned long long i = 0;
    while (i < n) {
        if ((int)(unsigned char)s[i] == (c & 255)) return (void *)(s + i);
        i = i + 1;
    }
    return 0;
}

void *memcpy(void *d, const void *s, unsigned long long n) {
    char *dd = (char *)d;
    const char *ss = (const char *)s;
    unsigned long long i = 0;
    while (i < n) {
        dd[i] = ss[i];
        i = i + 1;
    }
    return d;
}

void *memmove(void *d, const void *s, unsigned long long n) {
    char *dd = (char *)d;
    const char *ss = (const char *)s;
    unsigned long long i;
    if (dd == ss || n == 0) return d;
    if (dd < ss) {
        i = 0;
        while (i < n) {
            dd[i] = ss[i];
            i = i + 1;
        }
    } else {
        i = n;
        while (i > 0) {
            i = i - 1;
            dd[i] = ss[i];
        }
    }
    return d;
}

void *memset(void *d, int c, unsigned long long n) {
    char *dd = (char *)d;
    unsigned long long i = 0;
    while (i < n) {
        dd[i] = (char)c;
        i = i + 1;
    }
    return d;
}

int memcmp(const void *a, const void *b, unsigned long long n) {
    const char *x = (const char *)a;
    const char *y = (const char *)b;
    unsigned long long i = 0;
    while (i < n) {
        if (x[i] != y[i]) return (int)(unsigned char)x[i] - (int)(unsigned char)y[i];
        i = i + 1;
    }
    return 0;
}

static char *strtok_save;

char *strtok(char *s, const char *delim) {
    char *p;
    char *start;
    if (s != 0) strtok_save = s;
    p = strtok_save;
    if (p == 0) return 0;
    while (*p != 0 && strchr(delim, *p) != 0) p = p + 1;
    if (*p == 0) {
        strtok_save = p;
        return 0;
    }
    start = p;
    while (*p != 0 && strchr(delim, *p) == 0) p = p + 1;
    if (*p != 0) {
        *p = 0;
        p = p + 1;
    }
    strtok_save = p;
    return start;
}

/* ---------------- heap ---------------- */

static char *heap_ptr;
static unsigned long long heap_left;

void *malloc(unsigned long long n) {
    char *p;
    unsigned long long sz = n + 16;
    unsigned long long chunk;
    sz = (sz + 15) & ~((unsigned long long)15);
    if (sz > heap_left) {
        chunk = 1 << 20;
        while (chunk < sz) chunk = chunk * 2;
        heap_ptr = (char *)VirtualAlloc(0, chunk, 0x3000, 0x04);
        if (heap_ptr == 0) return 0;
        heap_left = chunk;
    }
    p = heap_ptr;
    *((unsigned long long *)p) = n;
    heap_ptr = heap_ptr + sz;
    heap_left = heap_left - sz;
    return (void *)(p + 16);
}

void free(void *p) {
    (void)p;
}

void *calloc(unsigned long long n, unsigned long long sz) {
    unsigned long long total = n * sz;
    void *p = malloc(total);
    if (p != 0) memset(p, 0, total);
    return p;
}

void *realloc(void *p, unsigned long long n) {
    void *np;
    unsigned long long old;
    if (p == 0) return malloc(n);
    if (n == 0) {
        free(p);
        return 0;
    }
    old = *((unsigned long long *)((char *)p - 16));
    np = malloc(n);
    if (np == 0) return 0;
    if (old > n) old = n;
    memcpy(np, p, old);
    return np;
}

/* ---------------- conversions ---------------- */

int atoi(const char *s) {
    int neg = 0;
    int v = 0;
    while (*s == ' ' || *s == '\t' || *s == '\n' || *s == '\r') s = s + 1;
    if (*s == '-') {
        neg = 1;
        s = s + 1;
    } else if (*s == '+') {
        s = s + 1;
    }
    while (*s >= '0' && *s <= '9') {
        v = v * 10 + (int)(*s - '0');
        s = s + 1;
    }
    if (neg) return -v;
    return v;
}

int abs(int v) {
    if (v < 0) return -v;
    return v;
}

long long llabs(long long v) {
    if (v < 0) return -v;
    return v;
}

long long strtoll(const char *s, char **end, int base) {
    long long v = 0;
    int neg = 0;
    int any = 0;
    int d;
    const char *p = s;
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p = p + 1;
    if (*p == '-') {
        neg = 1;
        p = p + 1;
    } else if (*p == '+') {
        p = p + 1;
    }
    if ((base == 0 || base == 16) && p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) {
        p = p + 2;
        base = 16;
    } else if (base == 0 && p[0] == '0') {
        base = 8;
    } else if (base == 0) {
        base = 10;
    }
    while (*p != 0) {
        if (*p >= '0' && *p <= '9') d = (int)(*p - '0');
        else if (*p >= 'a' && *p <= 'z') d = (int)(*p - 'a') + 10;
        else if (*p >= 'A' && *p <= 'Z') d = (int)(*p - 'A') + 10;
        else break;
        if (d >= base) break;
        v = v * base + d;
        any = 1;
        p = p + 1;
    }
    if (end != 0) {
        if (any) *end = (char *)p;
        else *end = (char *)s;
    }
    if (neg) return -v;
    return v;
}

long long strtol(const char *s, char **end, int base) {
    return strtoll(s, end, base);
}

unsigned long long strtoull(const char *s, char **end, int base) {
    unsigned long long v = 0;
    int any = 0;
    int d;
    const char *p = s;
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p = p + 1;
    if (*p == '+') p = p + 1;
    if ((base == 0 || base == 16) && p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) {
        p = p + 2;
        base = 16;
    } else if (base == 0 && p[0] == '0') {
        base = 8;
    } else if (base == 0) {
        base = 10;
    }
    while (*p != 0) {
        if (*p >= '0' && *p <= '9') d = (int)(*p - '0');
        else if (*p >= 'a' && *p <= 'z') d = (int)(*p - 'a') + 10;
        else if (*p >= 'A' && *p <= 'Z') d = (int)(*p - 'A') + 10;
        else break;
        if (d >= base) break;
        v = v * (unsigned long long)base + (unsigned long long)d;
        any = 1;
        p = p + 1;
    }
    if (end != 0) {
        if (any) *end = (char *)p;
        else *end = (char *)s;
    }
    return v;
}

unsigned long long strtoul(const char *s, char **end, int base) {
    return strtoull(s, end, base);
}

/* ---------------- rand / exit / atexit ---------------- */

static unsigned int rand_state = 1;

void srand(unsigned int s) {
    rand_state = s;
}

int rand(void) {
    rand_state = rand_state * 214013u + 2531011u;
    return (int)((rand_state >> 16) & 0x7fff);
}

/* Handlers live on the heap rather than in a fixed 32-pointer BSS array: that
   array is 256 zero bytes every image pays for inside `.data`, which is enough
   to push a small program's data past a 512-byte file-alignment block (hello
   world 4096 -> 3584 B).  A list also drops the old 32-handler cap, and
   prepending gives the LIFO order exit() wants. */
struct exit_rec {
    void (*fn)(void);
    struct exit_rec *next;
};
static struct exit_rec *exit_head;

int atexit(void (*fn)(void)) {
    struct exit_rec *r = (struct exit_rec *)malloc(16);
    if (r == 0) return -1;
    r->fn = fn;
    r->next = exit_head;
    exit_head = r;
    return 0;
}

void exit(int code) {
    struct exit_rec *r = exit_head;
    while (r != 0) {
        if (r->fn != 0) r->fn();
        r = r->next;
    }
    os_flush();
    ExitProcess((unsigned int)code);
}

void abort(void) {
    exit(3);
}

/* ---------------- qsort ---------------- */

void qsort(void *base, unsigned long long n, unsigned long long width, int (*cmp)(const void *, const void *)) {
    char *a = (char *)base;
    unsigned long long gap;
    unsigned long long i;
    char tmp[256];
    char *tmpbuf = tmp;
    int heap_tmp = 0;
    if (n < 2 || width == 0) return;
    if (width > 256) {
        tmpbuf = (char *)malloc(width);
        if (tmpbuf == 0) return;
        heap_tmp = 1;
    }
    gap = n / 2;
    while (gap > 0) {
        i = gap;
        while (i < n) {
            memcpy(tmpbuf, a + i * width, width);
            {
                unsigned long long j = i;
                while (j >= gap && cmp(a + (j - gap) * width, tmpbuf) > 0) {
                    memcpy(a + j * width, a + (j - gap) * width, width);
                    j = j - gap;
                }
                memcpy(a + j * width, tmpbuf, width);
            }
            i = i + 1;
        }
        gap = gap / 2;
    }
    if (heap_tmp) free(tmpbuf);
}

/* ---------------- float formatting ---------------- */

static double dabs(double x) {
    if (x < 0) return -x;
    return x;
}

/* The float formatter is reached through this pointer, not by a direct call, so
   the linker can drop it -- and everything only it pulls in (about 10 KB) --
   when no format string in the program uses a float conversion.  See
   pe.zig:scanNeedsFloat().  0 means "not linked"; the caller then prints a
   loud "<float?>" instead of silently formatting garbage. */
void zsc_ffmt_impl(struct W *w, double x, int prec, int width, int flags, int conv);
/* Stand-in installed by the linker when no format string needs floats: it must
   stay tiny, and it must be *visible by name* so pe.zig can retarget the
   pointer's relocation at it (results.md 8.17). */
void zsc_ffmt_none(struct W *w, double x, int prec, int width, int flags, int conv) {
    if (width > 0 && (flags & 1) == 0) w_rep(w, ' ', width - 8);
    w_str(w, "<float?>");
}
static void (*ffmt)(struct W *w, double x, int prec, int width, int flags, int conv) = zsc_ffmt_impl;

/* write unsigned integer with base/width/flags */
static void fmt_uint(struct W *w, unsigned long long v, int neg, int base, int upper, int width, int prec, int flags) {
    char dig[32];
    char tmp[80];
    int nd = 0;
    int n = 0;
    int zeros;
    int i;
    int has_prec;
    const char *chars;
    if (upper) chars = "0123456789ABCDEF";
    else chars = "0123456789abcdef";
    has_prec = prec >= 0;
    if (prec < 0) prec = 1;
    if (v == 0 && prec == 0) {
        nd = 0;
    } else {
        while (v != 0) {
            dig[nd] = chars[(int)(v % (unsigned long long)base)];
            nd = nd + 1;
            v = v / (unsigned long long)base;
        }
    }
    while (nd < prec) {
        dig[nd] = '0';
        nd = nd + 1;
    }
    /* prefix */
    if (neg) {
        tmp[n] = '-';
        n = n + 1;
    } else if ((flags & 2) != 0) {
        tmp[n] = '+';
        n = n + 1;
    } else if ((flags & 4) != 0) {
        tmp[n] = ' ';
        n = n + 1;
    }
    if ((flags & 16) != 0 && base == 16 && !(nd == 0 && v == 0)) {
        tmp[n] = '0';
        tmp[n + 1] = upper ? 'X' : 'x';
        n = n + 2;
    }
    zeros = 0;
    if ((flags & 8) != 0 && (flags & 1) == 0 && !has_prec) {
        if (width > n + nd) zeros = width - n - nd;
    }
    if ((flags & 1) == 0 && zeros == 0 && width > n + nd) {
        w_rep(w, ' ', width - n - nd);
    }
    for (i = 0; i < n; i++) w_ch(w, tmp[i]);
    w_rep(w, '0', zeros);
    i = nd;
    while (i > 0) {
        i = i - 1;
        w_ch(w, dig[i]);
    }
    if ((flags & 1) != 0 && width > n + nd + zeros) w_rep(w, ' ', width - n - nd - zeros);
}

/* unsigned 64-bit to decimal string, returns length */
static int u64_str(unsigned long long v, char *out) {
    char dig[24];
    int nd = 0;
    int i;
    if (v == 0) {
        out[0] = '0';
        return 1;
    }
    while (v != 0) {
        dig[nd] = (char)('0' + (int)(v % 10));
        nd = nd + 1;
        v = v / 10;
    }
    for (i = 0; i < nd; i++) out[i] = dig[nd - 1 - i];
    return nd;
}

/* Exact decimal expansion of an integral double >= 2^64.
   The value is m * 2^e2 with m < 2^53 and e2 > 0, so it is an integer: build it
   in base-1e9 limbs and print. Needed because (unsigned long long)x would
   overflow, and clamping to 1.8e19 printed 18000000000000000000 for 2^64. */
static int fmt_big_fixed(double x, int prec, char *buf) {
    union {
        double d;
        unsigned long long u;
    } v;
    unsigned int lim[40];
    int nl = 3;
    int i;
    int e2;
    int n = 0;
    unsigned long long m;
    v.d = x;
    e2 = (int)((v.u >> 52) & 0x7ff);
    m = v.u & 0xfffffffffffffULL;
    if (e2 == 0) {
        e2 = 1 - 1075;
    } else {
        m = m | (1ULL << 52);
        e2 = e2 - 1075;
    }
    /* m < 2^53 -> three base-1e9 limbs are enough to start with */
    lim[0] = (unsigned int)(m % 1000000000ULL);
    lim[1] = (unsigned int)((m / 1000000000ULL) % 1000000000ULL);
    lim[2] = (unsigned int)(m / 1000000000000000000ULL);
    while (e2 > 0) {
        unsigned long long carry = 0;
        i = 0;
        while (i < nl) {
            unsigned long long t = (unsigned long long)lim[i] * 2ULL + carry;
            lim[i] = (unsigned int)(t % 1000000000ULL);
            carry = t / 1000000000ULL;
            i = i + 1;
        }
        if (carry != 0 && nl < 40) {
            lim[nl] = (unsigned int)carry;
            nl = nl + 1;
        }
        e2 = e2 - 1;
    }
    while (nl > 1 && lim[nl - 1] == 0) nl = nl - 1;
    n = u64_str((unsigned long long)lim[nl - 1], buf);
    i = nl - 2;
    while (i >= 0) {
        unsigned int d = lim[i];
        int k = 8;
        buf[n + 9] = 0;
        while (k >= 0) {
            buf[n + k] = (char)('0' + (int)(d % 10));
            d = d / 10;
            k = k - 1;
        }
        n = n + 9;
        i = i - 1;
    }
    if (prec > 0) {
        buf[n] = '.';
        n = n + 1;
        for (i = 0; i < prec; i++) {
            buf[n] = '0';
            n = n + 1;
        }
    }
    buf[n] = 0;
    return n;
}

/* format |x| in fixed notation into buf (no sign), returns length */
static int fmt_fixed(double x, int prec, char *buf) {
    unsigned long long ip;
    double frac;
    char fd[24];
    int n = 0;
    int i;
    int carry;
    if (prec < 0) prec = 6;
    if (prec > 17) prec = 17;
    if (x < 0) x = -x;
    if (x >= 18446744073709551616.0) return fmt_big_fixed(x, prec, buf);
    ip = (unsigned long long)x;
    frac = x - (double)ip;
    for (i = 0; i < prec; i++) {
        int d;
        frac = frac * 10.0;
        d = (int)frac;
        if (d < 0) d = 0;
        if (d > 9) d = 9;
        fd[i] = (char)('0' + d);
        frac = frac - (double)d;
    }
    carry = 0;
    if (frac > 0.5) {
        carry = 1;
    } else if (frac == 0.5) {
        /* ties to even: 0.125 -> 0.12, 3.5 -> 4 */
        if (prec > 0) {
            if (fd[prec - 1] != '0' && fd[prec - 1] != '2' && fd[prec - 1] != '4' &&
                fd[prec - 1] != '6' && fd[prec - 1] != '8')
            {
                carry = 1;
            }
        } else if (ip % 2 != 0) {
            carry = 1;
        }
    }
    if (carry) {
        if (prec > 0) {
            i = prec - 1;
            while (i >= 0) {
                if (fd[i] != '9') {
                    fd[i] = (char)(fd[i] + 1);
                    carry = 0;
                    break;
                }
                fd[i] = '0';
                i = i - 1;
            }
        }
        if (carry) {
            ip = ip + 1;
            for (i = 0; i < prec; i++) fd[i] = '0';
        }
    }
    n = u64_str(ip, buf);
    if (prec > 0) {
        buf[n] = '.';
        n = n + 1;
        for (i = 0; i < prec; i++) {
            buf[n] = fd[i];
            n = n + 1;
        }
    }
    buf[n] = 0;
    return n;
}

/* format |x| in scientific notation: d.dddde±XX */
static int fmt_sci(double x, int prec, char *buf, int upper) {
    int exp = 0;
    char mbuf[40];
    int mn;
    int n = 0;
    int i;
    char esign;
    char edig[8];
    int ne = 0;
    if (x < 0) x = -x;
    if (prec < 0) prec = 6;
    if (prec > 17) prec = 17;
    if (x == 0.0) {
        exp = 0;
    } else {
        while (x >= 10.0) {
            x = x / 10.0;
            exp = exp + 1;
        }
        while (x < 1.0) {
            x = x * 10.0;
            exp = exp - 1;
        }
    }
    mn = fmt_fixed(x, prec, mbuf);
    /* fmt_fixed writes "d.ddd"; keep the digits only so the mantissa can be
       rebuilt with the decimal point in the right place. */
    {
        int di;
        int dn = 0;
        for (di = 0; di < mn; di++) {
            if (mbuf[di] != '.') {
                mbuf[dn] = mbuf[di];
                dn = dn + 1;
            }
        }
        mn = dn;
        mbuf[mn] = 0;
    }
    /* rounding may produce 10.000 -> renormalize to 1.000e(+1) */
    if (mn > 1 && mbuf[0] == '1' && mbuf[1] == '0') {
        exp = exp + 1;
        mn = 1;
        for (i = 0; i < prec; i++) {
            mbuf[1 + i] = '0';
            mn = mn + 1;
        }
        mbuf[mn] = 0;
    }
    buf[n] = mbuf[0];
    n = n + 1;
    if (prec > 0) {
        buf[n] = '.';
        n = n + 1;
        for (i = 0; i < prec; i++) {
            char c = '0';
            if (1 + i < mn) c = mbuf[1 + i];
            buf[n] = c;
            n = n + 1;
        }
    }
    buf[n] = upper ? 'E' : 'e';
    n = n + 1;
    if (exp < 0) {
        esign = '-';
        exp = -exp;
    } else {
        esign = '+';
    }
    buf[n] = esign;
    n = n + 1;
    if (exp == 0) {
        edig[ne] = '0';
        ne = ne + 1;
    } else {
        while (exp > 0) {
            edig[ne] = (char)('0' + (exp % 10));
            ne = ne + 1;
            exp = exp / 10;
        }
    }
    while (ne < 2) {
        edig[ne] = '0';
        ne = ne + 1;
    }
    i = ne;
    while (i > 0) {
        i = i - 1;
        buf[n] = edig[i];
        n = n + 1;
    }
    buf[n] = 0;
    return n;
}

static int strip_zeros(char *s) {
    int n = 0;
    int last = -1;
    int i;
    while (s[n] != 0) {
        if (s[n] == '.') last = n;
        n = n + 1;
    }
    if (last < 0) return n;
    i = n;
    while (i > last + 1 && s[i - 1] == '0') i = i - 1;
    if (i == last + 1) i = last;
    s[i] = 0;
    return i;
}

void zsc_ffmt_impl(struct W *w, double x, int prec, int width, int flags, int conv) {
    char buf[512];
    char body[512];
    int n = 0;
    int neg = 0;
    int blen;
    int i;
    int upper = conv == 'E' || conv == 'G' || conv == 'F';
    int ch = conv;
    if (ch >= 'A' && ch <= 'Z') ch = ch + 32;
    if (x != x) {
        w_str(w, upper ? "NAN" : "nan");
        return;
    }
    if (x < 0) {
        neg = 1;
        x = -x;
    } else if (x == 0.0 && 1.0 / x < 0.0) {
        /* negative zero keeps its sign, like glibc's "-0" */
        neg = 1;
    }
    if (prec < 0) prec = 6;
    if (ch == 'f') {
        blen = fmt_fixed(x, prec, body);
    } else if (ch == 'e') {
        blen = fmt_sci(x, prec, body, upper);
    } else {
        /* %g: choose style, then strip trailing zeros */
        int exp = 0;
        double m = x;
        int p = prec;
        if (p == 0) p = 1;
        if (x != 0.0) {
            while (m >= 10.0) {
                m = m / 10.0;
                exp = exp + 1;
            }
            while (m < 1.0) {
                m = m * 10.0;
                exp = exp - 1;
            }
        }
        if (exp < -4 || exp >= p) {
            blen = fmt_sci(x, p - 1, body, upper);
        } else {
            blen = fmt_fixed(x, p - 1 - exp, body);
        }
        if ((flags & 16) == 0) blen = strip_zeros(body);
    }
    if (neg) {
        buf[n] = '-';
        n = n + 1;
    } else if ((flags & 2) != 0) {
        buf[n] = '+';
        n = n + 1;
    } else if ((flags & 4) != 0) {
        buf[n] = ' ';
        n = n + 1;
    }
    for (i = 0; i < blen; i++) {
        buf[n] = body[i];
        n = n + 1;
    }
    buf[n] = 0;
    if ((flags & 1) == 0) {
        if ((flags & 8) != 0 && width > n) {
            int pad = width - n;
            int k;
            for (k = 0; k < n; k++) {
                if (buf[k] == '-' || buf[k] == '+' || buf[k] == ' ') w_ch(w, buf[k]);
            }
            i = (buf[0] == '-' || buf[0] == '+' || buf[0] == ' ') ? 1 : 0;
            w_rep(w, '0', pad);
            while (i < n) {
                w_ch(w, buf[i]);
                i = i + 1;
            }
            return;
        }
        w_rep(w, ' ', width - n);
    } else {
        w_rep(w, ' ', 0);
    }
    w_str(w, buf);
    if ((flags & 1) != 0 && width > n) w_rep(w, ' ', width - n);
}

/* ---------------- printf core ---------------- */

/* Full formatter: flags, field width, precision and length modifiers.
   Costs 4.1 KB of code plus the 2.0 KB `fmt_uint` padding machinery, so the
   linker replaces the `fmt_core` slot with `fmt_run_simple` whenever no call
   site in the program needs any of that (see `need_full_fmt` in pe.zig). */
static void fmt_run_full(struct W *w, const char *f, va_list ap) {
    while (*f != 0) {
        int flags = 0;
        int width = 0;
        int prec = -1;
        int lng = 0;
        int c;
        if (*f != '%') {
            w_ch(w, (int)(unsigned char)*f);
            f = f + 1;
            continue;
        }
        f = f + 1;
        while (*f == '-' || *f == '+' || *f == ' ' || *f == '#' || *f == '0') {
            if (*f == '-') flags = flags | 1;
            else if (*f == '+') flags = flags | 2;
            else if (*f == ' ') flags = flags | 4;
            else if (*f == '0') flags = flags | 8;
            else flags = flags | 16;
            f = f + 1;
        }
        if (*f == '*') {
            width = va_arg(ap, int);
            if (width < 0) {
                flags = flags | 1;
                width = -width;
            }
            f = f + 1;
        } else {
            while (*f >= '0' && *f <= '9') {
                width = width * 10 + (int)(*f - '0');
                f = f + 1;
            }
        }
        if (*f == '.') {
            f = f + 1;
            prec = 0;
            if (*f == '*') {
                prec = va_arg(ap, int);
                f = f + 1;
            } else {
                while (*f >= '0' && *f <= '9') {
                    prec = prec * 10 + (int)(*f - '0');
                    f = f + 1;
                }
            }
        }
        lng = 0;
        while (*f == 'l' || *f == 'h' || *f == 'z' || *f == 'j' || *f == 't' || *f == 'L') {
            if (*f == 'l') {
                lng = lng + 1;
            } else if (*f == 'z' || *f == 'j' || *f == 't') {
                /* size_t / intmax_t / ptrdiff_t are 64-bit here */
                lng = 2;
            }
            f = f + 1;
        }
        /* LLP64: plain `l` is still a 32-bit long; `ll`/`z`/`j`/`t` are 64-bit */
        if (lng == 1) lng = 0;
        c = *f;
        if (c == 0) break;
        f = f + 1;
        if (c == '%') {
            w_ch(w, '%');
        } else if (c == 'd' || c == 'i') {
            long long v;
            int neg;
            if (lng > 0) v = va_arg(ap, long long);
            else v = (long long)va_arg(ap, int);
            neg = 0;
            if (v < 0) {
                neg = 1;
                v = -v;
            }
            fmt_uint(w, (unsigned long long)v, neg, 10, 0, width, prec, flags);
        } else if (c == 'u' || c == 'x' || c == 'X' || c == 'o') {
            unsigned long long v;
            int base = 10;
            if (lng > 0) v = va_arg(ap, unsigned long long);
            else v = (unsigned long long)va_arg(ap, unsigned int);
            if (c == 'x' || c == 'X') base = 16;
            else if (c == 'o') base = 8;
            fmt_uint(w, v, 0, base, c == 'X', width, prec, flags);
        } else if (c == 'p') {
            unsigned long long v = (unsigned long long)va_arg(ap, void *);
            flags = flags | 16;
            fmt_uint(w, v, 0, 16, 0, width, prec < 0 ? 1 : prec, flags);
        } else if (c == 'c') {
            int ch2 = va_arg(ap, int);
            if ((flags & 1) == 0 && width > 1) w_rep(w, ' ', width - 1);
            w_ch(w, ch2 & 255);
            if ((flags & 1) != 0 && width > 1) w_rep(w, ' ', width - 1);
        } else if (c == 's') {
            const char *s = va_arg(ap, const char *);
            int len = 0;
            int i;
            if (s == 0) s = "(null)";
            while (s[len] != 0) len = len + 1;
            if (prec >= 0 && prec < len) len = prec;
            if ((flags & 1) == 0 && width > len) w_rep(w, ' ', width - len);
            for (i = 0; i < len; i++) w_ch(w, (int)(unsigned char)s[i]);
            if ((flags & 1) != 0 && width > len) w_rep(w, ' ', width - len);
        } else if (c == 'f' || c == 'e' || c == 'g' || c == 'E' || c == 'G' || c == 'F') {
            double v = va_arg(ap, double);
            ffmt(w, v, prec, width, flags, c);
        } else {
            w_ch(w, '%');
            w_ch(w, c);
        }
    }
}

/* Reduced formatter: unadorned `%d %i %u %x %X %s %c %%` only - no flags, no
   field width, no precision, no length modifier.  Over that subset it prints
   exactly what `fmt_run_full` prints, including `(null)` for a null `%s` and
   a trailing lone `%`, which both paths drop. */
static void fmt_uint_simple(struct W *w, unsigned long long v, int neg, int base, int upper) {
    char dig[32];
    int nd = 0;
    int i;
    const char *chars;
    if (upper) chars = "0123456789ABCDEF";
    else chars = "0123456789abcdef";
    if (v == 0) {
        dig[0] = '0';
        nd = 1;
    } else {
        while (v != 0) {
            dig[nd] = chars[(int)(v % (unsigned long long)base)];
            nd = nd + 1;
            v = v / (unsigned long long)base;
        }
    }
    if (neg) w_ch(w, '-');
    i = nd;
    while (i > 0) {
        i = i - 1;
        w_ch(w, dig[i]);
    }
}

static void fmt_run_simple(struct W *w, const char *f, va_list ap) {
    while (*f != 0) {
        int c;
        if (*f != '%') {
            w_ch(w, (int)(unsigned char)*f);
            f = f + 1;
            continue;
        }
        f = f + 1;
        c = *f;
        if (c == 0) break;
        f = f + 1;
        if (c == '%') {
            w_ch(w, '%');
        } else if (c == 'd' || c == 'i') {
            long long v = (long long)va_arg(ap, int);
            int neg = 0;
            if (v < 0) {
                neg = 1;
                v = -v;
            }
            fmt_uint_simple(w, (unsigned long long)v, neg, 10, 0);
        } else if (c == 'u') {
            fmt_uint_simple(w, (unsigned long long)va_arg(ap, unsigned int), 0, 10, 0);
        } else if (c == 'x' || c == 'X') {
            fmt_uint_simple(w, (unsigned long long)va_arg(ap, unsigned int), 0, 16, c == 'X');
        } else if (c == 's') {
            const char *s = va_arg(ap, const char *);
            if (s == 0) s = "(null)";
            while (*s != 0) {
                w_ch(w, (int)(unsigned char)*s);
                s = s + 1;
            }
        } else if (c == 'c') {
            w_ch(w, va_arg(ap, int) & 255);
        } else {
            w_ch(w, '%');
            w_ch(w, c);
        }
    }
}

/* Two printf cores.  The back end picks one for the whole program: when every
   format literal in it stays inside `fmt_run_simple`'s subset, calls go to
   `zsc_printf_simple`/`zsc_sprintf_simple` and the full parser plus `fmt_uint`
   (6.2 KB) never enter the image.  printf("%d\n", 42): 10 240 -> 6 144. */
int printf(const char *fmt, ...) {
    va_list ap;
    struct W w;
    va_start(ap, fmt);
    w.dst = 0;
    w.cap = 0;
    w.len = 0;
    fmt_run_full(&w, fmt, ap);
    va_end(ap);
    return (int)w.len;
}

int sprintf(char *dst, const char *fmt, ...) {
    va_list ap;
    struct W w;
    va_start(ap, fmt);
    w.dst = dst;
    w.cap = 0x7FFFFFFF;
    w.len = 0;
    fmt_run_full(&w, fmt, ap);
    va_end(ap);
    dst[w.len] = 0;
    return (int)w.len;
}

int zsc_printf_simple(const char *fmt, ...) {
    va_list ap;
    struct W w;
    va_start(ap, fmt);
    w.dst = 0;
    w.cap = 0;
    w.len = 0;
    fmt_run_simple(&w, fmt, ap);
    va_end(ap);
    return (int)w.len;
}

int zsc_sprintf_simple(char *dst, const char *fmt, ...) {
    va_list ap;
    struct W w;
    va_start(ap, fmt);
    w.dst = dst;
    w.cap = 0x7FFFFFFF;
    w.len = 0;
    fmt_run_simple(&w, fmt, ap);
    va_end(ap);
    dst[w.len] = 0;
    return (int)w.len;
}

int puts(const char *s) {
    if (s == 0) s = "(null)";
    while (*s != 0) {
        out_ch((int)(unsigned char)*s);
        s = s + 1;
    }
    out_ch(10);
    return 0;
}

int putchar(int c) {
    out_ch(c & 255);
    return c & 255;
}

/* ---------------- math ---------------- */

#define ZPI 3.14159265358979323846

double fabs(double x) {
    if (x < 0) return -x;
    return x;
}

static double sin_kernel(double x) {
    double term = x;
    double sum = x;
    int k;
    for (k = 1; k < 30; k++) {
        term = -term * x * x / (double)((2 * k) * (2 * k + 1));
        sum = sum + term;
        if (term < 0.0 ? -term < 1e-18 : term < 1e-18) break;
    }
    return sum;
}

static double cos_kernel(double x) {
    double term = 1.0;
    double sum = 1.0;
    int k;
    for (k = 1; k < 30; k++) {
        term = -term * x * x / (double)((2 * k - 1) * (2 * k));
        sum = sum + term;
        if (term < 0.0 ? -term < 1e-18 : term < 1e-18) break;
    }
    return sum;
}

double sin(double x) {
    double twopi = 2.0 * ZPI;
    while (x > ZPI) x = x - twopi;
    while (x < -ZPI) x = x + twopi;
    if (x > ZPI / 2.0) x = ZPI - x;
    if (x < -ZPI / 2.0) x = -ZPI - x;
    return sin_kernel(x);
}

double cos(double x) {
    double twopi = 2.0 * ZPI;
    while (x > ZPI) x = x - twopi;
    while (x < -ZPI) x = x + twopi;
    if (x > ZPI / 2.0) x = ZPI - x;
    if (x < -ZPI / 2.0) x = -ZPI - x;
    return cos_kernel(x);
}

double tan(double x) {
    return sin(x) / cos(x);
}

double atan(double x) {
    int inv = 0;
    int neg = 0;
    double sum;
    double term;
    int k;
    if (x < 0) {
        neg = 1;
        x = -x;
    }
    if (x > 1.0) {
        inv = 1;
        x = 1.0 / x;
    }
    sum = 0.0;
    if (x > 0.4142135623730951) {
        /* atan(x) = pi/4 + atan((x-1)/(x+1)) */
        sum = ZPI / 4.0;
        x = (x - 1.0) / (x + 1.0);
    }
    term = x;
    sum = sum + x;
    k = 1;
    while (k < 40) {
        term = -term * x * x;
        sum = sum + term / (double)(2 * k + 1);
        k = k + 1;
        if (term < 1e-18 && -term < 1e-18) break;
    }
    if (inv) sum = ZPI / 2.0 - sum;
    if (neg) sum = -sum;
    return sum;
}

double atan2(double y, double x) {
    if (x > 0) return atan(y / x);
    if (x < 0) {
        if (y >= 0) return atan(y / x) + ZPI;
        return atan(y / x) - ZPI;
    }
    if (y > 0) return ZPI / 2.0;
    if (y < 0) return -ZPI / 2.0;
    return 0.0;
}

double asin(double x) {
    if (x >= 1.0) return ZPI / 2.0;
    if (x <= -1.0) return -ZPI / 2.0;
    return atan(x / sqrt(1.0 - x * x));
}

double acos(double x) {
    return ZPI / 2.0 - asin(x);
}

double exp(double x) {
    double k;
    double r;
    double term;
    double sum;
    int n;
    int i;
    if (x > 709.0) return 1e308 * 10.0;
    if (x < -745.0) return 0.0;
    n = (int)(x / 0.6931471805599453 + (x < 0 ? -0.5 : 0.5));
    r = x - (double)n * 0.6931471805599453;
    term = 1.0;
    sum = 1.0;
    for (i = 1; i < 24; i++) {
        term = term * r / (double)i;
        sum = sum + term;
    }
    k = 1.0;
    if (n > 0) {
        for (i = 0; i < n; i++) k = k * 2.0;
    } else {
        for (i = 0; i < -n; i++) k = k / 2.0;
    }
    return sum * k;
}

double log(double x) {
    int e = 0;
    double m;
    double z;
    double z2;
    double term;
    double sum;
    int k;
    if (x <= 0) return -1e308 * 10.0;
    m = x;
    while (m >= 2.0) {
        m = m / 2.0;
        e = e + 1;
    }
    while (m < 1.0) {
        m = m * 2.0;
        e = e - 1;
    }
    /* log(m) with m in [1,2): use atanh series on z=(m-1)/(m+1) */
    z = (m - 1.0) / (m + 1.0);
    z2 = z * z;
    term = z;
    sum = z;
    k = 1;
    while (k < 30) {
        term = term * z2;
        sum = sum + term / (double)(2 * k + 1);
        k = k + 1;
    }
    return 2.0 * sum + (double)e * 0.6931471805599453;
}

double log10(double x) {
    double r = log(x) / 2.302585092994046;
    /* snap to the nearest integer when we are within rounding noise, so that
       log10(100.0) is exactly 2 and not 1.9999999999999998 */
    {
        double n = (double)(long long)(r < 0 ? r - 0.5 : r + 0.5);
        if (r - n < 1e-12 && n - r < 1e-12) return n;
    }
    return r;
}

double pow(double x, double y) {
    double yi;
    int neg = 0;
    if (y == 0.0) return 1.0;
    if (x == 0.0) return 0.0;
    if (x < 0) {
        yi = (double)(long long)y;
        if (yi != y) return 0.0;
        if (((long long)y % 2) != 0) neg = 1;
        x = -x;
    }
    if (y == 2.0) {
        if (neg) return -(x * x);
        return x * x;
    }
    if (y == 0.5) {
        if (neg) return 0.0;
        return sqrt(x);
    }
    {
        double r = exp(y * log(x));
        if (neg) return -r;
        return r;
    }
}

double fmod(double x, double y) {
    double q;
    int neg = 0;
    if (y == 0.0) return 0.0;
    if (x < 0) { neg = 1; x = -x; }
    if (y < 0) y = -y;
    q = x / y;
    if (q < 9.0e18) {
        q = (double)(unsigned long long)q;
    }
    x = x - q * y;
    if (neg) x = -x;
    return x;
}
