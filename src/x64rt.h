/* x64rt.h: runtime for the rcc x64 (RIR -> C -> PE) backend.
 *
 * The generated program is a plain C translation of the RIR image: one
 * function per RIR function, one label per instruction.  This header is the
 * part that was a hand-written assembly helper in rv32.inc: heap, string
 * arena, collector, panic state and printing.  Keeping it in C is the point
 * of the backend - a source-level debugger stops in rt_gc_collect on the
 * exact block that is being swept, and ASAN/UBSAN can see the arena.
 *
 * Semantics follow src/rvm.c (the golden model).  The one structural change
 * is the root set: the interpreter scans its fixed Frame array, while
 * compiled code links one RtRoots node per active C frame.  Both are
 * conservative over the same values.
 */
#ifndef X64RT_H
#define X64RT_H

#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define RT_NREG   16
#define RT_NSPILL 48
#define RT_GMAX   2048
#define RT_AMAX   2048
#define RT_VERBOSE 1

/* Native numbers must match rvm.c. */
enum {
    RT_NAT_GPIO_COUNT, RT_NAT_GPIO_MODE, RT_NAT_GPIO_WRITE, RT_NAT_GPIO_READ,
    RT_NAT_ADC_COUNT, RT_NAT_ADC_READ, RT_NAT_PWM_COUNT, RT_NAT_PWM_SET,
    RT_NAT_PWM_OFF, RT_NAT_SLEEP, RT_NAT_UPTIME, RT_NAT_RUN,
    RT_NAT_OPEN, RT_NAT_CREATE, RT_NAT_READ, RT_NAT_WRITE, RT_NAT_CLOSE,
    RT_NAT_UNLINK, RT_NAT_CAPTURE, RT_NAT_READDIR, RT_NAT_ISDIR,
    RT_NAT_YIELD, RT_NAT_READY
};

typedef struct RtRoots {
    struct RtRoots *prev;
    int *r;
    int *spill;
    int nr, ns;
} RtRoots;

static RtRoots *rt_roots;

static int rt_g[RT_GMAX];
static unsigned char rt_arena[RT_AMAX];
static const unsigned char *rt_arena_init;
static int rt_arena_size;
static const unsigned char *rt_strpool;
static int rt_heap_base, rt_heap_end, rt_gc_enabled;
static int rt_gc_count, rt_gc_failed;
static int rt_panic_flag, rt_panic_tag, rt_panic_val;
static int rt_argbuf[16];
static int rt_arena_start;

/* Compaction side table: one entry per live block, built when allocation
 * fails.  2048-byte arena / 4-byte minimum block = 512 entries. */
#define RT_MOVE_MAX 512
static uint16_t rt_move_from[RT_MOVE_MAX];
static uint16_t rt_move_to[RT_MOVE_MAX];
static int rt_move_n;
static clock_t rt_clock0;

#ifdef RT_TRACE
#define RT_TR(...) fprintf(stderr, __VA_ARGS__)
#else
#define RT_TR(...) ((void)0)
#endif

static void rt_fatal(const char *s)
{
    fputs(s, stdout);
    fflush(stdout);
    exit(1);
}

static int rt_uptime(void)
{
    return (int)(clock() * 1000 / CLOCKS_PER_SEC);
}

static int rt_elapsed_ms(void)
{
    return (int)((clock() - rt_clock0) * 1000 / CLOCKS_PER_SEC);
}

static void rt_print_int(int v) { printf("%d\n", v); }
static void rt_print_v(int v) { printf("%d", v); }

static void rt_print_str(int off)
{
    while (rt_strpool[off])
        putchar(rt_strpool[off++]);
}

static void rt_print_n(int off, int n)
{
    int i;
    for (i = 0; i < n; i++)
        putchar(rt_strpool[off + i]);
}

/* ---- string arena ---------------------------------------------------- */

#define RT_AB_SIZE_MASK 0x3fffffffu
#define RT_AB_ALLOC     0x40000000u
#define RT_AB_MARK      0x80000000u

/* Tagged dynamic-string handles; see docs/gsc-memory-model.md. */
#define RT_ARENA_TAG  0x20000000
#define RT_ARENA_MASK 0x1fffffff
static int rt_tagged;

