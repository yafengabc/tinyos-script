/* RV32 backend.  Included by rcc.c when building for RV32. */
#if defined(__riscv) || defined(RCC_ARCH_RV32)
/* ---- register mapping and instruction encoders ---------------------- */

enum {
    X_ZERO = 0, X_RA = 1, X_SP = 2, X_GP = 3,
    X_T0 = 5, X_T1 = 6, X_T2 = 7,
    X_S0 = 8, X_S1 = 9,
    X_A0 = 10, X_A1, X_A2, X_A3, X_A4, X_A5, X_A6, X_A7,
    X_S2 = 18, X_S3, X_S4, X_S5, X_S6, X_S7, X_S8, X_S9, X_S10, X_S11,
    X_T3 = 28, X_T4, X_T5, X_T6
};

#define GC_SP_OFF    (data_g_bytes + 0)
#define GC_FAIL_OFF  (data_g_bytes + 4)
#define GC_TOP_OFF   (data_g_bytes + 8)
#define ARENA_START_OFF (data_g_bytes + 12)
#define GC_STACK_OFF (data_g_bytes + 16)

#define HB_ALLOC 0x40000000u
#define HB_MARK  0x80000000u
#define HB_MASK  0x3fffffffu

/* Tagged dynamic-string handles: bit 29 set, low bits are the payload
 * offset.  Only emitted for images built with gsc -tags; untagged images
 * never set the tag bit. */
#define ARENA_TAG  0x20000000u
#define ARENA_MASK 0x1fffffffu

static int rreg(int n)
{
    if (n >= 0 && n <= 1)
        return X_S0 + n;
    if (n >= 2 && n <= 11)
        return X_S2 + (n - 2);
    if (n == 12)
        return X_GP;
    if (n >= 13 && n <= 15)
        return X_T0 + (n - 13);
    die("bad RIR register");
    return 0;
}

static uint32_t enc_r(uint32_t f7, int rd, int rs1, int rs2, uint32_t f3)
{
    return (f7 << 25) | ((uint32_t)rs2 << 20) | ((uint32_t)rs1 << 15) |
           (f3 << 12) | ((uint32_t)rd << 7) | 0x33;
}

static uint32_t enc_i(int32_t imm, int rd, int rs1, uint32_t f3, uint32_t op)
{
    return (((uint32_t)imm & 0xfff) << 20) | ((uint32_t)rs1 << 15) |
           (f3 << 12) | ((uint32_t)rd << 7) | op;
}

static uint32_t enc_s(int32_t imm, int rs2, int rs1, uint32_t f3)
{
    uint32_t u = (uint32_t)imm;
    return ((u >> 5 & 0x7f) << 25) | ((uint32_t)rs2 << 20) |
           ((uint32_t)rs1 << 15) | (f3 << 12) | ((u & 0x1f) << 7) | 0x23;
}

static uint32_t enc_b(int32_t off, int rs1, int rs2, uint32_t f3)
{
    uint32_t u = (uint32_t)off;
    return ((u >> 12 & 1) << 31) | ((u >> 5 & 0x3f) << 25) |
           ((uint32_t)rs2 << 20) | ((uint32_t)rs1 << 15) | (f3 << 12) |
           ((u >> 1 & 0xf) << 8) | ((u >> 11 & 1) << 7) | 0x63;
}

static uint32_t enc_j(int32_t off, int rd)
{
    uint32_t u = (uint32_t)off;
    return ((u >> 20 & 1) << 31) | ((u >> 1 & 0x3ff) << 21) |
           ((u >> 11 & 1) << 20) | ((u >> 12 & 0xff) << 12) |
           ((uint32_t)rd << 7) | 0x6f;
}

static void e_add(int rd, int rs1, int rs2) { e32(enc_r(0, rd, rs1, rs2, 0)); }
static void e_sub(int rd, int rs1, int rs2) { e32(enc_r(0x20, rd, rs1, rs2, 0)); }
static void e_mul(int rd, int rs1, int rs2) { e32(enc_r(1, rd, rs1, rs2, 0)); }
static void e_div(int rd, int rs1, int rs2) { e32(enc_r(1, rd, rs1, rs2, 4)); }
static void e_divu(int rd, int rs1, int rs2) { e32(enc_r(1, rd, rs1, rs2, 5)); }
static void e_rem(int rd, int rs1, int rs2) { e32(enc_r(1, rd, rs1, rs2, 6)); }
static void e_remu(int rd, int rs1, int rs2) { e32(enc_r(1, rd, rs1, rs2, 7)); }
static void e_slt(int rd, int rs1, int rs2) { e32(enc_r(0, rd, rs1, rs2, 2)); }
static void e_sltu(int rd, int rs1, int rs2) { e32(enc_r(0, rd, rs1, rs2, 3)); }
static void e_sltiu(int rd, int rs1, int32_t imm) { e32(enc_i(imm, rd, rs1, 3, 0x13)); }
static void e_sll(int rd, int rs1, int rs2) { e32(enc_r(0, rd, rs1, rs2, 1)); }
static void e_srl(int rd, int rs1, int rs2) { e32(enc_r(0, rd, rs1, rs2, 5)); }
static void e_sra(int rd, int rs1, int rs2) { e32(enc_r(0x20, rd, rs1, rs2, 5)); }
static void e_xor(int rd, int rs1, int rs2) { e32(enc_r(0, rd, rs1, rs2, 4)); }
static void e_or(int rd, int rs1, int rs2) { e32(enc_r(0, rd, rs1, rs2, 6)); }
static void e_and(int rd, int rs1, int rs2) { e32(enc_r(0, rd, rs1, rs2, 7)); }
static void e_addi(int rd, int rs1, int32_t imm) { e32(enc_i(imm, rd, rs1, 0, 0x13)); }
static void e_andi(int rd, int rs1, int32_t imm) { e32(enc_i(imm, rd, rs1, 7, 0x13)); }
static void e_xori(int rd, int rs1, int32_t imm) { e32(enc_i(imm, rd, rs1, 4, 0x13)); }
static void e_slli(int rd, int rs1, int sh) { e32(enc_i(sh & 31, rd, rs1, 1, 0x13)); }
static void e_srli(int rd, int rs1, int sh) { e32(enc_i(sh & 31, rd, rs1, 5, 0x13)); }
static void e_srai(int rd, int rs1, int sh) { e32(enc_i((sh & 31) | 0x400, rd, rs1, 5, 0x13)); }
static void e_lw(int rd, int32_t off, int rs1) { e32(enc_i(off, rd, rs1, 2, 0x03)); }
static void e_lhu(int rd, int32_t off, int rs1) { e32(enc_i(off, rd, rs1, 5, 0x03)); }
static void e_lbu(int rd, int32_t off, int rs1) { e32(enc_i(off, rd, rs1, 4, 0x03)); }
static void e_sw(int rs2, int32_t off, int rs1) { e32(enc_s(off, rs2, rs1, 2)); }
static void e_sh(int rs2, int32_t off, int rs1) { e32(enc_s(off, rs2, rs1, 1)); }
static void e_sb(int rs2, int32_t off, int rs1) { e32(enc_s(off, rs2, rs1, 0)); }
static void e_ecall(void) { e32(0x00000073); }
static void e_nop(void) { e_addi(X_ZERO, X_ZERO, 0); }
static void e_mv(int rd, int rs) { e_addi(rd, rs, 0); }
static void e_bne(int rs1, int rs2, int32_t off) { e32(enc_b(off, rs1, rs2, 1)); }
static void e_beq(int rs1, int rs2, int32_t off) { e32(enc_b(off, rs1, rs2, 0)); }
static void e_blt(int rs1, int rs2, int32_t off) { e32(enc_b(off, rs1, rs2, 4)); }
static void e_bge(int rs1, int rs2, int32_t off) { e32(enc_b(off, rs1, rs2, 5)); }
static void e_bltu(int rs1, int rs2, int32_t off) { e32(enc_b(off, rs1, rs2, 6)); }
static void e_bgeu(int rs1, int rs2, int32_t off) { e32(enc_b(off, rs1, rs2, 7)); }

static void e_li(int rd, int32_t v)
{
    if (v >= -2048 && v <= 2047) {
        e_addi(rd, X_ZERO, v);
        return;
    }
    {
        int32_t hi = (v + 0x800) >> 12;
        int32_t lo = v - (hi << 12);
        e32(((uint32_t)hi & 0xfffff) << 12 | ((uint32_t)rd << 7) | 0x37);
        if (lo)
            e_addi(rd, rd, lo);
    }
}

static int pc_label_for(int pc)
{
    int l;
    if (pc < 0 || pc >= PC_MAX)
        die("pc out of range");
    if (pc_label[pc] != PC_LABEL_NONE) {
        int lbl = (int)pc_label[pc];
        if (emit_pass == 2 && !label_seen[lbl]) {
            l = alloc_label();
            label_seen[lbl] = 1;
            if (l != lbl)
                die("label order mismatch");
        }
        return lbl;
    }
    l = alloc_label();
    if (l >= (int)PC_LABEL_NONE)
        die("too many labels");
    pc_label[pc] = (uint16_t)l;
    return l;
}

static void e_la(int rd, int label)
{
    if (emit_pass == 1) {
        text_len += 8;
        return;
    }
    {
        int32_t d = label_off[label] - text_len;
        int32_t hi = (d + 0x800) >> 12;
        int32_t lo = d - (hi << 12);
        e32(((uint32_t)hi & 0xfffff) << 12 | ((uint32_t)rd << 7) | 0x17);
        e_addi(rd, rd, lo);
    }
}

static void e_call(int label)
{
    if (emit_pass == 1) {
        text_len += 8;
        return;
    }
    {
        int32_t d = label_off[label] - text_len;
        int32_t hi = (d + 0x800) >> 12;
        int32_t lo = d - (hi << 12);
        e32(((uint32_t)hi & 0xfffff) << 12 | ((uint32_t)X_RA << 7) | 0x17);
        e32(enc_i(lo, X_RA, X_RA, 0, 0x67));
    }
}

static void e_j(int label)
{
    if (emit_pass == 1) {
        text_len += 4;
        return;
    }
    e32(enc_j(label_off[label] - text_len, X_ZERO));
}

static void e_branch_to(int f3, int rs1, int rs2, int label)
{
    if (emit_pass == 1) {
        text_len += 4;
        return;
    }
    e32(enc_b(label_off[label] - text_len, rs1, rs2, (uint32_t)f3));
}

/* Branch when the condition is true, using an inverted near branch over a
 * JAL, so only the ±1 MiB JAL range matters. */
static void cond_jump(int inv_f3, int rs1, int rs2, int target)
{
    int skip = new_label();
    e_branch_to(inv_f3, rs1, rs2, skip);
    e_j(target);
    bind_label(skip);
}

static void cond_jump_zero(int rs, int target)
{
    int skip = new_label();
    e_branch_to(1, rs, X_ZERO, skip);     /* bne rs, zero, skip */
    e_j(target);
    bind_label(skip);
}

/* Mask a (possibly tagged) string handle in place.  Emitted as nothing for
 * untagged images, so their code is byte-for-byte unchanged. */
static void e_smask(int reg)
{
    int skip;

    if (!tag_code)
        return;
    skip = new_label();
    e_branch_to(4, reg, X_ZERO, skip);       /* blt reg, zero, skip */
    e_li(X_T5, ARENA_TAG);
    e_and(X_T5, reg, X_T5);
    e_branch_to(0, X_T5, X_ZERO, skip);      /* beq, no tag */
    e_li(X_T5, ARENA_MASK);
    e_and(reg, reg, X_T5);
    bind_label(skip);
}

/* Convert a raw arena payload offset in reg to a tagged handle. */
static void e_tag(int reg)
{
    if (!tag_code)
        return;
    e_li(X_T5, ARENA_TAG);
    e_or(reg, reg, X_T5);
}

/* ---- emission -------------------------------------------------------- */

static int L_bounds, L_pi, L_pin, L_picommon, L_par, L_capture, L_gc;
static int L_scmp, L_slen, L_scpy, L_scat, L_atoi;
static int L_join, L_slice, L_salloc, L_bcopy, L_pchar, L_functab;
static int L_agc;
static int L_fmul, L_fdiv, L_fix, L_fixn0, L_fixn;
static int rodata_msg, rodata_p10, rodata_empty, rodata_panic;
static int data_bss_size;

static int func_label_for(int fid)
{
    int l;
    if (func_label[fid] >= 0) {
        if (emit_pass == 2 && !label_seen[func_label[fid]]) {
            l = alloc_label();
            label_seen[func_label[fid]] = 1;
            if (l != func_label[fid])
                die("label order mismatch");
        }
        return func_label[fid];
    }
    l = alloc_label();
    func_label[fid] = l;
    return l;
}

static int func_epi[FUNC_MAX];

static void emit_prologue(int fid, int frame, int argc)
{
    int i;
    bind_label(func_label_for(fid));
    e_addi(X_SP, X_SP, -frame);
    e_sw(X_RA, 0, X_SP);
    for (i = 0; i < 12; i++)
        e_sw(rreg(i), 4 + 4 * i, X_SP);
    e_sw(X_GP, 52, X_SP);
    if (argc > 0) {
        int n = argc > 13 ? 13 : argc;
        e_la(X_T3, data_argbuf);
        for (i = 0; i < n; i++)
            e_lw(rreg(i), 4 * i, X_T3);
    }
}

static void emit_epilogue(int fid, int frame)
{
    int i;
    bind_label(func_epi[fid]);
    e_lw(X_RA, 0, X_SP);
    for (i = 0; i < 12; i++)
        e_lw(rreg(i), 4 + 4 * i, X_SP);
    e_lw(X_GP, 52, X_SP);
    e_addi(X_SP, X_SP, frame);
    e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));      /* ret */
}

