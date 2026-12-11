/* rcc x64 backend: RIR -> C -> Windows PE.
 *
 * This is not a machine-code emitter.  It writes the RIR program out as C -
 * one function per RIR function, one label per instruction - and then runs
 * the host C compiler with the runtime in ../../src/x64rt.h.  The result is a
 * normal PE that a source-level debugger can follow in RIR order, and the
 * collector/arena code is C instead of hand-written assembly.
 *
 * Only built when rcc is compiled with RCC_ARCH_X64 (the host tool).  The
 * board builds keep the RV32/Thumb backends and never see this file.
 *
 * Command line:
 *     rcc --target x64 input.rir output.exe
 * The generated C is kept next to the output (output.c) for stepping.
 */

#include <stdarg.h>

static FILE *xc_f;
static char xc_cpath[2048];
static const char *xc_argv0 = "rcc";

static void xc_i32(int32_t v)
{
    if (v == (int32_t)0x80000000)
        fputs("(-2147483647-1)", xc_f);
    else
        fprintf(xc_f, "%d", (int)v);
}

static void xc_check_target(int t, int fid)
{
    if (t < func_start[fid] || t >= func_end[fid]) {
        fprintf(stderr, "rcc: x64: jump to %d leaves function %d\n", t, fid);
        exit(1);
    }
}

static const char *xc_oreg(int idx)
{
    static char buf[8][16];
    static int k;

    char *p = buf[k++ & 7];

    if (idx < 0)
        return "0";
    sprintf(p, "r[%d]", idx);
    return p;
}