static int rt_smask(int off)
{
    if (off < 0)
        return off;
    if (rt_tagged && (off & RT_ARENA_TAG)) {
        int raw = off & RT_ARENA_MASK;

        return (raw < rt_arena_size && raw < RT_AMAX) ? raw : 0;
    }
    return off;
}

static int rt_arena_len(int off)
{
    int n = 0;

    off = rt_smask(off);
    if (off < 0 || off >= rt_arena_size)
        return 0;
    while (off + n < rt_arena_size && rt_arena[off + n])
        n++;
    return n;
}

static void rt_arena_print(int off)
{
    int n, i;

    off = rt_smask(off);
    n = rt_arena_len(off);
    for (i = 0; i < n; i++)
        putchar(rt_arena[off + i]);
}

static int rt_arena_cmp(int a, int b)
{
    int la, lb, n, i;

    a = rt_smask(a);
    b = rt_smask(b);
    la = rt_arena_len(a);
    lb = rt_arena_len(b);
    n = la < lb ? la : lb;

    for (i = 0; i < n; i++) {
        unsigned char ca = rt_arena[a + i], cb = rt_arena[b + i];

        if (ca != cb)
            return ca < cb ? -1 : 1;
    }
    return la == lb ? 0 : (la < lb ? -1 : 1);
}

static int rt_arena_atoi(int off)
{
    int n, i = 0, sign = 1, v = 0;

    off = rt_smask(off);
    n = rt_arena_len(off);
    while (i < n && (rt_arena[off + i] == ' ' || rt_arena[off + i] == '\t'))
        i++;
    if (i < n && (rt_arena[off + i] == '-' || rt_arena[off + i] == '+')) {
        if (rt_arena[off + i] == '-')
            sign = -1;
        i++;
    }
    while (i < n && rt_arena[off + i] >= '0' && rt_arena[off + i] <= '9') {
        v = v * 10 + (rt_arena[off + i] - '0');
        i++;
    }
    return sign * v;
}

static int rt_arena_copy(int dst, int src, int cap)
{
    int sl, n, i;

    dst = rt_smask(dst);
    src = rt_smask(src);
    sl = rt_arena_len(src);
    if (cap > 0 && dst >= 0 && dst < rt_arena_size) {
        n = sl < cap - 1 ? sl : cap - 1;
        for (i = 0; i < n && dst + i < rt_arena_size; i++)
            rt_arena[dst + i] = rt_arena[src + i];
        if (dst + i < rt_arena_size)
            rt_arena[dst + i] = 0;
    }
    return sl;
}

static int rt_arena_cat(int dst, int src, int cap)
{
    int dl, sl, space, copy, i;

    dst = rt_smask(dst);
    src = rt_smask(src);
    dl = rt_arena_len(dst);
    sl = rt_arena_len(src);
    if (cap > dl + 1 && dst >= 0 && dst < rt_arena_size) {
        space = cap - 1 - dl;
        copy = sl < space ? sl : space;
        for (i = 0; i < copy && dst + dl + i < rt_arena_size; i++)
            rt_arena[dst + dl + i] = rt_arena[src + i];
        if (dst + dl + i < rt_arena_size)
            rt_arena[dst + dl + i] = 0;
    }
    return dl + sl;
}

static unsigned rt_ablk_get(int p)
{
    return (unsigned)rt_arena[p] | ((unsigned)rt_arena[p + 1] << 8) |
           ((unsigned)rt_arena[p + 2] << 16) |
           ((unsigned)rt_arena[p + 3] << 24);
}

static void rt_ablk_set(int p, unsigned h)
{
    rt_arena[p] = (uint8_t)h;
    rt_arena[p + 1] = (uint8_t)(h >> 8);
    rt_arena[p + 2] = (uint8_t)(h >> 16);
    rt_arena[p + 3] = (uint8_t)(h >> 24);
}

static int rt_ablk_size(unsigned h)
{
    return (int)(h & RT_AB_SIZE_MASK);
}

static void rt_arena_gc(void);

static int rt_arena_initial(void)
{
    int b = rt_arena_size - 4;

    if (b < 1)
        return rt_arena_size;
    return (int)((uint32_t)rt_arena[b] |
                 ((uint32_t)rt_arena[b + 1] << 8) |
                 ((uint32_t)rt_arena[b + 2] << 16) |
                 ((uint32_t)rt_arena[b + 3] << 24));
}