static void emit_native(int op, int id, int a0, int a1, int a2, int dst)
{
    int d = (op == R_NATIVER) ? dst : -1;
    int r0 = a0 < 0 ? X_ZERO : rreg(a0);
    int r1 = a1 < 0 ? X_ZERO : rreg(a1);
    int r2 = a2 < 0 ? X_ZERO : rreg(a2);
    switch (id) {
    case 0: /* gpio_count */
        e_li(X_A0, 0); e_li(X_A1, 0); e_li(X_A2, 0); e_li(X_A7, 26); e_ecall();
        if (d >= 0) e_mv(rreg(d), X_A0);
        break;
    case 1: /* gpio_mode */
        e_li(X_A0, 1); e_mv(X_A1, r0); e_mv(X_A2, r1); e_li(X_A7, 26); e_ecall();
        break;
    case 2: /* gpio_write */
        e_li(X_A0, 2); e_mv(X_A1, r0); e_mv(X_A2, r1); e_li(X_A7, 26); e_ecall();
        break;
    case 3: /* gpio_read */
        e_li(X_A0, 3); e_mv(X_A1, r0); e_li(X_A2, 0); e_li(X_A7, 26); e_ecall();
        if (d >= 0) e_mv(rreg(d), X_A0);
        break;
    case 4: /* adc_count */
        e_li(X_A0, 0); e_li(X_A1, 0); e_li(X_A7, 27); e_ecall();
        if (d >= 0) e_mv(rreg(d), X_A0);
        break;
    case 5: /* adc_read */
        e_li(X_A0, 1); e_mv(X_A1, r0); e_li(X_A7, 27); e_ecall();
        if (d >= 0) e_mv(rreg(d), X_A0);
        break;
    case 6: /* pwm_count */
        e_li(X_A0, 0); e_li(X_A1, 0); e_li(X_A7, 40); e_ecall();
        if (d >= 0) e_mv(rreg(d), X_A0);
        break;
    case 7: /* pwm_set */
        e_la(X_T3, data_pwmreq);
        e_sw(r0, 0, X_T3);
        e_sw(r1, 4, X_T3);
        e_sw(r2, 8, X_T3);
        e_li(X_A0, 1); e_la(X_A1, data_pwmreq); e_li(X_A2, 0); e_li(X_A7, 40); e_ecall();
        break;
    case 8: /* pwm_off */
        e_li(X_A0, 2); e_mv(X_A1, r0); e_li(X_A2, 0); e_li(X_A7, 40); e_ecall();
        break;
    case 9: /* sleep */
        e_mv(X_A0, r0); e_li(X_A7, 8); e_ecall();
        break;
    case 10: /* uptime */
        e_li(X_A7, 9); e_ecall();
        if (d >= 0) e_mv(rreg(d), X_A0);
        break;
    case 11: /* run(path) -> spawn + wait, return exit code */
        e_la(X_A0, data_arena);
        e_add(X_A0, X_A0, r0);
        e_li(X_A1, 0);
        e_li(X_A2, 0);
        e_li(X_A7, 3);                 /* SYS_EXEC */
        e_ecall();
        {
            int skip = new_label();
            e_branch_to(4, X_A0, X_ZERO, skip);   /* pid < 0 */
            e_li(X_A7, 12);                       /* SYS_WAIT */
            e_ecall();
            bind_label(skip);
        }
        if (d >= 0) e_mv(rreg(d), X_A0);
        break;
    default:
        die("bad native id");
    }
}


/* Native calls that take three arguments plus a result read them from the
 * shared argument buffer (ARG), like normal calls do. */
static void e_arg_val(int rd, int idx)
{
    e_la(X_T3, data_argbuf);
    e_lw(rd, idx * 4, X_T3);
}

static void e_arg_ptr(int rd, int idx)
{
    e_la(X_T3, data_argbuf);
    e_lw(rd, idx * 4, X_T3);
    e_la(X_T4, data_arena);
    e_add(rd, X_T4, rd);
}

static void emit_native_argbuf(int id, int dst)
{
    switch (id) {
    case 12: /* open(path) */
        e_arg_ptr(X_A0, 0);
        e_li(X_A7, 4);
        e_ecall();
        break;
    case 13: /* create(path) */
        e_arg_ptr(X_A0, 0);
        e_li(X_A7, 11);
        e_ecall();
        break;
    case 14: /* read(fd, buf, len) */
        e_arg_val(X_A0, 0);
        e_arg_ptr(X_A1, 1);
        e_arg_val(X_A2, 2);
        e_li(X_A7, 2);
        e_ecall();
        break;
    case 15: /* write(fd, buf, len) */
        e_arg_val(X_A0, 0);
        e_arg_ptr(X_A1, 1);
        e_arg_val(X_A2, 2);
        e_li(X_A7, 1);
        e_ecall();
        break;
    case 16: /* close(fd) */
        e_arg_val(X_A0, 0);
        e_li(X_A7, 5);
        e_ecall();
        break;
    case 17: /* unlink(path) */
        e_arg_ptr(X_A0, 0);
        e_li(X_A7, 31);
        e_ecall();
        break;
    case 18: /* capture(path, buf, cap) */
        e_arg_ptr(X_A0, 0);
        e_arg_ptr(X_A1, 1);
        e_arg_val(X_A2, 2);
        e_call(L_capture);
        break;
    case 19: /* readdir(index, buf, len) */
        e_arg_val(X_A0, 0);
        e_arg_ptr(X_A1, 1);
        e_arg_val(X_A2, 2);
        e_li(X_A7, 6);
        e_ecall();
        break;
    case 20: { /* isdir(path) */
        int no = new_label(), yes = new_label(), done = new_label();
        e_arg_ptr(X_A0, 0);
        e_la(X_A1, data_statbuf);
        e_li(X_A7, 18);                 /* SYS_STAT */
        e_ecall();
        e_branch_to(4, X_A0, X_ZERO, no);
        e_la(X_T3, data_statbuf);
        e_lbu(X_A0, 4, X_T3);
        e_li(X_T3, 1);
        e_branch_to(0, X_A0, X_T3, yes);
        e_li(X_A0, 0);
        e_j(done);
        bind_label(no);
        e_li(X_A0, -1);
        e_j(done);
        bind_label(yes);
        e_li(X_A0, 1);
        bind_label(done);
        break;
    }
    case 21: /* yield() */
        e_li(X_A7, 13);
        e_ecall();
        e_li(X_A0, 0);
        break;
    case 22: /* ready(fd): one non-blocking poll */
        e_arg_val(X_T0, 0);
        e_addi(X_SP, X_SP, -8);
        e_sw(X_T0, 0, X_SP);          /* fd */
        e_li(X_T0, 1);
        e_sw(X_T0, 4, X_SP);          /* events=POLLIN, revents=0 */
        e_mv(X_A0, X_SP);
        e_li(X_A1, 1);
        e_li(X_A7, 37);               /* SYS_POLL */
        e_ecall();
        e_lbu(X_A0, 6, X_SP);         /* revents low byte */
        e_addi(X_SP, X_SP, 8);
        break;
    default:
        die("bad argbuf native");
    }
    if (dst >= 0)
        e_mv(rreg(dst), X_A0);
}

/* Scan the free list for a block of at least need words and allocate it.
 * Jumps to done on success (payload in rreg(d)) or fail_label on exhaustion.
 * Clobbers t3-t6 and a0-a4; RIR values live in s0..s11/gp/t0..t2. */
static void emit_alloc_scan(int a, int d, int fail_label, int done_label)
{
    int loop = new_label(), next = new_label(), nosplit = new_label();
    int zloop = new_label(), alloc_done = new_label(), zloop_setup = new_label();

    e_addi(X_T6, rreg(a), 1);           /* header + payload */
    e_li(X_T3, hbase);
    e_li(X_A3, gsize);
    e_li(X_A4, 2);
    bind_label(loop);
    e_branch_to(7, X_T3, X_A3, fail_label);  /* p >= gsize */
    e_la(X_A0, data_g);
    e_slli(X_A1, X_T3, 2);
    e_add(X_A0, X_A0, X_A1);
    e_lw(X_T4, 0, X_A0);                /* header */
    e_li(X_A1, HB_MASK);
    e_and(X_T5, X_T4, X_A1);            /* size */
    e_branch_to(0, X_T5, X_ZERO, fail_label); /* corrupt/zero size */
    e_li(X_A1, HB_ALLOC);
    e_and(X_A1, X_T4, X_A1);
    e_branch_to(1, X_A1, X_ZERO, next); /* allocated */
    e_branch_to(6, X_T5, X_T6, next);   /* size < need */
    /* found: split if remainder >= 2 words */
    e_sub(X_A0, X_T5, X_T6);
    e_branch_to(6, X_A0, X_A4, nosplit);
    e_li(X_A1, HB_ALLOC);
    e_or(X_A1, X_T6, X_A1);
    e_la(X_A2, data_g);
    e_slli(X_A4, X_T3, 2);
    e_add(X_A2, X_A2, X_A4);
    e_sw(X_A1, 0, X_A2);
    e_add(X_A1, X_T3, X_T6);
    e_slli(X_A1, X_A1, 2);
    e_la(X_A2, data_g);
    e_add(X_A1, X_A1, X_A2);
    e_sw(X_A0, 0, X_A1);                /* remainder header */
    e_j(zloop_setup);
    bind_label(nosplit);
    e_mv(X_T6, X_T5);
    e_li(X_A1, HB_ALLOC);
    e_or(X_A1, X_T6, X_A1);
    e_la(X_A2, data_g);
    e_slli(X_A4, X_T3, 2);
    e_add(X_A2, X_A2, X_A4);
    e_sw(X_A1, 0, X_A2);
    bind_label(zloop_setup);
    /* zero payload: data_g + (p+1)*4, need-1 words */
    e_addi(X_A0, X_T3, 1);
    e_slli(X_A0, X_A0, 2);
    e_la(X_A1, data_g);
    e_add(X_A0, X_A0, X_A1);
    e_addi(X_A1, X_T6, -1);
    bind_label(zloop);
    e_branch_to(0, X_A1, X_ZERO, alloc_done);
    e_sw(X_ZERO, 0, X_A0);
    e_addi(X_A0, X_A0, 4);
    e_addi(X_A1, X_A1, -1);
    e_j(zloop);
    bind_label(alloc_done);
    e_addi(rreg(d), X_T3, 1);
    e_j(done_label);
    bind_label(next);
    e_add(X_T3, X_T3, X_T5);
    e_j(loop);
}