static void xc_emit_ins(int pc, int fid)
{
    int op = ir_op(pc);
    int a = ir_a(pc), b = ir_b(pc), c = ir_c(pc), d = ir_d(pc);

    fprintf(xc_f, "L%d:\n", pc);
    switch (op) {
    case R_CONST:
        fprintf(xc_f, "    r[%d] = ", d);
        xc_i32(a);
        fputs(";\n", xc_f);
        break;
    case R_MOV:    fprintf(xc_f, "    r[%d] = r[%d];\n", d, a); break;
    case R_ADD:    fprintf(xc_f, "    r[%d] = r[%d] + r[%d];\n", d, a, b); break;
    case R_SUB:    fprintf(xc_f, "    r[%d] = r[%d] - r[%d];\n", d, a, b); break;
    case R_MUL:    fprintf(xc_f, "    r[%d] = r[%d] * r[%d];\n", d, a, b); break;
    case R_DIV:    fprintf(xc_f, "    r[%d] = rt_div(r[%d], r[%d]);\n", d, a, b); break;
    case R_MOD:    fprintf(xc_f, "    r[%d] = rt_mod(r[%d], r[%d]);\n", d, a, b); break;
    case R_LT:     fprintf(xc_f, "    r[%d] = r[%d] < r[%d];\n", d, a, b); break;
    case R_GT:     fprintf(xc_f, "    r[%d] = r[%d] > r[%d];\n", d, a, b); break;
    case R_EQ:     fprintf(xc_f, "    r[%d] = r[%d] == r[%d];\n", d, a, b); break;
    case R_NE:     fprintf(xc_f, "    r[%d] = r[%d] != r[%d];\n", d, a, b); break;
    case R_LE:     fprintf(xc_f, "    r[%d] = r[%d] <= r[%d];\n", d, a, b); break;
    case R_GE:     fprintf(xc_f, "    r[%d] = r[%d] >= r[%d];\n", d, a, b); break;
    case R_JZ:     xc_check_target(b, fid); fprintf(xc_f, "    if (r[%d] == 0) goto L%d;\n", a, b); break;
    case R_JMP:    xc_check_target(a, fid); fprintf(xc_f, "    goto L%d;\n", a); break;
    case R_RET:    fprintf(xc_f, "    rt_roots = rt.prev;\n    return r[%d];\n", a); break;
    case R_HALT:   fputs("    rt_roots = rt.prev;\n    return 0;\n", xc_f); break;
    case R_LOADG:  fprintf(xc_f, "    r[%d] = rt_g[%d];\n", d, a); break;
    case R_STOREG: fprintf(xc_f, "    rt_g[%d] = r[%d];\n", a, b); break;
    case R_LOADA:  fprintf(xc_f, "    r[%d] = rt_loada(%d, r[%d], %d);\n", d, a, b, c); break;
    case R_STOREA: fprintf(xc_f, "    rt_storea(%d, r[%d], %d, r[%d]);\n", a, b, d, c); break;
    case R_STOREA_I: fprintf(xc_f, "    rt_storea(%d, r[%d], %d, ", a, b, d); xc_i32(c); fputs(");\n", xc_f); break;
    case R_PRINT:  fprintf(xc_f, "    rt_print_int(r[%d]);\n", a); break;
    case R_PRINTS: fprintf(xc_f, "    rt_print_str(%d);\n", a); break;
    case R_PRINTN: fprintf(xc_f, "    rt_print_n(%d, %d);\n", a, b); break;
    case R_PRINTV: fprintf(xc_f, "    rt_print_v(r[%d]);\n", a); break;
    case R_ARG:    fprintf(xc_f, "    rt_argbuf[%d] = r[%d];\n", a, b); break;
    case R_CALL:   fprintf(xc_f, "    r[%d] = xfn%d(%d);\n", b, a, c); break;
    case R_CALLR:
        fputs("    xtmp = r[", xc_f); fprintf(xc_f, "%d] - 1;\n", a);
        fprintf(xc_f, "    if (xtmp < 0 || xtmp >= %d) rt_fatal(\"rvm: bad indirect call\\n\");\n", nfunc);
        fprintf(xc_f, "    r[%d] = xfn_tab[xtmp](%d);\n", b, c);
        break;
    case R_LOADL:
        if (a < 0 || a >= (rir3 ? 48 : 16))
            die("x64: spill load out of range");
        fprintf(xc_f, "    r[%d] = sp[%d];\n", d, a);
        break;
    case R_STOREL:
        if (b < 0 || b >= (rir3 ? 48 : 16))
            die("x64: spill store out of range");
        fprintf(xc_f, "    sp[%d] = r[%d];\n", b, a);
        break;
    case R_INC:    fprintf(xc_f, "    r[%d] = r[%d] + 1;\n", d, a); break;
    case R_DEC:    fprintf(xc_f, "    r[%d] = r[%d] - 1;\n", d, a); break;
    case R_ADDI:   fprintf(xc_f, "    r[%d] = r[%d] + ", d, a); xc_i32(b); fputs(";\n", xc_f); break;
    case R_SUBI:   fprintf(xc_f, "    r[%d] = r[%d] - ", d, a); xc_i32(b); fputs(";\n", xc_f); break;
    case R_MULI:   fprintf(xc_f, "    r[%d] = r[%d] * ", d, a); xc_i32(b); fputs(";\n", xc_f); break;
    case R_JLT:    xc_check_target(c, fid); fprintf(xc_f, "    if (r[%d] < r[%d]) goto L%d;\n", a, b, c); break;
    case R_JGE:    xc_check_target(c, fid); fprintf(xc_f, "    if (r[%d] >= r[%d]) goto L%d;\n", a, b, c); break;
    case R_JGT:    xc_check_target(c, fid); fprintf(xc_f, "    if (r[%d] > r[%d]) goto L%d;\n", a, b, c); break;
    case R_JLE:    xc_check_target(c, fid); fprintf(xc_f, "    if (r[%d] <= r[%d]) goto L%d;\n", a, b, c); break;
    case R_JEQ:    xc_check_target(c, fid); fprintf(xc_f, "    if (r[%d] == r[%d]) goto L%d;\n", a, b, c); break;
    case R_JNE:    xc_check_target(c, fid); fprintf(xc_f, "    if (r[%d] != r[%d]) goto L%d;\n", a, b, c); break;
    case R_JLT_I:  xc_check_target(c, fid); fprintf(xc_f, "    if (r[%d] < ", a); xc_i32(b); fprintf(xc_f, ") goto L%d;\n", c); break;
    case R_JGE_I:  xc_check_target(c, fid); fprintf(xc_f, "    if (r[%d] >= ", a); xc_i32(b); fprintf(xc_f, ") goto L%d;\n", c); break;
    case R_JGT_I:  xc_check_target(c, fid); fprintf(xc_f, "    if (r[%d] > ", a); xc_i32(b); fprintf(xc_f, ") goto L%d;\n", c); break;
    case R_JLE_I:  xc_check_target(c, fid); fprintf(xc_f, "    if (r[%d] <= ", a); xc_i32(b); fprintf(xc_f, ") goto L%d;\n", c); break;
    case R_JEQ_I:  xc_check_target(c, fid); fprintf(xc_f, "    if (r[%d] == ", a); xc_i32(b); fprintf(xc_f, ") goto L%d;\n", c); break;
    case R_JNE_I:  xc_check_target(c, fid); fprintf(xc_f, "    if (r[%d] != ", a); xc_i32(b); fprintf(xc_f, ") goto L%d;\n", c); break;
    case R_NOP:    fputs("    ;\n", xc_f); break;
    case R_NATIVE:
        fprintf(xc_f, "    rt_native(%d, %s, %s, %s);\n", a,
                xc_oreg(b), xc_oreg(c), xc_oreg(d));
        break;
    case R_NATIVER:
        fprintf(xc_f, "    r[%d] = rt_nativer(%d, %s);\n", d, a, xc_oreg(b));
        break;
    case R_LOADD:  fprintf(xc_f, "    r[%d] = rt_g[r[%d] + %d];\n", d, a, b); break;
    case R_STORED: fprintf(xc_f, "    rt_g[r[%d] + %d] = r[%d];\n", a, b, c); break;
    case R_SHLI:   fprintf(xc_f, "    r[%d] = r[%d] << %d;\n", d, a, b); break;
    case R_SHRI:   fprintf(xc_f, "    r[%d] = r[%d] >> %d;\n", d, a, b); break;
    case R_FMUL:   fprintf(xc_f, "    r[%d] = rt_fmul16(r[%d], r[%d]);\n", d, a, b); break;
    case R_FDIV:   fprintf(xc_f, "    r[%d] = rt_fdiv16(r[%d], r[%d]);\n", d, a, b); break;
    case R_PRINTFIX:  fprintf(xc_f, "    rt_print_fix(r[%d], 1);\n", a); break;
    case R_PRINTFIXV: fprintf(xc_f, "    rt_print_fix(r[%d], 0);\n", a); break;
    case R_PRINTFIXN: fprintf(xc_f, "    rt_print_fix_n(r[%d], %d);\n", a, b); break;
    case R_BOUNDS: fprintf(xc_f, "    rt_bounds(r[%d], %d);\n", a, b); break;
    case R_LOADB:  fprintf(xc_f, "    r[%d] = rt_loadb(%d, r[%d]);\n", d, a, b); break;
    case R_STOREB: fprintf(xc_f, "    rt_storeb(%d, r[%d], r[%d]);\n", a, b, c); break;
    case R_STRCPY: fprintf(xc_f, "    r[%d] = rt_arena_copy(r[%d], r[%d], r[%d]);\n", d, a, b, c); break;
    case R_STRCAT: fprintf(xc_f, "    r[%d] = rt_arena_cat(r[%d], r[%d], r[%d]);\n", d, a, b, c); break;
    case R_STRLEN: fprintf(xc_f, "    r[%d] = rt_arena_len(r[%d]);\n", d, a); break;
    case R_STRCMP: fprintf(xc_f, "    r[%d] = rt_arena_cmp(r[%d], r[%d]);\n", d, a, b); break;
    case R_ATOI:   fprintf(xc_f, "    r[%d] = rt_arena_atoi(r[%d]);\n", d, a); break;
    case R_PRINTSTR: fprintf(xc_f, "    rt_arena_print(r[%d]);\n", a); break;
    case R_NATIVEC:
        fprintf(xc_f, "    r[%d] = rt_nativec(%d);\n", b, a);
        break;
    case R_ALLOC:  fprintf(xc_f, "    r[%d] = rt_heap_alloc(r[%d]);\n", d, a); break;
    case R_MEMCPY: fprintf(xc_f, "    rt_memcpy_words(r[%d], r[%d], r[%d]);\n", a, b, c); break;
    case R_MEMSET: fprintf(xc_f, "    rt_memset_words(r[%d], r[%d], r[%d]);\n", a, b, c); break;
    case R_PANIC:  fprintf(xc_f, "    rt_panic_code(r[%d]);\n", a); break;
    case R_AND:    fprintf(xc_f, "    r[%d] = r[%d] & r[%d];\n", d, a, b); break;
    case R_OR:     fprintf(xc_f, "    r[%d] = r[%d] | r[%d];\n", d, a, b); break;
    case R_XOR:    fprintf(xc_f, "    r[%d] = r[%d] ^ r[%d];\n", d, a, b); break;
    case R_ANDNOT: fprintf(xc_f, "    r[%d] = r[%d] & ~r[%d];\n", d, a, b); break;
    case R_SHL:    fprintf(xc_f, "    r[%d] = rt_shl(r[%d], r[%d]);\n", d, a, b); break;
    case R_SHR:    fprintf(xc_f, "    r[%d] = rt_shr(r[%d], r[%d]);\n", d, a, b); break;
    case R_STRJOIN:
        fprintf(xc_f, "    xtmp = rt_arena_join(r[%d], r[%d]);\n", a, b);
        fputs("    if (xtmp < 0) rt_fatal(\"panic 8\\n\");\n", xc_f);
        fprintf(xc_f, "    r[%d] = xtmp;\n", d);
        break;
    case R_STRSLICE:
        fprintf(xc_f, "    xtmp = rt_arena_slice(r[%d], r[%d], r[%d]);\n", a, b, c);
        fputs("    if (xtmp == -2) rt_fatal(\"panic 4\\n\");\n"
              "    if (xtmp < 0) rt_fatal(\"panic 8\\n\");\n", xc_f);
        fprintf(xc_f, "    r[%d] = xtmp;\n", d);
        break;
    case R_PUTCHAR: fprintf(xc_f, "    if (RT_VERBOSE) putchar(r[%d]);\n", a); break;
    case R_PANICSET:
        fprintf(xc_f, "    rt_panic_flag = 1; rt_panic_tag = %d; rt_panic_val = r[%d];\n", b, a);
        break;
    case R_PANICJ:
        xc_check_target(a, fid);
        fprintf(xc_f, "    if (rt_panic_flag) goto L%d;\n", a);
        break;
    case R_RECOVER:
        fprintf(xc_f, "    r[%d] = rt_panic_flag; rt_panic_flag = 0;\n", d);
        break;
    case R_PANICEND: fputs("    rt_panic_end();\n", xc_f); break;
    case R_STRALLOC:
        fprintf(xc_f, "    xtmp = rt_arena_alloc(r[%d]);\n", a);
        fputs("    if (xtmp < 0) rt_fatal(\"panic 8\\n\");\n", xc_f);
        fprintf(xc_f, "    r[%d] = xtmp;\n", d);
        break;
    default:
        fprintf(stderr, "rcc: x64: unsupported opcode %d at %d\n", op, pc);
        exit(1);
    }
}