static void rt_arena_reset(void)
{
    int used = rt_arena_initial();
    int start = (used + 3) & ~3;

    if (start < 4)
        start = 4;
    if (start + 8 > rt_arena_size) {
        rt_arena_start = rt_arena_size;
        return;
    }
    rt_arena_start = start;
    rt_ablk_set(start, (unsigned)((rt_arena_size - start) & ~3));
}

static int rt_arena_alloc(int n)
{
    int need, pass, p, limit = rt_arena_size;

    if (n < 0)
        return -1;
    need = (n + 4 + 3) & ~3;
    for (pass = 0; pass < 2; pass++) {
        for (p = rt_arena_start; p + 4 <= limit; ) {
            unsigned h = rt_ablk_get(p);
            int sz = rt_ablk_size(h);

            if (sz < 4 || p + sz > limit)
                return -1;
            if (!(h & RT_AB_ALLOC) && sz >= need) {
                if (sz - need >= 8) {
                    rt_ablk_set(p, (unsigned)need | RT_AB_ALLOC);
                    rt_ablk_set(p + need, (unsigned)(sz - need));
                } else {
                    rt_ablk_set(p, (unsigned)sz | RT_AB_ALLOC);
                }
                return rt_tagged ? ((p + 4) | RT_ARENA_TAG) : (p + 4);
            }
            p += sz;
        }
        if (pass == 0)
            rt_arena_gc();
    }
    RT_TR("arena: alloc %d failed\n", n);
    return -1;
}

static int rt_arena_join(int a, int b)
{
    RtRoots link;
    int ops[2];
    int al, bl, t, raw;

    ops[0] = a;
    ops[1] = b;
    link.prev = rt_roots;
    link.r = ops;
    link.spill = NULL;
    link.nr = 2;
    link.ns = 0;
    rt_roots = &link;

    al = rt_arena_len(ops[0]);
    bl = rt_arena_len(ops[1]);
    t = rt_arena_alloc(al + bl + 1);
    if (t >= 0) {
        raw = rt_smask(t);
        memmove(rt_arena + raw,
                rt_arena + ((unsigned)rt_smask(ops[0]) & (RT_AMAX - 1)),
                (size_t)al);
        memmove(rt_arena + raw + al,
                rt_arena + ((unsigned)rt_smask(ops[1]) & (RT_AMAX - 1)),
                (size_t)bl);
        rt_arena[raw + al + bl] = 0;
    }
    rt_roots = link.prev;
    return t;
}

static int rt_arena_slice(int s, int lo, int hi)
{
    RtRoots link;
    int ops[1];
    int sl, t, raw;

    ops[0] = s;
    link.prev = rt_roots;
    link.r = ops;
    link.spill = NULL;
    link.nr = 1;
    link.ns = 0;
    rt_roots = &link;

    sl = rt_arena_len(ops[0]);
    if (lo < 0 || hi < lo || hi > sl) {
        rt_roots = link.prev;
        return -2;
    }
    t = rt_arena_alloc(hi - lo + 1);
    if (t >= 0) {
        raw = rt_smask(t);
        memmove(rt_arena + raw,
                rt_arena + (((unsigned)rt_smask(ops[0]) + (unsigned)lo) &
                            (RT_AMAX - 1)),
                (size_t)(hi - lo));
        rt_arena[raw + hi - lo] = 0;
    }
    rt_roots = link.prev;
    return t;
}

/* ---- heap ------------------------------------------------------------ */

#define RT_HB_SIZE_MASK 0x3fffffffu
#define RT_HB_ALLOC     0x40000000u
#define RT_HB_MARK      0x80000000u
#define RT_GC_STACK     1024

static int rt_gc_stack[RT_GC_STACK];

static int rt_heap_ptr_ok(int p)
{
    unsigned h;
    int sz;

    if (p <= rt_heap_base || p >= rt_heap_end)
        return 0;
    h = (unsigned)rt_g[p - 1];
    if (!(h & RT_HB_ALLOC))
        return 0;
    sz = (int)(h & RT_HB_SIZE_MASK);
    if (sz < 2 || p - 1 + sz > rt_heap_end)
        return 0;
    return 1;
}