static void emit_insn(int fid, int pc)
{
    int op = ir_op(pc);
    int a = ir_a(pc), b = ir_b(pc), c = ir_c(pc), d = ir_d(pc);
    int rd, rs1, rs2;
    switch (op) {
    case R_CONST: e_li(rreg(d), a); break;
    case R_MOV: e_mv(rreg(d), rreg(a)); break;
    case R_ADD: e_add(rreg(d), rreg(a), rreg(b)); break;
    case R_SUB: e_sub(rreg(d), rreg(a), rreg(b)); break;
    case R_MUL: e_mul(rreg(d), rreg(a), rreg(b)); break;
    case R_DIV: {
        /* RV32's div raises no exception: x/0 gives -1, which disagrees with
         * rvm and the ARM backend.  Guard zero the same way R_MOD does.
         * INT_MIN / -1 already yields INT_MIN on RV32 hardware. */
        int nz = new_label(), end = new_label();
        e_branch_to(1, rreg(b), X_ZERO, nz);
        e_li(rreg(d), 0);
        e_j(end);
        bind_label(nz);
        e_div(rreg(d), rreg(a), rreg(b));
        bind_label(end);
        break;
    }
    case R_MOD: {
        int nz = new_label(), end = new_label();
        e_branch_to(1, rreg(b), X_ZERO, nz);
        e_li(rreg(d), 0);
        e_j(end);
        bind_label(nz);
        e_rem(rreg(d), rreg(a), rreg(b));
        bind_label(end);
        break;
    }
    case R_LT: e_slt(rreg(d), rreg(a), rreg(b)); break;
    case R_GT: e_slt(rreg(d), rreg(b), rreg(a)); break;
    case R_EQ:
        e_xor(rreg(d), rreg(a), rreg(b));
        e_sltiu(rreg(d), rreg(d), 1);
        break;
    case R_NE:
        e_xor(rreg(d), rreg(a), rreg(b));
        e_sltu(rreg(d), X_ZERO, rreg(d));
        break;
    case R_LE:
        e_slt(rreg(d), rreg(b), rreg(a));
        e_xori(rreg(d), rreg(d), 1);
        break;
    case R_GE:
        e_slt(rreg(d), rreg(a), rreg(b));
        e_xori(rreg(d), rreg(d), 1);
        break;
    case R_JZ: cond_jump_zero(rreg(a), pc_label_for(b)); break;
    case R_JMP: e_j(pc_label_for(a)); break;
    case R_RET:
        e_mv(X_A0, rreg(a));
        e_j(func_epi[fid]);
        break;
    case R_HALT:
        e_li(X_A0, 0);
        e_li(X_A7, 0);
        e_ecall();
        break;
    case R_LOADG:
        e_la(X_T3, data_g);
        e_lw(rreg(d), a * 4, X_T3);
        break;
    case R_STOREG:
        e_la(X_T3, data_g);
        e_sw(rreg(b), a * 4, X_T3);
        break;
    case R_LOADA:
    case R_STOREA:
    case R_STOREA_I: {
        int lim = (op == R_LOADA) ? c : d;
        int ok = new_label();
        e_li(X_T3, lim);
        e_branch_to(6, rreg(b), X_T3, ok);  /* bltu idx, len, ok */
        e_call(L_bounds);
        bind_label(ok);
        e_la(X_T4, data_g);
        if (a) {
            e_li(X_T5, a * 4);
            e_add(X_T4, X_T4, X_T5);
        }
        e_slli(X_T3, rreg(b), 2);
        e_add(X_T4, X_T4, X_T3);
        if (op == R_LOADA)
            e_lw(rreg(d), 0, X_T4);
        else if (op == R_STOREA)
            e_sw(rreg(c), 0, X_T4);
        else {
            e_li(X_T6, c);
            e_sw(X_T6, 0, X_T4);
        }
        break;
    }
    case R_PRINT:
        e_mv(X_A0, rreg(a));
        e_call(L_pi);
        break;
    case R_PRINTV:
        e_mv(X_A0, rreg(a));
        e_call(L_pin);
        break;
    case R_PRINTS: {
        int n = 0;
        int off = a;
        if (off >= 0 && off < strsize) {
            while (off + n < strsize && strpool[off + n])
                n++;
        }
        e_la(X_A1, data_strpool);
        if (off) {
            e_li(X_T3, off);
            e_add(X_A1, X_A1, X_T3);
        }
        e_li(X_A2, n);
        e_li(X_A0, 1);
        e_li(X_A7, 1);
        e_ecall();
        break;
    }
    case R_PRINTN:
        e_la(X_A1, data_strpool);
        if (a) {
            e_li(X_T3, a);
            e_add(X_A1, X_A1, X_T3);
        }
        e_li(X_A2, b);
        e_li(X_A0, 1);
        e_li(X_A7, 1);
        e_ecall();
        break;
    case R_PRINTSTR:
        e_mv(X_A0, rreg(a));
        e_call(L_par);
        break;
    case R_ARG:
        e_la(X_T3, data_argbuf);
        e_sw(rreg(b), a * 4, X_T3);
        break;
    case R_CALL:
        e_call(func_label_for(a));
        e_mv(rreg(b), X_A0);
        break;
    case R_CALLR: {
        int bad = new_label(), ok = new_label();

        e_mv(X_A3, rreg(a));              /* function value = id + 1 */
        e_addi(X_T0, X_A3, -1);
        e_li(X_T3, nfunc);
        e_branch_to(7, X_T0, X_T3, bad);  /* idx >= nfunc (unsigned) */
        e_la(X_T1, L_functab);
        e_slli(X_T2, X_T0, 2);
        e_add(X_T1, X_T1, X_T2);
        e_lw(X_T2, 0, X_T1);
        e_la(X_T1, L_functab);
        e_add(X_T2, X_T1, X_T2);
        e32(enc_i(0, X_RA, X_T2, 0, 0x67));
        e_mv(rreg(b), X_A0);
        e_j(ok);
        bind_label(bad);
        e_li(X_A0, 9);
        e_call(L_pi);
        e_li(X_A0, 1);
        e_li(X_A7, 0);
        e_ecall();
        bind_label(ok);
        break;
    }
    case R_PANICSET:
        e_la(X_T0, data_panic);
        e_sw(rreg(a), 0, X_T0);
        e_li(X_T1, b);
        e_sw(X_T1, 4, X_T0);
        e_li(X_T1, 1);
        e_sw(X_T1, 8, X_T0);
        break;
    case R_PANICJ:
        e_la(X_T0, data_panic);
        e_lw(X_T1, 8, X_T0);
        cond_jump(0, X_T1, X_ZERO, pc_label_for(a));
        break;
    case R_RECOVER:
        e_la(X_T0, data_panic);
        e_lw(X_T1, 8, X_T0);
        e_sw(X_ZERO, 8, X_T0);
        e_mv(rreg(d), X_T1);
        break;
    case R_PANICEND: {
        int num = new_label(), done = new_label();

        e_la(X_A1, rodata_panic);
        e_li(X_A0, 1);
        e_li(X_A2, 7);
        e_li(X_A7, 1);
        e_ecall();
        e_la(X_T0, data_panic);
        e_lw(X_T1, 4, X_T0);
        e_lw(X_A0, 0, X_T0);
        e_li(X_T2, 2);
        e_branch_to(1, X_T1, X_T2, num);
        e_call(L_par);
        e_j(done);
        bind_label(num);
        e_call(L_pin);
        bind_label(done);
        e_li(X_A0, 10);
        e_call(L_pchar);
        e_li(X_A0, 1);
        e_li(X_A7, 0);
        e_ecall();
        break;
    }
    case R_LOADL:
        e_lw(rreg(d), 56 + 4 * a, X_SP);
        break;
    case R_STOREL:
        e_sw(rreg(a), 56 + 4 * b, X_SP);
        break;
    case R_INC: e_addi(rreg(d), rreg(a), 1); break;
    case R_DEC: e_addi(rreg(d), rreg(a), -1); break;
    case R_ADDI:
        e_li(X_T3, b);
        e_add(rreg(d), rreg(a), X_T3);
        break;
    case R_SUBI:
        e_li(X_T3, b);
        e_sub(rreg(d), rreg(a), X_T3);
        break;
    case R_MULI:
        e_li(X_T3, b);
        e_mul(rreg(d), rreg(a), X_T3);
        break;
    case R_JLT: cond_jump(5, rreg(a), rreg(b), pc_label_for(c)); break;
    case R_JGE: cond_jump(4, rreg(a), rreg(b), pc_label_for(c)); break;
    case R_JGT: cond_jump(5, rreg(b), rreg(a), pc_label_for(c)); break;
    case R_JLE: cond_jump(4, rreg(b), rreg(a), pc_label_for(c)); break;
    case R_JEQ: cond_jump(1, rreg(a), rreg(b), pc_label_for(c)); break;
    case R_JNE: cond_jump(0, rreg(a), rreg(b), pc_label_for(c)); break;
    case R_JLT_I:
        e_li(X_T3, b);
        cond_jump(5, rreg(a), X_T3, pc_label_for(c));
        break;
    case R_JGE_I:
        e_li(X_T3, b);
        cond_jump(4, rreg(a), X_T3, pc_label_for(c));
        break;
    case R_JGT_I:
        e_li(X_T3, b);
        cond_jump(5, X_T3, rreg(a), pc_label_for(c));
        break;
    case R_JLE_I:
        e_li(X_T3, b);
        cond_jump(4, X_T3, rreg(a), pc_label_for(c));
        break;
    case R_JEQ_I:
        e_li(X_T3, b);
        cond_jump(1, rreg(a), X_T3, pc_label_for(c));
        break;
    case R_JNE_I:
        e_li(X_T3, b);
        cond_jump(0, rreg(a), X_T3, pc_label_for(c));
        break;
    case R_NOP: e_nop(); break;
    case R_LOADD:
        e_slli(X_T3, rreg(a), 2);
        if (b)
            e_addi(X_T3, X_T3, b * 4);
        e_la(X_T4, data_g);
        e_add(X_T3, X_T4, X_T3);
        e_lw(rreg(d), 0, X_T3);
        break;
    case R_STORED:
        e_slli(X_T3, rreg(a), 2);
        if (b)
            e_addi(X_T3, X_T3, b * 4);
        e_la(X_T4, data_g);
        e_add(X_T3, X_T4, X_T3);
        e_sw(rreg(c), 0, X_T3);
        break;
    case R_SHLI: e_slli(rreg(d), rreg(a), b); break;
    case R_SHRI: e_srai(rreg(d), rreg(a), b); break;
    case R_BOUNDS: {
        int ok = new_label();
        e_li(X_T3, b);
        e_branch_to(6, rreg(a), X_T3, ok);
        e_call(L_bounds);
        bind_label(ok);
        break;
    }
    case R_LOADB:
    case R_STOREB: {
        int fail = new_label(), ok = new_label();
        e_branch_to(4, rreg(b), X_ZERO, fail);   /* blt idx, zero, fail */
        e_li(X_T4, a);
        e_add(X_T4, X_T4, rreg(b));
        e_smask(X_T4);
        e_li(X_T3, dsize);
        e_branch_to(6, X_T4, X_T3, ok);          /* bltu base+idx, dsize, ok */
        bind_label(fail);
        e_call(L_bounds);
        bind_label(ok);
        e_la(X_T3, data_arena);
        e_add(X_T4, X_T3, X_T4);
        if (op == R_LOADB)
            e_lbu(rreg(d), 0, X_T4);
        else
            e_sb(rreg(c), 0, X_T4);
        break;
    }
    case R_STRLEN:
        e_mv(X_A0, rreg(a));
        e_call(L_slen);
        e_mv(rreg(d), X_A0);
        break;
    case R_STRCMP:
        e_mv(X_A0, rreg(a));
        e_mv(X_A1, rreg(b));
        e_call(L_scmp);
        e_mv(rreg(d), X_A0);
        break;
    case R_STRCPY:
        e_mv(X_A0, rreg(a));
        e_mv(X_A1, rreg(b));
        e_mv(X_A2, rreg(c));
        e_call(L_scpy);
        e_mv(rreg(d), X_A0);
        break;
    case R_STRCAT:
        e_mv(X_A0, rreg(a));
        e_mv(X_A1, rreg(b));
        e_mv(X_A2, rreg(c));
        e_call(L_scat);
        e_mv(rreg(d), X_A0);
        break;
    case R_ATOI:
        e_mv(X_A0, rreg(a));
        e_call(L_atoi);
        e_mv(rreg(d), X_A0);
        break;
    case R_STRALLOC:
        e_mv(X_A0, rreg(a));
        e_call(L_salloc);
        e_la(X_T3, data_arena);
        e_sub(rreg(d), X_A0, X_T3);
        e_tag(rreg(d));
        break;
    case R_FMUL:
        e_mv(X_A0, rreg(a));
        e_mv(X_A1, rreg(b));
        e_call(L_fmul);
        e_mv(rreg(d), X_A0);
        break;
    case R_FDIV:
        e_mv(X_A0, rreg(a));
        e_mv(X_A1, rreg(b));
        e_call(L_fdiv);
        e_mv(rreg(d), X_A0);
        break;
    case R_PRINTFIX:
        e_mv(X_A0, rreg(a));
        e_call(L_fix);
        break;
    case R_PRINTFIXV:
        e_mv(X_A0, rreg(a));
        e_call(L_fixn0);
        break;
    case R_PRINTFIXN:
        e_mv(X_A0, rreg(a));
        e_li(X_A1, b);
        e_call(L_fixn);
        break;
    case R_ALLOC: {
        int retry = new_label(), fail = new_label(), done = new_label();

        emit_alloc_scan(a, d, retry, done);
        bind_label(retry);
        e_call(L_gc);
        emit_alloc_scan(a, d, fail, done);
        bind_label(fail);
        e_li(rreg(d), 0);
        bind_label(done);
        break;
    }
    case R_MEMCPY: {
        int loop = new_label(), done = new_label();

        e_la(X_T3, data_g);
        e_slli(X_T4, rreg(b), 2);
        e_add(X_T3, X_T3, X_T4);             /* src */
        e_la(X_T4, data_g);
        e_slli(X_T5, rreg(a), 2);
        e_add(X_T4, X_T4, X_T5);             /* dst */
        e_mv(X_T5, rreg(c));
        bind_label(loop);
        e_branch_to(0, X_T5, X_ZERO, done);
        e_lw(X_T6, 0, X_T3);
        e_sw(X_T6, 0, X_T4);
        e_addi(X_T3, X_T3, 4);
        e_addi(X_T4, X_T4, 4);
        e_addi(X_T5, X_T5, -1);
        e_j(loop);
        bind_label(done);
        break;
    }
    case R_MEMSET: {
        int loop = new_label(), done = new_label();

        e_la(X_T4, data_g);
        e_slli(X_T5, rreg(a), 2);
        e_add(X_T4, X_T4, X_T5);
        e_mv(X_T5, rreg(c));
        bind_label(loop);
        e_branch_to(0, X_T5, X_ZERO, done);
        e_sw(rreg(b), 0, X_T4);
        e_addi(X_T4, X_T4, 4);
        e_addi(X_T5, X_T5, -1);
        e_j(loop);
        bind_label(done);
        break;
    }
    case R_PANIC:
        e_mv(X_A0, rreg(a));
        e_call(L_pi);                   /* print the code, then exit */
        e_li(X_A0, 1);
        e_li(X_A7, 0);
        e_ecall();
        break;
    case R_AND: e_and(rreg(d), rreg(a), rreg(b)); break;
    case R_OR: e_or(rreg(d), rreg(a), rreg(b)); break;
    case R_XOR: e_xor(rreg(d), rreg(a), rreg(b)); break;
    case R_ANDNOT:
        e_xori(X_T3, rreg(b), -1);
        e_and(rreg(d), rreg(a), X_T3);
        break;
    case R_SHL: {
        int big = new_label(), done = new_label();

        e_li(X_T3, 32);
        e_branch_to(7, rreg(b), X_T3, big);   /* count >= 32 (unsigned) */
        e_sll(rreg(d), rreg(a), rreg(b));
        e_j(done);
        bind_label(big);
        e_li(rreg(d), 0);
        bind_label(done);
        break;
    }
    case R_SHR: {
        int big = new_label(), done = new_label();

        e_li(X_T3, 32);
        e_branch_to(7, rreg(b), X_T3, big);
        e_sra(rreg(d), rreg(a), rreg(b));
        e_j(done);
        bind_label(big);
        e_srai(rreg(d), rreg(a), 31);         /* all sign bits */
        bind_label(done);
        break;
    }
    case R_STRJOIN:
        e_mv(X_A0, rreg(a));
        e_mv(X_A1, rreg(b));
        e_call(L_join);
        e_mv(rreg(d), X_A0);
        break;
    case R_STRSLICE:
        e_mv(X_A0, rreg(a));
        e_mv(X_A1, rreg(b));
        e_mv(X_A2, rreg(c));
        e_call(L_slice);
        e_mv(rreg(d), X_A0);
        break;
    case R_PUTCHAR:
        e_mv(X_A0, rreg(a));
        e_call(L_pchar);
        break;
    case R_NATIVEC:
        emit_native_argbuf(a, b);
        break;
    case R_NATIVE:
    case R_NATIVER:
        emit_native(op, a, b, c, op == R_NATIVE ? d : -1,
                    op == R_NATIVER ? d : -1);
        break;
    default:
        die("unknown opcode");
    }
    (void)rs1;
    (void)rs2;
    (void)rd;
}

static void emit_function(int fid)
{
    int frame = frame_for(fid);
    int pc;
    int epi = new_label();
    func_epi[fid] = epi;
    emit_prologue(fid, frame, max_argc[fid]);
    for (pc = func_start[fid]; pc < func_end[fid]; pc++) {
        int l = pc_label_for(pc);
        if (label_off[l] < 0)
            bind_label(l);
        emit_insn(fid, pc);
    }
    emit_epilogue(fid, frame);
}

/* ---- runtime helpers ------------------------------------------------ */