static void xc_emit_func(int fid)
{
    int pc;

    fprintf(xc_f,
            "static int xfn%d(int argc)\n"
            "{\n"
            "    int r[16];\n"
            "    int sp[48];\n"
            "    int xtmp = 0;\n"
            "    int i;\n"
            "    RtRoots rt;\n"
            "    rt.prev = rt_roots;\n"
            "    rt.r = r;\n"
            "    rt.spill = sp;\n"
            "    rt.nr = 16;\n"
            "    rt.ns = 48;\n"
            "    rt_roots = &rt;\n"
            "    for (i = 0; i < 16; i++) r[i] = 0;\n"
            "    for (i = 0; i < 48; i++) sp[i] = 0;\n"
            "    if (argc > 16) argc = 16;\n"
            "    for (i = 0; i < argc; i++) r[i] = rt_argbuf[i];\n",
            fid);
    for (pc = func_start[fid]; pc < func_end[fid]; pc++)
        xc_emit_ins(pc, fid);
    fprintf(xc_f, "L%d:\n    rt_roots = rt.prev;\n    return 0;\n}\n\n",
            func_end[fid]);
}

static void xc_emit_bytes(const char *name, const unsigned char *p, int n)
{
    int i;

    fprintf(xc_f, "static const unsigned char %s[%d] = {\n", name, n + 1);
    for (i = 0; i < n; i++) {
        if (i % 16 == 0)
            fputs("    ", xc_f);
        fprintf(xc_f, "%u,", (unsigned)p[i]);
        if (i % 16 == 15 || i == n - 1)
            fputc('\n', xc_f);
    }
    fputs("    0\n};\n\n", xc_f);
}