static void rt_heap_mark(int p)
{
    int sp = 0;

    if (!rt_heap_ptr_ok(p))
        return;
    if ((unsigned)rt_g[p - 1] & RT_HB_MARK)
        return;
    rt_g[p - 1] |= (int)RT_HB_MARK;
    rt_gc_stack[sp++] = p;
    while (sp) {
        int obj = rt_gc_stack[--sp];
        unsigned h = (unsigned)rt_g[obj - 1];
        int sz = (int)(h & RT_HB_SIZE_MASK);
        int i;

        for (i = 1; i < sz; i++) {
            int v = rt_g[obj - 1 + i];

            if (rt_heap_ptr_ok(v) && !((unsigned)rt_g[v - 1] & RT_HB_MARK)) {
                if (sp >= RT_GC_STACK) {
                    rt_gc_failed = 1;
                    return;
                }
                rt_g[v - 1] |= (int)RT_HB_MARK;
                rt_gc_stack[sp++] = v;
            }
        }
    }
}

static void rt_scan_roots(void (*mark)(int))
{
    RtRoots *x;
    int i;

    for (x = rt_roots; x; x = x->prev) {
        for (i = 0; i < x->nr; i++)
            mark(x->r[i]);
        for (i = 0; i < x->ns; i++)
            mark(x->spill[i]);
    }
    for (i = 0; i < 16; i++)
        mark(rt_argbuf[i]);
}

static void rt_gc_collect(void)
{
    int p;

    if (!rt_gc_enabled)
        return;
    RT_TR("gc: start heap=%d..%d\n", rt_heap_base, rt_heap_end);
    rt_gc_failed = 0;
    for (p = rt_heap_base; p < rt_heap_end; ) {
        unsigned h = (unsigned)rt_g[p];

        if (h & RT_HB_MARK)
            rt_g[p] = (int)(h & ~RT_HB_MARK);
        p += (int)(h & RT_HB_SIZE_MASK);
    }

    for (p = 0; p < rt_heap_base; p++)
        rt_heap_mark(rt_g[p]);
    rt_scan_roots(rt_heap_mark);
    if (rt_gc_failed) {
        RT_TR("gc: mark overflow, nothing freed\n");
        for (p = rt_heap_base; p < rt_heap_end; ) {
            unsigned h = (unsigned)rt_g[p];

            rt_g[p] = (int)(h & ~RT_HB_MARK);
            p += (int)(h & RT_HB_SIZE_MASK);
        }
        return;
    }

    p = rt_heap_base;
    {
        int prev_free = -1;

        while (p < rt_heap_end) {
            unsigned h = (unsigned)rt_g[p];
            int sz = (int)(h & RT_HB_SIZE_MASK);

            if (!(h & RT_HB_ALLOC)) {
                if (prev_free >= 0)
                    rt_g[prev_free] = (int)((unsigned)rt_g[prev_free] +
                                            (unsigned)sz);
                else
                    prev_free = p;
            } else if (h & RT_HB_MARK) {
                rt_g[p] = (int)(h & ~RT_HB_MARK);
                prev_free = -1;
            } else {
                rt_g[p] = sz;
                if (prev_free >= 0)
                    rt_g[prev_free] = (int)((unsigned)rt_g[prev_free] +
                                            (unsigned)sz);
                else
                    prev_free = p;
            }
            p += sz;
        }
    }
    rt_gc_count++;
    RT_TR("gc: done count=%d\n", rt_gc_count);
}

static void rt_arena_mark_value(int w)
{
    int p, limit = rt_arena_size;

    if (rt_tagged) {
        if (w < 0 || !(w & RT_ARENA_TAG))
            return;
        w &= RT_ARENA_MASK;
    }
    if (w < rt_arena_start + 4 || w >= limit)
        return;
    for (p = rt_arena_start; p + 4 <= limit; ) {
        unsigned h = rt_ablk_get(p);
        int sz = rt_ablk_size(h);

        if (sz < 4 || p + sz > limit)
            return;
        if ((h & RT_AB_ALLOC) && p + 4 == w) {
            rt_ablk_set(p, h | RT_AB_MARK);
            return;
        }
        p += sz;
    }
}

static void rt_arena_fix_value(int *pw)
{
    int w = *pw;
    int old, i;

    if (w < 0 || !(w & RT_ARENA_TAG))
        return;
    old = w & RT_ARENA_MASK;
    for (i = 0; i < rt_move_n; i++) {
        if (rt_move_from[i] == old) {
            *pw = RT_ARENA_TAG | rt_move_to[i];
            return;
        }
    }
}