static void emit_string_helpers(void)
{
    int ret, loop;
    bind_label(L_slen);
    e_smask(X_A0);
    ret = new_label();
    loop = new_label();
    e_li(X_T0, 0);
    e_branch_to(4, X_A0, X_ZERO, ret);
    e_la(X_T1, data_arena);
    e_add(X_T1, X_T1, X_A0);
    e_li(X_T2, dsize);
    e_sub(X_T2, X_T2, X_A0);
    bind_label(loop);
    e_branch_to(5, X_T0, X_T2, ret);
    e_lbu(X_T3, 0, X_T1);
    e_branch_to(0, X_T3, X_ZERO, ret);
    e_addi(X_T1, X_T1, 1);
    e_addi(X_T0, X_T0, 1);
    e_j(loop);
    bind_label(ret);
    e_mv(X_A0, X_T0);
    e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));

    bind_label(L_scmp);
    e_smask(X_A0);
    e_smask(X_A1);
    {
        int aempty = new_label(), aok = new_label();
        int bempty = new_label(), bok = new_label();
        int minl = new_label(), mind = new_label();
        int l = new_label(), eq = new_label(), diff = new_label(), less = new_label();
        e_li(X_T3, dsize);
        e_la(X_T1, data_arena);
        e_branch_to(4, X_A0, X_ZERO, aempty);
        e_branch_to(5, X_A0, X_T3, aempty);
        e_add(X_T1, X_T1, X_A0);
        e_sub(X_T4, X_T3, X_A0);
        e_j(aok);
        bind_label(aempty);
        e_la(X_T1, rodata_empty);
        e_li(X_T4, 1);
        bind_label(aok);
        e_la(X_T2, data_arena);
        e_branch_to(4, X_A1, X_ZERO, bempty);
        e_branch_to(5, X_A1, X_T3, bempty);
        e_add(X_T2, X_T2, X_A1);
        e_sub(X_T5, X_T3, X_A1);
        e_j(bok);
        bind_label(bempty);
        e_la(X_T2, rodata_empty);
        e_li(X_T5, 1);
        bind_label(bok);
        e_branch_to(4, X_T4, X_T5, minl);
        e_mv(X_T3, X_T5);
        e_j(mind);
        bind_label(minl);
        e_mv(X_T3, X_T4);
        bind_label(mind);
        e_li(X_T0, 0);
        bind_label(l);
        e_branch_to(5, X_T0, X_T3, eq);
        e_lbu(X_T4, 0, X_T1);
        e_lbu(X_T5, 0, X_T2);
        e_branch_to(1, X_T4, X_T5, diff);
        e_branch_to(0, X_T4, X_ZERO, eq);
        e_addi(X_T1, X_T1, 1);
        e_addi(X_T2, X_T2, 1);
        e_addi(X_T0, X_T0, 1);
        e_j(l);
        bind_label(diff);
        e_branch_to(6, X_T4, X_T5, less);
        e_li(X_A0, 1);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
        bind_label(less);
        e_li(X_A0, -1);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
        bind_label(eq);
        e_li(X_A0, 0);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
    }

    bind_label(L_scpy);
    e_smask(X_A0);
    e_smask(X_A1);
    {
        int r = new_label(), z = new_label(), src = new_label();
        int l = new_label(), term = new_label(), nn = new_label();
        e_addi(X_SP, X_SP, -32);
        e_sw(X_RA, 28, X_SP);
        e_sw(X_A0, 0, X_SP);
        e_sw(X_A1, 4, X_SP);
        e_sw(X_A2, 8, X_SP);
        e_mv(X_A0, X_A1);
        e_call(L_slen);
        e_mv(X_A3, X_A0);
        e_lw(X_A0, 0, X_SP);
        e_lw(X_A1, 4, X_SP);
        e_lw(X_A2, 8, X_SP);
        e_branch_to(4, X_A0, X_ZERO, r);
        e_li(X_T0, dsize);
        e_branch_to(5, X_A0, X_T0, r);
        e_branch_to(5, X_ZERO, X_A2, r);
        e_addi(X_T4, X_A2, -1);
        e_branch_to(4, X_T4, X_A3, nn);
        e_mv(X_T4, X_A3);
        bind_label(nn);
        e_la(X_T1, data_arena);
        e_branch_to(4, X_A1, X_ZERO, z);
        e_add(X_T1, X_T1, X_A1);
        e_j(src);
        bind_label(z);
        e_li(X_T4, 0);
        bind_label(src);
        e_la(X_T2, data_arena);
        e_add(X_T2, X_T2, X_A0);
        e_la(X_T6, data_arena);
        e_li(X_T5, dsize);
        e_add(X_T6, X_T6, X_T5);
        e_li(X_T0, 0);
        bind_label(l);
        e_branch_to(5, X_T0, X_T4, term);
        e_branch_to(7, X_T2, X_T6, r);
        e_lbu(X_T5, 0, X_T1);
        e_sb(X_T5, 0, X_T2);
        e_addi(X_T1, X_T1, 1);
        e_addi(X_T2, X_T2, 1);
        e_addi(X_T0, X_T0, 1);
        e_j(l);
        bind_label(term);
        e_branch_to(7, X_T2, X_T6, r);
        e_sb(X_ZERO, 0, X_T2);
        bind_label(r);
        e_mv(X_A0, X_A3);
        e_lw(X_RA, 28, X_SP);
        e_addi(X_SP, X_SP, 32);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
    }

    bind_label(L_scat);
    e_smask(X_A0);
    e_smask(X_A1);
    {
        int r = new_label(), z = new_label(), src = new_label();
        int l = new_label(), term = new_label(), nn = new_label();
        e_addi(X_SP, X_SP, -48);
        e_sw(X_RA, 44, X_SP);
        e_sw(X_A0, 0, X_SP);
        e_sw(X_A1, 4, X_SP);
        e_sw(X_A2, 8, X_SP);
        e_call(L_slen);
        e_mv(X_A3, X_A0);
        e_lw(X_A1, 4, X_SP);
        e_mv(X_A0, X_A1);
        e_call(L_slen);
        e_mv(X_A4, X_A0);
        e_lw(X_A0, 0, X_SP);
        e_lw(X_A1, 4, X_SP);
        e_lw(X_A2, 8, X_SP);
        e_add(X_A5, X_A3, X_A4);
        e_branch_to(4, X_A0, X_ZERO, r);
        e_li(X_T0, dsize);
        e_branch_to(5, X_A0, X_T0, r);
        e_addi(X_T4, X_A3, 1);
        e_branch_to(5, X_T4, X_A2, r);
        e_addi(X_T4, X_A2, -1);
        e_sub(X_T4, X_T4, X_A3);
        e_branch_to(4, X_T4, X_A4, nn);
        e_mv(X_T4, X_A4);
        bind_label(nn);
        e_la(X_T1, data_arena);
        e_branch_to(4, X_A1, X_ZERO, z);
        e_add(X_T1, X_T1, X_A1);
        e_j(src);
        bind_label(z);
        e_li(X_T4, 0);
        bind_label(src);
        e_la(X_T2, data_arena);
        e_add(X_T2, X_T2, X_A0);
        e_add(X_T2, X_T2, X_A3);
        e_la(X_T6, data_arena);
        e_li(X_T5, dsize);
        e_add(X_T6, X_T6, X_T5);
        e_li(X_T0, 0);
        bind_label(l);
        e_branch_to(5, X_T0, X_T4, term);
        e_branch_to(7, X_T2, X_T6, r);
        e_lbu(X_T5, 0, X_T1);
        e_sb(X_T5, 0, X_T2);
        e_addi(X_T1, X_T1, 1);
        e_addi(X_T2, X_T2, 1);
        e_addi(X_T0, X_T0, 1);
        e_j(l);
        bind_label(term);
        e_branch_to(7, X_T2, X_T6, r);
        e_sb(X_ZERO, 0, X_T2);
        bind_label(r);
        e_mv(X_A0, X_A5);
        e_lw(X_RA, 44, X_SP);
        e_addi(X_SP, X_SP, 48);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
    }

    bind_label(L_atoi);
    e_smask(X_A0);
    {
        int zero = new_label(), skip = new_label(), s1 = new_label(), sign = new_label();
        int plus = new_label(), digits = new_label(), l = new_label();
        int fin = new_label(), r = new_label();
        e_branch_to(4, X_A0, X_ZERO, zero);
        e_la(X_T1, data_arena);
        e_add(X_T1, X_T1, X_A0);
        e_li(X_T2, dsize);
        e_sub(X_T2, X_T2, X_A0);
        e_li(X_T0, 0);
        e_li(X_T6, 0);
        bind_label(skip);
        e_branch_to(5, X_T0, X_T2, zero);
        e_lbu(X_T3, 0, X_T1);
        e_li(X_T4, 32);
        e_branch_to(0, X_T3, X_T4, s1);
        e_li(X_T4, 9);
        e_branch_to(1, X_T3, X_T4, sign);
        bind_label(s1);
        e_addi(X_T1, X_T1, 1);
        e_addi(X_T0, X_T0, 1);
        e_j(skip);
        bind_label(sign);
        e_li(X_T4, 45);
        e_branch_to(1, X_T3, X_T4, plus);
        e_li(X_T6, 1);
        e_addi(X_T1, X_T1, 1);
        e_addi(X_T0, X_T0, 1);
        e_j(digits);
        bind_label(plus);
        e_li(X_T4, 43);
        e_branch_to(1, X_T3, X_T4, digits);
        e_addi(X_T1, X_T1, 1);
        e_addi(X_T0, X_T0, 1);
        bind_label(digits);
        e_li(X_T5, 0);
        bind_label(l);
        e_branch_to(5, X_T0, X_T2, fin);
        e_lbu(X_T3, 0, X_T1);
        e_li(X_T4, 48);
        e_branch_to(4, X_T3, X_T4, fin);
        e_li(X_T4, 57);
        e_branch_to(4, X_T4, X_T3, fin);
        e_addi(X_T3, X_T3, -48);
        e_li(X_T4, 10);
        e_mul(X_T5, X_T5, X_T4);
        e_add(X_T5, X_T5, X_T3);
        e_addi(X_T1, X_T1, 1);
        e_addi(X_T0, X_T0, 1);
        e_j(l);
        bind_label(fin);
        e_mv(X_A0, X_T5);
        e_branch_to(0, X_T6, X_ZERO, r);
        e_sub(X_A0, X_ZERO, X_A0);
        bind_label(r);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
        bind_label(zero);
        e_li(X_A0, 0);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
    }

    bind_label(L_bcopy);
    {
        int l = new_label(), done = new_label();
        bind_label(l);
        e_branch_to(0, X_A2, X_ZERO, done);
        e_lbu(X_T0, 0, X_A1);
        e_sb(X_T0, 0, X_A0);
        e_addi(X_A0, X_A0, 1);
        e_addi(X_A1, X_A1, 1);
        e_addi(X_A2, X_A2, -1);
        e_j(l);
        bind_label(done);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
    }

    /* A0 = payload bytes, returns the new string pointer in A0. */
    bind_label(L_salloc);
    {
        int retry = new_label(), aloop = new_label(), nextb = new_label();
        int whole = new_label(), got = new_label(), fail = new_label();
        int panic8 = new_label();

        e_addi(X_SP, X_SP, -32);
        e_sw(X_RA, 28, X_SP);
        e_sw(X_A0, 0, X_SP);
        e_sw(X_S0, 4, X_SP);
        e_sw(X_S1, 8, X_SP);
        e_sw(X_S2, 12, X_SP);
        e_addi(X_T0, X_A0, 7);
        e_srli(X_T0, X_T0, 2);
        e_slli(X_T0, X_T0, 2);           /* need = align4(n + 4) */
        e_li(X_S2, 0);                   /* retry flag */

        bind_label(retry);
        e_la(X_T1, data_g);
        e_li(X_T2, ARENA_START_OFF);
        e_add(X_T1, X_T1, X_T2);
        e_lw(X_S1, 0, X_T1);             /* start offset */
        e_la(X_S0, data_arena);
        e_mv(X_T6, X_S1);                /* p */

        bind_label(aloop);
        e_li(X_T1, dsize);
        e_branch_to(7, X_T6, X_T1, fail);
        e_add(X_T2, X_S0, X_T6);
        e_lw(X_T3, 0, X_T2);             /* header */
        e_li(X_T4, HB_MASK);
        e_and(X_T1, X_T3, X_T4);         /* size */
        e_li(X_T4, HB_ALLOC);
        e_and(X_T5, X_T3, X_T4);
        e_branch_to(1, X_T5, X_ZERO, nextb);
        e_branch_to(6, X_T1, X_T0, nextb);
        e_sub(X_T5, X_T1, X_T0);         /* extra */
        e_li(X_T4, 8);
        e_branch_to(6, X_T5, X_T4, whole);
        e_li(X_T4, HB_ALLOC);
        e_or(X_T4, X_T4, X_T0);
        e_sw(X_T4, 0, X_T2);
        e_add(X_T4, X_T2, X_T0);
        e_sw(X_T5, 0, X_T4);
        e_j(got);
        bind_label(whole);
        e_li(X_T4, HB_ALLOC);
        e_or(X_T4, X_T3, X_T4);
        e_sw(X_T4, 0, X_T2);
        bind_label(got);
        e_add(X_A0, X_S0, X_T6);
        e_addi(X_A0, X_A0, 4);
        e_lw(X_RA, 28, X_SP);
        e_lw(X_S0, 4, X_SP);
        e_lw(X_S1, 8, X_SP);
        e_lw(X_S2, 12, X_SP);
        e_addi(X_SP, X_SP, 32);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
        bind_label(nextb);
        e_add(X_T6, X_T6, X_T1);
        e_j(aloop);
        bind_label(fail);
        e_branch_to(1, X_S2, X_ZERO, panic8);
        e_li(X_S2, 1);
        e_call(L_agc);
        e_j(retry);
        bind_label(panic8);
        e_li(X_A0, 8);
        e_call(L_pi);
        e_li(X_A0, 1);
        e_li(X_A7, 0);
        e_ecall();
    }

    /* A0 = left offset, A1 = right offset -> concatenated offset. */
    bind_label(L_join);
    {
        e_addi(X_SP, X_SP, -32);
        e_sw(X_RA, 28, X_SP);
        e_sw(X_A0, 0, X_SP);
        e_sw(X_A1, 4, X_SP);
        e_call(L_slen);
        e_sw(X_A0, 8, X_SP);              /* la */
        e_lw(X_A0, 4, X_SP);
        e_call(L_slen);
        e_sw(X_A0, 12, X_SP);             /* lb */
        e_lw(X_T0, 8, X_SP);
        e_add(X_A0, X_A0, X_T0);
        e_addi(X_A0, X_A0, 1);
        e_call(L_salloc);
        e_sw(X_A0, 16, X_SP);             /* destination */
        e_lw(X_A1, 0, X_SP);
        e_smask(X_A1);
        e_la(X_T0, data_arena);
        e_add(X_A1, X_T0, X_A1);
        e_lw(X_A0, 16, X_SP);
        e_lw(X_A2, 8, X_SP);
        e_call(L_bcopy);
        e_lw(X_A0, 16, X_SP);
        e_lw(X_T0, 8, X_SP);
        e_add(X_A0, X_A0, X_T0);
        e_lw(X_A1, 4, X_SP);
        e_smask(X_A1);
        e_la(X_T0, data_arena);
        e_add(X_A1, X_T0, X_A1);
        e_lw(X_A2, 12, X_SP);
        e_call(L_bcopy);
        e_lw(X_A0, 16, X_SP);
        e_lw(X_T0, 8, X_SP);
        e_add(X_A0, X_A0, X_T0);
        e_lw(X_T0, 12, X_SP);
        e_add(X_A0, X_A0, X_T0);
        e_sb(X_ZERO, 0, X_A0);
        e_lw(X_A0, 16, X_SP);
        e_la(X_T0, data_arena);
        e_sub(X_A0, X_A0, X_T0);
        e_tag(X_A0);
        e_lw(X_RA, 28, X_SP);
        e_addi(X_SP, X_SP, 32);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
    }

    /* A0 = string, A1 = low, A2 = high -> sliced offset. */
    bind_label(L_slice);
    {
        int bad = new_label();
        e_addi(X_SP, X_SP, -32);
        e_sw(X_RA, 28, X_SP);
        e_sw(X_A0, 0, X_SP);
        e_sw(X_A1, 4, X_SP);
        e_sw(X_A2, 8, X_SP);
        e_call(L_slen);
        e_lw(X_T0, 4, X_SP);
        e_branch_to(4, X_T0, X_ZERO, bad);
        e_lw(X_T1, 8, X_SP);
        e_branch_to(4, X_T1, X_T0, bad);
        e_branch_to(4, X_A0, X_T1, bad);
        e_sub(X_T2, X_T1, X_T0);
        e_addi(X_A0, X_T2, 1);
        e_call(L_salloc);
        e_sw(X_A0, 12, X_SP);
        e_lw(X_A1, 0, X_SP);
        e_smask(X_A1);
        e_la(X_T0, data_arena);
        e_add(X_A1, X_T0, X_A1);
        e_lw(X_T0, 4, X_SP);
        e_add(X_A1, X_A1, X_T0);
        e_lw(X_A2, 8, X_SP);
        e_lw(X_T0, 4, X_SP);
        e_sub(X_A2, X_A2, X_T0);
        e_lw(X_A0, 12, X_SP);
        e_call(L_bcopy);
        e_lw(X_A0, 12, X_SP);
        e_lw(X_A2, 8, X_SP);
        e_lw(X_T0, 4, X_SP);
        e_sub(X_A2, X_A2, X_T0);
        e_add(X_A0, X_A0, X_A2);
        e_sb(X_ZERO, 0, X_A0);
        e_lw(X_A0, 12, X_SP);
        e_la(X_T0, data_arena);
        e_sub(X_A0, X_A0, X_T0);
        e_tag(X_A0);
        e_lw(X_RA, 28, X_SP);
        e_addi(X_SP, X_SP, 32);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
        bind_label(bad);
        e_li(X_A0, 4);
        e_call(L_pi);
        e_li(X_A0, 1);
        e_li(X_A7, 0);
        e_ecall();
    }

    /* A0 = byte; write one byte to stdout. */
    bind_label(L_pchar);
    e_addi(X_SP, X_SP, -16);
    e_sw(X_RA, 12, X_SP);
    e_sb(X_A0, 0, X_SP);
    e_mv(X_A1, X_SP);
    e_li(X_A0, 1);
    e_li(X_A2, 1);
    e_li(X_A7, 1);
    e_ecall();
    e_lw(X_RA, 12, X_SP);
    e_addi(X_SP, X_SP, 16);
    e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
}