static void xc_exe_src_dir(char *out, int cap)
{
    int n = (int)strlen(xc_argv0);
    int cut = -1, i;

    for (i = 0; i < n; i++)
        if (xc_argv0[i] == '/' || xc_argv0[i] == '\\')
            cut = i;
    if (cut < 0) {
        snprintf(out, cap, "src");
        return;
    }
    snprintf(out, cap, "%.*s/../src", cut, xc_argv0);
}

static void xc_make_c_path(const char *out)
{
    int n = (int)strlen(out);

    if (n > 4) {
        char e = out[n - 4];
        if (e == '.' &&
            (out[n - 3] == 'e' || out[n - 3] == 'E') &&
            (out[n - 2] == 'x' || out[n - 2] == 'X') &&
            (out[n - 1] == 'e' || out[n - 1] == 'E'))
            n -= 4;
    }
    snprintf(xc_cpath, sizeof xc_cpath, "%.*s.c", n, out);
}

static void xc_generate(void)
{
    const char *cc = getenv("RCC_CC");
    const char *inc = getenv("RCC_X64_INC");
    const char *flags = getenv("RCC_X64_FLAGS");
    char srcdir[2048];
    char cmd[8192];
    int i, rc;

    if (!cc || !*cc)
        cc = "gcc";
    analyze();
    if (gsize > 2048)
        die("x64: global+heap over 2048 words");
    xc_make_c_path(out_path);
    xc_f = fopen(xc_cpath, "wb");
    if (!xc_f)
        die("cannot create C output");

    fputs("/* Generated by rcc --target x64.  Keep for source-level debugging. */\n"
          "#include <stdio.h>\n"
          "#include <stdint.h>\n"
          "#include <stdlib.h>\n"
          "#include <string.h>\n"
          "#include \"x64rt.h\"\n\n", xc_f);

    xc_emit_bytes("xc_strpool", strpool, strsize);
    xc_emit_bytes("xc_arena", arena, dsize);

    fprintf(xc_f, "static int (*const xfn_tab[%d])(int);\n\n", nfunc);
    for (i = 0; i < nfunc; i++)
        fprintf(xc_f, "static int xfn%d(int argc);\n", i);
    fputc('\n', xc_f);
    for (i = 0; i < nfunc; i++)
        xc_emit_func(i);

    fprintf(xc_f, "static int (*const xfn_tab[%d])(int) = {\n", nfunc);
    for (i = 0; i < nfunc; i++)
        fprintf(xc_f, "    xfn%d,\n", i);
    fputs("};\n\n", xc_f);

    fprintf(xc_f,
            "int main(void)\n"
            "{\n"
            "    int ret;\n"
            "    rt_init(%d, %d, %d, xc_arena, xc_strpool, %d);\n"
            "    ret = xfn%d(0);\n"
            "    printf(\"result=%%d ir=%%d reps=1\", ret, %d);\n"
            "    if (rt_gc_enabled)\n"
            "        printf(\" gc=%%d\", rt_gc_count);\n"
            "    printf(\" exec_ms=%%d\\n\", rt_elapsed_ms());\n"
            "    return 0;\n"
            "}\n",
            gsize, hbase, dsize, tagged, main_fid, nir);
    fclose(xc_f);
    xc_f = NULL;

    xc_exe_src_dir(srcdir, sizeof srcdir);
#if defined(_WIN32)
    /* cmd.exe strips one leading and one trailing quote from a /c command.
     * Wrap the whole command in an extra pair so a quoted compiler path
     * survives:  cmd /c ""gcc" -o ... "
     */
    snprintf(cmd, sizeof cmd,
             "\"\"%s\" -std=gnu11 -O0 -g -fno-omit-frame-pointer"
             " -o \"%s\" \"%s\" -I \"%s\" -I src -I include",
             cc, out_path, xc_cpath, srcdir);
#else
    snprintf(cmd, sizeof cmd,
             "\"%s\" -std=gnu11 -O0 -g -fno-omit-frame-pointer"
             " -o \"%s\" \"%s\" -I \"%s\" -I src -I include",
             cc, out_path, xc_cpath, srcdir);
#endif
    if (inc && *inc) {
        int used = (int)strlen(cmd);

        snprintf(cmd + used, sizeof cmd - used, " -I \"%s\"", inc);
    }
    if (flags && *flags) {
        int used = (int)strlen(cmd);

        snprintf(cmd + used, sizeof cmd - used, " %s", flags);
    }
#if defined(_WIN32)
    {
        int used = (int)strlen(cmd);

        if (used + 1 < (int)sizeof cmd) {
            cmd[used] = '"';
            cmd[used + 1] = 0;
        }
    }
#endif
    rc = system(cmd);
    if (rc != 0) {
        fprintf(stderr, "rcc: x64 compile failed (%d):\n  %s\n", rc, cmd);
        exit(1);
    }
    printf("rcc: x64 %d text, %d c, %s\n", nir, (int)strlen(xc_cpath),
           out_path);
}