static void rt_fix_roots(void)
{
    RtRoots *x;
    int i, p;

    for (x = rt_roots; x; x = x->prev) {
        for (i = 0; i < x->nr; i++)
            rt_arena_fix_value(&x->r[i]);
        for (i = 0; i < x->ns; i++)
            rt_arena_fix_value(&x->spill[i]);
    }
    for (i = 0; i < 16; i++)
        rt_arena_fix_value(&rt_argbuf[i]);
    for (i = 0; i < rt_heap_base; i++)
        rt_arena_fix_value(&rt_g[i]);
    if (rt_panic_flag && rt_panic_tag == 2)
        rt_arena_fix_value(&rt_panic_val);
    p = rt_heap_base;
    while (p < rt_heap_end) {
        unsigned h = (unsigned)rt_g[p];
        int sz = (int)(h & RT_HB_SIZE_MASK);

        if (sz < 2 || p + sz > rt_heap_end)
            break;
        if (h & RT_HB_ALLOC) {
            for (i = 1; i < sz; i++)
                rt_arena_fix_value(&rt_g[p + i]);
        }
        p += sz;
    }
}

/* Pack live blocks down from rt_arena_start.  Roots are rewritten while the
 * old offsets are still in the chain; blocks only ever move down, so the
 * payload copy is a forward memmove and a new tail-free block covers the
 * rest. */
static int rt_arena_compact(int limit)
{
    int p, pack = rt_arena_start;
    int i;

    rt_move_n = 0;
    for (p = rt_arena_start; p + 4 <= limit; ) {
        unsigned h = rt_ablk_get(p);
        int sz = rt_ablk_size(h);

        if (sz < 4 || p + sz > limit)
            break;
        if (h & RT_AB_MARK) {
            if (rt_move_n >= RT_MOVE_MAX)
                return 0;
            rt_move_from[rt_move_n] = p + 4;
            rt_move_to[rt_move_n] = pack + 4;
            rt_move_n++;
            pack += sz;
        }
        p += sz;
    }

    rt_fix_roots();

    for (i = 0; i < rt_move_n; i++) {
        int from = rt_move_from[i];
        int to = rt_move_to[i];
        int sz = rt_ablk_size(rt_ablk_get(from - 4));

        if (from != to)
            memmove(rt_arena + to, rt_arena + from, (size_t)(sz - 4));
        rt_ablk_set(to - 4, (unsigned)sz | RT_AB_ALLOC);
    }

    if (limit - pack >= 4)
        rt_ablk_set(pack, (unsigned)((limit - pack) & ~3));
    RT_TR("agc: compacted %d blocks, used=%d\n", rt_move_n,
          pack - rt_arena_start);
    return 1;
}

static void rt_arena_gc(void)
{
    int p, limit = rt_arena_size;

    if (rt_arena_start + 4 > limit)
        return;
    RT_TR("agc: start\n");
    rt_gc_collect();
    for (p = rt_arena_start; p + 4 <= limit; ) {
        unsigned h = rt_ablk_get(p);
        int sz = rt_ablk_size(h);

        if (sz < 4 || p + sz > limit)
            return;
        rt_ablk_set(p, h & ~RT_AB_MARK);
        p += sz;
    }

    for (p = 0; p < rt_heap_base; p++)
        rt_arena_mark_value(rt_g[p]);
    rt_scan_roots(rt_arena_mark_value);
    if (rt_panic_flag && rt_panic_tag == 2)
        rt_arena_mark_value(rt_panic_val);
    for (p = rt_heap_base; p < rt_heap_end; ) {
        unsigned h = (unsigned)rt_g[p];
        int sz = (int)(h & RT_HB_SIZE_MASK);

        if (sz < 2 || p + sz > rt_heap_end)
            break;
        if (h & RT_HB_ALLOC) {
            int i;

            for (i = 1; i < sz; i++)
                rt_arena_mark_value(rt_g[p + i]);
        }
        p += sz;
    }

    if (rt_tagged && rt_arena_compact(limit)) {
        RT_TR("agc: done\n");
        return;
    }

    p = rt_arena_start;
    while (p + 4 <= limit) {
        unsigned h = rt_ablk_get(p);
        int sz = rt_ablk_size(h);

        if (sz < 4 || p + sz > limit)
            break;
        if (!(h & RT_AB_MARK))
            h &= ~RT_AB_ALLOC;
        else
            h &= ~RT_AB_MARK;
        rt_ablk_set(p, h);
        p += sz;
    }

    p = rt_arena_start;
    {
        int prev_free = -1;

        while (p + 4 <= limit) {
            unsigned h = rt_ablk_get(p);
            int sz = rt_ablk_size(h);

            if (sz < 4 || p + sz > limit)
                break;
            if (!(h & RT_AB_ALLOC)) {
                if (prev_free >= 0) {
                    unsigned ph = rt_ablk_get(prev_free);

                    rt_ablk_set(prev_free,
                                (unsigned)(rt_ablk_size(ph) + sz));
                    p += sz;
                    continue;
                }
                prev_free = p;
            } else {
                prev_free = -1;
            }
            p += sz;
        }
    }
    RT_TR("agc: done\n");
}