static void emit_float_helpers(void)
{
    bind_label(L_fmul);
    e_xor(X_T0, X_A0, X_A1);
    e_srai(X_T0, X_T0, 31);
    e_srai(X_T1, X_A0, 31);
    e_xor(X_T2, X_A0, X_T1);
    e_sub(X_T2, X_T2, X_T1);
    e_srai(X_T1, X_A1, 31);
    e_xor(X_T3, X_A1, X_T1);
    e_sub(X_T3, X_T3, X_T1);
    e_slli(X_T4, X_T2, 16); e_srli(X_T4, X_T4, 16);
    e_srli(X_T5, X_T2, 16);
    e_slli(X_T6, X_T3, 16); e_srli(X_T6, X_T6, 16);
    e_srli(X_A2, X_T3, 16);
    e_mul(X_A3, X_T4, X_T6);
    e_mul(X_A4, X_T4, X_A2);
    e_mul(X_A5, X_T5, X_T6);
    e_mul(X_A6, X_T5, X_A2);
    e_srli(X_A7, X_A3, 16);
    e_slli(X_T4, X_A4, 16); e_srli(X_T4, X_T4, 16); e_add(X_A7, X_A7, X_T4);
    e_slli(X_T4, X_A5, 16); e_srli(X_T4, X_T4, 16); e_add(X_A7, X_A7, X_T4);
    e_srli(X_T5, X_A4, 16); e_add(X_A6, X_A6, X_T5);
    e_srli(X_T5, X_A5, 16); e_add(X_A6, X_A6, X_T5);
    e_srli(X_T5, X_A7, 16); e_add(X_A6, X_A6, X_T5);
    e_slli(X_A6, X_A6, 16);
    e_slli(X_A7, X_A7, 16); e_srli(X_A7, X_A7, 16);
    e_or(X_A0, X_A6, X_A7);
    e_xor(X_A0, X_A0, X_T0);
    e_sub(X_A0, X_A0, X_T0);
    e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));

    bind_label(L_fdiv);
    {
        int nz = new_label(), negmax = new_label(), clamp = new_label();
        int loop = new_label(), done = new_label(), sub = new_label(), nosub = new_label();
        int posmax = new_label();
        e_branch_to(1, X_A1, X_ZERO, nz);
        e_branch_to(4, X_A0, X_ZERO, negmax);
        e_li(X_A0, 2147483647);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
        bind_label(negmax);
        e_li(X_A0, -2147483647 - 1);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
        bind_label(nz);
        e_xor(X_T0, X_A0, X_A1);
        e_srai(X_T0, X_T0, 31);
        e_srai(X_T1, X_A0, 31);
        e_xor(X_T2, X_A0, X_T1);
        e_sub(X_T2, X_T2, X_T1);
        e_srai(X_T1, X_A1, 31);
        e_xor(X_T3, X_A1, X_T1);
        e_sub(X_T3, X_T3, X_T1);
        e_divu(X_T4, X_T2, X_T3);
        e_remu(X_T5, X_T2, X_T3);
        e_li(X_T6, 32767);
        e_branch_to(4, X_T6, X_T4, clamp);
        e_li(X_A2, 0);
        e_li(X_A3, 0);
        bind_label(loop);
        e_li(X_A4, 16);
        e_branch_to(5, X_A3, X_A4, done);
        e_srli(X_A5, X_T5, 31);
        e_slli(X_T5, X_T5, 1);
        e_branch_to(1, X_A5, X_ZERO, sub);
        e_branch_to(6, X_T5, X_T3, nosub);
        bind_label(sub);
        e_sub(X_T5, X_T5, X_T3);
        e_li(X_A4, 15);
        e_sub(X_A4, X_A4, X_A3);
        e_li(X_A5, 1);
        e_sll(X_A5, X_A5, X_A4);
        e_or(X_A2, X_A2, X_A5);
        bind_label(nosub);
        e_addi(X_A3, X_A3, 1);
        e_j(loop);
        bind_label(done);
        e_slli(X_T4, X_T4, 16);
        e_or(X_A0, X_T4, X_A2);
        e_xor(X_A0, X_A0, X_T0);
        e_sub(X_A0, X_A0, X_T0);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
        bind_label(clamp);
        e_branch_to(0, X_T0, X_ZERO, posmax);
        e_li(X_A0, -2147483647 - 1);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
        bind_label(posmax);
        e_li(X_A0, 2147483647);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
    }

    bind_label(L_fix);
    e_li(X_A1, 1);
    {
        int body = new_label();
        e_j(body);
        bind_label(L_fixn0);
        e_li(X_A1, 0);
        bind_label(body);
    }
    {
        int pos = new_label(), dig = new_label(), trim = new_label();
        int emit = new_label(), done = new_label();
        e_addi(X_SP, X_SP, -32);
        e_sw(X_RA, 28, X_SP);
        e_sw(X_A1, 4, X_SP);
        e_sw(X_A0, 0, X_SP);
        e_lw(X_T0, 0, X_SP);
        e_branch_to(5, X_T0, X_ZERO, pos);
        e_li(X_T0, 45);
        e_sb(X_T0, 16, X_SP);
        e_li(X_A0, 1); e_addi(X_A1, X_SP, 16); e_li(X_A2, 1); e_li(X_A7, 1); e_ecall();
        e_lw(X_T0, 0, X_SP);
        e_sub(X_T0, X_ZERO, X_T0);
        e_sw(X_T0, 0, X_SP);
        bind_label(pos);
        e_lw(X_T0, 0, X_SP);
        e_srli(X_A0, X_T0, 16);
        e_call(L_pin);
        e_li(X_T0, 46);
        e_sb(X_T0, 16, X_SP);
        e_li(X_A0, 1); e_addi(X_A1, X_SP, 16); e_li(X_A2, 1); e_li(X_A7, 1); e_ecall();
        e_lw(X_T0, 0, X_SP);
        e_slli(X_T0, X_T0, 16); e_srli(X_T0, X_T0, 16);
        e_li(X_T1, 10000);
        e_mul(X_T0, X_T0, X_T1);
        e_li(X_T1, 32768);
        e_add(X_T0, X_T0, X_T1);
        e_srli(X_T0, X_T0, 16);
        e_sw(X_T0, 8, X_SP);
        e_li(X_T1, 10);
        e_li(X_T3, 3);
        bind_label(dig);
        e_remu(X_T4, X_T0, X_T1);
        e_addi(X_T4, X_T4, 48);
        e_addi(X_T5, X_SP, 12);
        e_add(X_T5, X_T5, X_T3);
        e_sb(X_T4, 0, X_T5);
        e_divu(X_T0, X_T0, X_T1);
        e_addi(X_T3, X_T3, -1);
        e_branch_to(5, X_T3, X_ZERO, dig);
        e_li(X_T3, 4);
        bind_label(trim);
        e_li(X_T4, 1);
        e_branch_to(5, X_T4, X_T3, emit);
        e_addi(X_T5, X_SP, 12);
        e_add(X_T5, X_T5, X_T3);
        e_addi(X_T5, X_T5, -1);
        e_lbu(X_T4, 0, X_T5);
        e_li(X_T6, 48);
        e_branch_to(1, X_T4, X_T6, emit);
        e_addi(X_T3, X_T3, -1);
        e_j(trim);
        bind_label(emit);
        e_addi(X_A1, X_SP, 12);
        e_mv(X_A2, X_T3);
        e_li(X_A0, 1); e_li(X_A7, 1); e_ecall();
        e_lw(X_T4, 4, X_SP);
        e_branch_to(0, X_T4, X_ZERO, done);
        e_li(X_T0, 10);
        e_sb(X_T0, 16, X_SP);
        e_li(X_A0, 1); e_addi(X_A1, X_SP, 16); e_li(X_A2, 1); e_li(X_A7, 1); e_ecall();
        bind_label(done);
        e_lw(X_RA, 28, X_SP);
        e_addi(X_SP, X_SP, 32);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
    }

    bind_label(L_fixn);
    {
        int d0 = new_label(), d4 = new_label(), dok = new_label();
        int pos = new_label(), nocarry = new_label(), nosign = new_label();
        int done = new_label(), digits = new_label();
        e_addi(X_SP, X_SP, -48);
        e_sw(X_RA, 44, X_SP);
        e_sw(X_A0, 0, X_SP);
        e_sw(X_A1, 4, X_SP);
        e_branch_to(4, X_A1, X_ZERO, d0);
        e_li(X_T0, 4);
        e_branch_to(4, X_T0, X_A1, d4);
        e_j(dok);
        bind_label(d0);
        e_li(X_A1, 0);
        e_sw(X_A1, 4, X_SP);
        e_j(dok);
        bind_label(d4);
        e_li(X_A1, 4);
        e_sw(X_A1, 4, X_SP);
        bind_label(dok);
        e_lw(X_T0, 0, X_SP);
        e_li(X_T5, 0);
        e_branch_to(5, X_T0, X_ZERO, pos);
        e_li(X_T5, 1);
        e_sub(X_T0, X_ZERO, X_T0);
        e_sw(X_T0, 0, X_SP);
        bind_label(pos);
        e_sw(X_T5, 28, X_SP);
        e_lw(X_T0, 0, X_SP);
        e_slli(X_T0, X_T0, 16); e_srli(X_T0, X_T0, 16);
        e_lw(X_A1, 4, X_SP);
        e_la(X_T1, rodata_p10);
        e_slli(X_T2, X_A1, 2);
        e_add(X_T1, X_T1, X_T2);
        e_lw(X_T2, 0, X_T1);
        e_mul(X_T0, X_T0, X_T2);
        e_li(X_T3, 32768);
        e_add(X_T0, X_T0, X_T3);
        e_srli(X_T0, X_T0, 16);
        e_lw(X_T4, 0, X_SP);
        e_srli(X_T4, X_T4, 16);
        e_branch_to(4, X_T0, X_T2, nocarry);
        e_sub(X_T0, X_T0, X_T2);
        e_addi(X_T4, X_T4, 1);
        bind_label(nocarry);
        e_sw(X_T4, 8, X_SP);
        e_sw(X_T0, 12, X_SP);
        e_lw(X_T5, 28, X_SP);
        e_branch_to(0, X_T5, X_ZERO, nosign);
        e_li(X_T0, 45);
        e_sb(X_T0, 24, X_SP);
        e_li(X_A0, 1); e_addi(X_A1, X_SP, 24); e_li(X_A2, 1); e_li(X_A7, 1); e_ecall();
        bind_label(nosign);
        e_lw(X_A0, 8, X_SP);
        e_call(L_pin);
        e_lw(X_T3, 4, X_SP);
        e_branch_to(0, X_T3, X_ZERO, done);
        e_li(X_T0, 46);
        e_sb(X_T0, 24, X_SP);
        e_li(X_A0, 1); e_addi(X_A1, X_SP, 24); e_li(X_A2, 1); e_li(X_A7, 1); e_ecall();
        e_lw(X_T3, 4, X_SP);
        e_addi(X_T3, X_T3, -1);
        e_lw(X_T0, 12, X_SP);
        e_li(X_T1, 10);
        bind_label(digits);
        e_remu(X_T2, X_T0, X_T1);
        e_addi(X_T2, X_T2, 48);
        e_addi(X_T4, X_SP, 16);
        e_add(X_T4, X_T4, X_T3);
        e_sb(X_T2, 0, X_T4);
        e_divu(X_T0, X_T0, X_T1);
        e_addi(X_T3, X_T3, -1);
        e_branch_to(5, X_T3, X_ZERO, digits);
        e_lw(X_A2, 4, X_SP);
        e_addi(X_A1, X_SP, 16);
        e_li(X_A0, 1); e_li(X_A7, 1); e_ecall();
        bind_label(done);
        e_lw(X_RA, 44, X_SP);
        e_addi(X_SP, X_SP, 48);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
    }
}