static int rt_heap_alloc(int words)
{
    int need, p;

    if (!rt_gc_enabled)
        return 0;
    if (words < 1)
        words = 1;
    need = words + 1;
    for (int pass = 0; pass < 2; pass++) {
        for (p = rt_heap_base; p < rt_heap_end; ) {
            unsigned h = (unsigned)rt_g[p];
            int sz = (int)(h & RT_HB_SIZE_MASK);

            if (!(h & RT_HB_ALLOC) && sz >= need) {
                if (sz - need >= 2) {
                    rt_g[p] = (int)((unsigned)need | RT_HB_ALLOC);
                    rt_g[p + need] = sz - need;
                } else {
                    rt_g[p] = (int)((unsigned)sz | RT_HB_ALLOC);
                    need = sz;
                }
                for (int i = 1; i < need; i++)
                    rt_g[p + i] = 0;
                return p + 1;
            }
            p += sz;
        }
        if (pass == 0)
            rt_gc_collect();
    }
    RT_TR("heap: alloc %d words failed\n", words);
    return 0;
}

/* Debugger helpers: `call rt_arena_dump()` at a breakpoint.  Not called by
 * generated code, so they cost nothing at run time. */
static void rt_arena_dump(void)
{
    int p = rt_arena_start, limit = rt_arena_size;

    printf("arena: size=%d start=%d\n", rt_arena_size, rt_arena_start);
    while (p + 4 <= limit) {
        unsigned h = rt_ablk_get(p);
        int sz = rt_ablk_size(h);

        if (sz < 4 || p + sz > limit) {
            printf("  %5d: bad header 0x%08x\n", p, h);
            break;
        }
        printf("  %5d: size=%4d %s%s data=\"%.*s\"\n", p, sz,
               (h & RT_AB_ALLOC) ? "alloc" : "free",
               (h & RT_AB_MARK) ? " mark" : "",
               sz > 4 ? sz - 4 : 0, (const char *)(rt_arena + p + 4));
        p += sz;
    }
    fflush(stdout);
}

static void rt_heap_dump(void)
{
    int p = rt_heap_base;

    printf("heap: %d..%d gc=%d\n", rt_heap_base, rt_heap_end, rt_gc_count);
    while (p < rt_heap_end) {
        unsigned h = (unsigned)rt_g[p];
        int sz = (int)(h & RT_HB_SIZE_MASK);

        if (sz < 2 || p + sz > rt_heap_end) {
            printf("  %5d: bad header 0x%08x\n", p, h);
            break;
        }
        printf("  %5d: size=%4d %s%s\n", p, sz,
               (h & RT_HB_ALLOC) ? "alloc" : "free",
               (h & RT_HB_MARK) ? " mark" : "");
        p += sz;
    }
    fflush(stdout);
}

/* ---- checked operations --------------------------------------------- */

static int rt_div(int a, int b)
{
    if (!b)
        return 0;
    if (a == (int)0x80000000 && b == -1)
        return (int)0x80000000;
    return a / b;
}

static int rt_mod(int a, int b)
{
    if (!b || (a == (int)0x80000000 && b == -1))
        return 0;
    return a % b;
}

static int rt_shl(int a, int b)
{
    if (b < 0 || b >= 32)
        return 0;
    return (int)((uint32_t)a << b);
}

static int rt_shr(int a, int b)
{
    if (b < 0 || b >= 32)
        return a < 0 ? -1 : 0;
    return a >> b;
}

static int rt_loadb(int base, int index)
{
    int off = base + index;

    if (rt_tagged && (off & RT_ARENA_TAG))
        off &= RT_ARENA_MASK;
    if (base < 0 || index < 0 || off < 0 || off >= rt_arena_size)
        rt_fatal("arena bounds\n");
    return (unsigned char)rt_arena[off];
}

static void rt_storeb(int base, int index, int val)
{
    int off = base + index;

    if (rt_tagged && (off & RT_ARENA_TAG))
        off &= RT_ARENA_MASK;
    if (base < 0 || index < 0 || off < 0 || off >= rt_arena_size)
        rt_fatal("arena bounds\n");
    rt_arena[off] = (unsigned char)val;
}

static int rt_loada(int base, int index, int len)
{
    if (index < 0 || index >= len)
        rt_fatal("bounds\n");
    return rt_g[base + index];
}

static void rt_storea(int base, int index, int len, int val)
{
    if (index < 0 || index >= len)
        rt_fatal("bounds\n");
    rt_g[base + index] = val;
}

static void rt_bounds(int v, int len)
{
    if (v < 0 || v >= len)
        rt_fatal("bounds\n");
}

static void rt_memcpy_words(int dst, int src, int n)
{
    if (!rt_gc_enabled || dst < 0 || src < 0 || n < 0 ||
        dst > rt_heap_end || src > rt_heap_end ||
        n > rt_heap_end - dst || n > rt_heap_end - src)
        rt_fatal("heap bounds\n");
    memmove(rt_g + dst, rt_g + src, (size_t)n * sizeof(int));
}

static void rt_memset_words(int dst, int val, int n)
{
    int i;

    if (!rt_gc_enabled || dst < 0 || n < 0 ||
        dst > rt_heap_end || n > rt_heap_end - dst)
        rt_fatal("heap bounds\n");
    for (i = 0; i < n; i++)
        rt_g[dst + i] = val;
}

static void rt_panic_code(int code)
{
    printf("panic %d\n", code);
    fflush(stdout);
    exit(1);
}

static void rt_panic_end(void)
{
    fputs("panic: ", stdout);
    if (rt_panic_tag == 2)
        rt_arena_print(rt_panic_val);
    else
        printf("%d", rt_panic_val);
    putchar('\n');
    fflush(stdout);
    exit(1);
}

/* ---- fixed point and natives ---------------------------------------- */

static int rt_fmul16(int a, int b)
{
    uint32_t ua, ub, a0, a1, b0, b1, p0, p1, p2, p3, mid, hi, r;
    int neg = (a < 0) != (b < 0);

    ua = a < 0 ? (uint32_t)0 - (uint32_t)a : (uint32_t)a;
    ub = b < 0 ? (uint32_t)0 - (uint32_t)b : (uint32_t)b;
    a0 = ua & 0xFFFFu; a1 = ua >> 16;
    b0 = ub & 0xFFFFu; b1 = ub >> 16;
    p0 = a0 * b0; p1 = a0 * b1; p2 = a1 * b0; p3 = a1 * b1;
    mid = (p0 >> 16) + (p1 & 0xFFFFu) + (p2 & 0xFFFFu);
    hi = p3 + (p1 >> 16) + (p2 >> 16) + (mid >> 16);
    r = (hi << 16) | (mid & 0xFFFFu);
    return (int)(neg ? (uint32_t)0 - r : r);
}

static int rt_fdiv16(int a, int b)
{
    uint32_t ua, ub, q, r, frac, carry;
    int neg, i;

    if (b == 0)
        return a < 0 ? (int)0x80000000 : 0x7fffffff;
    neg = (a < 0) != (b < 0);
    ua = a < 0 ? (uint32_t)0 - (uint32_t)a : (uint32_t)a;
    ub = b < 0 ? (uint32_t)0 - (uint32_t)b : (uint32_t)b;
    q = ua / ub;
    r = ua % ub;
    if (q > 0x7FFFu)
        return neg ? (int)0x80000000 : 0x7fffffff;
    frac = 0;
    for (i = 0; i < 16; i++) {
        carry = r >> 31;
        r <<= 1;
        if (carry || r >= ub) {
            r -= ub;
            frac |= 1u << (15 - i);
        }
    }
    q = (q << 16) | frac;
    return (int)(neg ? (uint32_t)0 - q : q);
}