/* capture(path, buf, cap): run a program with its stdout on a pipe and read
 * up to cap bytes back.  fd 1 is moved for the spawn (the child inherits it)
 * and restored immediately afterwards. */
static void emit_capture_helper(void)
{
    int loop, done, childfail, fail, ret;
    bind_label(L_capture);
    loop = new_label();
    done = new_label();
    childfail = new_label();
    fail = new_label();
    ret = new_label();
    e_addi(X_SP, X_SP, -32);
    e_sw(X_RA, 28, X_SP);
    e_sw(X_A0, 0, X_SP);                 /* path */
    e_sw(X_A1, 4, X_SP);                 /* buf  */
    e_sw(X_A2, 8, X_SP);                 /* cap  */
    e_addi(X_A0, X_SP, 16);              /* &fds */
    e_li(X_A7, 28); e_ecall();           /* pipe */
    e_branch_to(4, X_A0, X_ZERO, fail);
    e_li(X_A0, 1); e_li(X_A7, 35); e_ecall();          /* dup(1) */
    e_sw(X_A0, 12, X_SP);
    e_lw(X_A0, 20, X_SP); e_li(X_A1, 1); e_li(X_A7, 29); e_ecall();
    e_lw(X_A0, 20, X_SP); e_li(X_A7, 5); e_ecall();    /* close(write end) */
    e_lw(X_A0, 0, X_SP); e_li(X_A1, 0); e_li(X_A2, 0); e_li(X_A7, 3); e_ecall();
    e_sw(X_A0, 24, X_SP);                /* pid */
    e_lw(X_A0, 12, X_SP); e_li(X_A1, 1); e_li(X_A7, 29); e_ecall();
    e_lw(X_A0, 12, X_SP); e_li(X_A7, 5); e_ecall();    /* restore fd 1 */
    e_lw(X_A0, 24, X_SP);
    e_branch_to(4, X_A0, X_ZERO, childfail);
    e_li(X_T0, 0);
    bind_label(loop);
    e_lw(X_T1, 8, X_SP);
    e_branch_to(5, X_T0, X_T1, done);    /* n >= cap */
    e_lw(X_A0, 16, X_SP);
    e_lw(X_A1, 4, X_SP); e_add(X_A1, X_A1, X_T0);
    e_lw(X_A2, 8, X_SP); e_sub(X_A2, X_A2, X_T0);
    e_li(X_A7, 2); e_ecall();            /* read */
    e_branch_to(5, X_ZERO, X_A0, done);  /* r <= 0 */
    e_add(X_T0, X_T0, X_A0);
    e_j(loop);
    bind_label(done);
    e_lw(X_A0, 16, X_SP); e_li(X_A7, 5); e_ecall();
    e_lw(X_A0, 24, X_SP); e_li(X_A7, 12); e_ecall();
    e_mv(X_A0, X_T0);
    e_j(ret);
    bind_label(childfail);
    e_lw(X_A0, 16, X_SP); e_li(X_A7, 5); e_ecall();
    e_lw(X_A0, 24, X_SP);
    e_j(ret);
    bind_label(fail);
    e_li(X_A0, -1);
    bind_label(ret);
    e_lw(X_RA, 28, X_SP);
    e_addi(X_SP, X_SP, 32);
    e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
}

/* Mark one candidate word (a0).  Clobbers t0-t6; keeps s0-s3 and a1. */
static void emit_mark_value(void)
{
    int skip = new_label(), ovf = new_label();

    e_li(X_T0, 1);
    e_branch_to(4, X_A0, X_T0, skip);       /* value < 1 */
    e_li(X_T0, gsize);
    e_branch_to(7, X_A0, X_T0, skip);       /* value >= gsize */
    e_addi(X_T0, X_A0, -1);
    e_slli(X_T0, X_T0, 2);
    e_la(X_T1, data_g);
    e_add(X_T0, X_T0, X_T1);                /* &header */
    e_lw(X_T1, 0, X_T0);
    e_li(X_T2, HB_ALLOC);
    e_and(X_T2, X_T1, X_T2);
    e_branch_to(0, X_T2, X_ZERO, skip);     /* free block */
    e_li(X_T2, HB_MARK);
    e_and(X_T2, X_T1, X_T2);
    e_branch_to(1, X_T2, X_ZERO, skip);     /* already marked */
    e_li(X_T2, HB_MARK);
    e_or(X_T1, X_T1, X_T2);
    e_sw(X_T1, 0, X_T0);                    /* set mark */

    e_la(X_T0, data_g);
    e_li(X_T1, GC_SP_OFF);
    e_add(X_T0, X_T0, X_T1);
    e_lw(X_T1, 0, X_T0);                    /* mark sp */
    e_li(X_T2, GC_STACK_WORDS);
    e_branch_to(7, X_T1, X_T2, ovf);
    e_la(X_T2, data_g);
    e_li(X_T3, GC_STACK_OFF);
    e_add(X_T2, X_T2, X_T3);
    e_slli(X_T3, X_T1, 2);
    e_add(X_T2, X_T2, X_T3);
    e_sw(X_A0, 0, X_T2);
    e_addi(X_T1, X_T1, 1);
    e_sw(X_T1, 0, X_T0);
    e_j(skip);

    bind_label(ovf);
    e_la(X_T0, data_g);
    e_li(X_T1, GC_FAIL_OFF);
    e_add(X_T0, X_T0, X_T1);
    e_li(X_T1, 1);
    e_sw(X_T1, 0, X_T0);
    bind_label(skip);
}

static void emit_arena_mark_value(void)
{
    int loop = new_label(), next = new_label(), done = new_label();

    if (tag_code) {
        e_branch_to(4, X_A0, X_ZERO, done);      /* negative */
        e_li(X_T5, ARENA_TAG);
        e_and(X_T5, X_A0, X_T5);
        e_branch_to(0, X_T5, X_ZERO, done);      /* untagged */
        e_li(X_T5, ARENA_MASK);
        e_and(X_A0, X_A0, X_T5);
    }
    e_la(X_T0, data_g);
    e_li(X_T1, ARENA_START_OFF);
    e_add(X_T0, X_T0, X_T1);
    e_lw(X_T0, 0, X_T0);                 /* start */
    e_addi(X_T1, X_T0, 4);
    e_branch_to(6, X_A0, X_T1, done);    /* value < start + 4 */
    e_li(X_T2, dsize);
    e_branch_to(7, X_A0, X_T2, done);    /* value >= dsize */
    e_la(X_T3, data_arena);
    bind_label(loop);
    e_li(X_T1, dsize);
    e_branch_to(7, X_T0, X_T1, done);    /* p >= dsize */
    e_add(X_T1, X_T3, X_T0);
    e_lw(X_T4, 0, X_T1);                 /* header */
    e_li(X_T5, HB_MASK);
    e_and(X_T2, X_T4, X_T5);             /* size */
    e_li(X_T5, HB_ALLOC);
    e_and(X_T5, X_T4, X_T5);
    e_branch_to(0, X_T5, X_ZERO, next);  /* free block */
    e_addi(X_T5, X_T0, 4);
    e_branch_to(1, X_T5, X_A0, next);    /* payload mismatch */
    e_li(X_T5, HB_MARK);
    e_or(X_T4, X_T4, X_T5);
    e_sw(X_T4, 0, X_T1);
    e_j(done);
    bind_label(next);
    e_add(X_T0, X_T0, X_T2);
    e_j(loop);
    bind_label(done);
}

/* Rewrite a root word after compaction.  A1 points at the word; S3 = number
 * of move entries.  Clobbers T0-T5 and A0, leaves A1/S registers alone. */
static void emit_arena_fix_value(void)
{
    int loop = new_label(), next = new_label(), done = new_label();

    if (!tag_code)
        return;
    e_lw(X_A0, 0, X_A1);
    e_branch_to(4, X_A0, X_ZERO, done);
    e_li(X_T5, ARENA_TAG);
    e_and(X_T5, X_A0, X_T5);
    e_branch_to(0, X_T5, X_ZERO, done);
    e_li(X_T5, ARENA_MASK);
    e_and(X_A0, X_A0, X_T5);             /* old raw offset */
    e_li(X_T0, 0);
    bind_label(loop);
    e_branch_to(5, X_T0, X_S3, done);    /* i >= n */
    e_la(X_T1, data_move_from);
    e_slli(X_T2, X_T0, 1);
    e_add(X_T1, X_T1, X_T2);
    e_lhu(X_T2, 0, X_T1);
    e_branch_to(1, X_T2, X_A0, next);    /* from[i] != old */
    e_la(X_T1, data_move_to);
    e_slli(X_T2, X_T0, 1);
    e_add(X_T1, X_T1, X_T2);
    e_lhu(X_T2, 0, X_T1);
    e_li(X_T5, ARENA_TAG);
    e_or(X_T2, X_T2, X_T5);
    e_sw(X_T2, 0, X_A1);
    e_j(done);
    bind_label(next);
    e_addi(X_T0, X_T0, 1);
    e_j(loop);
    bind_label(done);
}

/* Walk the same roots as the mark pass.  fix=0 loads each word into A0 and
 * marks it; fix=1 passes its address in A1 to emit_arena_fix_value. */
static void emit_arena_scan_roots(int fix)
{
    int glob = new_label(), glob_done = new_label();
    int stk = new_label(), stk_done = new_label();
    int arg = new_label(), arg_done = new_label();
    int heap = new_label(), heap_next = new_label(), heap_done = new_label();
    int pay = new_label();

    if (tag_code) {
        e_la(X_A1, data_panic);
        if (fix) {
            emit_arena_fix_value();
        } else {
            e_lw(X_A0, 0, X_A1);
            emit_arena_mark_value();
        }
    }

    /* static globals below hbase */
    e_li(X_S0, 0);
    bind_label(glob);
    e_li(X_T0, hbase);
    e_branch_to(7, X_S0, X_T0, glob_done);
    e_la(X_T1, data_g);
    e_slli(X_T2, X_S0, 2);
    e_add(X_T1, X_T1, X_T2);
    if (fix) {
        e_mv(X_A1, X_T1);
        emit_arena_fix_value();
    } else {
        e_lw(X_A0, 0, X_T1);
        emit_arena_mark_value();
    }
    e_addi(X_S0, X_S0, 1);
    e_j(glob);
    bind_label(glob_done);

    /* native stack from SP to the high-water mark */
    e_mv(X_S0, X_SP);
    e_la(X_T0, data_g);
    e_li(X_T1, GC_TOP_OFF);
    e_add(X_T0, X_T0, X_T1);
    e_lw(X_S2, 0, X_T0);
    bind_label(stk);
    e_branch_to(7, X_S0, X_S2, stk_done);
    if (fix) {
        e_mv(X_A1, X_S0);
        emit_arena_fix_value();
    } else {
        e_lw(X_A0, 0, X_S0);
        emit_arena_mark_value();
    }
    e_addi(X_S0, X_S0, 4);
    e_j(stk);
    bind_label(stk_done);

    /* ARG buffer */
    e_li(X_S0, 0);
    bind_label(arg);
    e_li(X_T0, 16);
    e_branch_to(7, X_S0, X_T0, arg_done);
    e_la(X_T1, data_argbuf);
    e_slli(X_T2, X_S0, 2);
    e_add(X_T1, X_T1, X_T2);
    if (fix) {
        e_mv(X_A1, X_T1);
        emit_arena_fix_value();
    } else {
        e_lw(X_A0, 0, X_T1);
        emit_arena_mark_value();
    }
    e_addi(X_S0, X_S0, 1);
    e_j(arg);
    bind_label(arg_done);

    /* payload words of every allocated heap block */
    e_li(X_S0, hbase);
    bind_label(heap);
    e_li(X_T0, gsize);
    e_branch_to(7, X_S0, X_T0, heap_done);
    e_la(X_T1, data_g);
    e_slli(X_T2, X_S0, 2);
    e_add(X_T1, X_T1, X_T2);
    e_mv(X_S2, X_T1);                    /* header address */
    e_lw(X_T2, 0, X_T1);
    e_li(X_T3, HB_MASK);
    e_and(X_T2, X_T2, X_T3);             /* size */
    e_sw(X_T2, 52, X_SP);
    e_li(X_T3, 2);
    e_branch_to(6, X_T2, X_T3, heap_done);
    e_lw(X_T3, 0, X_T1);
    e_li(X_T4, HB_ALLOC);
    e_and(X_T3, X_T3, X_T4);
    e_branch_to(0, X_T3, X_ZERO, heap_next);
    e_li(X_T4, 1);
    e_sw(X_T4, 48, X_SP);
    bind_label(pay);
    e_lw(X_T4, 48, X_SP);
    e_lw(X_T2, 52, X_SP);
    e_branch_to(5, X_T4, X_T2, heap_next);
    e_slli(X_T5, X_T4, 2);
    e_add(X_T5, X_S2, X_T5);
    if (fix) {
        e_mv(X_A1, X_T5);
        emit_arena_fix_value();
    } else {
        e_lw(X_A0, 0, X_T5);
        emit_arena_mark_value();
    }
    e_lw(X_T4, 48, X_SP);
    e_addi(X_T4, X_T4, 1);
    e_sw(X_T4, 48, X_SP);
    e_j(pay);
    bind_label(heap_next);
    e_lw(X_T2, 52, X_SP);
    e_add(X_S0, X_S0, X_T2);
    e_j(heap);
    bind_label(heap_done);
}

static void emit_arena_gc_helper(void)
{
    int clear = new_label(), clear_done = new_label();
    int sweep = new_label(), unmarked = new_label(), store = new_label();
    int sweep_done = new_label();
    int coal = new_label(), coal_next = new_label(), coal_alloc = new_label();
    int coal_merge = new_label(), coal_done = new_label();

    bind_label(L_agc);
    e_addi(X_SP, X_SP, -64);
    e_sw(X_RA, 0, X_SP);
    e_sw(X_T0, 4, X_SP);
    e_sw(X_T1, 8, X_SP);
    e_sw(X_T2, 12, X_SP);
    e_sw(X_T3, 16, X_SP);
    e_sw(X_T4, 20, X_SP);
    e_sw(X_T5, 24, X_SP);
    e_sw(X_T6, 28, X_SP);
    e_sw(X_S0, 32, X_SP);
    e_sw(X_S1, 36, X_SP);
    e_sw(X_S2, 40, X_SP);
    e_sw(X_S3, 44, X_SP);

    e_call(L_gc);

    /* clear marks */
    e_la(X_S1, data_arena);
    e_la(X_T0, data_g);
    e_li(X_T1, ARENA_START_OFF);
    e_add(X_T0, X_T0, X_T1);
    e_lw(X_S0, 0, X_T0);
    bind_label(clear);
    e_li(X_T0, dsize);
    e_branch_to(7, X_S0, X_T0, clear_done);
    e_add(X_T1, X_S1, X_S0);
    e_lw(X_T2, 0, X_T1);
    e_li(X_T3, 0x7fffffff);
    e_and(X_T2, X_T2, X_T3);
    e_sw(X_T2, 0, X_T1);
    e_li(X_T3, HB_MASK);
    e_and(X_T3, X_T2, X_T3);
    e_add(X_S0, X_S0, X_T3);
    e_j(clear);
    bind_label(clear_done);

    emit_arena_scan_roots(0);

    if (tag_code) {
        int plan = new_label(), plan_done = new_label(), plan_next = new_label();
        int plan_bad = new_label(), mov = new_label(), mov_done = new_label();
        int mov_hdr = new_label(), tail_done = new_label();

        /* plan: pack live blocks down from arena_start */
        e_la(X_S1, data_arena);
        e_la(X_T0, data_g);
        e_li(X_T1, ARENA_START_OFF);
        e_add(X_T0, X_T0, X_T1);
        e_lw(X_S0, 0, X_T0);             /* p */
        e_mv(X_S2, X_S0);                /* pack */
        e_li(X_S3, 0);                   /* n */
        bind_label(plan);
        e_li(X_T0, dsize);
        e_branch_to(7, X_S0, X_T0, plan_done);
        e_add(X_T1, X_S1, X_S0);
        e_lw(X_T2, 0, X_T1);             /* header */
        e_li(X_T3, HB_MASK);
        e_and(X_T4, X_T2, X_T3);         /* size */
        e_li(X_T3, 4);
        e_branch_to(6, X_T4, X_T3, plan_bad);
        e_add(X_T3, X_S0, X_T4);
        e_li(X_T5, dsize);
        e_branch_to(6, X_T5, X_T3, plan_bad);
        e_li(X_T3, HB_MARK);
        e_and(X_T3, X_T2, X_T3);
        e_branch_to(0, X_T3, X_ZERO, plan_next);
        e_li(X_T3, MOVE_MAX);
        e_branch_to(5, X_S3, X_T3, plan_bad);
        e_la(X_T3, data_move_from);
        e_slli(X_T5, X_S3, 1);
        e_add(X_T3, X_T3, X_T5);
        e_addi(X_T5, X_S0, 4);
        e_sh(X_T5, 0, X_T3);
        e_la(X_T3, data_move_to);
        e_slli(X_T5, X_S3, 1);
        e_add(X_T3, X_T3, X_T5);
        e_addi(X_T5, X_S2, 4);
        e_sh(X_T5, 0, X_T3);
        e_addi(X_S3, X_S3, 1);
        e_add(X_S2, X_S2, X_T4);
        bind_label(plan_next);
        e_add(X_S0, X_S0, X_T4);
        e_j(plan);
        bind_label(plan_done);

        /* rewrite roots while old offsets are still in the chain */
        e_sw(X_S2, 56, X_SP);
        emit_arena_scan_roots(1);
        e_lw(X_S2, 56, X_SP);

        /* move payloads down and rewrite headers */
        e_li(X_S0, 0);
        bind_label(mov);
        e_branch_to(5, X_S0, X_S3, mov_done);
        e_la(X_T1, data_move_from);
        e_slli(X_T2, X_S0, 1);
        e_add(X_T1, X_T1, X_T2);
        e_lhu(X_T1, 0, X_T1);            /* from */
        e_la(X_T3, data_move_to);
        e_slli(X_T2, X_S0, 1);
        e_add(X_T3, X_T3, X_T2);
        e_lhu(X_T3, 0, X_T3);            /* to */
        e_add(X_T4, X_S1, X_T1);
        e_addi(X_T4, X_T4, -4);
        e_lw(X_T5, 0, X_T4);
        e_li(X_T6, HB_MASK);
        e_and(X_T5, X_T5, X_T6);         /* size */
        e_sw(X_T5, 48, X_SP);
        e_branch_to(0, X_T1, X_T3, mov_hdr);
        e_add(X_A0, X_S1, X_T3);
        e_add(X_A1, X_S1, X_T1);
        e_addi(X_A2, X_T5, -4);
        e_call(L_bcopy);
        e_lw(X_T5, 48, X_SP);
        e_add(X_T4, X_S1, X_T3);
        e_addi(X_T4, X_T4, -4);
        bind_label(mov_hdr);
        e_li(X_T6, HB_ALLOC);
        e_or(X_T5, X_T5, X_T6);
        e_sw(X_T5, 0, X_T4);
        e_addi(X_S0, X_S0, 1);
        e_j(mov);
        bind_label(mov_done);

        /* one free block covers the unused tail */
        e_li(X_T0, dsize);
        e_sub(X_T0, X_T0, X_S2);
        e_li(X_T1, 4);
        e_branch_to(6, X_T0, X_T1, tail_done);
        e_add(X_T1, X_S1, X_S2);
        e_sw(X_T0, 0, X_T1);
        bind_label(tail_done);
        e_j(coal_done);

        bind_label(plan_bad);
        e_j(sweep);
    }

    /* sweep: unmarked blocks become free; clear all mark bits */
    e_la(X_T0, data_g);
    e_li(X_T1, ARENA_START_OFF);
    e_add(X_T0, X_T0, X_T1);
    e_lw(X_S0, 0, X_T0);
    bind_label(sweep);
    e_li(X_T0, dsize);
    e_branch_to(7, X_S0, X_T0, sweep_done);
    e_add(X_T1, X_S1, X_S0);
    e_lw(X_T2, 0, X_T1);
    e_li(X_T3, HB_MARK);
    e_and(X_T4, X_T2, X_T3);
    e_branch_to(0, X_T4, X_ZERO, unmarked);
    e_li(X_T3, 0x7fffffff);
    e_and(X_T2, X_T2, X_T3);
    e_j(store);
    bind_label(unmarked);
    e_li(X_T3, HB_MASK);
    e_and(X_T2, X_T2, X_T3);
    bind_label(store);
    e_sw(X_T2, 0, X_T1);
    e_li(X_T3, HB_MASK);
    e_and(X_T3, X_T2, X_T3);
    e_add(X_S0, X_S0, X_T3);
    e_j(sweep);
    bind_label(sweep_done);

    /* coalesce adjacent free blocks */
    e_la(X_T0, data_g);
    e_li(X_T1, ARENA_START_OFF);
    e_add(X_T0, X_T0, X_T1);
    e_lw(X_S0, 0, X_T0);
    e_li(X_S2, -1);                      /* previous free offset */
    bind_label(coal);
    e_li(X_T0, dsize);
    e_branch_to(7, X_S0, X_T0, coal_done);
    e_add(X_T1, X_S1, X_S0);
    e_lw(X_T2, 0, X_T1);
    e_li(X_T3, HB_MASK);
    e_and(X_T4, X_T2, X_T3);             /* size */
    e_li(X_T3, HB_ALLOC);
    e_and(X_T5, X_T2, X_T3);
    e_branch_to(1, X_T5, X_ZERO, coal_alloc);
    e_li(X_T3, -1);
    e_branch_to(1, X_S2, X_T3, coal_merge);
    e_mv(X_S2, X_S0);
    e_j(coal_next);
    bind_label(coal_merge);
    e_add(X_T3, X_S1, X_S2);
    e_lw(X_T5, 0, X_T3);
    e_li(X_T6, HB_MASK);
    e_and(X_T5, X_T5, X_T6);
    e_add(X_T5, X_T5, X_T4);
    e_sw(X_T5, 0, X_T3);
    e_j(coal_next);
    bind_label(coal_alloc);
    e_li(X_S2, -1);
    bind_label(coal_next);
    e_add(X_S0, X_S0, X_T4);
    e_j(coal);
    bind_label(coal_done);

    e_lw(X_RA, 0, X_SP);
    e_lw(X_T0, 4, X_SP);
    e_lw(X_T1, 8, X_SP);
    e_lw(X_T2, 12, X_SP);
    e_lw(X_T3, 16, X_SP);
    e_lw(X_T4, 20, X_SP);
    e_lw(X_T5, 24, X_SP);
    e_lw(X_T6, 28, X_SP);
    e_lw(X_S0, 32, X_SP);
    e_lw(X_S1, 36, X_SP);
    e_lw(X_S2, 40, X_SP);
    e_lw(X_S3, 44, X_SP);
    e_addi(X_SP, X_SP, 64);
    e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
}