static void rt_print_fix(int v, int nl)
{
    unsigned u;
    unsigned ip, dec;
    char buf[5];
    int i, n = 4;

    if (v < 0) { putchar('-'); u = (unsigned)0 - (unsigned)v; }
    else u = (unsigned)v;
    ip = u >> 16;
    dec = (unsigned)((((u & 0xffff) * 10000u) + 32768u) >> 16);
    printf("%d", (int)ip);
    putchar('.');
    for (i = 3; i >= 0; i--) { buf[i] = (char)('0' + dec % 10); dec /= 10; }
    while (n > 1 && buf[n - 1] == '0') n--;
    for (i = 0; i < n; i++) putchar(buf[i]);
    if (nl) putchar('\n');
}

static void rt_print_fix_n(int v, int decimals)
{
    static const unsigned p10[5] = { 1u, 10u, 100u, 1000u, 10000u };
    unsigned u, ip, frac;
    int i;

    if (decimals < 0) decimals = 0;
    if (decimals > 4) decimals = 4;
    if (v < 0) { putchar('-'); u = (unsigned)0 - (unsigned)v; }
    else u = (unsigned)v;
    ip = u >> 16;
    frac = (unsigned)((((u & 0xffff) * p10[decimals]) + 32768u) >> 16);
    if (frac >= p10[decimals]) {
        frac -= p10[decimals];
        ip++;
    }
    printf("%d", (int)ip);
    if (decimals > 0) {
        putchar('.');
        for (i = decimals - 1; i >= 0; i--)
            putchar((char)('0' + (frac / p10[i]) % 10u));
    }
}

static int rt_gpio_state[64];

static void rt_native(int op, int a0, int a1, int a2)
{
    (void)a2;
    switch (op) {
    case RT_NAT_GPIO_MODE: break;
    case RT_NAT_GPIO_WRITE:
        if (a0 >= 0 && a0 < 64)
            rt_gpio_state[a0] = a1 ? 1 : 0;
        break;
    case RT_NAT_PWM_SET: break;
    case RT_NAT_PWM_OFF: break;
    case RT_NAT_SLEEP: break;
    }
}

static int rt_nativer(int op, int a0)
{
    switch (op) {
    case RT_NAT_GPIO_COUNT: return 8;
    case RT_NAT_GPIO_READ:
        return (a0 >= 0 && a0 < 64) ? rt_gpio_state[a0] : 0;
    case RT_NAT_ADC_COUNT: return 1;
    case RT_NAT_ADC_READ: return 2048;
    case RT_NAT_PWM_COUNT: return 4;
    case RT_NAT_UPTIME: return rt_uptime();
    case RT_NAT_RUN: return -1;
    }
    return 0;
}

static int rt_nativec(int op)
{
    if (op == RT_NAT_YIELD || op == RT_NAT_READY)
        return 0;
    return -1;
}

/* ---- startup --------------------------------------------------------- */

static void rt_init(int gsize, int hbase, int dsize,
                    const unsigned char *arena_init,
                    const unsigned char *strpool, int tagged)
{
    memset(rt_g, 0, sizeof rt_g);
    rt_tagged = tagged;
    rt_heap_base = hbase;
    rt_heap_end = gsize;
    rt_gc_enabled = (hbase < gsize);
    rt_gc_count = 0;
    if (rt_gc_enabled)
        rt_g[rt_heap_base] = rt_heap_end - rt_heap_base;
    rt_arena_init = arena_init;
    rt_strpool = strpool;
    rt_arena_size = dsize;
    memset(rt_arena, 0, sizeof rt_arena);
    if (dsize > 0)
        memcpy(rt_arena, rt_arena_init, (size_t)dsize);
    rt_arena_reset();
    rt_panic_flag = 0;
    rt_panic_tag = 0;
    rt_panic_val = 0;
    rt_roots = NULL;
    memset(rt_argbuf, 0, sizeof rt_argbuf);
    rt_clock0 = clock();
}

#endif /* X64RT_H */