static void emit_gc_helper(void)
{
    int clear = new_label(), clear_next = new_label(), clear_done = new_label();
    int stk = new_label(), stk_done = new_label();
    int arg = new_label(), arg_done = new_label();
    int again = new_label(), inner = new_label(), nextobj = new_label();
    int sweep = new_label(), free_path = new_label(), unmarked = new_label();
    int setprev = new_label(), advance = new_label(), sweep_done = new_label();
    int abort_l = new_label(), epi = new_label();

    bind_label(L_gc);
    e_addi(X_SP, X_SP, -32);
    e_sw(X_RA, 0, X_SP);
    e_sw(X_T0, 4, X_SP);
    e_sw(X_T1, 8, X_SP);
    e_sw(X_T2, 12, X_SP);
    e_sw(X_S0, 16, X_SP);
    e_sw(X_S1, 20, X_SP);
    e_sw(X_S2, 24, X_SP);
    e_sw(X_S3, 28, X_SP);

    /* clear marks left by a previous failed collection */
    e_li(X_S0, hbase);
    bind_label(clear);
    e_li(X_T0, gsize);
    e_branch_to(7, X_S0, X_T0, clear_done);
    e_la(X_T0, data_g);
    e_slli(X_T1, X_S0, 2);
    e_add(X_T0, X_T0, X_T1);
    e_lw(X_T2, 0, X_T0);
    e_li(X_T3, HB_MARK);
    e_and(X_T3, X_T2, X_T3);
    e_branch_to(0, X_T3, X_ZERO, clear_next);
    e_li(X_T3, HB_MASK);
    e_and(X_T2, X_T2, X_T3);
    e_sw(X_T2, 0, X_T0);
    bind_label(clear_next);
    e_li(X_T3, HB_MASK);
    e_and(X_T2, X_T2, X_T3);
    e_branch_to(0, X_T2, X_ZERO, clear_done);
    e_add(X_S0, X_S0, X_T2);
    e_j(clear);
    bind_label(clear_done);

    e_la(X_T0, data_g);
    e_li(X_T1, GC_SP_OFF);
    e_add(X_T0, X_T0, X_T1);
    e_sw(X_ZERO, 0, X_T0);                  /* mark stack empty */
    e_la(X_T0, data_g);
    e_li(X_T1, GC_FAIL_OFF);
    e_add(X_T0, X_T0, X_T1);
    e_sw(X_ZERO, 0, X_T0);

    /* roots: native stack from current SP to the initial SP */
    e_mv(X_S0, X_SP);
    bind_label(stk);
    e_la(X_T0, data_g);
    e_li(X_T1, GC_TOP_OFF);
    e_add(X_T0, X_T0, X_T1);
    e_lw(X_T1, 0, X_T0);
    e_branch_to(7, X_S0, X_T1, stk_done);
    e_lw(X_A0, 0, X_S0);
    emit_mark_value();
    e_addi(X_S0, X_S0, 4);
    e_j(stk);
    bind_label(stk_done);

    /* roots: ARG staging buffer */
    e_la(X_S0, data_argbuf);
    e_li(X_S1, 16);
    bind_label(arg);
    e_branch_to(0, X_S1, X_ZERO, arg_done);
    e_lw(X_A0, 0, X_S0);
    emit_mark_value();
    e_addi(X_S0, X_S0, 4);
    e_addi(X_S1, X_S1, -1);
    e_j(arg);
    bind_label(arg_done);

    /* static globals below hbase (gsc has hbase 0, but keep the loop) */
    if (hbase > 0) {
        e_li(X_S0, 0);
        int gl = new_label(), gd = new_label();
        bind_label(gl);
        e_li(X_T0, hbase);
        e_branch_to(7, X_S0, X_T0, gd);
        e_la(X_T0, data_g);
        e_slli(X_T1, X_S0, 2);
        e_add(X_T0, X_T0, X_T1);
        e_lw(X_A0, 0, X_T0);
        emit_mark_value();
        e_addi(X_S0, X_S0, 1);
        e_j(gl);
        bind_label(gd);
    }

    e_la(X_T0, data_g);
    e_li(X_T1, GC_FAIL_OFF);
    e_add(X_T0, X_T0, X_T1);
    e_lw(X_T1, 0, X_T0);
    e_branch_to(1, X_T1, X_ZERO, abort_l);

    /* drain the mark stack */
    bind_label(again);
    e_la(X_T0, data_g);
    e_li(X_T1, GC_SP_OFF);
    e_add(X_T0, X_T0, X_T1);
    e_lw(X_T1, 0, X_T0);
    e_branch_to(0, X_T1, X_ZERO, sweep);
    e_addi(X_T1, X_T1, -1);
    e_sw(X_T1, 0, X_T0);
    e_la(X_T2, data_g);
    e_li(X_T3, GC_STACK_OFF);
    e_add(X_T2, X_T2, X_T3);
    e_slli(X_T3, X_T1, 2);
    e_add(X_T2, X_T2, X_T3);
    e_lw(X_A0, 0, X_T2);                    /* payload */
    e_addi(X_S0, X_A0, -1);                 /* header index */
    e_la(X_T0, data_g);
    e_slli(X_T1, X_S0, 2);
    e_add(X_T0, X_T0, X_T1);
    e_lw(X_S1, 0, X_T0);
    e_li(X_T2, HB_MASK);
    e_and(X_S1, X_S1, X_T2);                /* size */
    e_li(X_S2, 1);                          /* payload word index */
    bind_label(inner);
    e_branch_to(7, X_S2, X_S1, nextobj);
    e_add(X_T0, X_S0, X_S2);
    e_slli(X_T0, X_T0, 2);
    e_la(X_T1, data_g);
    e_add(X_T0, X_T0, X_T1);
    e_lw(X_A0, 0, X_T0);
    emit_mark_value();
    e_addi(X_S2, X_S2, 1);
    e_j(inner);
    bind_label(nextobj);
    e_j(again);

    /* sweep and coalesce adjacent free blocks */
    bind_label(sweep);
    e_li(X_S0, hbase);
    e_li(X_S1, -1);                         /* previous free block */
    bind_label(free_path);
    e_li(X_T0, gsize);
    e_branch_to(7, X_S0, X_T0, sweep_done);
    e_la(X_T0, data_g);
    e_slli(X_T1, X_S0, 2);
    e_add(X_T0, X_T0, X_T1);
    e_lw(X_T2, 0, X_T0);                    /* header */
    e_li(X_T3, HB_MASK);
    e_and(X_T3, X_T2, X_T3);                /* size */
    e_branch_to(0, X_T3, X_ZERO, sweep_done);
    e_li(X_T4, HB_ALLOC);
    e_and(X_T4, X_T2, X_T4);
    e_branch_to(0, X_T4, X_ZERO, unmarked); /* not allocated: already free */
    e_li(X_T4, HB_MARK);
    e_and(X_T4, X_T2, X_T4);
    e_branch_to(0, X_T4, X_ZERO, unmarked); /* allocated, unmarked: free it */
    e_li(X_T4, 0x7fffffffu);
    e_and(X_T2, X_T2, X_T4);
    e_sw(X_T2, 0, X_T0);
    e_li(X_S1, -1);
    e_j(advance);
    bind_label(unmarked);
    e_li(X_T4, HB_MASK);
    e_and(X_T2, X_T2, X_T4);
    e_sw(X_T2, 0, X_T0);                    /* mark it free */
    e_li(X_T4, -1);
    e_branch_to(0, X_S1, X_T4, setprev);
    e_la(X_T4, data_g);
    e_slli(X_T5, X_S1, 2);
    e_add(X_T4, X_T4, X_T5);
    e_lw(X_T5, 0, X_T4);
    e_add(X_T5, X_T5, X_T3);
    e_sw(X_T5, 0, X_T4);
    e_j(advance);
    bind_label(setprev);
    e_mv(X_S1, X_S0);
    bind_label(advance);
    e_add(X_S0, X_S0, X_T3);
    e_j(free_path);
    bind_label(sweep_done);
    e_j(epi);

    bind_label(abort_l);
    bind_label(epi);
    e_lw(X_RA, 0, X_SP);
    e_lw(X_T0, 4, X_SP);
    e_lw(X_T1, 8, X_SP);
    e_lw(X_T2, 12, X_SP);
    e_lw(X_S0, 16, X_SP);
    e_lw(X_S1, 20, X_SP);
    e_lw(X_S2, 24, X_SP);
    e_lw(X_S3, 28, X_SP);
    e_addi(X_SP, X_SP, 32);
    e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
}

static void emit_helpers(void)
{
    emit_capture_helper();
    if (rir3)
        emit_gc_helper();
    if (rir3)
        emit_arena_gc_helper();
    bind_label(L_bounds);
    e_la(X_A1, rodata_msg);
    e_li(X_A2, 7);
    e_li(X_A0, 1);
    e_li(X_A7, 1);
    e_ecall();
    e_li(X_A0, 1);
    e_li(X_A7, 0);
    e_ecall();

    bind_label(L_pi);
    e_li(X_A1, 1);
    e_j(L_picommon);
    bind_label(L_pin);
    e_li(X_A1, 0);
    bind_label(L_picommon);
    {
        int pos = new_label(), digit = new_label(), sign = new_label();
        int nowrap = new_label();
        e_addi(X_SP, X_SP, -32);
        e_sw(X_RA, 28, X_SP);
        e_sw(X_A1, 24, X_SP);
        e_mv(X_T0, X_A0);
        e_addi(X_T1, X_SP, 20);
        e_li(X_T2, 0);
        e_branch_to(5, X_T0, X_ZERO, pos);      /* bge t0, zero, pos */
        e_li(X_T2, 1);
        e_sub(X_T0, X_ZERO, X_T0);
        bind_label(pos);
        e_li(X_T3, 10);
        e_mv(X_T4, X_T1);
        bind_label(digit);
        e_remu(X_T5, X_T0, X_T3);
        e_addi(X_T5, X_T5, 48);
        e_addi(X_T4, X_T4, -1);
        e_sb(X_T5, 0, X_T4);
        e_divu(X_T0, X_T0, X_T3);
        e_branch_to(1, X_T0, X_ZERO, digit);    /* bne t0, zero, digit */
        e_branch_to(0, X_T2, X_ZERO, sign);     /* beq t2, zero, sign */
        e_addi(X_T4, X_T4, -1);
        e_li(X_T5, 45);
        e_sb(X_T5, 0, X_T4);
        bind_label(sign);
        e_lw(X_T6, 24, X_SP);
        e_branch_to(0, X_T6, X_ZERO, nowrap);   /* beq t6, zero, nowrap */
        e_li(X_T5, 10);
        e_sb(X_T5, 0, X_T1);
        e_addi(X_T1, X_T1, 1);
        bind_label(nowrap);
        e_sub(X_A2, X_T1, X_T4);
        e_mv(X_A1, X_T4);
        e_li(X_A0, 1);
        e_li(X_A7, 1);
        e_ecall();
        e_lw(X_RA, 28, X_SP);
        e_addi(X_SP, X_SP, 32);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
    }

    bind_label(L_par);
    e_smask(X_A0);
    {
        int ret = new_label(), loop = new_label(), done = new_label();
        e_branch_to(4, X_A0, X_ZERO, ret);      /* blt a0, zero, ret */
        e_addi(X_SP, X_SP, -16);
        e_sw(X_RA, 12, X_SP);
        e_la(X_T1, data_arena);
        e_add(X_T1, X_T1, X_A0);
        e_li(X_T2, dsize);
        e_sub(X_T2, X_T2, X_A0);
        e_mv(X_T3, X_T1);
        e_li(X_T4, 0);
        bind_label(loop);
        e_branch_to(5, X_T4, X_T2, done);       /* bge t4, t2, done */
        e_lbu(X_T5, 0, X_T1);
        e_branch_to(0, X_T5, X_ZERO, done);     /* beq t5, zero, done */
        e_addi(X_T1, X_T1, 1);
        e_addi(X_T4, X_T4, 1);
        e_j(loop);
        bind_label(done);
        e_mv(X_A1, X_T3);
        e_mv(X_A2, X_T4);
        e_li(X_A0, 1);
        e_li(X_A7, 1);
        e_ecall();
        e_lw(X_RA, 12, X_SP);
        e_addi(X_SP, X_SP, 16);
        bind_label(ret);
        e32(enc_i(0, X_ZERO, X_RA, 0, 0x67));
    }
    emit_string_helpers();
    emit_float_helpers();
}

/* ---- layout, ELF and LZ4TOS ----------------------------------------- */

static void emit_rodata(void)
{
    static const uint8_t msg[] = "bounds\n";
    static const uint8_t zero = 0;
    static const int32_t p10[5] = { 1, 10, 100, 1000, 10000 };
    int i;

    while (text_len & 3)
        e_bytes(&zero, 1);
    bind_label(rodata_msg);
    e_bytes(msg, 7);

    while (text_len & 3)
        e_bytes(&zero, 1);
    bind_label(rodata_empty);
    e_bytes(&zero, 1);
    bind_label(rodata_panic);
    e_bytes((const uint8_t *)"panic: ", 7);
    e_bytes(&zero, 1);
    bind_label(data_strpool);
    if (strsize > 0)
        e_bytes(strpool, strsize);
    e_bytes(&zero, 1);

    while (text_len & 3)
        e_bytes(&zero, 1);
    bind_label(rodata_p10);
    for (i = 0; i < 5; i++)
        e32((uint32_t)p10[i]);
}

void rcc_arch_emit_body(void)
{
    int i, halt;
    text_len = 0;
    halt = new_label();
    if (rir3) {
        e_la(X_T3, data_g);
        if (hbase) {
            e_li(X_T4, hbase * 4);
            e_add(X_T3, X_T3, X_T4);
        }
        e_li(X_T4, gsize - hbase);
        e_sw(X_T4, 0, X_T3);                 /* one free heap block */
        e_la(X_T3, data_g);
        e_li(X_T4, GC_TOP_OFF);
        e_add(X_T3, X_T3, X_T4);
        e_sw(X_SP, 0, X_T3);                 /* stack high-water mark */

        /* initialise the managed string region after the literals */
        {
            int astart = new_label(), aspace = new_label(), adone = new_label();
            int anone = new_label();

            e_la(X_T3, data_arena);
            e_li(X_T4, dsize - 4);
            e_add(X_T3, X_T3, X_T4);
            e_lw(X_T4, 0, X_T3);             /* initial literal end */
            e_addi(X_T4, X_T4, 3);
            e_srli(X_T4, X_T4, 2);
            e_slli(X_T4, X_T4, 2);
            e_li(X_T5, 4);
            e_branch_to(7, X_T4, X_T5, astart);
            e_li(X_T4, 4);
            bind_label(astart);
            e_addi(X_T5, X_T4, 8);
            e_li(X_T6, dsize);
            e_branch_to(6, X_T5, X_T6, aspace);
            e_mv(X_T4, X_T6);
            e_j(anone);
            bind_label(aspace);
            e_li(X_T5, dsize);
            e_sub(X_T5, X_T5, X_T4);
            e_srli(X_T5, X_T5, 2);
            e_slli(X_T5, X_T5, 2);
            e_la(X_T6, data_arena);
            e_add(X_T6, X_T6, X_T4);
            e_sw(X_T5, 0, X_T6);             /* one free string block */
            e_j(adone);
            bind_label(anone);
            e_li(X_T4, dsize);
            bind_label(adone);
            e_la(X_T5, data_g);
            e_li(X_T6, ARENA_START_OFF);
            e_add(X_T5, X_T5, X_T6);
            e_sw(X_T4, 0, X_T5);
        }
    }
    e_call(func_label_for(main_fid));
    e_li(X_A7, 0);
    e_ecall();
    bind_label(halt);
    e_j(halt);
    for (i = 0; i < nfunc; i++)
        emit_function(func_order[i]);
    emit_helpers();
    while (text_len & 3)
        e32(0);
    bind_label(L_functab);
    for (i = 0; i < nfunc; i++) {
        int fl = func_label_for(i);
        if (emit_pass == 2)
            e32((uint32_t)(label_off[fl] - label_off[L_functab]));
        else
            e32(0);
    }
    emit_rodata();
}
void rcc_arch_init_labels(void)
{
    L_bounds = new_label();
    L_pi = new_label();
    L_pin = new_label();
    L_picommon = new_label();
    L_par = new_label();
    L_scmp = new_label();
    L_slen = new_label();
    L_scpy = new_label();
    L_scat = new_label();
    L_atoi = new_label();
    L_join = new_label();
    L_slice = new_label();
    L_salloc = new_label();
    L_agc = new_label();
    L_bcopy = new_label();
    L_pchar = new_label();
    L_functab = new_label();
    L_fmul = new_label();
    L_fdiv = new_label();
    L_fix = new_label();
    L_fixn0 = new_label();
    L_fixn = new_label();
    rodata_msg = new_label();
    rodata_p10 = new_label();
    rodata_empty = new_label();
    rodata_panic = new_label();
    L_capture = new_label();
    L_gc = new_label();
}

int rcc_arch_data_align(void) { return 16; }
int rcc_arch_machine(void) { return 243; }   /* EM_RISCV */
uint32_t rcc_arch_flags(void) { return 0; }
int rcc_arch_labels(void) { return label_next; }

#else
typedef int rcc_rv32_backend_not_selected;
int rcc_arch_labels(void) { return 0; }
#endif
