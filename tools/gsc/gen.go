package main

import (
	"go/ast"
	"go/constant"
	"go/token"
	"go/types"
	"sort"
)

type slot struct {
	base int
	size int
}

type value struct {
	slot  slot
	typ   types.Type
	multi []value
}

type fix struct {
	at    int
	field int // 0=a, 1=b, 2=c
	label int
}

type deferInfo struct {
	flag     slot
	args     []slot
	retBuf   slot
	callee   slot
	indirect bool
	fn       *types.Func
	w        int
}

type gen struct {
	c  *compiler
	fd *ast.FuncDecl

	vars     map[types.Object]slot
	params   []types.Object
	localTop int
	tempTop  int
	tempHigh int
	retPtr   slot
	retWords int

	addressed  map[types.Object]bool
	paramStage map[types.Object]slot
	addrLocals []types.Object
	mapPtrSlot slot

	namedResults []types.Object
	sig          *types.Signature
	panicL       int
	isLit        bool
	captures     []types.Object
	envSlot      slot

	defers    map[*ast.DeferStmt]*deferInfo
	deferList []*deferInfo

	entry  int
	labels map[int]int
	fixups []fix
	nextL  int

	loops      []loopCtx
	breakStack []int
	fallStack  []int
}

type loopCtx struct {
	breakL, contL int
}

func (g *gen) die(pos token.Pos, format string, args ...interface{}) {
	g.c.die(pos, format, args...)
}

func (g *gen) pc() int { return len(g.c.im.code) }

func (g *gen) emit(op int, a, b, c, d int) int {
	g.c.im.code = append(g.c.im.code, ins{int32(op), int32(a), int32(b), int32(c), int32(d)})
	return len(g.c.im.code) - 1
}

func (g *gen) label() int {
	g.nextL++
	return g.nextL
}

func (g *gen) mark(l int) { g.labels[l] = g.pc() }

func (g *gen) fix(at, field, l int) {
	g.fixups = append(g.fixups, fix{at, field, l})
}

func (g *gen) jmp(l int) {
	at := g.emit(opJMP, 0, 0, 0, 0)
	g.fix(at, 0, l)
}

func (g *gen) jz(reg, l int) {
	at := g.emit(opJZ, reg, 0, 0, 0)
	g.fix(at, 1, l)
}

func (g *gen) jneImm(reg, imm, l int) {
	at := g.emit(opJNE_I, reg, imm, 0, 0)
	g.fix(at, 2, l)
}

func (g *gen) jge(a, b, l int) {
	at := g.emit(opJGE, a, b, 0, 0)
	g.fix(at, 2, l)
}

func (g *gen) jltImm(a, imm, l int) {
	at := g.emit(opJLT_I, a, imm, 0, 0)
	g.fix(at, 2, l)
}

func (g *gen) jgeImm(a, imm, l int) {
	at := g.emit(opJGE_I, a, imm, 0, 0)
	g.fix(at, 2, l)
}

func (g *gen) patch() {
	for _, f := range g.fixups {
		target, ok := g.labels[f.label]
		if !ok {
			g.die(g.fd.Pos(), "internal: unresolved label %d", f.label)
		}
		switch f.field {
		case 0:
			g.c.im.code[f.at].a = int32(target)
		case 1:
			g.c.im.code[f.at].b = int32(target)
		case 2:
			g.c.im.code[f.at].c = int32(target)
		}
	}
	g.fixups = nil
}

// compileMethodWrapper emits the adapter behind a method value x.M.  The
// adapter's parameters are the method's ordinary parameters (without the
// receiver), followed by the return buffer and the hidden environment word.
// The environment points at the bound receiver, which the adapter reloads and
// passes to the real method as its first argument.
func (g *gen) compileIfaceMethodWrapper(fn *types.Func, iface types.Type, mi int) {
	sig := fn.Type().(*types.Signature)
	pw := 0
	for i := 0; i < sig.Params().Len(); i++ {
		pw += g.words(sig.Params().At(i).Type(), g.fd.Pos())
	}
	retWords := 0
	for i := 0; i < sig.Results().Len(); i++ {
		retWords += g.words(sig.Results().At(i).Type(), g.fd.Pos())
	}

	g.vars = make(map[types.Object]slot)
	g.labels = make(map[int]int)
	g.localTop = 0
	paramBase := g.localTop
	g.localTop += pw
	retSlot := slot{}
	if retWords > 1 {
		retSlot = slot{base: g.localTop, size: 1}
		g.localTop++
	}
	envSlot := slot{base: g.localTop, size: 1}
	g.localTop++
	descSlot := slot{base: g.localTop, size: 1}
	g.localTop++
	dataSlot := slot{base: g.localTop, size: 1}
	g.localTop++
	codeSlot := slot{base: g.localTop, size: 1}
	g.localTop++
	if g.localTop > maxSlots {
		g.die(g.fd.Pos(), "interface method value needs %d slots (max %d)", g.localTop, maxSlots)
	}
	g.tempTop = g.localTop

	g.entry = g.pc()
	w := 0
	for j := 0; j < pw; j++ {
		g.emit(opSTOREL, w, paramBase+j, 0, 0)
		w++
	}
	if retWords > 1 {
		g.emit(opSTOREL, w, retSlot.base, 0, 0)
		w++
	}
	g.emit(opSTOREL, w, envSlot.base, 0, 0)

	// env points at {descriptor, data}.
	g.load(envSlot, 0)
	g.emit(opLOADA, 0, 0, g.gsize(), 1)
	g.store(1, descSlot)
	g.load(descSlot, 0)
	nilL := g.label()
	g.jz(0, nilL)
	g.load(envSlot, 0)
	g.emit(opLOADA, 1, 0, g.gsize(), 1)
	g.store(1, dataSlot)
	g.load(descSlot, 0)
	g.emit(opLOADA, mi+1, 0, g.gsize(), 1)
	g.store(1, codeSlot)

	reg := 0
	for j := 0; j < pw; j++ {
		g.load(slot{base: paramBase + j, size: 1}, reg)
		g.emit(opARG, reg, reg, 0, 0)
		reg++
	}
	if retWords > 1 {
		g.load(retSlot, reg)
		g.emit(opARG, reg, reg, 0, 0)
		reg++
	}
	g.load(dataSlot, reg)
	g.emit(opARG, reg, reg, 0, 0)
	reg++
	if reg > 16 {
		g.die(g.fd.Pos(), "interface method value call needs more than 16 argument words")
	}
	g.load(codeSlot, 15)
	okl := g.label()
	g.jneImm(15, 0, okl)
	g.emit(opCONST, 9, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.emit(opCALLR, 15, 0, reg, 0)
	retL := g.label()
	g.jmpIfPanicTo(retL)
	g.mark(retL)
	g.emit(opRET, 0, 0, 0, 0)

	g.mark(nilL)
	g.emit(opCONST, 9, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.patch()
}

func (g *gen) compileMethodWrapper(fn *types.Func, deref bool) {
	sig := fn.Type().(*types.Signature)
	recv := sig.Recv()
	if recv == nil {
		g.die(g.fd.Pos(), "internal: method value wrapper for a plain function")
	}
	rn := g.words(recv.Type(), g.fd.Pos())
	pw := 0
	for i := 0; i < sig.Params().Len(); i++ {
		pw += g.words(sig.Params().At(i).Type(), g.fd.Pos())
	}
	retWords := 0
	for i := 0; i < sig.Results().Len(); i++ {
		retWords += g.words(sig.Results().At(i).Type(), g.fd.Pos())
	}

	g.vars = make(map[types.Object]slot)
	g.labels = make(map[int]int)
	g.localTop = 0
	recvBase := g.localTop
	g.localTop += rn
	ptrSlot := slot{}
	if deref {
		ptrSlot = slot{base: g.localTop, size: 1}
		g.localTop++
	}
	paramBase := g.localTop
	g.localTop += pw
	retSlot := slot{}
	if retWords > 1 {
		retSlot = slot{base: g.localTop, size: 1}
		g.localTop++
	}
	envSlot := slot{base: g.localTop, size: 1}
	g.localTop++
	if g.localTop > maxSlots {
		g.die(g.fd.Pos(), "method value needs %d slots (max %d)", g.localTop, maxSlots)
	}
	g.tempTop = g.localTop

	g.entry = g.pc()
	w := 0
	for j := 0; j < pw; j++ {
		g.emit(opSTOREL, w, paramBase+j, 0, 0)
		w++
	}
	if retWords > 1 {
		g.emit(opSTOREL, w, retSlot.base, 0, 0)
		w++
	}
	g.emit(opSTOREL, w, envSlot.base, 0, 0)
	w++

	// Pull the bound receiver out of the environment before touching any
	// argument registers.
	if deref {
		g.load(envSlot, 0)
		g.emit(opLOADA, 0, 0, g.gsize(), 1)
		g.store(1, ptrSlot)
		for j := 0; j < rn; j++ {
			g.load(ptrSlot, 0)
			g.emit(opLOADA, j, 0, g.gsize(), 1)
			g.store(1, slot{base: recvBase + j, size: 1})
		}
	} else {
		for j := 0; j < rn; j++ {
			g.load(envSlot, 0)
			g.emit(opLOADA, j, 0, g.gsize(), 1)
			g.store(1, slot{base: recvBase + j, size: 1})
		}
	}

	reg := 0
	for j := 0; j < rn; j++ {
		g.load(slot{base: recvBase + j, size: 1}, reg)
		g.emit(opARG, reg, reg, 0, 0)
		reg++
	}
	for j := 0; j < pw; j++ {
		g.load(slot{base: paramBase + j, size: 1}, reg)
		g.emit(opARG, reg, reg, 0, 0)
		reg++
	}
	if retWords > 1 {
		g.load(retSlot, reg)
		g.emit(opARG, reg, reg, 0, 0)
		reg++
	}
	g.emit(opCONST, 0, 0, 0, reg)
	g.emit(opARG, reg, reg, 0, 0)
	reg++
	if reg > 16 {
		g.die(g.fd.Pos(), "method value call needs more than 16 argument words")
	}
	id, ok := g.c.fid[fn]
	if !ok {
		g.die(g.fd.Pos(), "internal: no id for method %s", fn.Name())
	}
	g.emit(opCALL, id, 0, reg, 0)
	retL := g.label()
	g.jmpIfPanicTo(retL)
	g.mark(retL)
	g.emit(opRET, 0, 0, 0, 0)
	g.patch()
}

func (g *gen) alloc(n int) slot {
	s := slot{base: g.tempTop, size: n}
	g.tempTop += n
	if g.tempTop > g.tempHigh {
		g.tempHigh = g.tempTop
	}
	if g.tempTop > maxSlots {
		g.die(g.fd.Pos(), "function needs more than %d slots", maxSlots)
	}
	return s
}

func (g *gen) load(s slot, reg int) {
	g.emit(opLOADL, s.base, 0, 0, reg)
}

func (g *gen) store(reg int, s slot) {
	g.emit(opSTOREL, reg, s.base, 0, 0)
}

func (g *gen) constVal(v int32) value {
	s := g.alloc(1)
	g.emit(opCONST, int(v), 0, 0, 0)
	g.store(0, s)
	return value{slot: s}
}

func (g *gen) copyVal(dst slot, v value) {
	for i := 0; i < v.slot.size && i < dst.size; i++ {
		g.emit(opLOADL, v.slot.base+i, 0, 0, 0)
		g.emit(opSTOREL, 0, dst.base+i, 0, 0)
	}
}

func (g *gen) zero(dst slot) {
	g.emit(opCONST, 0, 0, 0, 0)
	for i := 0; i < dst.size; i++ {
		g.emit(opSTOREL, 0, dst.base+i, 0, 0)
	}
}

func (g *gen) compile() {
	sig := g.c.sigOf[g.fd]
	if sig == nil {
		sig, _ = g.c.info.Defs[g.fd.Name].Type().(*types.Signature)
	}
	if sig == nil {
		g.die(g.fd.Pos(), "internal: no signature")
	}
	g.sig = sig
	if lit := g.c.litDecl[g.fd]; lit != nil {
		g.isLit = true
		g.captures = g.c.litCaptures[lit]
	}
	g.vars = make(map[types.Object]slot)
	g.labels = make(map[int]int)
	g.panicL = g.label()
	g.addressed = make(map[types.Object]bool)
	g.paramStage = make(map[types.Object]slot)
	g.analyzeAddresses()

	// The receiver of a method is its first argument.
	if recv := sig.Recv(); recv != nil {
		size := g.words(recv.Type(), recv.Pos())
		if g.cellObject(recv) {
			g.paramStage[recv] = slot{base: g.localTop, size: size}
			g.localTop += size
			g.vars[recv] = slot{base: g.localTop, size: 1}
			g.localTop++
		} else {
			s := slot{base: g.localTop, size: size}
			g.localTop += size
			g.vars[recv] = s
		}
		g.params = append(g.params, recv)
	}
	// Parameters occupy the next slots, in order; CALL delivered them in r0..
	for i := 0; i < sig.Params().Len(); i++ {
		p := sig.Params().At(i)
		size := g.words(p.Type(), p.Pos())
		if g.cellObject(p) {
			g.paramStage[p] = slot{base: g.localTop, size: size}
			g.localTop += size
			g.vars[p] = slot{base: g.localTop, size: 1}
			g.localTop++
		} else {
			s := slot{base: g.localTop, size: size}
			g.localTop += size
			g.vars[p] = s
		}
		g.params = append(g.params, p)
	}
	for i := 0; i < sig.Results().Len(); i++ {
		g.retWords += g.words(sig.Results().At(i).Type(), g.fd.Pos())
	}
	if g.retWords > 1 {
		g.retPtr = slot{base: g.localTop, size: 1}
		g.localTop++
	}
	if g.isLit {
		g.envSlot = slot{base: g.localTop, size: 1}
		g.localTop++
	}
	if sig.Results().Len() > 0 && sig.Results().At(0).Name() != "" {
		for i := 0; i < sig.Results().Len(); i++ {
			o := sig.Results().At(i)
			size := g.words(o.Type(), o.Pos())
			if g.cellObject(o) {
				g.vars[o] = slot{base: g.localTop, size: 1}
				g.localTop++
				g.addrLocals = append(g.addrLocals, o)
			} else {
				g.vars[o] = slot{base: g.localTop, size: size}
				g.localTop += size
			}
			g.namedResults = append(g.namedResults, o)
		}
	}

	// All local variables get a slot before any code, so temporaries never
	// collide with a variable that is defined later in the body.
	type def struct {
		pos token.Pos
		obj *types.Var
	}
	var defs []def
	var litSpans [][2]token.Pos
	ast.Inspect(g.fd.Body, func(n ast.Node) bool {
		if lit, ok := n.(*ast.FuncLit); ok {
			litSpans = append(litSpans, [2]token.Pos{lit.Pos(), lit.End()})
		}
		return true
	})
	inLit := func(p token.Pos) bool {
		for _, s := range litSpans {
			if p >= s[0] && p <= s[1] {
				return true
			}
		}
		return false
	}
	for id, obj := range g.c.info.Defs {
		v, ok := obj.(*types.Var)
		if !ok {
			continue
		}
		if id.Pos() < g.fd.Body.Pos() || id.Pos() > g.fd.Body.End() {
			continue
		}
		if inLit(id.Pos()) {
			continue
		}
		defs = append(defs, def{id.Pos(), v})
	}
	sort.Slice(defs, func(i, j int) bool { return defs[i].pos < defs[j].pos })
	for _, d := range defs {
		if _, ok := g.vars[d.obj]; ok {
			continue
		}
		size := g.words(d.obj.Type(), d.obj.Pos())
		if g.cellObject(d.obj) {
			g.vars[d.obj] = slot{base: g.localTop, size: 1}
			g.localTop++
			g.addrLocals = append(g.addrLocals, d.obj)
		} else {
			s := slot{base: g.localTop, size: size}
			g.localTop += size
			g.vars[d.obj] = s
		}
	}
	for node, obj := range g.c.info.Implicits {
		cc, ok := node.(*ast.CaseClause)
		if !ok {
			continue
		}
		v, ok := obj.(*types.Var)
		if !ok {
			continue
		}
		if cc.Pos() < g.fd.Body.Pos() || cc.End() > g.fd.Body.End() {
			continue
		}
		if inLit(cc.Pos()) {
			continue
		}
		if _, exists := g.vars[v]; exists {
			continue
		}
		size := g.words(v.Type(), v.Pos())
		if size < 1 {
			size = 1
		}
		if g.cellObject(v) {
			g.vars[v] = slot{base: g.localTop, size: 1}
			g.localTop++
			g.addrLocals = append(g.addrLocals, v)
		} else {
			g.vars[v] = slot{base: g.localTop, size: size}
			g.localTop += size
		}
	}
	g.defers = make(map[*ast.DeferStmt]*deferInfo)
	ast.Inspect(g.fd.Body, func(n ast.Node) bool {
		if ds, ok := n.(*ast.DeferStmt); ok {
			info := &deferInfo{flag: slot{base: g.localTop, size: 1}}
			g.localTop++
			g.defers[ds] = info
			g.deferList = append(g.deferList, info)
		}
		return true
	})
	if g.localTop > maxSlots {
		g.die(g.fd.Pos(), "locals need %d slots (max %d)", g.localTop, maxSlots)
	}
	g.tempTop = g.localTop

	g.entry = g.pc()
	{
		w := 0
		for _, p := range g.params {
			s := g.vars[p]
			if st, ok := g.paramStage[p]; ok {
				s = st
			}
			for j := 0; j < s.size; j++ {
				g.emit(opSTOREL, w, s.base+j, 0, 0)
				w++
			}
		}
		if w > 16 {
			g.die(g.fd.Pos(), "function parameters need more than 16 words")
		}
		if g.retWords > 1 {
			g.emit(opSTOREL, w, g.retPtr.base, 0, 0)
			w++
		}
		if g.isLit {
			g.emit(opSTOREL, w, g.envSlot.base, 0, 0)
			w++
		}
		for _, p := range g.params {
			st, ok := g.paramStage[p]
			if !ok {
				continue
			}
			g.allocCell(p, p.Type())
			ps := g.vars[p]
			for j := 0; j < st.size; j++ {
				g.load(ps, 0)
				if j != 0 {
					g.emit(opADDI, 0, j, 0, 0)
				}
				g.load(slot{base: st.base + j, size: 1}, 1)
				g.emit(opSTOREA, 0, 0, 1, g.gsize())
			}
		}
		for _, obj := range g.addrLocals {
			g.allocCell(obj, obj.Type())
		}
		for _, o := range g.namedResults {
			g.zeroObject(o)
		}
		for _, d := range g.deferList {
			g.emit(opCONST, 0, 0, 0, 0)
			g.store(0, d.flag)
		}
	}
	if g.isLit {
		for i, o := range g.captures {
			cs := slot{base: g.localTop, size: 1}
			g.localTop++
			g.load(g.envSlot, 0)
			if i != 0 {
				g.emit(opADDI, 0, i, 0, 0)
			}
			g.emit(opLOADA, 0, 0, g.gsize(), 1)
			g.store(1, cs)
			g.vars[o] = cs
			g.addressed[o] = true
		}
		if g.localTop > maxSlots {
			g.die(g.fd.Pos(), "locals need more than %d slots", maxSlots)
		}
	}

	if g.fd.Recv == nil && g.fd.Name.Name == "main" {
		for _, gi := range g.c.globalInits {
			v := g.evalExpr(gi.expr)
			if v.multi != nil {
				g.die(gi.expr.Pos(), "multi-value global initializer is not supported")
			}
			v = g.convertFor(gi.obj.Type(), v, gi.expr.Pos())
			gs, ok := g.c.globals[gi.obj]
			if !ok {
				g.die(gi.expr.Pos(), "internal: no global slot")
			}
			for j := 0; j < gs.size; j++ {
				g.load(slot{base: v.slot.base + j, size: 1}, 0)
				g.emit(opSTOREG, gs.base+j, 0, 0, 0)
			}
		}
		for _, fn := range g.c.inits {
			id, ok := g.c.fid[fn]
			if !ok {
				g.die(g.fd.Pos(), "internal: no id for init")
			}
			g.emit(opCALL, id, 0, 0, 0)
		}
	}
	g.compileStmt(g.fd.Body)
	g.emitDefers()
	g.emitZeroResults()
	g.emit(opRET, 0, 0, 0, 0)

	g.mark(g.panicL)
	g.emitDefers()
	if g.fd.Recv == nil && g.fd.Name.Name == "main" {
		abort := g.label()
		g.jmpIfPanicTo(abort)
		if len(g.namedResults) > 0 {
			g.emitResultValues()
		} else {
			g.emitZeroResults()
		}
		g.emit(opRET, 0, 0, 0, 0)
		g.mark(abort)
		g.emit(opPANICEND, 0, 0, 0, 0)
	} else {
		if len(g.namedResults) > 0 {
			g.emitResultValues()
		} else {
			g.emitZeroResults()
		}
		g.emit(opRET, 0, 0, 0, 0)
	}
	g.patch()
}

func (c *compiler) words(t types.Type, pos token.Pos) int {
	u := t.Underlying()
	if _, ok := u.(*types.Pointer); ok {
		return 1
	}
	if _, ok := u.(*types.Map); ok {
		return 1
	}
	if _, ok := u.(*types.Signature); ok {
		return 2
	}
	if iface, ok := u.(*types.Interface); ok {
		if c.isErrorType(t) {
			return 1
		}
		if iface.NumMethods() == 0 {
			return 2
		}
		return 2
	}
	if a, ok := u.(*types.Array); ok {
		ew := c.words(a.Elem(), pos)
		if ew < 1 {
			return 0
		}
		return int(a.Len()) * ew
	}
	if _, ok := u.(*types.Slice); ok {
		return 3
	}
	if st, ok := u.(*types.Struct); ok {
		n := 0
		for i := 0; i < st.NumFields(); i++ {
			n += c.words(st.Field(i).Type(), pos)
		}
		if n == 0 {
			n = 1
		}
		return n
	}
	if b, ok := u.(*types.Basic); ok {
		switch {
		case b.Info()&types.IsInteger != 0, b.Kind() == types.Bool, b.Kind() == types.String:
			return 1
		}
	}
	c.die(pos, "unsupported type %s", t)
	return 0
}

func (g *gen) allocCell(obj types.Object, t types.Type) {
	size := g.words(t, g.fd.Pos())
	g.emit(opCONST, size, 0, 0, 0)
	g.emit(opALLOC, 0, 0, 0, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 6, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.store(0, g.vars[obj])
}

func (g *gen) analyzeAddresses() {
	var mark func(ast.Expr)
	mark = func(e ast.Expr) {
		for {
			if p, ok := e.(*ast.ParenExpr); ok {
				e = p.X
				continue
			}
			break
		}
		switch x := e.(type) {
		case *ast.Ident:
			if obj := g.c.objOf(x); obj != nil {
				if _, global := g.c.globals[obj]; !global {
					if _, ok := obj.(*types.Var); ok {
						g.addressed[obj] = true
					}
				}
			}
		case *ast.SelectorExpr:
			if t := g.c.typeOf(x.X); t != nil {
				if _, ptr := t.Underlying().(*types.Pointer); !ptr {
					mark(x.X)
				}
			}
		}
	}
	ast.Inspect(g.fd.Body, func(n ast.Node) bool {
		if u, ok := n.(*ast.UnaryExpr); ok && u.Op == token.AND {
			mark(u.X)
		}
		if sel, ok := n.(*ast.SelectorExpr); ok {
			if s := g.c.info.Selections[sel]; s != nil && s.Kind() == types.MethodVal {
				fn, _ := s.Obj().(*types.Func)
				if fn != nil {
					if rs, ok := fn.Type().(*types.Signature); ok {
						if r := rs.Recv(); r != nil {
							if _, ptr := r.Type().Underlying().(*types.Pointer); ptr {
								mark(sel.X)
							}
						}
					}
				}
			}
		}
		return true
	})
}

func (g *gen) words(t types.Type, pos token.Pos) int { return g.c.words(t, pos) }

func (g *gen) isArrayType(t types.Type) bool {
	_, ok := t.Underlying().(*types.Array)
	return ok
}

// containsArray reports whether a value of this type has an array anywhere in
// it.  Such locals live in heap cells so array elements can be indexed and
// sliced through an address.
func (g *gen) containsArray(t types.Type) bool {
	switch u := t.Underlying().(type) {
	case *types.Array:
		return true
	case *types.Struct:
		for i := 0; i < u.NumFields(); i++ {
			if g.containsArray(u.Field(i).Type()) {
				return true
			}
		}
	}
	return false
}

type sfield struct {
	off  int
	size int
}

type slayout struct {
	size   int
	fields map[*types.Var]sfield
	order  []*types.Var
}

func (g *gen) structLayout(st *types.Struct) *slayout {
	l := &slayout{fields: make(map[*types.Var]sfield)}
	off := 0
	for i := 0; i < st.NumFields(); i++ {
		f := st.Field(i)
		sz := g.words(f.Type(), f.Pos())
		l.fields[f] = sfield{off: off, size: sz}
		l.order = append(l.order, f)
		off += sz
	}
	l.size = off
	if l.size == 0 {
		l.size = 1
	}
	return l
}

func (g *gen) structOf(t types.Type) *types.Struct {
	st, _ := t.Underlying().(*types.Struct)
	return st
}

func (g *gen) isPointerType(t types.Type) bool {
	_, ok := t.Underlying().(*types.Pointer)
	return ok
}

func (g *gen) isIfaceValue(t types.Type) bool {
	if t == nil {
		return false
	}
	_, ok := t.Underlying().(*types.Interface)
	return ok && !g.c.isErrorType(t)
}

func isUntypedNilType(t types.Type) bool {
	if t == nil {
		return true
	}
	b, ok := t.Underlying().(*types.Basic)
	return ok && b.Kind() == types.UntypedNil
}

// selectionPath walks an embedded-field index path and returns the flat word
// offset and the type reached.  Pointer-embedded fields in the middle of a
// path are rejected; the final step may still be a pointer field.
func (g *gen) selectionPath(t types.Type, path []int, pos token.Pos) (int, types.Type, bool) {
	off := 0
	for i, idx := range path {
		if pt, ok := t.Underlying().(*types.Pointer); ok {
			t = pt.Elem()
		}
		st, ok := t.Underlying().(*types.Struct)
		if !ok || idx < 0 || idx >= st.NumFields() {
			return 0, nil, false
		}
		f := st.Field(idx)
		lay := g.structLayout(st)
		fs, ok := lay.fields[f]
		if !ok {
			return 0, nil, false
		}
		if i+1 < len(path) && g.isPointerType(f.Type()) {
			g.die(pos, "pointer-embedded fields are not supported")
		}
		off += fs.off
		t = f.Type()
	}
	return off, t, true
}

// baseAddr returns the address of the object an expression denotes: the
// pointer value for a pointer expression, otherwise the address of the
// operand.
func (g *gen) baseAddr(x ast.Expr) (slot, bool) {
	if g.isPointerType(g.c.typeOf(x)) {
		return g.evalExpr(x).slot, true
	}
	return g.addressOf(x)
}

func (g *gen) loadAt(x ast.Expr, off, n int) value {
	if a, ok := g.baseAddr(x); ok {
		dst := g.alloc(n)
		for j := 0; j < n; j++ {
			g.load(a, 0)
			if off+j != 0 {
				g.emit(opADDI, 0, off+j, 0, 0)
			}
			g.emit(opLOADA, 0, 0, g.gsize(), 1)
			g.store(1, slot{base: dst.base + j, size: 1})
		}
		return value{slot: dst, typ: g.c.typeOf(x)}
	}
	v := g.evalExpr(x)
	if off+n > v.slot.size {
		g.die(x.Pos(), "internal: field offset out of range")
	}
	return value{slot: slot{base: v.slot.base + off, size: n}, typ: g.c.typeOf(x)}
}

func (g *gen) addrAt(x ast.Expr, off int) (slot, bool) {
	a, ok := g.baseAddr(x)
	if !ok {
		return slot{}, false
	}
	return g.addToSlot(a, off), true
}

// methodReceiver builds the receiver value for a method selection, following
// embedded fields when the selection is promoted.
func (g *gen) methodReceiver(x ast.Expr, sel *types.Selection, r *types.Var) (value, bool) {
	bt := g.c.typeOf(x)
	path := sel.Index()
	// Method selections append the method's own index after the embedded
	// field path; fields live one level above it.
	if len(path) > 0 {
		path = path[:len(path)-1]
	}
	rPtr := g.isPointerType(r.Type())
	if len(path) == 0 {
		if rPtr {
			if g.isPointerType(bt) {
				return value{slot: g.evalExpr(x).slot, typ: bt}, true
			}
			a, ok := g.addrAt(x, 0)
			if !ok {
				return value{}, false
			}
			return value{slot: a, typ: r.Type()}, true
		}
		if g.isPointerType(bt) {
			pv := g.evalExpr(x)
			elem := bt.Underlying().(*types.Pointer).Elem()
			n := g.words(elem, x.Pos())
			dst := g.alloc(n)
			for j := 0; j < n; j++ {
				g.load(pv.slot, 0)
				if j != 0 {
					g.emit(opADDI, 0, j, 0, 0)
				}
				g.emit(opLOADA, 0, 0, g.gsize(), 1)
				g.store(1, slot{base: dst.base + j, size: 1})
			}
			return value{slot: dst, typ: elem}, true
		}
		n := g.words(bt, x.Pos())
		v := g.loadAt(x, 0, n)
		return value{slot: v.slot, typ: bt}, true
	}
	off, ft, ok := g.selectionPath(bt, path, x.Pos())
	if !ok {
		return value{}, false
	}
	ftPtr := g.isPointerType(ft)
	switch {
	case rPtr && !ftPtr:
		a, ok := g.addrAt(x, off)
		if !ok {
			return value{}, false
		}
		return value{slot: a, typ: r.Type()}, true
	case rPtr && ftPtr:
		v := g.loadAt(x, off, 1)
		return value{slot: v.slot, typ: ft}, true
	case !rPtr && ftPtr:
		p := g.loadAt(x, off, 1)
		elem := ft.Underlying().(*types.Pointer).Elem()
		n := g.words(elem, x.Pos())
		dst := g.alloc(n)
		for j := 0; j < n; j++ {
			g.load(p.slot, 0)
			if j != 0 {
				g.emit(opADDI, 0, j, 0, 0)
			}
			g.emit(opLOADA, 0, 0, g.gsize(), 1)
			g.store(1, slot{base: dst.base + j, size: 1})
		}
		return value{slot: dst, typ: elem}, true
	default:
		n := g.words(ft, x.Pos())
		v := g.loadAt(x, off, n)
		return value{slot: v.slot, typ: ft}, true
	}
}

func (g *gen) isInt(t types.Type) bool {
	b, ok := t.Underlying().(*types.Basic)
	return ok && (b.Info()&types.IsInteger != 0)
}

func (g *gen) isBool(t types.Type) bool {
	b, ok := t.Underlying().(*types.Basic)
	return ok && b.Kind() == types.Bool
}

func (g *gen) isString(t types.Type) bool {
	b, ok := t.Underlying().(*types.Basic)
	return ok && b.Info()&types.IsString != 0
}

func (g *gen) isFuncType(t types.Type) bool {
	_, ok := t.Underlying().(*types.Signature)
	return ok
}

func (g *gen) isIntSlice(t types.Type) bool {
	s, ok := t.Underlying().(*types.Slice)
	if !ok {
		return false
	}
	return g.isInt(s.Elem())
}

func (g *gen) sliceInfo(t types.Type, pos token.Pos) (types.Type, int, bool) {
	s, ok := t.Underlying().(*types.Slice)
	if !ok {
		return nil, 0, false
	}
	return s.Elem(), g.words(s.Elem(), pos), true
}

func (g *gen) mapKeyShape(t types.Type) bool {
	switch u := t.Underlying().(type) {
	case *types.Basic:
		return u.Info()&(types.IsInteger|types.IsBoolean) != 0
	case *types.Pointer:
		return true
	case *types.Struct:
		for i := 0; i < u.NumFields(); i++ {
			if !g.mapKeyShape(u.Field(i).Type()) {
				return false
			}
		}
		return true
	case *types.Array:
		return g.mapKeyShape(u.Elem())
	}
	return false
}

func (g *gen) mapKeyOK(t types.Type) bool {
	if g.isString(t) {
		return true
	}
	return g.mapKeyShape(t)
}

func (g *gen) mapInfo(t types.Type, pos token.Pos) (int, int, int, bool) {
	m, ok := t.Underlying().(*types.Map)
	if !ok {
		return 0, 0, 0, false
	}
	if !g.mapKeyOK(m.Key()) {
		g.die(pos, "map keys must be comparable words without string fields, not %s", m.Key())
	}
	kw := g.words(m.Key(), pos)
	vw := g.words(m.Elem(), pos)
	return kw, vw, 1 + kw + vw, true
}

func (g *gen) mapKeyIsString(t types.Type) bool {
	m, ok := t.Underlying().(*types.Map)
	return ok && g.isString(m.Key())
}

// mapKeyMismatch jumps to the next entry when the key comparison failed.
// STRCMP yields 0 for equal strings, while EQ yields 1 for equal words.
func (g *gen) mapKeyMismatch(keyStr bool, next int) {
	if keyStr {
		g.jneImm(6, 0, next)
	} else {
		g.jz(6, next)
	}
}

// emitKeyCompare compares the probe key with the entry key; r4 must hold the
// entry address.  It jumps to next on the first mismatching word.
func (g *gen) emitKeyCompare(keySlot slot, kw int, keyStr bool, next int) {
	if kw == 1 {
		g.emit(opADDI, 4, 1, 0, 5)
		g.emit(opLOADA, 0, 5, g.gsize(), 6)
		g.load(keySlot, 1)
		if keyStr {
			g.emit(opSTRCMP, 6, 1, 0, 6)
		} else {
			g.emit(opEQ, 6, 1, 0, 6)
		}
		g.mapKeyMismatch(keyStr, next)
		return
	}
	for j := 0; j < kw; j++ {
		g.emit(opADDI, 4, 1+j, 0, 5)
		g.emit(opLOADA, 0, 5, g.gsize(), 6)
		g.load(slot{base: keySlot.base + j, size: 1}, 1)
		g.emit(opEQ, 6, 1, 0, 6)
		g.jz(6, next)
	}
}

func (g *gen) compileStmt(s ast.Stmt) {
	if s == nil {
		return
	}
	// Conservative GC scans every frame slot and register.  Zero the scratch
	// area between statements so a stale pointer from the previous statement
	// cannot pin an old slice and starve the heap.
	if g.tempHigh > g.localTop {
		g.emit(opCONST, 0, 0, 0, 0)
		for i := g.localTop; i < g.tempHigh; i++ {
			g.emit(opSTOREL, 0, i, 0, 0)
		}
	}
	for r := 0; r < 16; r++ {
		g.emit(opCONST, 0, 0, 0, r)
	}
	g.tempTop = g.localTop
	g.tempHigh = g.localTop
	switch st := s.(type) {
	case *ast.BlockStmt:
		for _, x := range st.List {
			g.compileStmt(x)
		}
	case *ast.ExprStmt:
		g.evalExpr(st.X)
	case *ast.AssignStmt:
		g.compileAssign(st)
	case *ast.DeclStmt:
		g.compileDecl(st)
	case *ast.IncDecStmt:
		g.compileIncDec(st)
	case *ast.IfStmt:
		g.compileIf(st)
	case *ast.ForStmt:
		g.compileFor(st)
	case *ast.RangeStmt:
		g.compileRange(st)
	case *ast.SwitchStmt:
		g.compileSwitch(st)
	case *ast.TypeSwitchStmt:
		g.compileTypeSwitch(st)
	case *ast.ReturnStmt:
		if len(g.namedResults) > 0 {
			g.compileNamedReturn(st)
			break
		}
		if g.retWords > 1 {
			var vals []value
			if len(st.Results) == 1 {
				v := g.evalExpr(st.Results[0])
				if v.multi != nil {
					vals = v.multi
				} else {
					vals = []value{v}
				}
			} else {
				for _, e := range st.Results {
					vals = append(vals, g.evalExpr(e))
				}
			}
			off := 0
			for i, v := range vals {
				if i < g.sig.Results().Len() {
					v = g.convertFor(g.sig.Results().At(i).Type(), v, st.Pos())
				}
				if v.multi != nil {
					g.die(st.Pos(), "nested multi-value return is not supported")
				}
				for j := 0; j < v.slot.size; j++ {
					g.load(g.retPtr, 0)
					g.emit(opADDI, 0, off+j, 0, 1)
					g.load(slot{base: v.slot.base + j, size: 1}, 2)
					g.emit(opSTOREA, 0, 1, 2, g.gsize())
				}
				off += v.slot.size
			}
			if off != g.retWords {
				g.die(st.Pos(), "return has %d words, want %d", off, g.retWords)
			}
			g.emitDefers()
			g.emit(opCONST, 0, 0, 0, 0)
			g.emit(opRET, 0, 0, 0, 0)
			break
		}
		if len(st.Results) > 1 {
			g.die(st.Pos(), "multiple return values are not supported here")
		}
		if len(st.Results) == 1 {
			v := g.evalExpr(st.Results[0])
			if v.multi != nil {
				g.die(st.Pos(), "multi-value return in a single-value function")
			}
			if v.slot.size != 1 {
				g.die(st.Pos(), "only single-word returns are supported")
			}
			v = g.convertFor(g.sig.Results().At(0).Type(), v, st.Pos())
			g.emitDefers()
			g.load(v.slot, 0)
		} else {
			g.emitDefers()
			g.emit(opCONST, 0, 0, 0, 0)
		}
		g.emit(opRET, 0, 0, 0, 0)
	case *ast.BranchStmt:
		g.compileBranch(st)
	case *ast.DeferStmt:
		g.compileDefer(st)
	case *ast.EmptyStmt:
	default:
		g.die(s.Pos(), "unsupported statement %T", s)
	}
}

func (g *gen) compileAssign(st *ast.AssignStmt) {
	if len(st.Lhs) != len(st.Rhs) && !(len(st.Rhs) == 1 && len(st.Lhs) > 1) {
		g.die(st.Pos(), "multiple assignment is not supported yet")
	}
	if st.Tok != token.ASSIGN && st.Tok != token.DEFINE {
		if len(st.Lhs) != 1 {
			g.die(st.Pos(), "compound assignment needs one target")
		}
		old := g.evalExpr(st.Lhs[0])
		rhs := g.evalExpr(st.Rhs[0])
		if old.slot.size != 1 || rhs.slot.size != 1 {
			g.die(st.Pos(), "compound assignment needs word operands")
		}
		if g.isString(g.c.typeOf(st.Lhs[0])) {
			if st.Tok != token.ADD_ASSIGN {
				g.die(st.Pos(), "only += is supported on strings")
			}
			s := g.alloc(1)
			g.load(old.slot, 0)
			g.load(rhs.slot, 1)
			g.emit(opSTRJOIN, 0, 1, 0, 0)
			g.store(0, s)
			g.assignTo(st.Lhs[0], value{slot: s})
			return
		}
		op := 0
		switch st.Tok {
		case token.ADD_ASSIGN:
			op = opADD
		case token.SUB_ASSIGN:
			op = opSUB
		case token.MUL_ASSIGN:
			op = opMUL
		case token.QUO_ASSIGN:
			op = opDIV
		case token.REM_ASSIGN:
			op = opMOD
		case token.AND_ASSIGN:
			op = opAND
		case token.OR_ASSIGN:
			op = opOR
		case token.XOR_ASSIGN:
			op = opXOR
		case token.AND_NOT_ASSIGN:
			op = opANDNOT
		case token.SHL_ASSIGN:
			op = opSHL
		case token.SHR_ASSIGN:
			op = opSHR
		default:
			g.die(st.Pos(), "unsupported assignment %s", st.Tok)
		}
		g.load(old.slot, 0)
		g.load(rhs.slot, 1)
		g.emit(op, 0, 1, 0, 0)
		ns := g.alloc(1)
		g.store(0, ns)
		g.assignTo(st.Lhs[0], value{slot: ns})
		return
	}
	if len(st.Lhs) > 1 {
		var vals []value
		if len(st.Rhs) == 1 {
			if ta, ok := st.Rhs[0].(*ast.TypeAssertExpr); ok {
				v := g.evalTypeAssert(ta, true)
				vals = v.multi
			}
			if idx, ok := st.Rhs[0].(*ast.IndexExpr); ok && vals == nil {
				if _, _, _, isMap := g.mapInfo(g.c.typeOf(idx.X), idx.Pos()); isMap {
					v, found := g.evalMapGet(idx, true)
					vals = []value{v, {slot: found, typ: types.Typ[types.Bool]}}
				}
			}
			if vals == nil {
				v := g.evalExpr(st.Rhs[0])
				if v.multi != nil {
					vals = v.multi
				} else {
					vals = []value{v}
				}
			}
		} else {
			for _, rhs := range st.Rhs {
				vals = append(vals, g.evalExpr(rhs))
			}
		}
		if len(vals) != len(st.Lhs) {
			g.die(st.Pos(), "assignment has %d values, want %d", len(vals), len(st.Lhs))
		}
		for i, lhs := range st.Lhs {
			if st.Tok == token.DEFINE {
				id, ok := lhs.(*ast.Ident)
				if !ok {
					g.die(lhs.Pos(), ":= needs an identifier")
				}
				if id.Name == "_" {
					continue
				}
				obj := g.c.info.Defs[id]
				if obj == nil {
					// At least one name was already declared in this scope.
					g.assignTo(lhs, vals[i])
				} else {
					g.storeObject(obj, vals[i])
				}
			} else {
				g.assignTo(lhs, vals[i])
			}
		}
		return
	}
	for i, lhs := range st.Lhs {
		rhs := st.Rhs[i]
		if st.Tok == token.DEFINE {
			id, ok := lhs.(*ast.Ident)
			if !ok {
				g.die(lhs.Pos(), ":= needs an identifier")
			}
			v := g.evalExpr(rhs)
			if v.multi != nil {
				g.die(rhs.Pos(), "multi-value call in a single-value assignment")
			}
			if id.Name == "_" {
				continue
			}
			if obj := g.c.info.Defs[id]; obj != nil {
				g.storeObject(obj, v)
			} else {
				g.assignTo(lhs, v)
			}
			continue
		}
		v := g.evalExpr(rhs)
		if v.multi != nil {
			g.die(rhs.Pos(), "multi-value call in a single-value assignment")
		}
		g.assignTo(lhs, v)
	}
}

func (g *gen) compileDecl(st *ast.DeclStmt) {
	gd, ok := st.Decl.(*ast.GenDecl)
	if !ok {
		g.die(st.Pos(), "only var declarations are supported")
	}
	switch gd.Tok {
	case token.CONST, token.TYPE:
		// Constants and local type declarations exist only for the type
		// checker; uses are folded into values or share the representation.
		return
	case token.VAR:
	default:
		g.die(st.Pos(), "only var declarations are supported")
	}
	for _, sp := range gd.Specs {
		vs := sp.(*ast.ValueSpec)
		for i, id := range vs.Names {
			obj := g.c.info.Defs[id]
			if id.Name == "_" {
				if i < len(vs.Values) {
					g.evalExpr(vs.Values[i])
				}
				continue
			}
			if i < len(vs.Values) {
				v := g.evalExpr(vs.Values[i])
				g.storeObject(obj, v)
			} else {
				g.zeroObject(obj)
			}
		}
	}
}

func (g *gen) compileIncDec(st *ast.IncDecStmt) {
	v := g.evalExpr(st.X)
	if v.slot.size != 1 || !g.isInt(g.c.typeOf(st.X)) {
		g.die(st.Pos(), "++/-- needs an integer")
	}
	op := opADD
	if st.Tok == token.DEC {
		op = opSUB
	}
	g.load(v.slot, 0)
	g.emit(opCONST, 1, 0, 0, 1)
	g.emit(op, 0, 1, 0, 0)
	ns := g.alloc(1)
	g.store(0, ns)
	g.assignTo(st.X, value{slot: ns})
}

func (g *gen) compileIf(st *ast.IfStmt) {
	if st.Init != nil {
		g.compileStmt(st.Init)
	}
	elseL := g.label()
	doneL := g.label()
	v := g.evalExpr(st.Cond)
	g.load(v.slot, 0)
	g.jz(0, elseL)
	g.compileStmt(st.Body)
	g.jmp(doneL)
	g.mark(elseL)
	if st.Else != nil {
		g.compileStmt(st.Else)
	}
	g.mark(doneL)
}

func (g *gen) freshCell(obj types.Object, typ types.Type, copyOld bool) {
	n := g.words(typ, g.fd.Pos())
	if n < 1 {
		n = 1
	}
	cell := g.alloc(1)
	g.emit(opCONST, n, 0, 0, 0)
	g.emit(opALLOC, 0, 0, 0, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 6, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.store(0, cell)
	if copyOld {
		old := g.vars[obj]
		for j := 0; j < n; j++ {
			g.load(old, 1)
			if j != 0 {
				g.emit(opADDI, 1, j, 0, 1)
			}
			g.emit(opLOADA, 0, 1, g.gsize(), 2)
			g.load(cell, 3)
			if j != 0 {
				g.emit(opADDI, 3, j, 0, 3)
			}
			g.emit(opSTOREA, 0, 3, 2, g.gsize())
		}
	}
	g.load(cell, 0)
	g.store(0, g.vars[obj])
}

func (g *gen) rangeFresh(st *ast.RangeStmt, e ast.Expr, typ types.Type) {
	if st.Tok != token.DEFINE || e == nil {
		return
	}
	id, ok := e.(*ast.Ident)
	if !ok || id.Name == "_" {
		return
	}
	obj := g.c.info.Defs[id]
	if obj == nil || !g.c.captured[obj] {
		return
	}
	g.freshCell(obj, typ, false)
}

func (g *gen) compileFor(st *ast.ForStmt) {
	if st.Init != nil {
		g.compileStmt(st.Init)
	}
	condL := g.label()
	postL := g.label()
	doneL := g.label()
	g.loops = append(g.loops, loopCtx{breakL: doneL, contL: postL})
	g.breakStack = append(g.breakStack, doneL)
	g.mark(condL)
	if st.Cond != nil {
		v := g.evalExpr(st.Cond)
		g.load(v.slot, 0)
		g.jz(0, doneL)
	}
	g.compileStmt(st.Body)
	g.mark(postL)
	if as, ok := st.Init.(*ast.AssignStmt); ok && as.Tok == token.DEFINE {
		for _, l := range as.Lhs {
			id, ok := l.(*ast.Ident)
			if !ok || id.Name == "_" {
				continue
			}
			obj := g.c.info.Defs[id]
			if obj != nil && g.c.captured[obj] {
				g.freshCell(obj, obj.Type(), true)
			}
		}
	}
	if st.Post != nil {
		g.compileStmt(st.Post)
	}
	g.jmp(condL)
	g.mark(doneL)
	g.loops = g.loops[:len(g.loops)-1]
	g.breakStack = g.breakStack[:len(g.breakStack)-1]
}

func (g *gen) parseRangeTarget(st *ast.RangeStmt, e ast.Expr, v value) {
	if e == nil {
		return
	}
	id, ok := e.(*ast.Ident)
	if ok && id.Name == "_" {
		return
	}
	if st.Tok == token.DEFINE {
		if !ok {
			g.die(e.Pos(), "range := needs an identifier")
		}
		obj := g.c.info.Defs[id]
		g.storeObject(obj, v)
		return
	}
	g.assignTo(e, v)
}

func (g *gen) compileRange(st *ast.RangeStmt) {
	// Reserve the loop counter before evaluating X: it must be a hidden local
	// below the scratch area, not a temporary that the body will clear.
	idx := slot{base: g.localTop, size: 1}
	g.localTop++
	if g.localTop > maxSlots {
		g.die(st.Pos(), "locals need more than %d slots", maxSlots)
	}
	g.tempTop = g.localTop
	g.tempHigh = g.localTop

	t := g.c.typeOf(st.X)
	x := g.evalExpr(st.X)
	if kw, vw, ew, ok := g.mapInfo(t, st.Pos()); ok {
		g.compileMapRange(st, x, kw, vw, ew, idx)
		return
	}
	if g.isInt(t) {
		g.compileIntRange(st, x, idx, t)
		return
	}
	isString := g.isString(t)
	isArray := false
	var arr *types.Array
	ew := 1
	if !isString {
		if a, ok := t.Underlying().(*types.Array); ok {
			isArray = true
			arr = a
			ew = g.words(a.Elem(), st.Pos())
		} else {
			var ok bool
			_, ew, ok = g.sliceInfo(t, st.Pos())
			if !ok {
				g.die(st.Pos(), "range is only supported on slices, arrays, maps and string")
			}
		}
	}
	// Promote the iterated value and its length below the scratch area: the
	// body clears temporaries at every statement boundary.
	var src slot
	var lenSlot slot
	if isString {
		src = slot{base: g.localTop, size: 1}
		g.localTop++
		lenSlot = slot{base: g.localTop, size: 1}
		g.localTop++
		g.copyVal(src, x)
		g.load(src, 0)
		g.emit(opSTRLEN, 0, 0, 0, 1)
		g.store(1, lenSlot)
	} else if isArray {
		n := int(arr.Len()) * ew
		src = slot{base: g.localTop, size: 3}
		g.localTop += 3
		// Copy the array into a heap cell before src reuses the first temp
		// words; the loop body may clear temporaries, the cell survives.
		g.emit(opCONST, n, 0, 0, 0)
		g.emit(opALLOC, 0, 0, 0, 0)
		okl := g.label()
		g.jneImm(0, 0, okl)
		g.emit(opCONST, 6, 0, 0, 0)
		g.emit(opPANIC, 0, 0, 0, 0)
		g.mark(okl)
		cell := g.alloc(1)
		g.store(0, cell)
		for j := 0; j < n; j++ {
			g.load(cell, 1)
			if j != 0 {
				g.emit(opADDI, 1, j, 0, 1)
			}
			g.load(slot{base: x.slot.base + j, size: 1}, 2)
			g.emit(opSTOREA, 0, 1, 2, g.gsize())
		}
		g.load(cell, 0)
		g.store(0, slot{base: src.base, size: 1})
		g.emit(opCONST, int(arr.Len()), 0, 0, 0)
		g.store(0, slot{base: src.base + 1, size: 1})
		g.store(0, slot{base: src.base + 2, size: 1})
		lenSlot = slot{base: src.base + 1, size: 1}
	} else {
		src = slot{base: g.localTop, size: 3}
		g.localTop += 3
		g.copyVal(src, x)
		lenSlot = slot{base: src.base + 1, size: 1}
	}
	if g.localTop > maxSlots {
		g.die(st.Pos(), "locals need more than %d slots", maxSlots)
	}
	g.tempTop = g.localTop
	g.tempHigh = g.localTop

	g.emit(opCONST, 0, 0, 0, 0)
	g.store(0, idx)

	cond := g.label()
	post := g.label()
	done := g.label()
	g.loops = append(g.loops, loopCtx{breakL: done, contL: post})
	g.breakStack = append(g.breakStack, done)

	g.mark(cond)
	g.load(idx, 0)
	g.load(lenSlot, 1)
	g.jge(0, 1, done)

	g.rangeFresh(st, st.Key, types.Typ[types.Int])
	g.parseRangeTarget(st, st.Key, value{slot: idx, typ: types.Typ[types.Int]})
	if st.Value != nil {
		dst := g.alloc(ew)
		if isString {
			g.load(src, 0)
			g.load(idx, 1)
			g.emit(opADD, 0, 1, 0, 0)
			g.emit(opLOADB, 0, 0, 0, 2)
			g.store(2, dst)
		} else {
			for j := 0; j < ew; j++ {
				g.load(idx, 0)
				if ew != 1 {
					g.emit(opCONST, ew, 0, 0, 1)
					g.emit(opMUL, 0, 1, 0, 0)
				}
				g.load(src, 1)
				g.emit(opADD, 1, 0, 0, 1)
				off := j
				if off != 0 {
					g.emit(opADDI, 1, off, 0, 1)
				}
				g.emit(opLOADA, 0, 1, g.gsize(), 2)
				g.store(2, slot{base: dst.base + j, size: 1})
			}
		}
		var vt types.Type = types.Typ[types.Byte]
		if isArray {
			vt = arr.Elem()
		} else if !isString {
			vt = g.c.typeOf(st.X).Underlying().(*types.Slice).Elem()
		}
		g.rangeFresh(st, st.Value, vt)
		g.parseRangeTarget(st, st.Value, value{slot: dst, typ: vt})
	}
	g.compileStmt(st.Body)
	g.mark(post)
	g.load(idx, 0)
	g.emit(opCONST, 1, 0, 0, 1)
	g.emit(opADD, 0, 1, 0, 0)
	g.store(0, idx)
	g.jmp(cond)
	g.mark(done)
	g.loops = g.loops[:len(g.loops)-1]
	g.breakStack = g.breakStack[:len(g.breakStack)-1]
}

func (g *gen) compileMapRange(st *ast.RangeStmt, x value, kw, vw, ew int, idx slot) {
	// Promote the map pointer and its capacity below the scratch area, like
	// the slice range does, so statement boundaries cannot clear them.
	src := slot{base: g.localTop, size: 1}
	g.localTop++
	capSlot := slot{base: g.localTop, size: 1}
	g.localTop++
	if g.localTop > maxSlots {
		g.die(st.Pos(), "locals need more than %d slots", maxSlots)
	}
	g.copyVal(src, x)
	g.tempTop = g.localTop
	g.tempHigh = g.localTop

	g.emit(opCONST, 0, 0, 0, 0)
	g.store(0, idx)
	g.store(0, capSlot)
	notNil := g.label()
	cond := g.label()
	post := g.label()
	done := g.label()
	g.load(src, 0)
	g.jneImm(0, 0, notNil)
	g.jmp(cond)
	g.mark(notNil)
	g.load(src, 0)
	g.emit(opADDI, 0, 1, 0, 1)
	g.emit(opLOADA, 0, 1, g.gsize(), 1)
	g.store(1, capSlot)

	g.loops = append(g.loops, loopCtx{breakL: done, contL: post})
	g.breakStack = append(g.breakStack, done)

	g.mark(cond)
	g.load(idx, 0)
	g.load(capSlot, 1)
	g.jge(0, 1, done)
	g.mapPtrSlot = src
	entry := g.mapAddr(idx, ew)
	g.load(entry, 4)
	g.emit(opLOADA, 0, 4, g.gsize(), 5)
	g.jz(5, post)

	m := g.c.typeOf(st.X).Underlying().(*types.Map)
	keyDst := g.alloc(kw)
	for j := 0; j < kw; j++ {
		g.emit(opADDI, 4, 1+j, 0, 5)
		g.emit(opLOADA, 0, 5, g.gsize(), 6)
		g.store(6, slot{base: keyDst.base + j, size: 1})
	}
	g.rangeFresh(st, st.Key, m.Key())
	g.parseRangeTarget(st, st.Key, value{slot: keyDst, typ: m.Key()})

	if st.Value != nil {
		dst := g.alloc(vw)
		for j := 0; j < vw; j++ {
			g.emit(opADDI, 4, 1+kw+j, 0, 5)
			g.emit(opLOADA, 0, 5, g.gsize(), 6)
			g.store(6, slot{base: dst.base + j, size: 1})
		}
		g.rangeFresh(st, st.Value, m.Elem())
		g.parseRangeTarget(st, st.Value, value{slot: dst, typ: m.Elem()})
	}
	g.compileStmt(st.Body)

	g.mark(post)
	g.load(idx, 0)
	g.emit(opADDI, 0, 1, 0, 0)
	g.store(0, idx)
	g.jmp(cond)
	g.mark(done)
	g.loops = g.loops[:len(g.loops)-1]
	g.breakStack = g.breakStack[:len(g.breakStack)-1]
}

func (g *gen) compileIntRange(st *ast.RangeStmt, x value, idx slot, t types.Type) {
	limit := slot{base: g.localTop, size: 1}
	g.localTop++
	if g.localTop > maxSlots {
		g.die(st.Pos(), "locals need more than %d slots", maxSlots)
	}
	g.copyVal(limit, x)
	g.tempTop = g.localTop
	g.tempHigh = g.localTop

	g.emit(opCONST, 0, 0, 0, 0)
	g.store(0, idx)
	cond := g.label()
	post := g.label()
	done := g.label()
	g.loops = append(g.loops, loopCtx{breakL: done, contL: post})
	g.breakStack = append(g.breakStack, done)

	g.mark(cond)
	g.load(idx, 0)
	g.load(limit, 1)
	g.jge(0, 1, done)
	g.rangeFresh(st, st.Key, t)
	g.parseRangeTarget(st, st.Key, value{slot: idx, typ: t})
	g.compileStmt(st.Body)
	g.mark(post)
	g.load(idx, 0)
	g.emit(opCONST, 1, 0, 0, 1)
	g.emit(opADD, 0, 1, 0, 0)
	g.store(0, idx)
	g.jmp(cond)
	g.mark(done)
	g.loops = g.loops[:len(g.loops)-1]
	g.breakStack = g.breakStack[:len(g.breakStack)-1]
}

func (g *gen) valuesEqual(a, b value, isStr bool) slot {
	dst := g.alloc(1)
	g.load(a.slot, 0)
	g.load(b.slot, 1)
	if isStr {
		g.emit(opSTRCMP, 0, 1, 0, 0)
		g.emit(opCONST, 0, 0, 0, 1)
		g.emit(opEQ, 0, 1, 0, 0)
	} else {
		g.emit(opEQ, 0, 1, 0, 0)
	}
	g.store(0, dst)
	return dst
}

func (g *gen) compileSwitch(st *ast.SwitchStmt) {
	if st.Init != nil {
		g.compileStmt(st.Init)
	}
	var tag value
	if st.Tag == nil {
		tag = g.constVal(1)
	} else {
		tag = g.evalExpr(st.Tag)
	}
	end := g.label()
	defaultL := end
	type item struct {
		clause *ast.CaseClause
		body   int
	}
	var items []item
	for _, c := range st.Body.List {
		cl := c.(*ast.CaseClause)
		l := g.label()
		items = append(items, item{cl, l})
		if len(cl.List) == 0 {
			defaultL = l
		}
	}
	for _, it := range items {
		for _, e := range it.clause.List {
			cv := g.evalExpr(e)
			isStr := g.isString(g.c.typeOf(e))
			eq := g.valuesEqual(tag, cv, isStr)
			g.load(eq, 0)
			g.jneImm(0, 0, it.body)
		}
	}
	g.jmp(defaultL)
	g.breakStack = append(g.breakStack, end)
	for i, it := range items {
		g.mark(it.body)
		next := end
		if i+1 < len(items) {
			next = items[i+1].body
		}
		g.fallStack = append(g.fallStack, next)
		g.compileStmt(&ast.BlockStmt{List: it.clause.Body, Lbrace: it.clause.Pos()})
		g.fallStack = g.fallStack[:len(g.fallStack)-1]
		g.jmp(end)
	}
	g.breakStack = g.breakStack[:len(g.breakStack)-1]
	g.mark(end)
}

func (g *gen) compileTypeSwitch(st *ast.TypeSwitchStmt) {
	if st.Init != nil {
		g.compileStmt(st.Init)
	}
	var ta *ast.TypeAssertExpr
	switch as := st.Assign.(type) {
	case *ast.ExprStmt:
		ta, _ = as.X.(*ast.TypeAssertExpr)
	case *ast.AssignStmt:
		if len(as.Rhs) == 1 {
			ta, _ = as.Rhs[0].(*ast.TypeAssertExpr)
		}
	}
	if ta == nil || ta.Type != nil {
		g.die(st.Pos(), "type switch needs x.(type)")
	}
	src := g.c.typeOf(ta.X)
	if !g.isIfaceValue(src) {
		if g.c.isErrorType(src) {
			g.die(st.Pos(), "type switches on error are not supported")
		}
		g.die(st.Pos(), "type switch needs an interface value")
	}
	tag := g.evalExpr(ta.X)
	if tag.slot.size != 2 {
		g.die(st.Pos(), "internal: interface value is not two words")
	}
	tagSlot := slot{base: g.localTop, size: 2}
	g.localTop += 2
	if g.tempTop < g.localTop {
		g.tempTop = g.localTop
	}
	if g.localTop > maxSlots {
		g.die(st.Pos(), "type switch needs more than %d slots", maxSlots)
	}
	g.load(slot{base: tag.slot.base, size: 1}, 0)
	g.store(0, slot{base: tagSlot.base, size: 1})
	g.load(slot{base: tag.slot.base + 1, size: 1}, 0)
	g.store(0, slot{base: tagSlot.base + 1, size: 1})

	end := g.label()
	defaultL := end
	type item struct {
		cl   *ast.CaseClause
		body int
	}
	var items []item
	var defaultClause *ast.CaseClause
	for _, c := range st.Body.List {
		cl := c.(*ast.CaseClause)
		l := g.label()
		items = append(items, item{cl, l})
		if len(cl.List) == 0 {
			defaultClause = cl
			defaultL = l
		}
	}
	g.breakStack = append(g.breakStack, end)

	for _, it := range items {
		if len(it.cl.List) == 0 {
			continue
		}
		next := g.label()
		match := it.body
		for _, e := range it.cl.List {
			t := g.c.info.TypeOf(e)
			if t == nil {
				g.die(e.Pos(), "internal: no case type")
			}
			if isUntypedNilType(t) {
				g.load(tagSlot, 0)
				g.jz(0, match)
				continue
			}
			if _, ok := t.Underlying().(*types.Interface); ok {
				if g.c.isErrorType(t) {
					g.die(e.Pos(), "error cases in type switches are not supported")
				}
				if len(ifaceMethods(t)) != 0 {
					if _, ok := g.ifaceMap(src, t, e.Pos()); !ok {
						g.die(e.Pos(), "interface case needs methods not exposed by %s", src)
					}
				}
				g.load(tagSlot, 0)
				g.jneImm(0, 0, match)
				continue
			}
			g.load(tagSlot, 0)
			g.jz(0, next)
			g.load(tagSlot, 0)
			g.emit(opLOADA, 0, 0, g.gsize(), 1)
			g.emit(opCONST, g.c.typeID(t), 0, 0, 2)
			at := g.emit(opJEQ, 1, 2, 0, 0)
			g.fix(at, 2, match)
		}
		g.jmp(next)
		g.mark(match)

		var obj *types.Var
		if v, ok := g.c.info.Implicits[it.cl].(*types.Var); ok {
			if _, ok := g.vars[v]; ok {
				obj = v
			}
		}
		if obj != nil {
			if len(it.cl.List) == 1 {
				t := g.c.info.TypeOf(it.cl.List[0])
				if isUntypedNilType(t) {
					g.zeroObject(obj)
				} else if _, isIface := t.Underlying().(*types.Interface); isIface {
					if len(ifaceMethods(t)) == 0 {
						g.storeRawObject(obj, tagSlot)
					} else {
						idx, _ := g.ifaceMap(src, t, it.cl.Pos())
						tmp := g.alloc(2)
						g.emitIfaceRetype(value{slot: tagSlot, typ: src}, t, idx, tmp)
						g.storeRawObject(obj, tmp)
					}
				} else {
					n := g.words(t, it.cl.Pos())
					tmp := g.alloc(n)
					for j := 0; j < n; j++ {
						g.load(slot{base: tagSlot.base + 1, size: 1}, 0)
						if j != 0 {
							g.emit(opADDI, 0, j, 0, 0)
						}
						g.emit(opLOADA, 0, 0, g.gsize(), 1)
						g.store(1, slot{base: tmp.base + j, size: 1})
					}
					g.storeRawObject(obj, tmp)
				}
			} else {
				g.storeRawObject(obj, tagSlot)
			}
		}

		g.compileStmt(&ast.BlockStmt{List: it.cl.Body, Lbrace: it.cl.Pos()})
		g.jmp(end)
		g.mark(next)
	}

	g.jmp(defaultL)
	if defaultClause != nil {
		g.mark(defaultL)
		if v, ok := g.c.info.Implicits[defaultClause].(*types.Var); ok {
			if _, ok := g.vars[v]; ok {
				g.storeRawObject(v, tagSlot)
			}
		}
		g.compileStmt(&ast.BlockStmt{List: defaultClause.Body, Lbrace: defaultClause.Pos()})
		g.jmp(end)
	}
	g.breakStack = g.breakStack[:len(g.breakStack)-1]
	g.mark(end)
}

// storeRawObject writes words into a variable without converting them.
func (g *gen) storeRawObject(obj types.Object, src slot) {
	dst, ok := g.vars[obj]
	if !ok {
		return
	}
	if g.cellObject(obj) {
		for j := 0; j < src.size; j++ {
			g.load(slot{base: src.base + j, size: 1}, 1)
			g.load(dst, 0)
			if j != 0 {
				g.emit(opADDI, 0, j, 0, 0)
			}
			g.emit(opSTOREA, 0, 0, 1, g.gsize())
		}
		return
	}
	n := src.size
	if dst.size < n {
		n = dst.size
	}
	for j := 0; j < n; j++ {
		g.load(slot{base: src.base + j, size: 1}, 0)
		g.store(0, slot{base: dst.base + j, size: 1})
	}
}

func (g *gen) compileDefer(st *ast.DeferStmt) {
	if len(g.loops) > 0 {
		g.die(st.Pos(), "defer inside a loop is not supported")
	}
	info := g.defers[st]
	if info == nil {
		g.die(st.Pos(), "internal: no defer info")
	}
	call := st.Call
	var fn *types.Func
	var sig *types.Signature
	var vals []value
	indirect := func() {
		t := g.c.typeOf(call.Fun)
		if t == nil {
			g.die(call.Pos(), "defer needs a function or method call")
		}
		s, ok := t.Underlying().(*types.Signature)
		if !ok {
			g.die(call.Pos(), "defer needs a function or method call")
		}
		callee := g.evalExpr(call.Fun)
		if callee.slot.size != 2 {
			g.die(call.Fun.Pos(), "function value must be two words")
		}
		info.callee = slot{base: g.localTop, size: 2}
		g.localTop += 2
		g.load(slot{base: callee.slot.base, size: 1}, 0)
		g.store(0, slot{base: info.callee.base, size: 1})
		g.load(slot{base: callee.slot.base + 1, size: 1}, 0)
		g.store(0, slot{base: info.callee.base + 1, size: 1})
		if g.tempTop < g.localTop {
			g.tempTop = g.localTop
		}
		info.indirect = true
		sig = s
		vals = g.callArgs(call, s)
	}
	switch fun := call.Fun.(type) {
	case *ast.Ident:
		if f, ok := g.c.info.Uses[fun].(*types.Func); ok {
			fn = f
			sig = f.Type().(*types.Signature)
			vals = g.callArgs(call, sig)
		} else {
			indirect()
		}
	case *ast.SelectorExpr:
		sel := g.c.info.Selections[fun]
		if sel == nil || sel.Kind() != types.MethodVal {
			indirect()
			break
		}
		f, ok := sel.Obj().(*types.Func)
		if !ok {
			g.die(call.Pos(), "bad method selector")
		}
		fn = f
		rsig := fn.Type().(*types.Signature)
		if r := rsig.Recv(); r != nil {
			rv, ok := g.methodReceiver(fun.X, sel, r)
			if !ok {
				g.die(fun.X.Pos(), "method receiver is not addressable")
			}
			vals = []value{rv}
		}
		vals = append(vals, g.callArgs(call, rsig)...)
		sig = rsig
	default:
		indirect()
	}
	if sig == nil {
		g.die(call.Pos(), "defer needs a function or method call")
	}
	resWords := 0
	for i := 0; i < sig.Results().Len(); i++ {
		resWords += g.words(sig.Results().At(i).Type(), call.Pos())
	}
	w := 0
	for _, v := range vals {
		for j := 0; j < v.slot.size; j++ {
			s := slot{base: g.localTop, size: 1}
			g.localTop++
			g.load(slot{base: v.slot.base + j, size: 1}, 0)
			g.store(0, s)
			info.args = append(info.args, s)
			w++
		}
	}
	if resWords > 1 {
		info.retBuf = slot{base: g.localTop, size: 1}
		g.localTop++
		g.emit(opCONST, resWords, 0, 0, 0)
		g.emit(opALLOC, 0, 0, 0, 0)
		okl := g.label()
		g.jneImm(0, 0, okl)
		g.emit(opCONST, 4, 0, 0, 0)
		g.emit(opPANIC, 0, 0, 0, 0)
		g.mark(okl)
		g.store(0, info.retBuf)
		w++
	}
	if w > 15 {
		g.die(call.Pos(), "deferred call needs more than 15 argument words")
	}
	info.fn = fn
	info.w = w
	g.emit(opCONST, 1, 0, 0, 0)
	g.store(0, info.flag)
	if g.localTop > maxSlots {
		g.die(st.Pos(), "locals need more than %d slots", maxSlots)
	}
}

func (g *gen) emitDefers() {
	for i := len(g.deferList) - 1; i >= 0; i-- {
		d := g.deferList[i]
		skip := g.label()
		g.load(d.flag, 0)
		g.jz(0, skip)
		w := 0
		for _, s := range d.args {
			g.load(s, w)
			g.emit(opARG, w, w, 0, 0)
			w++
		}
		if d.retBuf.size != 0 {
			g.load(d.retBuf, w)
			g.emit(opARG, w, w, 0, 0)
			w++
		}
		if d.indirect {
			g.load(slot{base: d.callee.base + 1, size: 1}, w)
			g.emit(opARG, w, w, 0, 0)
			w++
			g.load(slot{base: d.callee.base, size: 1}, 15)
			okl := g.label()
			g.jneImm(15, 0, okl)
			g.emit(opCONST, 9, 0, 0, 0)
			g.emit(opPANIC, 0, 0, 0, 0)
			g.mark(okl)
			g.emit(opCALLR, 15, 0, w, 0)
			g.mark(skip)
			continue
		}
		g.emit(opCONST, 0, 0, 0, w)
		g.emit(opARG, w, w, 0, 0)
		w++
		id, ok := g.c.fid[d.fn]
		if !ok {
			g.die(g.fd.Pos(), "internal: no id for deferred function")
		}
		g.emit(opCALL, id, 0, w, 0)
		g.mark(skip)
	}
}

func (g *gen) compileBranch(st *ast.BranchStmt) {
	l := -1
	switch st.Tok {
	case token.BREAK:
		if len(g.breakStack) > 0 {
			l = g.breakStack[len(g.breakStack)-1]
		}
	case token.CONTINUE:
		if len(g.loops) > 0 {
			l = g.loops[len(g.loops)-1].contL
		}
	case token.FALLTHROUGH:
		if len(g.fallStack) > 0 {
			l = g.fallStack[len(g.fallStack)-1]
		}
	default:
		g.die(st.Pos(), "unsupported branch %s", st.Tok)
	}
	if l < 0 {
		g.die(st.Pos(), "%s outside a loop/switch", st.Tok)
	}
	g.jmp(l)
}

// cellObject reports whether a variable lives behind a heap cell: either its
// address was taken, or it holds an array (which must be indexable).
func (g *gen) cellObject(obj types.Object) bool {
	if obj == nil || obj.Type() == nil {
		return false
	}
	return g.addressed[obj] || g.containsArray(obj.Type()) || g.c.captured[obj]
}

func (g *gen) zeroObject(obj types.Object) {
	if gs, ok := g.c.globals[obj]; ok {
		g.emit(opCONST, 0, 0, 0, 0)
		for j := 0; j < gs.size; j++ {
			g.emit(opSTOREG, gs.base+j, 0, 0, 0)
		}
		return
	}
	if g.cellObject(obj) {
		p := g.vars[obj]
		g.emit(opCONST, 0, 0, 0, 0)
		for j := 0; j < g.words(obj.Type(), g.fd.Pos()); j++ {
			g.load(p, 1)
			if j != 0 {
				g.emit(opADDI, 1, j, 0, 1)
			}
			g.emit(opSTOREA, 0, 1, 0, g.gsize())
		}
		return
	}
	g.zero(g.vars[obj])
}

func (g *gen) objectValue(obj types.Object) value {
	s := g.vars[obj]
	if g.cellObject(obj) {
		n := g.words(obj.Type(), g.fd.Pos())
		dst := g.alloc(n)
		for j := 0; j < n; j++ {
			g.load(s, 0)
			if j != 0 {
				g.emit(opADDI, 0, j, 0, 0)
			}
			g.emit(opLOADA, 0, 0, g.gsize(), 1)
			g.store(1, slot{base: dst.base + j, size: 1})
		}
		return value{slot: dst, typ: obj.Type()}
	}
	return value{slot: s, typ: obj.Type()}
}

func (g *gen) compileNamedReturn(st *ast.ReturnStmt) {
	if len(st.Results) > 0 {
		var vals []value
		if len(st.Results) == 1 {
			v := g.evalExpr(st.Results[0])
			if v.multi != nil {
				vals = v.multi
			} else {
				vals = []value{v}
			}
		} else {
			for _, e := range st.Results {
				vals = append(vals, g.evalExpr(e))
			}
		}
		if len(vals) != len(g.namedResults) {
			g.die(st.Pos(), "return has %d values, want %d", len(vals), len(g.namedResults))
		}
		for i, v := range vals {
			if v.multi != nil {
				g.die(st.Pos(), "nested multi-value return is not supported")
			}
			g.storeObject(g.namedResults[i], v)
		}
	}
	g.emitDefers()
	g.emitResultValues()
	g.emit(opRET, 0, 0, 0, 0)
}

func (g *gen) emitResultValues() {
	off := 0
	for _, o := range g.namedResults {
		v := g.objectValue(o)
		n := g.words(o.Type(), g.fd.Pos())
		if g.retWords > 1 {
			for j := 0; j < n; j++ {
				g.load(g.retPtr, 0)
				g.emit(opADDI, 0, off+j, 0, 1)
				g.load(slot{base: v.slot.base + j, size: 1}, 2)
				g.emit(opSTOREA, 0, 1, 2, g.gsize())
			}
		} else {
			g.load(v.slot, 0)
		}
		off += n
	}
	if off != g.retWords {
		g.die(g.fd.Pos(), "return has %d words, want %d", off, g.retWords)
	}
	if g.retWords > 1 {
		g.emit(opCONST, 0, 0, 0, 0)
	}
}

func (g *gen) emitZeroResults() {
	if g.retWords > 1 {
		for j := 0; j < g.retWords; j++ {
			g.load(g.retPtr, 0)
			g.emit(opADDI, 0, j, 0, 1)
			g.emit(opCONST, 0, 0, 0, 2)
			g.emit(opSTOREA, 0, 1, 2, g.gsize())
		}
	}
	g.emit(opCONST, 0, 0, 0, 0)
}

func (g *gen) jmpIfPanicTo(l int) {
	at := g.emit(opPANICJ, 0, 0, 0, 0)
	g.fix(at, 0, l)
}

func (g *gen) jmpIfPanic() {
	g.jmpIfPanicTo(g.panicL)
}

func (g *gen) convertFor(dst types.Type, v value, pos token.Pos) value {
	if dst == nil {
		return v
	}
	if _, ok := dst.Underlying().(*types.Signature); ok {
		if v.typ == nil {
			s := g.alloc(2)
			g.emit(opCONST, 0, 0, 0, 0)
			g.store(0, slot{base: s.base, size: 1})
			g.store(0, slot{base: s.base + 1, size: 1})
			return value{slot: s, typ: dst}
		}
		if _, ok := v.typ.Underlying().(*types.Signature); ok {
			return v
		}
		g.die(pos, "only function values can be assigned to a func")
	}
	if g.c.isErrorType(dst) {
		if v.typ == nil || g.c.isErrorType(v.typ) || isUntypedNilType(v.typ) {
			return v
		}
		if g.isPointerType(v.typ) {
			ms := types.NewMethodSet(v.typ)
			sel := ms.Lookup(nil, "Error")
			if sel == nil || len(sel.Index()) != 1 {
				g.die(pos, "only *T with a direct Error method can be assigned to error")
			}
			fn, ok := sel.Obj().(*types.Func)
			if !ok {
				g.die(pos, "only *T with a direct Error method can be assigned to error")
			}
			sig := fn.Type().(*types.Signature)
			if sig.Recv() == nil || !g.isPointerType(sig.Recv().Type()) ||
				sig.Params().Len() != 0 || sig.Results().Len() != 1 ||
				!g.isString(sig.Results().At(0).Type()) {
				g.die(pos, "Error must be func() string with a pointer receiver")
			}
			if ms.Lookup(nil, "Is") != nil {
				g.die(pos, "custom Is methods are not supported")
			}
			if ms.Lookup(nil, "As") != nil {
				g.die(pos, "custom As methods are not supported")
			}
			id, ok := g.c.fid[fn]
			if !ok {
				g.die(pos, "error method is not compiled by gsc")
			}
			box := g.alloc(1)
			g.emit(opCONST, 4, 0, 0, 0)
			g.emit(opALLOC, 0, 0, 0, 0)
			okl := g.label()
			g.jneImm(0, 0, okl)
			g.emit(opCONST, 4, 0, 0, 0)
			g.emit(opPANIC, 0, 0, 0, 0)
			g.mark(okl)
			g.store(0, box)
			g.load(box, 1)
			g.emit(opCONST, 1, 0, 0, 2)
			g.emit(opSTOREA, 0, 1, 2, g.gsize())
			g.load(box, 1)
			g.emit(opADDI, 1, 1, 0, 1)
			g.emit(opCONST, int(id+1), 0, 0, 2)
			g.emit(opSTOREA, 0, 1, 2, g.gsize())
			g.load(box, 1)
			g.emit(opADDI, 1, 2, 0, 1)
			g.load(v.slot, 2)
			g.emit(opSTOREA, 0, 1, 2, g.gsize())
			g.load(box, 1)
			g.emit(opADDI, 1, 3, 0, 1)
			g.emit(opCONST, g.c.typeID(v.typ), 0, 0, 2)
			g.emit(opSTOREA, 0, 1, 2, g.gsize())
			return value{slot: box, typ: dst}
		}
		g.die(pos, "only *T with an Error method, errors.New and nil can be assigned to error")
	}
	if iface, ok := dst.Underlying().(*types.Interface); ok {
		t := v.typ
		if t == nil {
			s := g.alloc(2)
			g.emit(opCONST, 0, 0, 0, 0)
			g.store(0, slot{base: s.base, size: 1})
			g.store(0, slot{base: s.base + 1, size: 1})
			return value{slot: s, typ: dst}
		}
		t = types.Default(t)
		if b, ok := t.Underlying().(*types.Basic); ok && b.Kind() == types.UntypedNil {
			s := g.alloc(2)
			g.emit(opCONST, 0, 0, 0, 0)
			g.store(0, slot{base: s.base, size: 1})
			g.store(0, slot{base: s.base + 1, size: 1})
			return value{slot: s, typ: dst}
		}
		nv := value{slot: v.slot, typ: t, multi: v.multi}
		if _, src := t.Underlying().(*types.Interface); src {
			if g.c.isErrorType(t) {
				g.die(pos, "converting error to another interface is not supported")
			}
			return g.convertIface(dst, nv, iface, pos)
		}
		return g.boxInterface(dst, nv, iface, pos)
	}
	return v
}

// boxInterface converts a concrete value to a two-word interface value.  The
// first word points at a heap descriptor {typeID, method...}; the second points
// at a heap box holding the value itself.
func (g *gen) boxInterface(dst types.Type, v value, iface *types.Interface, pos token.Pos) value {
	if !types.Implements(v.typ, iface) {
		g.die(pos, "%s does not implement %s", v.typ, dst)
	}
	n := g.words(v.typ, pos)
	if n < 1 {
		n = 1
	}
	data := g.alloc(1)
	g.emit(opCONST, n, 0, 0, 0)
	g.emit(opALLOC, 0, 0, 0, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 3, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.store(0, data)
	for j := 0; j < n; j++ {
		g.load(slot{base: v.slot.base + j, size: 1}, 2)
		g.load(data, 1)
		if j != 0 {
			g.emit(opADDI, 1, j, 0, 1)
		}
		g.emit(opSTOREA, 0, 1, 2, g.gsize())
	}

	methods := ifaceMethods(dst)
	desc := g.alloc(1)
	g.emit(opCONST, len(methods)+1, 0, 0, 0)
	g.emit(opALLOC, 0, 0, 0, 0)
	okl = g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 3, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.store(0, desc)
	g.load(desc, 0)
	g.emit(opCONST, g.c.typeID(v.typ), 0, 0, 1)
	g.emit(opSTOREA, 0, 0, 1, g.gsize())
	for i, m := range methods {
		sel := types.NewMethodSet(v.typ).Lookup(m.Pkg(), m.Name())
		if sel == nil {
			g.die(pos, "%s does not implement %s", v.typ, dst)
		}
		if len(sel.Index()) != 1 {
			g.die(pos, "promoted methods in interface values are not supported")
		}
		fn, ok := sel.Obj().(*types.Func)
		if !ok {
			g.die(pos, "bad interface method %s", m.Name())
		}
		rsig := fn.Type().(*types.Signature)
		deref := rsig.Recv() != nil && !g.isPointerType(rsig.Recv().Type()) && g.isPointerType(v.typ)
		wid := g.c.methodWrapperID(fn, deref)
		g.load(desc, 0)
		g.emit(opADDI, 0, i+1, 0, 1)
		g.emit(opCONST, wid+1, 0, 0, 2)
		g.emit(opSTOREA, 0, 1, 2, g.gsize())
	}
	out := g.alloc(2)
	g.load(desc, 0)
	g.store(0, slot{base: out.base, size: 1})
	g.load(data, 0)
	g.store(0, slot{base: out.base + 1, size: 1})
	return value{slot: out, typ: dst}
}

// convertIface changes the descriptor of an existing interface value so its
// methods appear in dst's order.  The destination must not require a method the
// source interface does not expose.
func (g *gen) convertIface(dst types.Type, v value, iface *types.Interface, pos token.Pos) value {
	srcMethods := ifaceMethods(v.typ)
	dstMethods := ifaceMethods(dst)
	index := make(map[string]int, len(srcMethods))
	for i, m := range srcMethods {
		index[m.Name()] = i
	}
	for _, m := range dstMethods {
		if _, ok := index[m.Name()]; !ok {
			g.die(pos, "interface conversion needs method %s, which %s does not expose", m.Name(), v.typ)
		}
	}
	srcDesc := g.alloc(1)
	g.load(slot{base: v.slot.base, size: 1}, 0)
	g.store(0, srcDesc)
	desc := g.alloc(1)
	nilL := g.label()
	done := g.label()
	g.load(srcDesc, 0)
	g.jz(0, nilL)
	g.emit(opCONST, len(dstMethods)+1, 0, 0, 0)
	g.emit(opALLOC, 0, 0, 0, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 3, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.store(0, desc)
	g.load(srcDesc, 1)
	g.emit(opLOADA, 0, 1, g.gsize(), 2)
	g.load(desc, 1)
	g.emit(opSTOREA, 0, 1, 2, g.gsize())
	for i, m := range dstMethods {
		si := index[m.Name()]
		g.load(srcDesc, 1)
		g.emit(opLOADA, si+1, 1, g.gsize(), 2)
		g.load(desc, 1)
		g.emit(opADDI, 1, i+1, 0, 1)
		g.emit(opSTOREA, 0, 1, 2, g.gsize())
	}
	g.jmp(done)
	g.mark(nilL)
	g.emit(opCONST, 0, 0, 0, 0)
	g.store(0, desc)
	g.mark(done)
	out := g.alloc(2)
	g.load(desc, 0)
	g.store(0, slot{base: out.base, size: 1})
	g.load(slot{base: v.slot.base + 1, size: 1}, 0)
	g.store(0, slot{base: out.base + 1, size: 1})
	return value{slot: out, typ: dst}
}

func (g *gen) storeObject(obj types.Object, v value) {
	v = g.convertFor(obj.Type(), v, g.fd.Pos())
	if gs, ok := g.c.globals[obj]; ok {
		for j := 0; j < gs.size && j < v.slot.size; j++ {
			g.load(slot{base: v.slot.base + j, size: 1}, 0)
			g.emit(opSTOREG, gs.base+j, 0, 0, 0)
		}
		return
	}
	dst, ok := g.vars[obj]
	if !ok {
		g.die(g.fd.Pos(), "internal: no slot for variable")
	}
	if g.cellObject(obj) {
		for j := 0; j < v.slot.size; j++ {
			g.load(dst, 0)
			if j != 0 {
				g.emit(opADDI, 0, j, 0, 0)
			}
			g.load(slot{base: v.slot.base + j, size: 1}, 1)
			g.emit(opSTOREA, 0, 0, 1, g.gsize())
		}
		return
	}
	g.copyVal(dst, v)
}

func (g *gen) assignTo(lhs ast.Expr, v value) {
	switch x := lhs.(type) {
	case *ast.Ident:
		if x.Name == "_" {
			return
		}
		obj := g.c.objOf(x)
		v = g.convertFor(obj.Type(), v, x.Pos())
		if gs, ok := g.c.globals[obj]; ok {
			for j := 0; j < gs.size; j++ {
				g.load(slot{base: v.slot.base + j, size: 1}, 0)
				g.emit(opSTOREG, gs.base+j, 0, 0, 0)
			}
			break
		}
		dst, ok := g.vars[obj]
		if !ok {
			g.die(x.Pos(), "assignment to non-local %s", x.Name)
		}
		if g.cellObject(obj) {
			for j := 0; j < v.slot.size; j++ {
				g.load(dst, 0)
				if j != 0 {
					g.emit(opADDI, 0, j, 0, 0)
				}
				g.load(slot{base: v.slot.base + j, size: 1}, 1)
				g.emit(opSTOREA, 0, 0, 1, g.gsize())
			}
			break
		}
		g.copyVal(dst, v)
	case *ast.IndexExpr:
		if _, _, _, ok := g.mapInfo(g.c.typeOf(x.X), x.Pos()); ok {
			m := g.c.typeOf(x.X).Underlying().(*types.Map)
			v = g.convertFor(m.Elem(), v, x.Pos())
			g.evalMapSet(x, v)
			break
		}
		switch u := g.c.typeOf(x.X).Underlying().(type) {
		case *types.Slice:
			v = g.convertFor(u.Elem(), v, x.Pos())
		case *types.Array:
			v = g.convertFor(u.Elem(), v, x.Pos())
		}
		addr, ew := g.indexAddr(x)
		if v.slot.size != ew {
			g.die(x.Pos(), "element size mismatch")
		}
		for j := 0; j < ew; j++ {
			g.load(addr, 1)
			if j != 0 {
				g.emit(opADDI, 1, j, 0, 1)
			}
			g.load(slot{base: v.slot.base + j, size: 1}, 0)
			g.emit(opSTOREA, 0, 1, 0, g.gsize())
		}
	case *ast.StarExpr:
		if pt, ok := g.c.typeOf(x.X).Underlying().(*types.Pointer); ok {
			v = g.convertFor(pt.Elem(), v, x.Pos())
		}
		p := g.evalExpr(x.X)
		for j := 0; j < v.slot.size; j++ {
			g.load(p.slot, 0)
			if j != 0 {
				g.emit(opADDI, 0, j, 0, 0)
			}
			g.load(slot{base: v.slot.base + j, size: 1}, 1)
			g.emit(opSTOREA, 0, 0, 1, g.gsize())
		}
	case *ast.SelectorExpr:
		sel := g.c.info.Selections[x]
		if sel == nil || sel.Kind() != types.FieldVal {
			g.die(x.Pos(), "only struct fields can be assigned")
		}
		bt := g.c.typeOf(x.X)
		off, ft, ok := g.selectionPath(bt, sel.Index(), x.Pos())
		if !ok {
			g.die(x.Pos(), "bad struct field assignment")
		}
		n := g.words(ft, x.Pos())
		v = g.convertFor(ft, v, x.Pos())
		if n != v.slot.size {
			g.die(x.Pos(), "field value size mismatch")
		}
		if a, ok := g.baseAddr(x.X); ok {
			for j := 0; j < n; j++ {
				g.load(a, 1)
				if off+j != 0 {
					g.emit(opADDI, 1, off+j, 0, 1)
				}
				g.load(slot{base: v.slot.base + j, size: 1}, 0)
				g.emit(opSTOREA, 0, 1, 0, g.gsize())
			}
			break
		}
		base := g.evalExpr(x.X)
		if off+n > base.slot.size {
			g.die(x.Pos(), "internal: field offset out of range")
		}
		g.copyVal(slot{base: base.slot.base + off, size: n}, v)
		break
	default:
		g.die(lhs.Pos(), "unsupported assignment target %T", lhs)
	}
}

func (g *gen) gsize() int { return g.c.im.hbase + 1 + g.c.im.heapWords }

func (g *gen) arrayPtr(e ast.Expr, arr *types.Array) slot {
	if a, ok := g.addressOf(e); ok {
		return a
	}
	v := g.evalExpr(e)
	n := g.words(arr, e.Pos())
	p := g.alloc(1)
	g.emit(opCONST, n, 0, 0, 0)
	g.emit(opALLOC, 0, 0, 0, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 6, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.store(0, p)
	for j := 0; j < n; j++ {
		g.load(p, 1)
		if j != 0 {
			g.emit(opADDI, 1, j, 0, 1)
		}
		g.load(slot{base: v.slot.base + j, size: 1}, 2)
		g.emit(opSTOREA, 0, 1, 2, g.gsize())
	}
	return p
}

func (g *gen) evalSliceExpr(x *ast.SliceExpr) value {
	t := g.c.typeOf(x.X)
	if g.isString(t) {
		if x.Low == nil && x.High == nil {
			return g.evalExpr(x.X)
		}
		s := g.evalExpr(x.X)
		lo := g.constVal(0).slot
		if x.Low != nil {
			lo = g.evalExpr(x.Low).slot
		}
		l := g.alloc(1)
		g.load(s.slot, 0)
		g.emit(opSTRLEN, 0, 0, 0, 1)
		g.store(1, l)
		hi := l
		if x.High != nil {
			hi = g.evalExpr(x.High).slot
		}
		bad := g.label()
		okl := g.label()
		g.load(lo, 0)
		g.jltImm(0, 0, bad)
		g.load(hi, 1)
		g.jltImm(1, 0, bad)
		g.jlt(1, 0, bad) // hi < lo
		g.load(l, 2)
		g.jlt(2, 1, bad) // len < hi
		g.jmp(okl)
		g.mark(bad)
		g.emit(opCONST, 4, 0, 0, 0)
		g.emit(opPANIC, 0, 0, 0, 0)
		g.mark(okl)
		d := g.alloc(1)
		g.load(s.slot, 0)
		g.load(lo, 1)
		g.load(hi, 2)
		g.emit(opSTRSLICE, 0, 1, 2, 3)
		g.store(3, d)
		return value{slot: d, typ: g.c.typeOf(x)}
	}
	var elem types.Type
	var ew int
	var ptr slot
	var baseLen, baseCap slot
	if arr, ok := t.Underlying().(*types.Array); ok {
		elem = arr.Elem()
		ew = g.words(elem, x.Pos())
		ptr = g.arrayPtr(x.X, arr)
		s := g.constVal(int32(arr.Len())).slot
		baseLen, baseCap = s, s
	} else if pt, ok := t.Underlying().(*types.Pointer); ok {
		arr, ok := pt.Elem().Underlying().(*types.Array)
		if !ok {
			g.die(x.Pos(), "slice base must be a slice or an array pointer")
		}
		elem = arr.Elem()
		ew = g.words(elem, x.Pos())
		ptr = g.evalExpr(x.X).slot
		s := g.constVal(int32(arr.Len())).slot
		baseLen, baseCap = s, s
	} else {
		s, ok := t.Underlying().(*types.Slice)
		if !ok {
			g.die(x.Pos(), "slice base must be a slice or an array")
		}
		elem = s.Elem()
		ew = g.words(elem, x.Pos())
		v := g.evalExpr(x.X)
		ptr = slot{base: v.slot.base, size: 1}
		baseLen = slot{base: v.slot.base + 1, size: 1}
		baseCap = slot{base: v.slot.base + 2, size: 1}
	}
	_ = elem

	lo := g.constVal(0).slot
	if x.Low != nil {
		lo = g.evalExpr(x.Low).slot
	}
	hi := baseLen
	if x.High != nil {
		hi = g.evalExpr(x.High).slot
	}
	maxv := baseCap
	if x.Max != nil {
		maxv = g.evalExpr(x.Max).slot
	}

	bad := g.label()
	okl := g.label()
	g.load(lo, 0)
	g.jltImm(0, 0, bad)
	g.load(hi, 1)
	g.jltImm(1, 0, bad)
	g.load(maxv, 2)
	g.jltImm(2, 0, bad)
	g.load(baseCap, 3)
	g.jlt(3, 0, bad) // cap < lo
	g.jlt(3, 1, bad) // cap < hi
	g.jlt(1, 0, bad) // hi < lo
	g.jlt(2, 1, bad) // max < hi
	g.jmp(okl)
	g.mark(bad)
	g.emit(opCONST, 4, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)

	res := g.alloc(3)
	g.load(ptr, 0)
	g.load(lo, 1)
	if ew != 1 {
		g.emit(opCONST, ew, 0, 0, 2)
		g.emit(opMUL, 1, 2, 0, 1)
	}
	g.emit(opADD, 0, 1, 0, 0)
	g.store(0, slot{base: res.base, size: 1})
	g.load(hi, 0)
	g.load(lo, 1)
	g.emit(opSUB, 0, 1, 0, 0)
	g.store(0, slot{base: res.base + 1, size: 1})
	g.load(maxv, 0)
	g.load(lo, 1)
	g.emit(opSUB, 0, 1, 0, 0)
	g.store(0, slot{base: res.base + 2, size: 1})
	return value{slot: res, typ: g.c.typeOf(x)}
}

func (g *gen) indexAddr(x *ast.IndexExpr) (slot, int) {
	t := g.c.typeOf(x.X)
	if arr, ok := t.Underlying().(*types.Array); ok {
		ew := g.words(arr.Elem(), x.Pos())
		idx := g.evalExpr(x.Index)
		if idx.slot.size != 1 || !g.isInt(g.c.typeOf(x.Index)) {
			g.die(x.Index.Pos(), "index must be an integer")
		}
		g.load(idx.slot, 1)
		bad := g.label()
		okl := g.label()
		g.jltImm(1, 0, bad)
		g.jgeImm(1, int(arr.Len()), bad)
		g.jmp(okl)
		g.mark(bad)
		g.emit(opCONST, 4, 0, 0, 0)
		g.emit(opPANIC, 0, 0, 0, 0)
		g.mark(okl)
		if ew != 1 {
			g.emit(opCONST, ew, 0, 0, 3)
			g.emit(opMUL, 1, 3, 0, 1)
		}
		g.load(g.arrayPtr(x.X, arr), 0)
		g.emit(opADD, 0, 1, 0, 3)
		addr := g.alloc(1)
		g.store(3, addr)
		return addr, ew
	}
	if pt, ok := t.Underlying().(*types.Pointer); ok {
		if arr, ok := pt.Elem().Underlying().(*types.Array); ok {
			ew := g.words(arr.Elem(), x.Pos())
			idx := g.evalExpr(x.Index)
			if idx.slot.size != 1 || !g.isInt(g.c.typeOf(x.Index)) {
				g.die(x.Index.Pos(), "index must be an integer")
			}
			base := g.evalExpr(x.X)
			g.load(idx.slot, 1)
			bad := g.label()
			okl := g.label()
			g.jltImm(1, 0, bad)
			g.jgeImm(1, int(arr.Len()), bad)
			g.jmp(okl)
			g.mark(bad)
			g.emit(opCONST, 4, 0, 0, 0)
			g.emit(opPANIC, 0, 0, 0, 0)
			g.mark(okl)
			if ew != 1 {
				g.emit(opCONST, ew, 0, 0, 3)
				g.emit(opMUL, 1, 3, 0, 1)
			}
			g.load(base.slot, 0)
			g.emit(opADD, 0, 1, 0, 3)
			addr := g.alloc(1)
			g.store(3, addr)
			return addr, ew
		}
		g.die(x.Pos(), "only slices, arrays and array pointers can be indexed")
	}
	_, ew, ok := g.sliceInfo(t, x.Pos())
	if !ok {
		g.die(x.Pos(), "indexing is only supported on slices")
	}
	base := g.evalExpr(x.X)
	idx := g.evalExpr(x.Index)
	if idx.slot.size != 1 || !g.isInt(g.c.typeOf(x.Index)) {
		g.die(x.Index.Pos(), "index must be an integer")
	}
	g.load(base.slot, 0)                               // data pointer
	g.load(idx.slot, 1)                                // index
	g.load(slot{base: base.slot.base + 1, size: 1}, 2) // length
	bad := g.label()
	okl := g.label()
	g.jltImm(1, 0, bad)
	g.jge(1, 2, bad)
	g.jmp(okl)
	g.mark(bad)
	g.emit(opCONST, 4, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	if ew != 1 {
		g.emit(opCONST, ew, 0, 0, 3)
		g.emit(opMUL, 1, 3, 0, 1)
	}
	g.emit(opADD, 0, 1, 0, 3)
	addr := g.alloc(1)
	g.store(3, addr)
	return addr, ew
}

func (g *gen) evalExpr(e ast.Expr) value {
	switch x := e.(type) {
	case *ast.ParenExpr:
		return g.evalExpr(x.X)
	case *ast.BasicLit:
		return g.evalBasicLit(x)
	case *ast.Ident:
		return g.evalIdent(x)
	case *ast.UnaryExpr:
		return g.evalUnary(x)
	case *ast.StarExpr:
		return g.evalStar(x)
	case *ast.BinaryExpr:
		return g.evalBinary(x)
	case *ast.CallExpr:
		return g.evalCall(x)
	case *ast.FuncLit:
		return g.evalFuncLit(x)
	case *ast.SliceExpr:
		return g.evalSliceExpr(x)
	case *ast.IndexExpr:
		if _, _, _, ok := g.mapInfo(g.c.typeOf(x.X), x.Pos()); ok {
			v, _ := g.evalMapGet(x, false)
			return v
		}
		if g.isString(g.c.typeOf(x.X)) {
			sv := g.evalExpr(x.X)
			iv := g.evalExpr(x.Index)
			g.load(sv.slot, 0)
			g.load(iv.slot, 1)
			g.emit(opSTRLEN, 0, 0, 0, 2)
			bad := g.label()
			okl := g.label()
			g.jltImm(1, 0, bad)
			g.jge(1, 2, bad)
			g.jmp(okl)
			g.mark(bad)
			g.emit(opCONST, 4, 0, 0, 0)
			g.emit(opPANIC, 0, 0, 0, 0)
			g.mark(okl)
			g.emit(opADD, 0, 1, 0, 3)
			g.emit(opLOADB, 0, 3, 0, 4)
			s := g.alloc(1)
			g.store(4, s)
			return value{slot: s, typ: types.Typ[types.Byte]}
		}
		addr, ew := g.indexAddr(x)
		s := g.alloc(ew)
		for j := 0; j < ew; j++ {
			g.load(addr, 0)
			if j != 0 {
				g.emit(opADDI, 0, j, 0, 0)
			}
			g.emit(opLOADA, 0, 0, g.gsize(), 1)
			g.store(1, slot{base: s.base + j, size: 1})
		}
		return value{slot: s, typ: g.c.typeOf(x)}
	case *ast.TypeAssertExpr:
		return g.evalTypeAssert(x, false)
	case *ast.SelectorExpr:
		return g.evalSelector(x)
	case *ast.CompositeLit:
		return g.evalComposite(x)
	default:
		g.die(e.Pos(), "unsupported expression %T", e)
		return value{}
	}
}

func (g *gen) evalBasicLit(x *ast.BasicLit) value {
	switch x.Kind {
	case token.INT:
		cv := g.c.info.Types[x].Value
		if cv == nil {
			g.die(x.Pos(), "not a constant")
		}
		i, ok := constant.Int64Val(cv)
		if !ok {
			g.die(x.Pos(), "integer constant out of range")
		}
		return value{slot: g.constVal(int32(i)).slot, typ: g.c.info.TypeOf(x)}
	case token.STRING:
		cv := g.c.info.Types[x].Value
		if cv == nil {
			g.die(x.Pos(), "not a constant string")
		}
		off := len(g.c.im.arena)
		s := constant.StringVal(cv)
		g.c.im.arena = append(g.c.im.arena, []byte(s)...)
		g.c.im.arena = append(g.c.im.arena, 0)
		if len(g.c.im.arena) > maxDSize {
			g.die(x.Pos(), "string arena exceeds %d bytes", maxDSize)
		}
		return value{slot: g.constVal(int32(off)).slot, typ: g.c.info.TypeOf(x)}
	default:
		g.die(x.Pos(), "unsupported literal")
		return value{}
	}
}

func (g *gen) evalIdent(x *ast.Ident) value {
	obj := g.c.objOf(x)
	if obj == nil {
		g.die(x.Pos(), "unknown identifier %s", x.Name)
	}
	switch o := obj.(type) {
	case *types.Var:
		if s, ok := g.vars[o]; ok {
			if g.cellObject(o) {
				sz := g.words(o.Type(), x.Pos())
				dst := g.alloc(sz)
				for j := 0; j < sz; j++ {
					g.load(s, 0)
					if j != 0 {
						g.emit(opADDI, 0, j, 0, 0)
					}
					g.emit(opLOADA, 0, 0, g.gsize(), 1)
					g.store(1, slot{base: dst.base + j, size: 1})
				}
				return value{slot: dst, typ: o.Type()}
			}
			return value{slot: s, typ: o.Type()}
		}
		if gs, ok := g.c.globals[o]; ok {
			s := g.alloc(gs.size)
			for j := 0; j < gs.size; j++ {
				g.emit(opLOADG, gs.base+j, 0, 0, 0)
				g.store(0, slot{base: s.base + j, size: 1})
			}
			return value{slot: s, typ: o.Type()}
		}
		g.die(x.Pos(), "variable %s has no slot", x.Name)
	case *types.Nil:
		return value{slot: g.constVal(0).slot, typ: types.Typ[types.UntypedNil]}
	case *types.Const:
		cv := o.Val()
		if cv.Kind() == constant.String {
			s := constant.StringVal(cv)
			off := len(g.c.im.arena)
			g.c.im.arena = append(g.c.im.arena, []byte(s)...)
			g.c.im.arena = append(g.c.im.arena, 0)
			if len(g.c.im.arena) > maxDSize {
				g.die(x.Pos(), "string arena exceeds %d bytes", maxDSize)
			}
			return value{slot: g.constVal(int32(off)).slot, typ: o.Type()}
		}
		if cv.Kind() == constant.Bool {
			b := int32(0)
			if constant.BoolVal(cv) {
				b = 1
			}
			return value{slot: g.constVal(b).slot, typ: o.Type()}
		}
		if i, ok := constant.Int64Val(cv); ok {
			return value{slot: g.constVal(int32(i)).slot, typ: o.Type()}
		}
		g.die(x.Pos(), "unsupported constant %s", x.Name)
	case *types.Func:
		sig := o.Type().(*types.Signature)
		if sig.Recv() != nil {
			g.die(x.Pos(), "method values are not supported")
		}
		id, ok := g.c.fid[o]
		if !ok {
			g.die(x.Pos(), "function %s cannot be used as a value", o.Name())
		}
		s := g.alloc(2)
		g.emit(opCONST, int(id+1), 0, 0, 0)
		g.store(0, slot{base: s.base, size: 1})
		g.emit(opCONST, 0, 0, 0, 0)
		g.store(0, slot{base: s.base + 1, size: 1})
		return value{slot: s, typ: o.Type()}
	case *types.Builtin:
		g.die(x.Pos(), "builtin %s cannot be used as a value", o.Name())
	}
	g.die(x.Pos(), "unsupported identifier %s", x.Name)
	return value{}
}

func (g *gen) addressOf(e ast.Expr) (slot, bool) {
	switch x := e.(type) {
	case *ast.ParenExpr:
		return g.addressOf(x.X)
	case *ast.Ident:
		obj := g.c.objOf(x)
		if gs, ok := g.c.globals[obj]; ok {
			return g.constVal(int32(gs.base)).slot, true
		}
		if g.cellObject(obj) {
			return g.vars[obj], true
		}
		return slot{}, false
	case *ast.StarExpr:
		v := g.evalExpr(x.X)
		return v.slot, true
	case *ast.SelectorExpr:
		sel := g.c.info.Selections[x]
		if sel == nil || sel.Kind() != types.FieldVal {
			return slot{}, false
		}
		off, _, ok := g.selectionPath(g.c.typeOf(x.X), sel.Index(), x.Pos())
		if !ok {
			return slot{}, false
		}
		b, ok := g.baseAddr(x.X)
		if !ok {
			return slot{}, false
		}
		return g.addToSlot(b, off), true
	case *ast.IndexExpr:
		addr, _ := g.indexAddr(x)
		return addr, true
	case *ast.CompositeLit:
		v := g.evalComposite(x)
		n := g.words(v.typ, x.Pos())
		p := g.alloc(1)
		// allocate the heap cell and copy the literal words
		g.emit(opCONST, n, 0, 0, 0)
		g.emit(opALLOC, 0, 0, 0, 0)
		okl := g.label()
		g.jneImm(0, 0, okl)
		g.emit(opCONST, 6, 0, 0, 0)
		g.emit(opPANIC, 0, 0, 0, 0)
		g.mark(okl)
		g.store(0, p)
		for j := 0; j < n; j++ {
			g.load(p, 1)
			if j != 0 {
				g.emit(opADDI, 1, j, 0, 1)
			}
			g.load(slot{base: v.slot.base + j, size: 1}, 2)
			g.emit(opSTOREA, 0, 1, 2, g.gsize())
		}
		return p, true
	}
	return slot{}, false
}

func (g *gen) addToSlot(s slot, off int) slot {
	if off == 0 {
		return s
	}
	dst := g.alloc(1)
	g.load(s, 0)
	g.emit(opADDI, 0, off, 0, 0)
	g.store(0, dst)
	return dst
}

func (g *gen) evalStar(x *ast.StarExpr) value {
	pt, ok := g.c.typeOf(x.X).Underlying().(*types.Pointer)
	if !ok {
		g.die(x.Pos(), "* of a non-pointer")
	}
	v := g.evalExpr(x.X)
	n := g.words(pt.Elem(), x.Pos())
	dst := g.alloc(n)
	for j := 0; j < n; j++ {
		g.load(v.slot, 0)
		if j != 0 {
			g.emit(opADDI, 0, j, 0, 0)
		}
		g.emit(opLOADA, 0, 0, g.gsize(), 1)
		g.store(1, slot{base: dst.base + j, size: 1})
	}
	return value{slot: dst, typ: pt.Elem()}
}

func (g *gen) evalUnary(x *ast.UnaryExpr) value {
	if x.Op == token.AND {
		p, ok := g.addressOf(x.X)
		if !ok {
			g.die(x.Pos(), "expression is not addressable")
		}
		dst := g.alloc(1)
		g.load(p, 0)
		g.store(0, dst)
		return value{slot: dst, typ: g.c.typeOf(x)}
	}
	if x.Op == token.MUL {
		pt, ok := g.c.typeOf(x.X).Underlying().(*types.Pointer)
		if !ok {
			g.die(x.Pos(), "* of a non-pointer")
		}
		v := g.evalExpr(x.X)
		n := g.words(pt.Elem(), x.Pos())
		dst := g.alloc(n)
		for j := 0; j < n; j++ {
			g.load(v.slot, 0)
			if j != 0 {
				g.emit(opADDI, 0, j, 0, 0)
			}
			g.emit(opLOADA, 0, 0, g.gsize(), 1)
			g.store(1, slot{base: dst.base + j, size: 1})
		}
		return value{slot: dst, typ: pt.Elem()}
	}
	v := g.evalExpr(x.X)
	if v.slot.size != 1 {
		g.die(x.Pos(), "unary operator needs a word")
	}
	s := g.alloc(1)
	switch x.Op {
	case token.SUB:
		g.emit(opCONST, 0, 0, 0, 0)
		g.load(v.slot, 1)
		g.emit(opSUB, 0, 1, 0, 0)
		g.store(0, s)
	case token.NOT:
		g.load(v.slot, 0)
		g.emit(opCONST, 0, 0, 0, 1)
		g.emit(opEQ, 0, 1, 0, 0)
		g.store(0, s)
	case token.ADD:
		return v
	case token.XOR:
		g.load(v.slot, 0)
		g.emit(opCONST, -1, 0, 0, 1)
		g.emit(opXOR, 0, 1, 0, 0)
		g.store(0, s)
	default:
		g.die(x.Pos(), "unsupported unary %s", x.Op)
	}
	return value{slot: s, typ: g.c.typeOf(x)}
}

func (g *gen) evalBinary(x *ast.BinaryExpr) value {
	if x.Op == token.LAND || x.Op == token.LOR {
		return g.evalShortCircuit(x)
	}
	if g.isIfaceValue(g.c.typeOf(x.X)) || g.isIfaceValue(g.c.typeOf(x.Y)) {
		if x.Op != token.EQL && x.Op != token.NEQ {
			g.die(x.Pos(), "interfaces can only be compared to nil")
		}
		lhsI := g.isIfaceValue(g.c.typeOf(x.X))
		rhsI := g.isIfaceValue(g.c.typeOf(x.Y))
		if lhsI && rhsI {
			g.die(x.Pos(), "interface equality is not supported")
		}
		var iv ast.Expr
		var nilExpr ast.Expr
		if lhsI {
			iv, nilExpr = x.X, x.Y
		} else {
			iv, nilExpr = x.Y, x.X
		}
		tv := g.c.info.Types[nilExpr]
		if !tv.IsNil() {
			g.die(x.Pos(), "interfaces can only be compared to nil")
		}
		v := g.evalExpr(iv)
		s := g.alloc(1)
		g.load(slot{base: v.slot.base, size: 1}, 0)
		g.emit(opCONST, 0, 0, 0, 1)
		if x.Op == token.EQL {
			g.emit(opEQ, 0, 1, 0, 0)
		} else {
			g.emit(opNE, 0, 1, 0, 0)
		}
		g.store(0, s)
		return value{slot: s, typ: types.Typ[types.Bool]}
	}
	if g.isFuncType(g.c.typeOf(x.X)) || g.isFuncType(g.c.typeOf(x.Y)) {
		if x.Op != token.EQL && x.Op != token.NEQ {
			g.die(x.Pos(), "functions can only be compared to nil")
		}
		a := g.evalExpr(x.X)
		b := g.evalExpr(x.Y)
		s := g.alloc(1)
		g.load(a.slot, 0)
		g.load(b.slot, 1)
		if x.Op == token.EQL {
			g.emit(opEQ, 0, 1, 0, 0)
		} else {
			g.emit(opNE, 0, 1, 0, 0)
		}
		g.store(0, s)
		return value{slot: s, typ: types.Typ[types.Bool]}
	}
	if g.isString(g.c.typeOf(x.X)) {
		if x.Op == token.ADD {
			a := g.evalExpr(x.X)
			b := g.evalExpr(x.Y)
			s := g.alloc(1)
			g.load(a.slot, 0)
			g.load(b.slot, 1)
			g.emit(opSTRJOIN, 0, 1, 0, 0)
			g.store(0, s)
			return value{slot: s, typ: g.c.typeOf(x)}
		}
		return g.evalStringCmp(x)
	}
	a := g.evalExpr(x.X)
	b := g.evalExpr(x.Y)
	if a.slot.size != 1 || b.slot.size != 1 {
		g.die(x.Pos(), "binary operator needs word operands")
	}
	op := 0
	switch x.Op {
	case token.ADD:
		op = opADD
	case token.SUB:
		op = opSUB
	case token.MUL:
		op = opMUL
	case token.QUO:
		op = opDIV
	case token.REM:
		op = opMOD
	case token.LSS:
		op = opLT
	case token.GTR:
		op = opGT
	case token.EQL:
		op = opEQ
	case token.NEQ:
		op = opNE
	case token.LEQ:
		op = opLE
	case token.GEQ:
		op = opGE
	case token.AND:
		op = opAND
	case token.OR:
		op = opOR
	case token.XOR:
		op = opXOR
	case token.AND_NOT:
		op = opANDNOT
	case token.SHL:
		op = opSHL
	case token.SHR:
		op = opSHR
	default:
		g.die(x.Pos(), "unsupported binary operator %s", x.Op)
	}
	s := g.alloc(1)
	g.load(a.slot, 0)
	g.load(b.slot, 1)
	g.emit(op, 0, 1, 0, 0)
	g.store(0, s)
	return value{slot: s, typ: g.c.typeOf(x)}
}

func (g *gen) evalShortCircuit(x *ast.BinaryExpr) value {
	s := g.alloc(1)
	shortL := g.label()
	doneL := g.label()
	a := g.evalExpr(x.X)
	g.load(a.slot, 0)
	if x.Op == token.LAND {
		g.jz(0, shortL)
	} else {
		g.jneImm(0, 0, shortL)
	}
	b := g.evalExpr(x.Y)
	g.load(b.slot, 0)
	g.emit(opCONST, 0, 0, 0, 1)
	g.emit(opNE, 0, 1, 0, 0)
	g.store(0, s)
	g.jmp(doneL)
	g.mark(shortL)
	g.emit(opCONST, 0, 0, 0, 0)
	if x.Op == token.LOR {
		g.emit(opCONST, 1, 0, 0, 0)
	}
	g.store(0, s)
	g.mark(doneL)
	return value{slot: s, typ: g.c.typeOf(x)}
}

func (g *gen) evalStringCmp(x *ast.BinaryExpr) value {
	if x.Op != token.EQL && x.Op != token.NEQ {
		g.die(x.Pos(), "only == and != are supported on strings")
	}
	a := g.evalExpr(x.X)
	b := g.evalExpr(x.Y)
	s := g.alloc(1)
	g.load(a.slot, 0)
	g.load(b.slot, 1)
	g.emit(opSTRCMP, 0, 1, 0, 0)
	g.emit(opCONST, 0, 0, 0, 1)
	if x.Op == token.EQL {
		g.emit(opEQ, 0, 1, 0, 0)
	} else {
		g.emit(opNE, 0, 1, 0, 0)
	}
	g.store(0, s)
	return value{slot: s, typ: g.c.typeOf(x)}
}

func (g *gen) evalFuncLit(lit *ast.FuncLit) value {
	id, ok := g.c.litFid[lit]
	if !ok {
		g.die(lit.Pos(), "function literals are only supported inside a function")
	}
	caps := g.c.litCaptures[lit]
	env := g.alloc(1)
	if len(caps) == 0 {
		g.emit(opCONST, 0, 0, 0, 0)
		g.store(0, env)
	} else {
		g.emit(opCONST, len(caps), 0, 0, 0)
		g.emit(opALLOC, 0, 0, 0, 0)
		okl := g.label()
		g.jneImm(0, 0, okl)
		g.emit(opCONST, 3, 0, 0, 0)
		g.emit(opPANIC, 0, 0, 0, 0)
		g.mark(okl)
		g.store(0, env)
		for i, o := range caps {
			var p slot
			if gs, ok := g.c.globals[o]; ok {
				p = g.constVal(int32(gs.base)).slot
			} else if g.cellObject(o) {
				p = g.vars[o]
			} else {
				g.die(lit.Pos(), "closure capture is not addressable")
			}
			g.load(env, 0)
			if i != 0 {
				g.emit(opADDI, 0, i, 0, 0)
			}
			g.load(p, 1)
			g.emit(opSTOREA, 0, 0, 1, g.gsize())
		}
	}
	fv := g.alloc(2)
	g.emit(opCONST, int(id+1), 0, 0, 0)
	g.store(0, slot{base: fv.base, size: 1})
	g.load(env, 0)
	g.store(0, slot{base: fv.base + 1, size: 1})
	return value{slot: fv, typ: g.c.typeOf(lit)}
}

func (g *gen) evalCall(x *ast.CallExpr) value {
	if id, ok := x.Fun.(*ast.Ident); ok {
		if b, ok := g.c.info.Uses[id].(*types.Builtin); ok {
			return g.evalBuiltin(x, b.Name())
		}
		if tn, ok := g.c.info.Uses[id].(*types.TypeName); ok {
			if len(x.Args) != 1 {
				g.die(x.Pos(), "conversion takes one argument")
			}
			if _, ok := tn.Type().Underlying().(*types.Interface); ok {
				v := g.evalExpr(x.Args[0])
				return g.convertFor(tn.Type(), v, x.Pos())
			}
			v := g.evalExpr(x.Args[0])
			if v.slot.size != 1 {
				g.die(x.Pos(), "only word conversions are supported")
			}
			u, _ := tn.Type().Underlying().(*types.Basic)
			if u == nil || u.Info()&types.IsInteger == 0 {
				g.die(x.Pos(), "conversion to %s is not supported", tn.Name())
			}
			return value{slot: v.slot, typ: tn.Type()}
		}
		if fn, ok := g.c.info.Uses[id].(*types.Func); ok {
			return g.evalUserCall(x, fn)
		}
	}
	if sel, ok := x.Fun.(*ast.SelectorExpr); ok {
		if s := g.c.info.Selections[sel]; s != nil && s.Kind() == types.MethodVal {
			fn, ok := s.Obj().(*types.Func)
			if !ok {
				g.die(x.Pos(), "bad method selector")
			}
			var vals []value
			rsig := fn.Type().(*types.Signature)
			if r := rsig.Recv(); r != nil {
				if _, ok := r.Type().Underlying().(*types.Interface); ok {
					if !g.c.isErrorType(r.Type()) {
						return g.evalIfaceCall(x, sel, fn, rsig)
					}
					if len(x.Args) != 0 || rsig.Results().Len() != 1 {
						g.die(x.Pos(), "only error.Error() is supported")
					}
					return g.errorString(g.evalExpr(sel.X))
				}
				rv, ok := g.methodReceiver(sel.X, s, r)
				if !ok {
					g.die(sel.X.Pos(), "method receiver is not addressable")
				}
				vals = []value{rv}
			} else {
				vals = []value{g.evalExpr(sel.X)}
			}
			vals = append(vals, g.callArgs(x, rsig)...)
			return g.callWords(x, fn, vals)
		}
		if fn, ok := g.c.info.Uses[sel.Sel].(*types.Func); ok {
			if fn.Pkg() != nil && fn.Pkg().Path() == "fmt" {
				return g.evalFmt(x, fn.Name())
			}
			if fn.Pkg() != nil && fn.Pkg().Path() == "errors" && fn.Name() == "New" {
				if len(x.Args) != 1 {
					g.die(x.Pos(), "errors.New takes one string")
				}
				v := g.evalExpr(x.Args[0])
				if !g.isString(g.c.typeOf(x.Args[0])) {
					g.die(x.Args[0].Pos(), "errors.New needs a string")
				}
				box := g.alloc(1)
				g.emit(opCONST, 3, 0, 0, 0)
				g.emit(opALLOC, 0, 0, 0, 0)
				okl := g.label()
				g.jneImm(0, 0, okl)
				g.emit(opCONST, 3, 0, 0, 0)
				g.emit(opPANIC, 0, 0, 0, 0)
				g.mark(okl)
				g.store(0, box)
				g.load(box, 1)
				g.emit(opADDI, 1, 1, 0, 1)
				g.load(v.slot, 2)
				if !g.c.tagged {
					// Tagged images store the handle itself; the old
					// untagged encoding biases it by one.
					g.emit(opADDI, 2, 1, 0, 2)
				}
				g.emit(opSTOREA, 0, 1, 2, g.gsize())
				return value{slot: box, typ: g.c.typeOf(x)}
			}
			if fn.Pkg() != nil && fn.Pkg().Path() == "errors" && fn.Name() == "Unwrap" {
				if len(x.Args) != 1 {
					g.die(x.Pos(), "errors.Unwrap takes one error")
				}
				ev := g.evalExpr(x.Args[0])
				ev = g.convertFor(types.Universe.Lookup("error").Type(), ev, x.Args[0].Pos())
				res := g.alloc(1)
				nilL := g.label()
				wrapL := g.label()
				done := g.label()
				g.load(ev.slot, 0)
				g.jz(0, nilL)
				g.load(ev.slot, 1)
				g.emit(opLOADA, 0, 1, g.gsize(), 2)
				g.emit(opCONST, 2, 0, 0, 3)
				at := g.emit(opJEQ, 2, 3, 0, 0)
				g.fix(at, 2, wrapL)
				g.emit(opCONST, 0, 0, 0, 0)
				g.store(0, res)
				g.jmp(done)
				g.mark(wrapL)
				g.load(ev.slot, 1)
				g.emit(opADDI, 1, 2, 0, 1)
				g.emit(opLOADA, 0, 1, g.gsize(), 2)
				g.store(2, res)
				g.jmp(done)
				g.mark(nilL)
				g.emit(opCONST, 0, 0, 0, 0)
				g.store(0, res)
				g.mark(done)
				return value{slot: res, typ: g.c.typeOf(x)}
			}
			if fn.Pkg() != nil && fn.Pkg().Path() == "errors" && fn.Name() == "Is" {
				if len(x.Args) != 2 {
					g.die(x.Pos(), "errors.Is takes two errors")
				}
				errIface := types.Universe.Lookup("error").Type()
				ev := g.convertFor(errIface, g.evalExpr(x.Args[0]), x.Args[0].Pos())
				tv := g.convertFor(errIface, g.evalExpr(x.Args[1]), x.Args[1].Pos())
				ev = value{slot: g.copyTemp(ev.slot), typ: errIface}
				res := g.alloc(1)
				tt := g.alloc(1)
				tnil := g.label()
				tdone := g.label()
				g.load(tv.slot, 0)
				g.jz(0, tnil)
				g.load(tv.slot, 1)
				g.emit(opLOADA, 0, 1, g.gsize(), 2)
				g.store(2, tt)
				g.jmp(tdone)
				g.mark(tnil)
				g.emit(opCONST, 0, 0, 0, 0)
				g.store(0, tt)
				g.mark(tdone)

				loop := g.label()
				trueL := g.label()
				falseL := g.label()
				targNil := g.label()
				customL := g.label()
				cmpRecv := g.label()
				unwrapL := g.label()
				done := g.label()
				g.mark(loop)
				g.load(tv.slot, 0)
				g.jz(0, targNil)
				g.load(ev.slot, 0)
				g.jz(0, falseL)
				g.load(ev.slot, 0)
				g.load(tv.slot, 1)
				g.emit(opEQ, 0, 1, 0, 0)
				g.jneImm(0, 0, trueL)
				g.load(ev.slot, 1)
				g.emit(opLOADA, 0, 1, g.gsize(), 2)
				g.emit(opCONST, 1, 0, 0, 3)
				at := g.emit(opJEQ, 2, 3, 0, 0)
				g.fix(at, 2, customL)
				g.emit(opCONST, 2, 0, 0, 3)
				at = g.emit(opJEQ, 2, 3, 0, 0)
				g.fix(at, 2, unwrapL)
				g.jmp(falseL)
				g.mark(customL)
				g.load(tt, 0)
				g.emit(opCONST, 1, 0, 0, 1)
				at = g.emit(opJEQ, 0, 1, 0, 0)
				g.fix(at, 2, cmpRecv)
				g.jmp(falseL)
				g.mark(cmpRecv)
				g.load(ev.slot, 1)
				g.emit(opADDI, 1, 2, 0, 1)
				g.emit(opLOADA, 0, 1, g.gsize(), 2)
				g.load(tv.slot, 1)
				g.emit(opADDI, 1, 2, 0, 1)
				g.emit(opLOADA, 0, 1, g.gsize(), 3)
				at = g.emit(opJEQ, 2, 3, 0, 0)
				g.fix(at, 2, trueL)
				g.jmp(falseL)
				g.mark(unwrapL)
				g.load(ev.slot, 1)
				g.emit(opADDI, 1, 2, 0, 1)
				g.emit(opLOADA, 0, 1, g.gsize(), 2)
				g.store(2, ev.slot)
				g.jmp(loop)
				g.mark(targNil)
				g.load(ev.slot, 0)
				g.emit(opCONST, 0, 0, 0, 1)
				g.emit(opEQ, 0, 1, 0, 0)
				g.store(0, res)
				g.jmp(done)
				g.mark(trueL)
				g.emit(opCONST, 1, 0, 0, 0)
				g.store(0, res)
				g.jmp(done)
				g.mark(falseL)
				g.emit(opCONST, 0, 0, 0, 0)
				g.store(0, res)
				g.mark(done)
				return value{slot: res, typ: g.c.typeOf(x)}
			}
			if fn.Pkg() != nil && fn.Pkg().Path() == "errors" && fn.Name() == "As" {
				if len(x.Args) != 2 {
					g.die(x.Pos(), "errors.As takes an error and a target")
				}
				errIface := types.Universe.Lookup("error").Type()
				ev := g.convertFor(errIface, g.evalExpr(x.Args[0]), x.Args[0].Pos())
				ev = value{slot: g.copyTemp(ev.slot), typ: errIface}
				tt := g.c.typeOf(x.Args[1])
				pt, ok := tt.Underlying().(*types.Pointer)
				if !ok {
					g.die(x.Args[1].Pos(), "errors.As target must be a pointer")
				}
				elem := pt.Elem()
				tp := g.evalExpr(x.Args[1])
				res := g.alloc(1)
				done := g.label()
				trueL := g.label()
				falseL := g.label()
				loop := g.label()
				unwrapL := g.label()
				matchL := g.label()
				customL := g.label()

				if g.c.isErrorType(elem) {
					g.load(ev.slot, 0)
					g.jz(0, falseL)
					g.load(tp.slot, 0)
					g.load(ev.slot, 1)
					g.emit(opSTOREA, 0, 0, 1, g.gsize())
					g.jmp(trueL)
				} else {
					if !types.Implements(elem, errIface.Underlying().(*types.Interface)) {
						g.die(x.Args[1].Pos(), "errors.As target must be *error or a pointer to an error type")
					}
					wantID := g.c.typeID(elem)
					g.mark(loop)
					g.load(ev.slot, 0)
					g.jz(0, falseL)
					g.load(ev.slot, 1)
					g.emit(opLOADA, 0, 1, g.gsize(), 2)
					g.emit(opCONST, 1, 0, 0, 3)
					at := g.emit(opJEQ, 2, 3, 0, 0)
					g.fix(at, 2, customL)
					g.emit(opCONST, 2, 0, 0, 3)
					at = g.emit(opJEQ, 2, 3, 0, 0)
					g.fix(at, 2, unwrapL)
					g.jmp(falseL)
					g.mark(customL)
					g.load(ev.slot, 1)
					g.emit(opADDI, 1, 3, 0, 1)
					g.emit(opLOADA, 0, 1, g.gsize(), 2)
					g.emit(opCONST, wantID, 0, 0, 3)
					at = g.emit(opJEQ, 2, 3, 0, 0)
					g.fix(at, 2, matchL)
					g.jmp(falseL)
					g.mark(unwrapL)
					g.load(ev.slot, 1)
					g.emit(opADDI, 1, 2, 0, 1)
					g.emit(opLOADA, 0, 1, g.gsize(), 2)
					g.store(2, ev.slot)
					g.jmp(loop)
					g.mark(matchL)
					g.load(tp.slot, 0)
					g.load(ev.slot, 1)
					g.emit(opADDI, 1, 2, 0, 1)
					g.emit(opLOADA, 0, 1, g.gsize(), 2)
					g.emit(opSTOREA, 0, 0, 2, g.gsize())
					g.jmp(trueL)
				}
				g.mark(trueL)
				g.emit(opCONST, 1, 0, 0, 0)
				g.store(0, res)
				g.jmp(done)
				g.mark(falseL)
				g.emit(opCONST, 0, 0, 0, 0)
				g.store(0, res)
				g.mark(done)
				return value{slot: res, typ: g.c.typeOf(x)}
			}
			g.die(x.Pos(), "package function %s is not supported yet", fn.Name())
		}
	}
	if t := g.c.typeOf(x.Fun); t != nil {
		if sig, ok := t.Underlying().(*types.Signature); ok {
			return g.evalIndirectCall(x, sig)
		}
	}
	g.die(x.Pos(), "unsupported call")
	return value{}
}

// errorString evaluates Error() on a boxed error value.  Tag 0 is a plain
// message, tag 1 is a custom pointer-receiver method, and tag 2 is an Errorf
// message with a wrapped error.
func (g *gen) errorString(ev value) value {
	res := g.alloc(1)
	nilL := g.label()
	strL := g.label()
	done := g.label()
	g.load(ev.slot, 0)
	g.jz(0, nilL)
	g.load(ev.slot, 1)
	g.emit(opLOADA, 0, 1, g.gsize(), 2)
	g.jz(2, strL)
	g.emit(opCONST, 2, 0, 0, 3)
	at := g.emit(opJEQ, 2, 3, 0, 0)
	g.fix(at, 2, strL)
	g.load(ev.slot, 1)
	g.emit(opADDI, 1, 1, 0, 1)
	g.emit(opLOADA, 0, 1, g.gsize(), 3)
	g.load(ev.slot, 1)
	g.emit(opADDI, 1, 2, 0, 1)
	g.emit(opLOADA, 0, 1, g.gsize(), 4)
	g.emit(opMOV, 4, 0, 0, 0)
	g.emit(opARG, 0, 0, 0, 0)
	g.emit(opMOV, 3, 0, 0, 15)
	okl := g.label()
	g.jneImm(15, 0, okl)
	g.emit(opCONST, 9, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.emit(opCALLR, 15, 0, 1, 0)
	g.jmpIfPanic()
	g.store(0, res)
	g.jmp(done)
	g.mark(strL)
	g.load(ev.slot, 1)
	g.emit(opADDI, 1, 1, 0, 1)
	g.emit(opLOADA, 0, 1, g.gsize(), 2)
	if !g.c.tagged {
		g.emit(opSUBI, 2, 1, 0, 2)
	}
	g.store(2, res)
	g.jmp(done)
	g.mark(nilL)
	g.emit(opCONST, -1, 0, 0, 0)
	g.store(0, res)
	g.mark(done)
	return value{slot: res, typ: types.Typ[types.String]}
}

func (g *gen) printValue(v value, t types.Type) {
	if g.isIfaceValue(t) {
		g.die(g.fd.Pos(), "printing interface values is not supported")
	}
	g.load(v.slot, 0)
	if g.isString(t) {
		g.emit(opPRINTSTR, 0, 0, 0, 0)
	} else {
		g.emit(opPRINTV, 0, 0, 0, 0)
	}
}

func (g *gen) printLiteral(s string) {
	for i := 0; i < len(s); i += 200 {
		end := i + 200
		if end > len(s) {
			end = len(s)
		}
		part := s[i:end]
		off := len(g.c.im.arena)
		g.c.im.arena = append(g.c.im.arena, []byte(part)...)
		g.c.im.arena = append(g.c.im.arena, 0)
		if len(g.c.im.arena) > maxDSize {
			g.die(token.NoPos, "string arena exceeds %d bytes", maxDSize)
		}
		g.emit(opCONST, off, 0, 0, 0)
		g.emit(opPRINTSTR, 0, 0, 0, 0)
	}
}

func (g *gen) emitCharConst(ch byte) {
	g.emit(opCONST, int(ch), 0, 0, 0)
	g.emit(opPUTCHAR, 0, 0, 0, 0)
}

func (g *gen) emitRepeat(ch byte, count slot) {
	loop := g.label()
	done := g.label()
	g.mark(loop)
	g.load(count, 0)
	g.jz(0, done)
	g.emitCharConst(ch)
	g.load(count, 0)
	g.emit(opSUBI, 0, 1, 0, 0)
	g.store(0, count)
	g.jmp(loop)
	g.mark(done)
}

func (g *gen) clampNonNeg(s slot) {
	ok := g.label()
	g.load(s, 0)
	g.jgeImm(0, 0, ok)
	g.emit(opCONST, 0, 0, 0, 0)
	g.store(0, s)
	g.mark(ok)
}

func (g *gen) countDecimal(mag slot) slot {
	n := g.constVal(1).slot
	t := g.alloc(1)
	g.load(mag, 0)
	g.store(0, t)
	loop := g.label()
	done := g.label()
	g.mark(loop)
	g.load(t, 0)
	g.jltImm(0, 10, done)
	g.load(t, 0)
	g.emit(opCONST, 10, 0, 0, 1)
	g.emit(opDIV, 0, 1, 0, 0)
	g.store(0, t)
	g.load(n, 0)
	g.emit(opADDI, 0, 1, 0, 0)
	g.store(0, n)
	g.jmp(loop)
	g.mark(done)
	return n
}

func (g *gen) countHex(v, neg slot) slot {
	n := g.alloc(1)
	g.emit(opCONST, 1, 0, 0, 0)
	g.store(0, n)
	pos := g.label()
	done := g.label()
	g.load(neg, 0)
	g.jz(0, pos)
	g.emit(opCONST, 8, 0, 0, 0)
	g.store(0, n)
	g.jmp(done)
	g.mark(pos)
	t := g.alloc(1)
	g.load(v, 0)
	g.emit(opSHRI, 0, 4, 0, 0)
	g.store(0, t)
	loop := g.label()
	g.mark(loop)
	g.load(t, 0)
	g.jz(0, done)
	g.load(t, 0)
	g.emit(opSHRI, 0, 4, 0, 0)
	g.store(0, t)
	g.load(n, 0)
	g.emit(opADDI, 0, 1, 0, 0)
	g.store(0, n)
	g.jmp(loop)
	g.mark(done)
	return n
}

func (g *gen) emitIntPad(v value, width int, zero, left bool) {
	neg := g.alloc(1)
	minInt := g.alloc(1)
	mag := g.alloc(1)
	n := g.alloc(1)
	pad := g.alloc(1)

	g.load(v.slot, 0)
	g.emit(opCONST, 0, 0, 0, 1)
	g.emit(opLT, 0, 1, 0, 0)
	g.store(0, neg)

	g.load(v.slot, 0)
	g.emit(opCONST, -2147483648, 0, 0, 1)
	g.emit(opEQ, 0, 1, 0, 0)
	g.store(0, minInt)

	g.load(v.slot, 0)
	g.store(0, mag)
	haveMag := g.label()
	g.load(minInt, 0)
	g.jneImm(0, 0, haveMag)
	g.load(neg, 0)
	g.jz(0, haveMag)
	g.emit(opCONST, 0, 0, 0, 0)
	g.load(v.slot, 1)
	g.emit(opSUB, 0, 1, 0, 0)
	g.store(0, mag)
	g.mark(haveMag)

	g.emit(opCONST, 10, 0, 0, 0)
	g.store(0, n)
	haveN := g.label()
	g.load(minInt, 0)
	g.jneImm(0, 0, haveN)
	cn := g.countDecimal(mag)
	g.load(cn, 0)
	g.store(0, n)
	g.mark(haveN)

	g.emit(opCONST, width, 0, 0, 0)
	g.load(n, 1)
	g.emit(opSUB, 0, 1, 0, 0)
	g.load(neg, 1)
	g.emit(opSUB, 0, 1, 0, 0)
	g.store(0, pad)
	g.clampNonNeg(pad)

	switch {
	case left:
		ifNeg := g.label()
		g.load(neg, 0)
		g.jz(0, ifNeg)
		g.emitCharConst('-')
		g.mark(ifNeg)
	case zero:
		ifNeg := g.label()
		g.load(neg, 0)
		g.jz(0, ifNeg)
		g.emitCharConst('-')
		g.mark(ifNeg)
		g.emitRepeat('0', pad)
	default:
		g.emitRepeat(' ', pad)
		ifNeg := g.label()
		g.load(neg, 0)
		g.jz(0, ifNeg)
		g.emitCharConst('-')
		g.mark(ifNeg)
	}

	ifMin := g.label()
	done := g.label()
	g.load(minInt, 0)
	g.jz(0, ifMin)
	g.printLiteral("2147483648")
	g.jmp(done)
	g.mark(ifMin)
	g.load(mag, 0)
	g.emit(opPRINTV, 0, 0, 0, 0)
	g.mark(done)

	if left {
		g.emitRepeat(' ', pad)
	}
}

func (g *gen) emitHexPad(v value, width int, zero, left bool, upper bool) {
	neg := g.alloc(1)
	n := g.alloc(1)
	pad := g.alloc(1)
	shift := g.alloc(1)

	g.load(v.slot, 0)
	g.emit(opCONST, 0, 0, 0, 1)
	g.emit(opLT, 0, 1, 0, 0)
	g.store(0, neg)
	cn := g.countHex(v.slot, neg)
	g.load(cn, 0)
	g.store(0, n)

	g.emit(opCONST, width, 0, 0, 0)
	g.load(n, 1)
	g.emit(opSUB, 0, 1, 0, 0)
	g.store(0, pad)
	g.clampNonNeg(pad)

	if !left {
		if zero {
			g.emitRepeat('0', pad)
		} else {
			g.emitRepeat(' ', pad)
		}
	}

	g.load(n, 0)
	g.emit(opSUBI, 0, 1, 0, 0)
	g.emit(opMULI, 0, 4, 0, 0)
	g.store(0, shift)

	loop := g.label()
	done := g.label()
	small := g.label()
	printed := g.label()
	g.mark(loop)
	g.load(shift, 0)
	g.jltImm(0, 0, done)
	g.load(v.slot, 0)
	g.load(shift, 1)
	g.emit(opSHR, 0, 1, 0, 0)
	g.emit(opCONST, 15, 0, 0, 1)
	g.emit(opAND, 0, 1, 0, 0)
	g.emit(opCONST, 10, 0, 0, 1)
	g.jlt(0, 1, small)
	g.emit(opSUBI, 0, 10, 0, 0)
	base := int('a')
	if upper {
		base = 'A'
	}
	g.emit(opCONST, base, 0, 0, 1)
	g.emit(opADD, 0, 1, 0, 0)
	g.jmp(printed)
	g.mark(small)
	g.emit(opCONST, '0', 0, 0, 1)
	g.emit(opADD, 0, 1, 0, 0)
	g.mark(printed)
	g.emit(opPUTCHAR, 0, 0, 0, 0)
	g.load(shift, 0)
	g.emit(opSUBI, 0, 4, 0, 0)
	g.store(0, shift)
	g.jmp(loop)
	g.mark(done)

	if left {
		g.emitRepeat(' ', pad)
	}
}

func (g *gen) emitCharPad(v value, width int, left bool) {
	pad := g.alloc(1)
	g.emit(opCONST, width-1, 0, 0, 0)
	g.store(0, pad)
	g.clampNonNeg(pad)
	if !left {
		g.emitRepeat(' ', pad)
	}
	g.load(v.slot, 0)
	g.emit(opPUTCHAR, 0, 0, 0, 0)
	if left {
		g.emitRepeat(' ', pad)
	}
}

func (g *gen) emitStringPad(v value, width int, left bool) {
	pad := g.alloc(1)
	l := g.alloc(1)
	g.load(v.slot, 0)
	g.emit(opSTRLEN, 0, 0, 0, 1)
	g.store(1, l)
	g.emit(opCONST, width, 0, 0, 0)
	g.load(l, 1)
	g.emit(opSUB, 0, 1, 0, 0)
	g.store(0, pad)
	g.clampNonNeg(pad)
	if !left {
		g.emitRepeat(' ', pad)
	}
	g.load(v.slot, 0)
	g.emit(opPRINTSTR, 0, 0, 0, 0)
	if left {
		g.emitRepeat(' ', pad)
	}
}

func (g *gen) constString(s string) value {
	off := len(g.c.im.arena)
	g.c.im.arena = append(g.c.im.arena, []byte(s)...)
	g.c.im.arena = append(g.c.im.arena, 0)
	if len(g.c.im.arena) > maxDSize {
		g.die(g.fd.Pos(), "string arena exceeds %d bytes", maxDSize)
	}
	return value{slot: g.constVal(int32(off)).slot, typ: types.Typ[types.String]}
}

func (g *gen) copyTemp(src slot) slot {
	dst := g.alloc(1)
	g.load(src, 0)
	g.store(0, dst)
	return dst
}

func (g *gen) addSlots(a, b slot) slot {
	dst := g.alloc(1)
	g.load(a, 0)
	g.load(b, 1)
	g.emit(opADD, 0, 1, 0, 0)
	g.store(0, dst)
	return dst
}

func (g *gen) addConstSlot(a slot, c int) slot {
	dst := g.alloc(1)
	g.load(a, 0)
	if c > 0 {
		g.emit(opADDI, 0, c, 0, 0)
	} else if c < 0 {
		g.emit(opSUBI, 0, -c, 0, 0)
	}
	g.store(0, dst)
	return dst
}

func (g *gen) strAlloc(n slot) slot {
	dst := g.alloc(1)
	g.load(n, 0)
	g.emit(opSTRALLOC, 0, 0, 0, 0)
	g.store(0, dst)
	return dst
}

func (g *gen) storeByteAt(off slot, ch byte) {
	g.load(off, 0)
	g.emit(opCONST, int(ch), 0, 0, 1)
	g.emit(opSTOREB, 0, 0, 1, 0)
}

func (g *gen) fillBufferAt(off, count slot, ch byte) {
	p := g.copyTemp(off)
	n := g.copyTemp(count)
	loop := g.label()
	done := g.label()
	g.mark(loop)
	g.load(n, 0)
	g.jz(0, done)
	g.storeByteAt(p, ch)
	g.load(p, 0)
	g.emit(opADDI, 0, 1, 0, 0)
	g.store(0, p)
	g.load(n, 0)
	g.emit(opSUBI, 0, 1, 0, 0)
	g.store(0, n)
	g.jmp(loop)
	g.mark(done)
}

// copyStringAt copies n bytes from an arena string into a buffer offset.
func (g *gen) copyStringAt(v value, dst, n slot) {
	i := g.alloc(1)
	g.emit(opCONST, 0, 0, 0, 0)
	g.store(0, i)
	loop := g.label()
	done := g.label()
	g.mark(loop)
	g.load(i, 0)
	g.load(n, 1)
	g.jge(0, 1, done)
	g.load(v.slot, 0)
	g.load(i, 1)
	g.emit(opADD, 0, 1, 0, 0)
	g.emit(opLOADB, 0, 0, 0, 2)
	g.load(dst, 0)
	g.load(i, 1)
	g.emit(opADD, 0, 1, 0, 0)
	g.emit(opSTOREB, 0, 0, 2, 0)
	g.load(i, 0)
	g.emit(opADDI, 0, 1, 0, 0)
	g.store(0, i)
	g.jmp(loop)
	g.mark(done)
}

// strPiece renders a string with optional width padding into a fresh arena
// string.
func (g *gen) strPiece(v value, width int, left bool) value {
	if width == 0 && !left {
		return v
	}
	l := g.alloc(1)
	g.load(v.slot, 0)
	g.emit(opSTRLEN, 0, 0, 0, 1)
	g.store(1, l)
	pad := g.alloc(1)
	g.emit(opCONST, width, 0, 0, 0)
	g.load(l, 1)
	g.emit(opSUB, 0, 1, 0, 0)
	g.store(0, pad)
	g.clampNonNeg(pad)
	L := g.addSlots(l, pad)
	base := g.strAlloc(g.addConstSlot(L, 1))
	g.storeByteAt(g.addSlots(base, L), 0)
	if left {
		g.copyStringAt(v, base, l)
		g.fillBufferAt(g.addSlots(base, l), pad, ' ')
	} else {
		g.fillBufferAt(base, pad, ' ')
		g.copyStringAt(v, g.addSlots(base, pad), l)
	}
	return value{slot: base, typ: types.Typ[types.String]}
}

func (g *gen) decDigits(mag, minInt, digitEnd slot) {
	const minText = "2147483648"
	ifMin := g.label()
	done := g.label()
	g.load(minInt, 0)
	g.jz(0, ifMin)
	tmp := g.alloc(1)
	for k := 0; k < len(minText); k++ {
		d := len(minText) - 1 - k
		g.load(digitEnd, 0)
		if d != 0 {
			g.emit(opSUBI, 0, d, 0, 0)
		}
		g.store(0, tmp)
		g.storeByteAt(tmp, minText[k])
	}
	g.jmp(done)
	g.mark(ifMin)
	loop := g.label()
	zero := g.label()
	g.load(mag, 0)
	g.emit(opCONST, 0, 0, 0, 1)
	at := g.emit(opJEQ, 0, 1, 0, 0)
	g.fix(at, 2, zero)
	g.mark(loop)
	g.load(mag, 0)
	g.emit(opCONST, 10, 0, 0, 1)
	g.emit(opMOD, 0, 1, 0, 0)
	g.emit(opADDI, 0, '0', 0, 0)
	g.load(digitEnd, 1)
	g.emit(opSTOREB, 0, 1, 0, 0)
	g.load(digitEnd, 0)
	g.emit(opSUBI, 0, 1, 0, 0)
	g.store(0, digitEnd)
	g.load(mag, 0)
	g.emit(opCONST, 10, 0, 0, 1)
	g.emit(opDIV, 0, 1, 0, 0)
	g.store(0, mag)
	g.load(mag, 0)
	g.jneImm(0, 0, loop)
	g.jmp(done)
	g.mark(zero)
	g.load(digitEnd, 0)
	g.emit(opCONST, '0', 0, 0, 1)
	g.emit(opSTOREB, 0, 0, 1, 0)
	g.mark(done)
}

func (g *gen) intPiece(v value, width int, zero, left bool) value {
	neg := g.alloc(1)
	minInt := g.alloc(1)
	mag := g.alloc(1)
	n := g.alloc(1)

	g.load(v.slot, 0)
	g.emit(opCONST, 0, 0, 0, 1)
	g.emit(opLT, 0, 1, 0, 0)
	g.store(0, neg)

	g.load(v.slot, 0)
	g.emit(opCONST, -2147483648, 0, 0, 1)
	g.emit(opEQ, 0, 1, 0, 0)
	g.store(0, minInt)

	g.load(v.slot, 0)
	g.store(0, mag)
	haveMag := g.label()
	g.load(minInt, 0)
	g.jneImm(0, 0, haveMag)
	g.load(neg, 0)
	g.jz(0, haveMag)
	g.emit(opCONST, 0, 0, 0, 0)
	g.load(v.slot, 1)
	g.emit(opSUB, 0, 1, 0, 0)
	g.store(0, mag)
	g.mark(haveMag)

	g.emit(opCONST, 10, 0, 0, 0)
	g.store(0, n)
	haveN := g.label()
	g.load(minInt, 0)
	g.jneImm(0, 0, haveN)
	cn := g.countDecimal(mag)
	g.load(cn, 0)
	g.store(0, n)
	g.mark(haveN)

	natural := g.addSlots(n, neg)
	pad := g.alloc(1)
	g.emit(opCONST, width, 0, 0, 0)
	g.load(natural, 1)
	g.emit(opSUB, 0, 1, 0, 0)
	g.store(0, pad)
	g.clampNonNeg(pad)
	L := g.addSlots(natural, pad)
	base := g.strAlloc(g.addConstSlot(L, 1))
	g.storeByteAt(g.addSlots(base, L), 0)

	var digitEnd slot
	switch {
	case left:
		ifNeg := g.label()
		g.load(neg, 0)
		g.jz(0, ifNeg)
		g.storeByteAt(base, '-')
		g.mark(ifNeg)
		digitEnd = g.addConstSlot(g.addSlots(base, natural), -1)
		g.fillBufferAt(g.addSlots(base, natural), pad, ' ')
	case zero:
		ifNeg := g.label()
		g.load(neg, 0)
		g.jz(0, ifNeg)
		g.storeByteAt(base, '-')
		g.mark(ifNeg)
		g.fillBufferAt(g.addSlots(base, neg), pad, '0')
		digitEnd = g.addConstSlot(g.addSlots(base, L), -1)
	default:
		g.fillBufferAt(base, pad, ' ')
		ifNeg := g.label()
		g.load(neg, 0)
		g.jz(0, ifNeg)
		g.storeByteAt(g.addSlots(base, pad), '-')
		g.mark(ifNeg)
		digitEnd = g.addConstSlot(g.addSlots(base, L), -1)
	}
	g.decDigits(mag, minInt, digitEnd)
	return value{slot: base, typ: types.Typ[types.String]}
}

func (g *gen) hexPiece(v value, width int, zero, left, upper bool) value {
	neg := g.alloc(1)
	g.load(v.slot, 0)
	g.emit(opCONST, 0, 0, 0, 1)
	g.emit(opLT, 0, 1, 0, 0)
	g.store(0, neg)
	n := g.countHex(v.slot, neg)
	natural := g.copyTemp(n)
	pad := g.alloc(1)
	g.emit(opCONST, width, 0, 0, 0)
	g.load(natural, 1)
	g.emit(opSUB, 0, 1, 0, 0)
	g.store(0, pad)
	g.clampNonNeg(pad)
	L := g.addSlots(natural, pad)
	base := g.strAlloc(g.addConstSlot(L, 1))
	g.storeByteAt(g.addSlots(base, L), 0)

	var start slot
	if left {
		start = base
		g.fillBufferAt(g.addSlots(base, natural), pad, ' ')
	} else {
		start = g.addSlots(base, pad)
		if zero {
			g.fillBufferAt(base, pad, '0')
		} else {
			g.fillBufferAt(base, pad, ' ')
		}
	}
	i := g.alloc(1)
	g.emit(opCONST, 0, 0, 0, 0)
	g.store(0, i)
	shift := g.alloc(1)
	g.load(n, 0)
	g.emit(opSUBI, 0, 1, 0, 0)
	g.emit(opMULI, 0, 4, 0, 0)
	g.store(0, shift)
	loop := g.label()
	done := g.label()
	g.mark(loop)
	g.load(shift, 0)
	g.jltImm(0, 0, done)
	g.load(v.slot, 0)
	g.load(shift, 1)
	g.emit(opSHR, 0, 1, 0, 0)
	g.emit(opCONST, 15, 0, 0, 1)
	g.emit(opAND, 0, 1, 0, 0)
	small := g.label()
	printed := g.label()
	g.emit(opCONST, 10, 0, 0, 1)
	g.jlt(0, 1, small)
	g.emit(opSUBI, 0, 10, 0, 0)
	baseCh := int('a')
	if upper {
		baseCh = 'A'
	}
	g.emit(opCONST, baseCh, 0, 0, 1)
	g.emit(opADD, 0, 1, 0, 0)
	g.jmp(printed)
	g.mark(small)
	g.emit(opCONST, '0', 0, 0, 1)
	g.emit(opADD, 0, 1, 0, 0)
	g.mark(printed)
	g.load(start, 1)
	g.load(i, 2)
	g.emit(opADD, 1, 2, 0, 1)
	g.emit(opSTOREB, 0, 1, 0, 0)
	g.load(i, 0)
	g.emit(opADDI, 0, 1, 0, 0)
	g.store(0, i)
	g.load(shift, 0)
	g.emit(opSUBI, 0, 4, 0, 0)
	g.store(0, shift)
	g.jmp(loop)
	g.mark(done)
	return value{slot: base, typ: types.Typ[types.String]}
}

func (g *gen) charPiece(v value, width int, left bool) value {
	L := width
	if L < 1 {
		L = 1
	}
	pad := g.constVal(int32(L - 1)).slot
	base := g.strAlloc(g.constVal(int32(L + 1)).slot)
	g.storeByteAt(g.addConstSlot(base, L), 0)
	if left {
		g.load(v.slot, 1)
		g.load(base, 0)
		g.emit(opSTOREB, 0, 0, 1, 0)
		g.fillBufferAt(g.addConstSlot(base, 1), pad, ' ')
	} else {
		g.fillBufferAt(base, pad, ' ')
		g.load(v.slot, 1)
		g.load(g.addConstSlot(base, L-1), 0)
		g.emit(opSTOREB, 0, 0, 1, 0)
	}
	return value{slot: base, typ: types.Typ[types.String]}
}

func (g *gen) boolPiece(v value) value {
	res := g.alloc(1)
	t := g.constString("true")
	f := g.constString("false")
	falseL := g.label()
	done := g.label()
	g.load(v.slot, 0)
	g.jz(0, falseL)
	g.load(t.slot, 0)
	g.store(0, res)
	g.jmp(done)
	g.mark(falseL)
	g.load(f.slot, 0)
	g.store(0, res)
	g.mark(done)
	return value{slot: res, typ: types.Typ[types.String]}
}

func (g *gen) joinStrings(a, b value) value {
	s := g.alloc(1)
	g.load(a.slot, 0)
	g.load(b.slot, 1)
	g.emit(opSTRJOIN, 0, 1, 0, 0)
	g.store(0, s)
	return value{slot: s, typ: types.Typ[types.String]}
}

func (g *gen) makeError(box slot, msg value, wrapped value, hasWrap bool) value {
	g.emit(opCONST, 3, 0, 0, 0)
	g.emit(opALLOC, 0, 0, 0, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 3, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.store(0, box)
	tag := 0
	if hasWrap {
		tag = 2
	}
	g.load(box, 1)
	g.emit(opCONST, tag, 0, 0, 2)
	g.emit(opSTOREA, 0, 1, 2, g.gsize())
	g.load(box, 1)
	g.emit(opADDI, 1, 1, 0, 1)
	g.load(msg.slot, 2)
	if !g.c.tagged {
		g.emit(opADDI, 2, 1, 0, 2)
	}
	g.emit(opSTOREA, 0, 1, 2, g.gsize())
	g.load(box, 1)
	g.emit(opADDI, 1, 2, 0, 1)
	if hasWrap {
		g.load(wrapped.slot, 2)
	} else {
		g.emit(opCONST, 0, 0, 0, 2)
	}
	g.emit(opSTOREA, 0, 1, 2, g.gsize())
	errType := types.Universe.Lookup("error").Type()
	return value{slot: box, typ: errType}
}

func (g *gen) evalErrorf(x *ast.CallExpr) value {
	if len(x.Args) < 1 {
		g.die(x.Pos(), "fmt.Errorf needs a format")
	}
	saved := g.tempTop
	box := g.alloc(1)
	accSlot := g.alloc(1)
	wrapSlot := g.alloc(1)
	haveAcc := false
	cv := g.c.info.Types[x.Args[0]].Value
	if cv == nil || cv.Kind() != constant.String {
		g.die(x.Args[0].Pos(), "fmt.Errorf format must be a constant string")
	}
	format := constant.StringVal(cv)
	argi := 1
	var wrapped value
	hasWrap := false
	lit := make([]byte, 0, 16)
	add := func(p value) {
		if !haveAcc {
			g.load(p.slot, 0)
			g.store(0, accSlot)
			haveAcc = true
			return
		}
		g.load(accSlot, 0)
		g.load(p.slot, 1)
		g.emit(opSTRJOIN, 0, 1, 0, 0)
		g.store(0, accSlot)
	}
	flush := func() {
		if len(lit) > 0 {
			base := g.tempTop
			add(g.constString(string(lit)))
			g.tempTop = base
			lit = lit[:0]
		}
	}
	for i := 0; i < len(format); i++ {
		if format[i] != '%' {
			lit = append(lit, format[i])
			continue
		}
		if i+1 < len(format) && format[i+1] == '%' {
			lit = append(lit, '%')
			i++
			continue
		}
		flush()
		if i+1 >= len(format) {
			g.die(x.Pos(), "fmt.Errorf: trailing %%")
		}
		i++
		left := false
		zero := false
		for i < len(format) && (format[i] == '-' || format[i] == '0') {
			if format[i] == '-' {
				left = true
			} else {
				zero = true
			}
			i++
		}
		width := 0
		for i < len(format) && format[i] >= '0' && format[i] <= '9' {
			width = width*10 + int(format[i]-'0')
			i++
		}
		if i >= len(format) {
			g.die(x.Pos(), "fmt.Errorf: trailing %%")
		}
		verb := format[i]
		if width > 200 {
			g.die(x.Pos(), "fmt.Errorf: width %d is too large", width)
		}
		if argi >= len(x.Args) {
			g.die(x.Pos(), "fmt.Errorf: missing argument for %%%c", verb)
		}
		arg := x.Args[argi]
		argi++
		pieceBase := g.tempTop
		v := g.evalExpr(arg)
		t := g.c.typeOf(arg)
		var piece value
		switch verb {
		case 'd':
			if !g.isInt(t) {
				g.die(arg.Pos(), "%%d needs an integer")
			}
			piece = g.intPiece(v, width, zero, left)
		case 'x', 'X':
			if !g.isInt(t) {
				g.die(arg.Pos(), "%%%c needs an integer", verb)
			}
			piece = g.hexPiece(v, width, zero, left, verb == 'X')
		case 'c':
			if !g.isInt(t) {
				g.die(arg.Pos(), "%%c needs an integer")
			}
			piece = g.charPiece(v, width, left)
		case 's':
			if !g.isString(t) {
				g.die(arg.Pos(), "%%s needs a string")
			}
			piece = g.strPiece(v, width, left)
		case 'w':
			if hasWrap {
				g.die(arg.Pos(), "fmt.Errorf: multiple %%w verbs")
			}
			ev := g.convertFor(types.Universe.Lookup("error").Type(), v, arg.Pos())
			g.load(ev.slot, 0)
			g.store(0, wrapSlot)
			wrapped = value{slot: wrapSlot, typ: ev.typ}
			hasWrap = true
			msg := g.alloc(1)
			nilL := g.label()
			done := g.label()
			g.load(ev.slot, 0)
			g.jz(0, nilL)
			s := g.errorString(ev)
			g.load(s.slot, 0)
			g.store(0, msg)
			g.jmp(done)
			g.mark(nilL)
			nm := g.constString("%!w(<nil>)")
			g.load(nm.slot, 0)
			g.store(0, msg)
			g.mark(done)
			piece = g.strPiece(value{slot: msg, typ: types.Typ[types.String]}, width, left)
		case 'v':
			if width != 0 || zero || left {
				g.die(arg.Pos(), "width is not supported for %%v")
			}
			switch {
			case g.isString(t):
				piece = v
			case g.isBool(t):
				piece = g.boolPiece(v)
			default:
				if v.slot.size != 1 {
					g.die(arg.Pos(), "%%v needs a word value")
				}
				piece = g.intPiece(v, 0, false, false)
			}
		case 't':
			if width != 0 || zero || left {
				g.die(arg.Pos(), "width is not supported for %%t")
			}
			if !g.isBool(t) {
				g.die(arg.Pos(), "%%t needs a bool")
			}
			piece = g.boolPiece(v)
		default:
			g.die(arg.Pos(), "fmt.Errorf verb %%%c is not supported", verb)
		}
		add(piece)
		g.tempTop = pieceBase
	}
	flush()
	if argi != len(x.Args) {
		g.die(x.Pos(), "fmt.Errorf: too many arguments")
	}
	if !haveAcc {
		g.emit(opCONST, 0, 0, 0, 0)
		g.store(0, accSlot)
	}
	msg := value{slot: accSlot, typ: types.Typ[types.String]}
	out := g.makeError(box, msg, wrapped, hasWrap)
	g.tempTop = saved + 3
	return out
}

func (g *gen) evalFmt(x *ast.CallExpr, name string) value {
	switch name {
	case "Print", "Println":
		prevStr := false
		for i, arg := range x.Args {
			v := g.evalExpr(arg)
			t := g.c.typeOf(arg)
			if i > 0 && (name == "Println" || (!prevStr && !g.isString(t))) {
				g.emit(opPRINTS, 2, 0, 0, 0) // " "
			}
			g.printValue(v, t)
			prevStr = g.isString(t)
		}
		if name == "Println" {
			g.emit(opPRINTS, 0, 0, 0, 0) // "\n"
		}
		return value{}
	case "Printf":
		if len(x.Args) < 1 {
			g.die(x.Pos(), "fmt.Printf needs a format")
		}
		cv := g.c.info.Types[x.Args[0]].Value
		if cv == nil || cv.Kind() != constant.String {
			g.die(x.Args[0].Pos(), "fmt.Printf format must be a constant string")
		}
		format := constant.StringVal(cv)
		argi := 1
		lit := make([]byte, 0, 16)
		flush := func() {
			if len(lit) > 0 {
				g.printLiteral(string(lit))
				lit = lit[:0]
			}
		}
		for i := 0; i < len(format); i++ {
			if format[i] != '%' {
				lit = append(lit, format[i])
				continue
			}
			if i+1 < len(format) && format[i+1] == '%' {
				lit = append(lit, '%')
				i++
				continue
			}
			flush()
			if i+1 >= len(format) {
				g.die(x.Pos(), "fmt.Printf: trailing %%")
			}
			i++
			left := false
			zero := false
			for i < len(format) && (format[i] == '-' || format[i] == '0') {
				if format[i] == '-' {
					left = true
				} else {
					zero = true
				}
				i++
			}
			width := 0
			for i < len(format) && format[i] >= '0' && format[i] <= '9' {
				width = width*10 + int(format[i]-'0')
				i++
			}
			if i >= len(format) {
				g.die(x.Pos(), "fmt.Printf: trailing %%")
			}
			verb := format[i]
			if width > 200 {
				g.die(x.Pos(), "fmt.Printf: width %d is too large", width)
			}
			if argi >= len(x.Args) {
				g.die(x.Pos(), "fmt.Printf: missing argument for %%%c", verb)
			}
			arg := x.Args[argi]
			argi++
			v := g.evalExpr(arg)
			t := g.c.typeOf(arg)
			switch verb {
			case 'd':
				if !g.isInt(t) {
					g.die(arg.Pos(), "%%d needs an integer")
				}
				if width == 0 && !zero && !left {
					g.load(v.slot, 0)
					g.emit(opPRINTV, 0, 0, 0, 0)
				} else {
					g.emitIntPad(v, width, zero, left)
				}
			case 'x', 'X':
				if !g.isInt(t) {
					g.die(arg.Pos(), "%%%c needs an integer", verb)
				}
				g.emitHexPad(v, width, zero, left, verb == 'X')
			case 'c':
				if !g.isInt(t) {
					g.die(arg.Pos(), "%%c needs an integer")
				}
				g.emitCharPad(v, width, left)
			case 's':
				if !g.isString(t) {
					g.die(arg.Pos(), "%%s needs a string")
				}
				g.emitStringPad(v, width, left)
			case 'v':
				if width != 0 || zero || left {
					g.die(arg.Pos(), "width is not supported for %%v")
				}
				g.printValue(v, t)
			case 't':
				if width != 0 || zero || left {
					g.die(arg.Pos(), "width is not supported for %%t")
				}
				if !g.isBool(t) {
					g.die(arg.Pos(), "%%t needs a bool")
				}
				g.load(v.slot, 0)
				g.emit(opPRINTV, 0, 0, 0, 0)
			default:
				g.die(arg.Pos(), "fmt.Printf verb %%%c is not supported", verb)
			}
		}
		flush()
		if argi != len(x.Args) {
			g.die(x.Pos(), "fmt.Printf: too many arguments")
		}
		return value{}
	case "Errorf":
		return g.evalErrorf(x)
	default:
		g.die(x.Pos(), "fmt.%s is not supported", name)
	}
	return value{}
}

func (g *gen) evalBuiltin(x *ast.CallExpr, name string) value {
	switch name {
	case "println", "print":
		if len(x.Args) == 0 {
			if name == "println" {
				g.emit(opPRINTS, 0, 0, 0, 0)
			}
			return value{}
		}
		if name == "println" {
			return g.evalFmt(x, "Println")
		}
		return g.evalFmt(x, "Print")
	case "len", "cap":
		if len(x.Args) != 1 {
			g.die(x.Pos(), "%s takes one argument", name)
		}
		t := g.c.typeOf(x.Args[0])
		if g.isString(t) {
			if name == "cap" {
				g.die(x.Pos(), "cap(string) is not valid")
			}
			v := g.evalExpr(x.Args[0])
			s := g.alloc(1)
			g.load(v.slot, 0)
			g.emit(opSTRLEN, 0, 0, 0, 1)
			g.store(1, s)
			return value{slot: s, typ: types.Typ[types.Int]}
		}
		if arr, ok := t.Underlying().(*types.Array); ok {
			s := g.alloc(1)
			g.emit(opCONST, int(arr.Len()), 0, 0, 0)
			g.store(0, s)
			return value{slot: s, typ: types.Typ[types.Int]}
		}
		if _, _, _, ok := g.mapInfo(t, x.Pos()); ok {
			if name == "cap" {
				g.die(x.Pos(), "cap(map) is not valid")
			}
			v := g.evalExpr(x.Args[0])
			s := g.alloc(1)
			zero := g.label()
			done := g.label()
			g.load(v.slot, 0)
			g.jz(0, zero)
			g.emit(opLOADA, 0, 0, g.gsize(), 1)
			g.store(1, s)
			g.jmp(done)
			g.mark(zero)
			g.emit(opCONST, 0, 0, 0, 0)
			g.store(0, s)
			g.mark(done)
			return value{slot: s, typ: types.Typ[types.Int]}
		}
		if _, _, ok := g.sliceInfo(t, x.Pos()); !ok {
			g.die(x.Pos(), "%s is only supported on slices and string", name)
		}
		v := g.evalExpr(x.Args[0])
		s := g.alloc(1)
		off := 1
		if name == "cap" {
			off = 2
		}
		g.load(slot{base: v.slot.base + off, size: 1}, 0)
		g.store(0, s)
		return value{slot: s, typ: types.Typ[types.Int]}
	case "make":
		return g.evalMake(x)
	case "append":
		return g.evalAppend(x)
	case "copy":
		return g.evalCopy(x)
	case "delete":
		return g.evalMapDelete(x)
	case "new":
		pt, ok := g.c.typeOf(x).Underlying().(*types.Pointer)
		if !ok {
			g.die(x.Pos(), "new result is not a pointer")
		}
		n := g.words(pt.Elem(), x.Pos())
		g.emit(opCONST, n, 0, 0, 0)
		g.emit(opALLOC, 0, 0, 0, 0)
		okl := g.label()
		g.jneImm(0, 0, okl)
		g.emit(opCONST, 6, 0, 0, 0)
		g.emit(opPANIC, 0, 0, 0, 0)
		g.mark(okl)
		s := g.alloc(1)
		g.store(0, s)
		return value{slot: s, typ: pt}
	case "panic":
		if len(x.Args) != 1 {
			g.die(x.Pos(), "panic takes one argument")
		}
		v := g.evalExpr(x.Args[0])
		t := g.c.typeOf(x.Args[0])
		tag := 1
		if g.isString(t) {
			tag = 2
		} else if !g.isInt(t) {
			g.die(x.Args[0].Pos(), "panic value must be an integer or string")
		}
		g.load(v.slot, 0)
		g.emit(opPANICSET, 0, tag, 0, 0)
		g.jmp(g.panicL)
		return value{}
	case "recover":
		if len(x.Args) != 0 {
			g.die(x.Pos(), "recover takes no arguments")
		}
		s := g.alloc(1)
		g.emit(opRECOVER, 0, 0, 0, 0)
		g.store(0, s)
		return value{slot: s, typ: g.c.typeOf(x)}
	default:
		g.die(x.Pos(), "builtin %s is not supported", name)
	}
	return value{}
}

func (g *gen) evalMake(x *ast.CallExpr) value {
	t := g.c.typeOf(x)
	if _, vw, ew, ok := g.mapInfo(t, x.Pos()); ok {
		return g.evalMakeMap(x, vw, ew)
	}
	_, ew, ok := g.sliceInfo(t, x.Pos())
	if !ok {
		g.die(x.Pos(), "make is only supported for slices")
	}
	if len(x.Args) < 2 || len(x.Args) > 3 {
		g.die(x.Pos(), "make([]T, len[, cap])")
	}
	ln := g.evalExpr(x.Args[1])
	cp := ln
	if len(x.Args) == 3 {
		cp = g.evalExpr(x.Args[2])
	}
	if ln.slot.size != 1 || cp.slot.size != 1 {
		g.die(x.Pos(), "make length/cap must be integers")
	}
	g.load(cp.slot, 0)
	if ew != 1 {
		g.emit(opCONST, ew, 0, 0, 1)
		g.emit(opMUL, 0, 1, 0, 0)
	}
	g.emit(opALLOC, 0, 0, 0, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 2, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	res := g.alloc(3)
	g.store(0, slot{base: res.base, size: 1})
	g.load(ln.slot, 0)
	g.store(0, slot{base: res.base + 1, size: 1})
	g.load(cp.slot, 0)
	g.store(0, slot{base: res.base + 2, size: 1})
	return value{slot: res, typ: t}
}

func (g *gen) jlt(a, b, l int) {
	at := g.emit(opJLT, a, b, 0, 0)
	g.fix(at, 2, l)
}

func (g *gen) mapAddr(i slot, ew int) slot {
	// entry address = ptr + 2 + i*ew
	g.load(i, 0)
	if ew != 1 {
		g.emit(opCONST, ew, 0, 0, 1)
		g.emit(opMUL, 0, 1, 0, 0)
	}
	g.emit(opADDI, 0, 2, 0, 0)
	g.load(g.mapPtrSlot, 1)
	g.emit(opADD, 1, 0, 0, 0)
	s := g.alloc(1)
	g.store(0, s)
	return s
}

func (g *gen) evalMapGet(x *ast.IndexExpr, wantOK bool) (value, slot) {
	kw, vw, ew, ok := g.mapInfo(g.c.typeOf(x.X), x.Pos())
	if !ok {
		g.die(x.Pos(), "map index needs a map value")
	}
	keyStr := g.mapKeyIsString(g.c.typeOf(x.X))
	m := g.evalExpr(x.X)
	k := g.evalExpr(x.Index)
	res := g.alloc(vw)
	g.zero(res)
	var found slot
	if wantOK {
		found = g.alloc(1)
		g.emit(opCONST, 0, 0, 0, 0)
		g.store(0, found)
	}
	ptrSlot := m.slot
	keySlot := k.slot
	g.mapPtrSlot = ptrSlot
	i := g.alloc(1)
	g.emit(opCONST, 0, 0, 0, 0)
	g.store(0, i)
	done := g.label()
	loop := g.label()
	next := g.label()
	g.load(ptrSlot, 0)
	g.jz(0, done)
	g.mark(loop)
	g.load(i, 2)
	g.load(ptrSlot, 0)
	g.emit(opADDI, 0, 1, 0, 1)
	g.emit(opLOADA, 0, 1, g.gsize(), 1) // cap
	g.jge(2, 1, done)
	entry := g.mapAddr(i, ew)
	g.load(entry, 4)
	g.emit(opLOADA, 0, 4, g.gsize(), 5) // used
	g.jz(5, next)
	g.emitKeyCompare(keySlot, kw, keyStr, next)
	g.emit(opADDI, 4, 1+kw, 0, 5)
	for j := 0; j < vw; j++ {
		g.emit(opMOV, 5, 0, 0, 1)
		if j != 0 {
			g.emit(opADDI, 1, j, 0, 1)
		}
		g.emit(opLOADA, 0, 1, g.gsize(), 2)
		g.store(2, slot{base: res.base + j, size: 1})
	}
	if wantOK {
		g.emit(opCONST, 1, 0, 0, 0)
		g.store(0, found)
	}
	g.jmp(done)
	g.mark(next)
	g.load(i, 0)
	g.emit(opADDI, 0, 1, 0, 0)
	g.store(0, i)
	g.jmp(loop)
	g.mark(done)
	return value{slot: res, typ: g.c.typeOf(x)}, found
}

func (g *gen) evalMapSet(x *ast.IndexExpr, v value) {
	kw, vw, ew, ok := g.mapInfo(g.c.typeOf(x.X), x.Pos())
	if !ok {
		g.die(x.Pos(), "map index needs a map value")
	}
	keyStr := g.mapKeyIsString(g.c.typeOf(x.X))
	m := g.evalExpr(x.X)
	k := g.evalExpr(x.Index)
	ptrSlot := m.slot
	keySlot := k.slot
	g.mapPtrSlot = ptrSlot
	i := g.alloc(1)
	firstFree := g.alloc(1)
	g.emit(opCONST, 0, 0, 0, 0)
	g.store(0, i)
	g.store(0, firstFree)
	loop := g.label()
	after := g.label()
	next := g.label()
	free := g.label()
	done := g.label()
	panicL := g.label()
	g.load(ptrSlot, 0)
	g.jz(0, panicL)
	g.mark(loop)
	g.load(i, 2)
	g.load(ptrSlot, 0)
	g.emit(opADDI, 0, 1, 0, 1)
	g.emit(opLOADA, 0, 1, g.gsize(), 1)
	g.jge(2, 1, after)
	entry := g.mapAddr(i, ew)
	g.load(entry, 4)
	g.emit(opLOADA, 0, 4, g.gsize(), 5)
	g.jz(5, free)
	g.emitKeyCompare(keySlot, kw, keyStr, next)
	// found: store value
	g.emit(opADDI, 4, 1+kw, 0, 5)
	for j := 0; j < vw; j++ {
		g.emit(opMOV, 5, 0, 0, 1)
		if j != 0 {
			g.emit(opADDI, 1, j, 0, 1)
		}
		g.load(slot{base: v.slot.base + j, size: 1}, 2)
		g.emit(opSTOREA, 0, 1, 2, g.gsize())
	}
	g.jmp(done)
	g.mark(free)
	g.load(firstFree, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.load(entry, 0)
	g.store(0, firstFree)
	g.mark(okl)
	g.mark(next)
	g.load(i, 0)
	g.emit(opADDI, 0, 1, 0, 0)
	g.store(0, i)
	g.jmp(loop)
	g.mark(after)
	g.load(firstFree, 4)
	g.jz(4, panicL)
	// insert at firstFree
	g.emit(opCONST, 1, 0, 0, 5)
	g.emit(opSTOREA, 0, 4, 5, g.gsize())
	for j := 0; j < kw; j++ {
		g.emit(opADDI, 4, 1+j, 0, 5)
		g.load(slot{base: keySlot.base + j, size: 1}, 6)
		g.emit(opSTOREA, 0, 5, 6, g.gsize())
	}
	g.emit(opADDI, 4, 1+kw, 0, 5)
	for j := 0; j < vw; j++ {
		g.emit(opMOV, 5, 0, 0, 1)
		if j != 0 {
			g.emit(opADDI, 1, j, 0, 1)
		}
		g.load(slot{base: v.slot.base + j, size: 1}, 2)
		g.emit(opSTOREA, 0, 1, 2, g.gsize())
	}
	g.load(ptrSlot, 0)
	g.emit(opLOADA, 0, 0, g.gsize(), 1)
	g.emit(opADDI, 1, 1, 0, 1)
	g.emit(opSTOREA, 0, 0, 1, g.gsize())
	g.jmp(done)
	g.mark(panicL)
	g.emit(opCONST, 7, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(done)
}

func (g *gen) evalCopy(x *ast.CallExpr) value {
	if len(x.Args) != 2 {
		g.die(x.Pos(), "copy takes two slices")
	}
	_, ew, ok := g.sliceInfo(g.c.typeOf(x.Args[0]), x.Pos())
	if !ok {
		g.die(x.Pos(), "copy destination must be a slice")
	}
	if _, ew2, ok := g.sliceInfo(g.c.typeOf(x.Args[1]), x.Pos()); !ok || ew2 != ew {
		g.die(x.Pos(), "copy operands must have the same element type")
	}
	d := g.evalExpr(x.Args[0])
	s := g.evalExpr(x.Args[1])
	g.load(slot{base: d.slot.base + 1, size: 1}, 0)
	g.load(slot{base: s.slot.base + 1, size: 1}, 1)
	dstSmall := g.label()
	have := g.label()
	g.jlt(0, 1, dstSmall)
	g.emit(opMOV, 1, 0, 0, 3)
	g.jmp(have)
	g.mark(dstSmall)
	g.emit(opMOV, 0, 0, 0, 3)
	g.mark(have)
	g.emit(opMOV, 3, 0, 0, 2)
	if ew != 1 {
		g.emit(opMULI, 2, ew, 0, 2)
	}
	g.load(d.slot, 0)
	g.load(s.slot, 1)
	g.emit(opMEMCPY, 0, 1, 2, 0)
	res := g.alloc(1)
	g.store(3, res)
	return value{slot: res, typ: types.Typ[types.Int]}
}

func (g *gen) evalMakeMap(x *ast.CallExpr, vw, ew int) value {
	const capn = 8
	words := 2 + capn*ew
	g.emit(opCONST, words, 0, 0, 0)
	g.emit(opALLOC, 0, 0, 0, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 8, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	s := g.alloc(1)
	g.store(0, s)
	g.load(s, 0)
	g.emit(opADDI, 0, 1, 0, 1)
	g.emit(opCONST, capn, 0, 0, 2)
	g.emit(opSTOREA, 0, 1, 2, g.gsize())
	return value{slot: s, typ: g.c.typeOf(x)}
}

func (g *gen) evalMapLit(x *ast.CompositeLit, kw, vw, ew int) value {
	n := len(x.Elts)
	capn := 8
	if n*2 > capn {
		capn = n * 2
	}
	words := 2 + capn*ew
	g.emit(opCONST, words, 0, 0, 0)
	g.emit(opALLOC, 0, 0, 0, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 8, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	ptr := g.alloc(1)
	g.store(0, ptr)
	for i, e := range x.Elts {
		kv := e.(*ast.KeyValueExpr)
		kvKey := g.evalExpr(kv.Key)
		kvVal := g.evalExpr(kv.Value)
		kvVal = g.convertFor(g.c.typeOf(x).Underlying().(*types.Map).Elem(), kvVal, kv.Value.Pos())
		g.load(ptr, 0)
		off := 2 + i*ew
		if off != 0 {
			g.emit(opADDI, 0, off, 0, 0)
		}
		entry := g.alloc(1)
		g.store(0, entry)
		g.emit(opCONST, 1, 0, 0, 1)
		g.emit(opSTOREA, 0, 0, 1, g.gsize())
		g.load(entry, 0)
		for j := 0; j < kw; j++ {
			g.emit(opADDI, 0, 1+j, 0, 1)
			g.load(slot{base: kvKey.slot.base + j, size: 1}, 2)
			g.emit(opSTOREA, 0, 1, 2, g.gsize())
			g.load(entry, 0)
		}
		g.emit(opADDI, 0, 1+kw, 0, 1)
		for j := 0; j < vw; j++ {
			g.emit(opADDI, 1, j, 0, 2)
			g.load(slot{base: kvVal.slot.base + j, size: 1}, 3)
			g.emit(opSTOREA, 0, 2, 3, g.gsize())
		}
	}
	g.load(ptr, 0)
	g.emit(opCONST, n, 0, 0, 1)
	g.emit(opSTOREA, 0, 0, 1, g.gsize())
	g.load(ptr, 0)
	g.emit(opADDI, 0, 1, 0, 0)
	g.emit(opCONST, capn, 0, 0, 1)
	g.emit(opSTOREA, 0, 0, 1, g.gsize())
	return value{slot: ptr, typ: g.c.typeOf(x)}
}

func (g *gen) evalMapDelete(x *ast.CallExpr) value {
	if len(x.Args) != 2 {
		g.die(x.Pos(), "delete takes a map and a key")
	}
	kw, _, ew, ok := g.mapInfo(g.c.typeOf(x.Args[0]), x.Pos())
	if !ok {
		g.die(x.Pos(), "delete needs a map value")
	}
	keyStr := g.mapKeyIsString(g.c.typeOf(x.Args[0]))
	m := g.evalExpr(x.Args[0])
	k := g.evalExpr(x.Args[1])
	ptrSlot := m.slot
	keySlot := k.slot
	g.mapPtrSlot = ptrSlot
	i := g.alloc(1)
	g.emit(opCONST, 0, 0, 0, 0)
	g.store(0, i)
	done := g.label()
	loop := g.label()
	next := g.label()
	g.load(ptrSlot, 0)
	g.jz(0, done)
	g.mark(loop)
	g.load(i, 2)
	g.load(ptrSlot, 0)
	g.emit(opADDI, 0, 1, 0, 1)
	g.emit(opLOADA, 0, 1, g.gsize(), 1)
	g.jge(2, 1, done)
	entry := g.mapAddr(i, ew)
	g.load(entry, 4)
	g.emit(opLOADA, 0, 4, g.gsize(), 5)
	g.jz(5, next)
	g.emitKeyCompare(keySlot, kw, keyStr, next)
	g.emit(opCONST, 0, 0, 0, 5)
	g.emit(opSTOREA, 0, 4, 5, g.gsize())
	g.load(ptrSlot, 0)
	g.emit(opLOADA, 0, 0, g.gsize(), 1)
	g.emit(opADDI, 1, -1, 0, 1)
	g.emit(opSTOREA, 0, 0, 1, g.gsize())
	g.jmp(done)
	g.mark(next)
	g.load(i, 0)
	g.emit(opADDI, 0, 1, 0, 0)
	g.store(0, i)
	g.jmp(loop)
	g.mark(done)
	return value{}
}

func (g *gen) appendOne(s slot, e value, ew int) slot {
	res := g.alloc(3)
	inPlace := g.label()
	done := g.label()

	g.load(s, 0)                               // ptr
	g.load(slot{base: s.base + 1, size: 1}, 1) // len
	g.load(slot{base: s.base + 2, size: 1}, 2) // cap
	g.jlt(1, 2, inPlace)

	// grow: newcap = max(4, cap*2) elements
	g.emit(opMULI, 2, 2, 0, 6)
	g.emit(opCONST, 4, 0, 0, 3)
	growOK := g.label()
	g.jge(6, 3, growOK)
	g.emit(opMOV, 3, 0, 0, 6)
	g.mark(growOK)
	// allocate newcap*ew words
	g.emit(opMULI, 6, ew, 0, 7)
	g.emit(opALLOC, 7, 0, 0, 3)
	okl := g.label()
	g.jneImm(3, 0, okl)
	g.emit(opCONST, 3, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	// copy len*ew words
	g.emit(opMULI, 1, ew, 0, 8)
	g.emit(opMEMCPY, 3, 0, 8, 0)
	g.emit(opADD, 3, 8, 0, 4) // new ptr + len*ew
	for j := 0; j < ew; j++ {
		g.load(slot{base: e.slot.base + j, size: 1}, 5)
		g.emit(opSTOREA, 0, 4, 5, g.gsize())
		if j != ew-1 {
			g.emit(opADDI, 4, 1, 0, 4)
		}
	}
	g.emit(opADDI, 1, 1, 0, 5) // new length
	g.store(3, slot{base: res.base, size: 1})
	g.store(5, slot{base: res.base + 1, size: 1})
	g.store(6, slot{base: res.base + 2, size: 1})
	g.jmp(done)

	g.mark(inPlace)
	g.emit(opMULI, 1, ew, 0, 3)
	g.emit(opADD, 0, 3, 0, 4)
	for j := 0; j < ew; j++ {
		g.load(slot{base: e.slot.base + j, size: 1}, 5)
		g.emit(opSTOREA, 0, 4, 5, g.gsize())
		if j != ew-1 {
			g.emit(opADDI, 4, 1, 0, 4)
		}
	}
	g.emit(opADDI, 1, 1, 0, 5)
	g.store(0, slot{base: res.base, size: 1})
	g.store(5, slot{base: res.base + 1, size: 1})
	g.store(2, slot{base: res.base + 2, size: 1})
	g.mark(done)
	return res
}

func (g *gen) appendSpread(x *ast.CallExpr, dest slot, ew int, elem types.Type) value {
	srcT := g.c.typeOf(x.Args[1])
	selem, sew, ok := g.sliceInfo(srcT, x.Pos())
	if !ok || sew != ew || !types.AssignableTo(selem, elem) {
		g.die(x.Args[1].Pos(), "append ... needs a slice with the same element type")
	}
	src := g.evalExpr(x.Args[1])
	res := g.alloc(3)
	inPlace := g.label()
	growLoop := g.label()
	capOK := g.label()
	done := g.label()

	g.load(dest, 0)                                   // r0 = ptr
	g.load(slot{base: dest.base + 1, size: 1}, 1)     // r1 = len
	g.load(slot{base: dest.base + 2, size: 1}, 2)     // r2 = cap
	g.load(slot{base: src.slot.base + 1, size: 1}, 3) // r3 = src len
	g.load(src.slot, 4)                               // r4 = src ptr
	g.emit(opADD, 1, 3, 0, 5)                         // r5 = need
	g.jge(2, 5, inPlace)

	g.emit(opMOV, 2, 0, 0, 6)
	g.emit(opCONST, 4, 0, 0, 7)
	haveMin := g.label()
	g.jge(6, 7, haveMin)
	g.emit(opMOV, 7, 0, 0, 6)
	g.mark(haveMin)
	g.mark(growLoop)
	g.jge(6, 5, capOK)
	g.emit(opMULI, 6, 2, 0, 6)
	g.jmp(growLoop)
	g.mark(capOK)
	g.emit(opMULI, 6, ew, 0, 7)
	g.emit(opALLOC, 7, 0, 0, 7)
	okl := g.label()
	g.jneImm(7, 0, okl)
	g.emit(opCONST, 3, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.emit(opMULI, 1, ew, 0, 8)
	g.emit(opMEMCPY, 7, 0, 8, 0)
	g.emit(opADD, 7, 8, 0, 8)
	g.emit(opMULI, 3, ew, 0, 9)
	g.emit(opMEMCPY, 8, 4, 9, 0)
	g.store(7, slot{base: res.base, size: 1})
	g.store(5, slot{base: res.base + 1, size: 1})
	g.store(6, slot{base: res.base + 2, size: 1})
	g.jmp(done)

	g.mark(inPlace)
	g.emit(opMULI, 1, ew, 0, 8)
	g.emit(opADD, 0, 8, 0, 8)
	g.emit(opMULI, 3, ew, 0, 9)
	g.emit(opMEMCPY, 8, 4, 9, 0)
	g.store(0, slot{base: res.base, size: 1})
	g.store(5, slot{base: res.base + 1, size: 1})
	g.store(2, slot{base: res.base + 2, size: 1})
	g.mark(done)
	return value{slot: res, typ: g.c.typeOf(x)}
}

func (g *gen) evalAppend(x *ast.CallExpr) value {
	if len(x.Args) < 1 {
		g.die(x.Pos(), "append needs a slice")
	}
	elem, ew, ok := g.sliceInfo(g.c.typeOf(x.Args[0]), x.Pos())
	if !ok {
		g.die(x.Pos(), "append's first argument must be a slice")
	}
	sVal := g.evalExpr(x.Args[0])
	if len(x.Args) == 1 {
		return sVal
	}
	if x.Ellipsis.IsValid() {
		if len(x.Args) != 2 {
			g.die(x.Pos(), "append ... takes one source slice")
		}
		return g.appendSpread(x, sVal.slot, ew, elem)
	}
	s := sVal.slot
	for _, arg := range x.Args[1:] {
		if !types.AssignableTo(g.c.typeOf(arg), elem) {
			g.die(arg.Pos(), "append element type mismatch")
		}
		e := g.evalExpr(arg)
		e = g.convertFor(elem, e, arg.Pos())
		if e.slot.size != ew {
			g.die(arg.Pos(), "append element size mismatch")
		}
		s = g.appendOne(s, e, ew)
	}
	return value{slot: s, typ: g.c.typeOf(x)}
}

// ifaceMap matches dst's methods against src.  It returns the source method
// index for each destination method.  ok is false when src does not expose a
// method with the same name and signature.
func (g *gen) ifaceMap(src, dst types.Type, pos token.Pos) ([]int, bool) {
	srcM := ifaceMethods(src)
	dstM := ifaceMethods(dst)
	byName := make(map[string]*types.Func, len(srcM))
	for _, m := range srcM {
		byName[m.Name()] = m
	}
	idx := make([]int, 0, len(dstM))
	for _, d := range dstM {
		s, ok := byName[d.Name()]
		if !ok {
			return nil, false
		}
		ds := d.Type().(*types.Signature)
		ss := s.Type().(*types.Signature)
		if !types.Identical(ds.Params(), ss.Params()) ||
			!types.Identical(ds.Results(), ss.Results()) {
			return nil, false
		}
		for i, m := range srcM {
			if m == s {
				idx = append(idx, i)
				break
			}
		}
	}
	return idx, true
}

// emitIfaceRetype builds a descriptor for dst from an existing interface value
// whose methods are a superset of dst's.
func (g *gen) emitIfaceRetype(iv value, dst types.Type, idx []int, out slot) {
	desc := g.alloc(1)
	data := g.alloc(1)
	newDesc := g.alloc(1)
	g.load(slot{base: iv.slot.base, size: 1}, 0)
	g.store(0, desc)
	g.load(slot{base: iv.slot.base + 1, size: 1}, 0)
	g.store(0, data)

	g.emit(opCONST, len(idx)+1, 0, 0, 0)
	g.emit(opALLOC, 0, 0, 0, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 3, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.store(0, newDesc)

	g.load(desc, 1)
	g.emit(opLOADA, 0, 1, g.gsize(), 2)
	g.load(newDesc, 1)
	g.emit(opSTOREA, 0, 1, 2, g.gsize())
	for k, si := range idx {
		g.load(desc, 1)
		g.emit(opLOADA, si+1, 1, g.gsize(), 2)
		g.load(newDesc, 1)
		g.emit(opADDI, 1, k+1, 0, 1)
		g.emit(opSTOREA, 0, 1, 2, g.gsize())
	}
	g.load(newDesc, 0)
	g.store(0, slot{base: out.base, size: 1})
	g.load(data, 0)
	g.store(0, slot{base: out.base + 1, size: 1})
}

func (g *gen) evalTypeAssert(x *ast.TypeAssertExpr, commaOK bool) value {
	src := g.c.typeOf(x.X)
	if !g.isIfaceValue(src) {
		if g.c.isErrorType(src) {
			g.die(x.Pos(), "type assertions on error are not supported")
		}
		g.die(x.Pos(), "type assertion needs an interface value")
	}
	if x.Type == nil {
		g.die(x.Pos(), "type switches are not supported yet")
	}
	dst := g.c.info.TypeOf(x.Type)
	if dst == nil {
		g.die(x.Pos(), "internal: no assertion type")
	}
	if _, ok := dst.Underlying().(*types.Interface); ok {
		if g.c.isErrorType(dst) {
			g.die(x.Pos(), "assertion to error is not supported")
		}
		dstMethods := ifaceMethods(dst)
		idx := []int(nil)
		if len(dstMethods) > 0 {
			var ok bool
			idx, ok = g.ifaceMap(src, dst, x.Pos())
			if !ok {
				g.die(x.Pos(), "assertion needs methods not exposed by %s", src)
			}
		}
		iv := g.evalExpr(x.X)
		res := g.alloc(2)
		okv := g.alloc(1)
		miss := g.label()
		done := g.label()
		g.load(slot{base: iv.slot.base, size: 1}, 0)
		g.jz(0, miss)
		if len(dstMethods) == 0 {
			g.load(slot{base: iv.slot.base, size: 1}, 0)
			g.store(0, slot{base: res.base, size: 1})
			g.load(slot{base: iv.slot.base + 1, size: 1}, 0)
			g.store(0, slot{base: res.base + 1, size: 1})
		} else {
			g.emitIfaceRetype(iv, dst, idx, res)
		}
		g.emit(opCONST, 1, 0, 0, 0)
		g.store(0, okv)
		g.jmp(done)
		g.mark(miss)
		g.emit(opCONST, 0, 0, 0, 0)
		g.store(0, okv)
		g.store(0, slot{base: res.base, size: 1})
		g.store(0, slot{base: res.base + 1, size: 1})
		if !commaOK {
			g.emit(opCONST, 10, 0, 0, 0)
			g.emit(opPANIC, 0, 0, 0, 0)
		}
		g.mark(done)
		if commaOK {
			return value{multi: []value{
				{slot: res, typ: dst},
				{slot: okv, typ: types.Typ[types.Bool]},
			}}
		}
		return value{slot: res, typ: dst}
	}

	iv := g.evalExpr(x.X)
	n := g.words(dst, x.Pos())
	res := g.alloc(n)
	okv := g.alloc(1)
	desc := g.alloc(1)
	data := g.alloc(1)
	g.load(slot{base: iv.slot.base, size: 1}, 0)
	g.store(0, desc)
	g.load(slot{base: iv.slot.base + 1, size: 1}, 0)
	g.store(0, data)

	miss := g.label()
	hit := g.label()
	done := g.label()
	g.load(desc, 0)
	g.jz(0, miss)
	g.load(desc, 1)
	g.emit(opLOADA, 0, 1, g.gsize(), 0)
	g.emit(opCONST, g.c.typeID(dst), 0, 0, 1)
	at := g.emit(opJEQ, 0, 1, 0, 0)
	g.fix(at, 2, hit)
	g.jmp(miss)
	g.mark(miss)
	g.emit(opCONST, 0, 0, 0, 0)
	g.store(0, okv)
	g.zero(res)
	if !commaOK {
		g.emit(opCONST, 10, 0, 0, 0)
		g.emit(opPANIC, 0, 0, 0, 0)
	}
	g.jmp(done)
	g.mark(hit)
	for j := 0; j < n; j++ {
		g.load(data, 0)
		if j != 0 {
			g.emit(opADDI, 0, j, 0, 0)
		}
		g.emit(opLOADA, 0, 0, g.gsize(), 1)
		g.store(1, slot{base: res.base + j, size: 1})
	}
	g.emit(opCONST, 1, 0, 0, 0)
	g.store(0, okv)
	g.mark(done)
	if commaOK {
		return value{multi: []value{
			{slot: res, typ: dst},
			{slot: okv, typ: types.Typ[types.Bool]},
		}}
	}
	return value{slot: res, typ: dst}
}

func (g *gen) evalSelector(x *ast.SelectorExpr) value {
	sel := g.c.info.Selections[x]
	if sel != nil && sel.Kind() == types.MethodVal {
		return g.evalMethodValue(x, sel)
	}
	if sel == nil || sel.Kind() != types.FieldVal {
		if sel != nil && sel.Kind() == types.MethodExpr {
			g.die(x.Pos(), "method expressions are not supported")
		}
		g.die(x.Pos(), "only struct field selectors are values")
	}
	bt := g.c.typeOf(x.X)
	off, ft, ok := g.selectionPath(bt, sel.Index(), x.Pos())
	if !ok {
		g.die(x.Pos(), "selector base is not a struct")
	}
	n := g.words(ft, x.Pos())
	if a, ok := g.baseAddr(x.X); ok {
		dst := g.alloc(n)
		for j := 0; j < n; j++ {
			g.load(a, 0)
			if off+j != 0 {
				g.emit(opADDI, 0, off+j, 0, 0)
			}
			g.emit(opLOADA, 0, 0, g.gsize(), 1)
			g.store(1, slot{base: dst.base + j, size: 1})
		}
		return value{slot: dst, typ: ft}
	}
	base := g.evalExpr(x.X)
	if off+n > base.slot.size {
		g.die(x.Pos(), "internal: field offset out of range")
	}
	return value{slot: slot{base: base.slot.base + off, size: n}, typ: ft}
}

// evalMethodValue turns x.M into a two-word closure whose environment holds
// the bound receiver.  A generated adapter takes the method's ordinary
// parameters plus the hidden environment word, reloads the receiver, and
// tail-calls the real method.
func (g *gen) evalMethodValue(x *ast.SelectorExpr, sel *types.Selection) value {
	fn, ok := sel.Obj().(*types.Func)
	if !ok {
		g.die(x.Pos(), "bad method selector")
	}
	sig := fn.Type().(*types.Signature)
	r := sig.Recv()
	if r == nil {
		g.die(x.Pos(), "method value without a receiver")
	}
	if _, ok := r.Type().Underlying().(*types.Interface); ok {
		if g.c.isErrorType(r.Type()) {
			g.die(x.Pos(), "error method values are not supported")
		}
		iv := g.evalExpr(x.X)
		iface := g.c.typeOf(x.X)
		methods := ifaceMethods(iface)
		mi := -1
		for i, m := range methods {
			if m.Name() == fn.Name() {
				mi = i
				break
			}
		}
		if mi < 0 {
			g.die(x.Pos(), "internal: interface method %s not found", fn.Name())
		}
		box := g.alloc(1)
		g.emit(opCONST, 2, 0, 0, 0)
		g.emit(opALLOC, 0, 0, 0, 0)
		okl := g.label()
		g.jneImm(0, 0, okl)
		g.emit(opCONST, 3, 0, 0, 0)
		g.emit(opPANIC, 0, 0, 0, 0)
		g.mark(okl)
		g.store(0, box)
		g.load(slot{base: iv.slot.base, size: 1}, 2)
		g.load(box, 1)
		g.emit(opSTOREA, 0, 1, 2, g.gsize())
		g.load(slot{base: iv.slot.base + 1, size: 1}, 2)
		g.load(box, 1)
		g.emit(opADDI, 1, 1, 0, 1)
		g.emit(opSTOREA, 0, 1, 2, g.gsize())
		wid := g.c.ifaceWrapperID(fn, iface, mi)
		fv := g.alloc(2)
		g.emit(opCONST, wid+1, 0, 0, 0)
		g.store(0, slot{base: fv.base, size: 1})
		g.load(box, 0)
		g.store(0, slot{base: fv.base + 1, size: 1})
		return value{slot: fv, typ: g.c.typeOf(x)}
	}
	rv, ok := g.methodReceiver(x.X, sel, r)
	if !ok {
		g.die(x.X.Pos(), "method receiver is not addressable")
	}
	n := rv.slot.size
	if n < 1 {
		n = 1
	}
	env := g.alloc(1)
	g.emit(opCONST, n, 0, 0, 0)
	g.emit(opALLOC, 0, 0, 0, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 3, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.store(0, env)
	for j := 0; j < n; j++ {
		g.load(slot{base: rv.slot.base + j, size: 1}, 2)
		g.load(env, 1)
		if j != 0 {
			g.emit(opADDI, 1, j, 0, 1)
		}
		g.emit(opSTOREA, 0, 1, 2, g.gsize())
	}
	wid := g.c.methodWrapperID(fn, false)
	fv := g.alloc(2)
	g.emit(opCONST, wid+1, 0, 0, 0)
	g.store(0, slot{base: fv.base, size: 1})
	g.load(env, 0)
	g.store(0, slot{base: fv.base + 1, size: 1})
	return value{slot: fv, typ: g.c.typeOf(x)}
}

func (g *gen) evalComposite(x *ast.CompositeLit) value {
	t := g.c.typeOf(x)
	if kw, vw, ew, ok := g.mapInfo(t, x.Pos()); ok {
		return g.evalMapLit(x, kw, vw, ew)
	}
	if arr, ok := t.Underlying().(*types.Array); ok {
		return g.evalArrayLit(x, arr)
	}
	if st := g.structOf(t); st != nil {
		return g.evalStructLit(x, st)
	}
	return g.evalSliceLit(x)
}

func (g *gen) evalArrayLit(x *ast.CompositeLit, arr *types.Array) value {
	n := int(arr.Len())
	ew := g.words(arr.Elem(), x.Pos())
	res := g.alloc(n * ew)
	g.zero(res)
	next := 0
	for _, e := range x.Elts {
		idx := next
		val := e
		if kv, ok := e.(*ast.KeyValueExpr); ok {
			tv := g.c.info.Types[kv.Key]
			if tv.Value == nil {
				g.die(kv.Key.Pos(), "array literal index must be constant")
			}
			i, ok := constant.Int64Val(tv.Value)
			if !ok {
				g.die(kv.Key.Pos(), "bad array literal index")
			}
			idx = int(i)
			val = kv.Value
		}
		if idx < 0 || idx >= n {
			g.die(val.Pos(), "array literal index out of range")
		}
		v := g.evalExpr(val)
		v = g.convertFor(arr.Elem(), v, val.Pos())
		g.copyVal(slot{base: res.base + idx*ew, size: ew}, v)
		next = idx + 1
	}
	return value{slot: res, typ: g.c.typeOf(x)}
}

func (g *gen) evalStructLit(x *ast.CompositeLit, st *types.Struct) value {
	lay := g.structLayout(st)
	res := g.alloc(lay.size)
	g.zero(res)
	if len(x.Elts) == 0 {
		return value{slot: res, typ: g.c.typeOf(x)}
	}
	if _, keyed := x.Elts[0].(*ast.KeyValueExpr); keyed {
		for _, e := range x.Elts {
			kv := e.(*ast.KeyValueExpr)
			id, ok := kv.Key.(*ast.Ident)
			if !ok {
				g.die(kv.Pos(), "struct literal field must be an identifier")
			}
			f, ok := g.c.info.Uses[id].(*types.Var)
			if !ok {
				g.die(kv.Pos(), "unknown struct field")
			}
			fs, ok := lay.fields[f]
			if !ok {
				g.die(kv.Pos(), "field %s is not in this struct", id.Name)
			}
			v := g.evalExpr(kv.Value)
			v = g.convertFor(f.Type(), v, kv.Value.Pos())
			g.copyVal(slot{base: res.base + fs.off, size: fs.size}, v)
		}
		return value{slot: res, typ: g.c.typeOf(x)}
	}
	if len(x.Elts) != len(lay.order) {
		g.die(x.Pos(), "struct literal has %d values, want %d", len(x.Elts), len(lay.order))
	}
	for i, e := range x.Elts {
		fs := lay.fields[lay.order[i]]
		v := g.evalExpr(e)
		v = g.convertFor(lay.order[i].Type(), v, e.Pos())
		g.copyVal(slot{base: res.base + fs.off, size: fs.size}, v)
	}
	return value{slot: res, typ: g.c.typeOf(x)}
}

func (g *gen) evalSliceLit(x *ast.CompositeLit) value {
	t := g.c.typeOf(x)
	_, ew, ok := g.sliceInfo(t, x.Pos())
	if !ok {
		g.die(x.Pos(), "only slice literals are supported")
	}
	elem := t.Underlying().(*types.Slice).Elem()
	n := len(x.Elts)
	g.emit(opCONST, n, 0, 0, 0)
	if ew != 1 {
		g.emit(opCONST, ew, 0, 0, 1)
		g.emit(opMUL, 0, 1, 0, 0)
	}
	g.emit(opALLOC, 0, 0, 0, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 5, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	res := g.alloc(3)
	g.store(0, slot{base: res.base, size: 1})
	g.emit(opCONST, n, 0, 0, 1)
	g.store(1, slot{base: res.base + 1, size: 1})
	g.store(1, slot{base: res.base + 2, size: 1})
	for i, elt := range x.Elts {
		v := g.evalExpr(elt)
		v = g.convertFor(elem, v, elt.Pos())
		for j := 0; j < ew; j++ {
			g.load(slot{base: res.base, size: 1}, 0)
			off := i*ew + j
			if off != 0 {
				g.emit(opADDI, 0, off, 0, 0)
			}
			g.load(slot{base: v.slot.base + j, size: 1}, 2)
			g.emit(opSTOREA, 0, 0, 2, g.gsize())
		}
	}
	return value{slot: res, typ: t}
}

func (g *gen) makeVariadicSlice(st types.Type, args []ast.Expr) value {
	s, ok := st.Underlying().(*types.Slice)
	if !ok {
		g.die(token.NoPos, "internal: variadic parameter is not a slice")
	}
	elem := s.Elem()
	ew := g.words(elem, token.NoPos)
	n := len(args)
	header := g.alloc(3)
	if n == 0 {
		g.emit(opCONST, 0, 0, 0, 0)
		g.store(0, slot{base: header.base, size: 1})
		g.store(0, slot{base: header.base + 1, size: 1})
		g.store(0, slot{base: header.base + 2, size: 1})
		return value{slot: header, typ: st}
	}
	data := g.alloc(1)
	g.emit(opCONST, n*ew, 0, 0, 0)
	g.emit(opALLOC, 0, 0, 0, 0)
	okl := g.label()
	g.jneImm(0, 0, okl)
	g.emit(opCONST, 3, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.store(0, data)
	for i, a := range args {
		v := g.evalExpr(a)
		v = g.convertFor(elem, v, a.Pos())
		if v.slot.size != ew {
			g.die(a.Pos(), "variadic argument size mismatch")
		}
		for j := 0; j < ew; j++ {
			g.load(data, 1)
			if i*ew+j != 0 {
				g.emit(opADDI, 1, i*ew+j, 0, 1)
			}
			g.load(slot{base: v.slot.base + j, size: 1}, 2)
			g.emit(opSTOREA, 0, 1, 2, g.gsize())
		}
	}
	g.load(data, 0)
	g.store(0, slot{base: header.base, size: 1})
	g.emit(opCONST, n, 0, 0, 0)
	g.store(0, slot{base: header.base + 1, size: 1})
	g.store(0, slot{base: header.base + 2, size: 1})
	return value{slot: header, typ: st}
}

// callArgs evaluates a call's explicit arguments, packing the tail into a
// slice when the function is variadic.
func (g *gen) callArgs(x *ast.CallExpr, sig *types.Signature) []value {
	if !sig.Variadic() {
		vals := make([]value, 0, len(x.Args))
		for _, a := range x.Args {
			vals = append(vals, g.evalExpr(a))
		}
		return vals
	}
	np := sig.Params().Len()
	fixed := np - 1
	vals := make([]value, 0, np)
	for i := 0; i < fixed; i++ {
		vals = append(vals, g.evalExpr(x.Args[i]))
	}
	group := x.Args[fixed:]
	if x.Ellipsis.IsValid() {
		vals = append(vals, g.evalExpr(group[0]))
		return vals
	}
	vals = append(vals, g.makeVariadicSlice(sig.Params().At(np-1).Type(), group))
	return vals
}

func (g *gen) evalUserCall(x *ast.CallExpr, fn *types.Func) value {
	sig := fn.Type().(*types.Signature)
	return g.callWords(x, fn, g.callArgs(x, sig))
}

func (g *gen) callWords(x *ast.CallExpr, fn *types.Func, vals []value) value {
	id, ok := g.c.fid[fn]
	if !ok {
		g.die(x.Pos(), "unknown function %s", fn.Name())
	}
	sig := fn.Type().(*types.Signature)
	var targets []types.Type
	if recv := sig.Recv(); recv != nil {
		targets = append(targets, recv.Type())
	}
	for i := 0; i < sig.Params().Len(); i++ {
		targets = append(targets, sig.Params().At(i).Type())
	}
	for i, v := range vals {
		if i < len(targets) {
			vals[i] = g.convertFor(targets[i], v, x.Pos())
		}
	}
	resWords := 0
	for i := 0; i < sig.Results().Len(); i++ {
		resWords += g.words(sig.Results().At(i).Type(), x.Pos())
	}
	argWords := 0
	for _, v := range vals {
		argWords += v.slot.size
	}
	if argWords > 15 || (resWords > 1 && argWords > 14) {
		g.die(x.Pos(), "call needs more than 15 argument words")
	}
	var ptrSlot slot
	if resWords > 1 {
		g.emit(opCONST, resWords, 0, 0, 0)
		g.emit(opALLOC, 0, 0, 0, 0)
		okl := g.label()
		g.jneImm(0, 0, okl)
		g.emit(opCONST, 4, 0, 0, 0)
		g.emit(opPANIC, 0, 0, 0, 0)
		g.mark(okl)
		ptrSlot = g.alloc(1)
		g.store(0, ptrSlot)
	}
	w := 0
	for _, v := range vals {
		for j := 0; j < v.slot.size; j++ {
			g.load(slot{base: v.slot.base + j, size: 1}, w)
			g.emit(opARG, w, w, 0, 0)
			w++
		}
	}
	if resWords > 1 {
		g.load(ptrSlot, w)
		g.emit(opARG, w, w, 0, 0)
		w++
	}
	g.emit(opCONST, 0, 0, 0, w)
	g.emit(opARG, w, w, 0, 0)
	w++
	g.emit(opCALL, id, 0, w, 0)
	g.jmpIfPanic()
	if resWords == 0 {
		return value{}
	}
	if resWords == 1 {
		if g.words(sig.Results().At(0).Type(), x.Pos()) != 1 {
			g.die(x.Pos(), "internal: one-word result has the wrong size")
		}
		s := g.alloc(1)
		g.store(0, s)
		return value{slot: s, typ: sig.Results().At(0).Type()}
	}
	if sig.Results().Len() == 1 {
		t := sig.Results().At(0).Type()
		n := g.words(t, x.Pos())
		s := g.alloc(n)
		for j := 0; j < n; j++ {
			g.load(ptrSlot, 0)
			g.emit(opADDI, 0, j, 0, 1)
			g.emit(opLOADA, 0, 1, g.gsize(), 2)
			g.store(2, slot{base: s.base + j, size: 1})
		}
		return value{slot: s, typ: t}
	}
	var out []value
	off := 0
	for i := 0; i < sig.Results().Len(); i++ {
		t := sig.Results().At(i).Type()
		n := g.words(t, x.Pos())
		s := g.alloc(n)
		for j := 0; j < n; j++ {
			g.load(ptrSlot, 0)
			g.emit(opADDI, 0, off+j, 0, 1)
			g.emit(opLOADA, 0, 1, g.gsize(), 2)
			g.store(2, slot{base: s.base + j, size: 1})
		}
		out = append(out, value{slot: s, typ: t})
		off += n
	}
	return value{multi: out}
}

func (g *gen) evalIfaceCall(x *ast.CallExpr, sel *ast.SelectorExpr, fn *types.Func, sig *types.Signature) value {
	iv := g.evalExpr(sel.X)
	iface := g.c.typeOf(sel.X)
	methods := ifaceMethods(iface)
	mi := -1
	for i, m := range methods {
		if m.Name() == fn.Name() {
			mi = i
			break
		}
	}
	if mi < 0 {
		g.die(x.Pos(), "internal: interface method %s not found", fn.Name())
	}
	desc := g.alloc(1)
	data := g.alloc(1)
	g.load(slot{base: iv.slot.base, size: 1}, 0)
	g.store(0, desc)
	g.load(slot{base: iv.slot.base + 1, size: 1}, 0)
	g.store(0, data)

	callee := g.alloc(2)
	nilL := g.label()
	okL := g.label()
	g.load(desc, 0)
	g.jz(0, nilL)
	g.load(desc, 1)
	g.emit(opLOADA, mi+1, 1, g.gsize(), 2)
	g.store(2, slot{base: callee.base, size: 1})
	g.jmp(okL)
	g.mark(nilL)
	g.emit(opCONST, 9, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okL)
	g.load(data, 0)
	g.store(0, slot{base: callee.base + 1, size: 1})

	vals := g.callArgs(x, sig)
	for i, v := range vals {
		if i < sig.Params().Len() {
			vals[i] = g.convertFor(sig.Params().At(i).Type(), v, x.Pos())
		}
	}
	return g.callIndirect(x, sig, callee, vals)
}

func (g *gen) evalIndirectCall(x *ast.CallExpr, sig *types.Signature) value {
	callee := g.evalExpr(x.Fun)
	if callee.slot.size != 2 {
		g.die(x.Fun.Pos(), "function value must be two words")
	}
	vals := g.callArgs(x, sig)
	for i, v := range vals {
		if i < sig.Params().Len() {
			vals[i] = g.convertFor(sig.Params().At(i).Type(), v, x.Pos())
		}
	}
	return g.callIndirect(x, sig, callee.slot, vals)
}

func (g *gen) callIndirect(x *ast.CallExpr, sig *types.Signature, callee slot, vals []value) value {
	resWords := 0
	for i := 0; i < sig.Results().Len(); i++ {
		resWords += g.words(sig.Results().At(i).Type(), x.Pos())
	}
	argWords := 0
	for _, v := range vals {
		argWords += v.slot.size
	}
	if argWords > 15 || (resWords > 1 && argWords > 14) {
		g.die(x.Pos(), "indirect call needs more than 15 argument words")
	}
	var ptrSlot slot
	if resWords > 1 {
		g.emit(opCONST, resWords, 0, 0, 0)
		g.emit(opALLOC, 0, 0, 0, 0)
		okl := g.label()
		g.jneImm(0, 0, okl)
		g.emit(opCONST, 4, 0, 0, 0)
		g.emit(opPANIC, 0, 0, 0, 0)
		g.mark(okl)
		ptrSlot = g.alloc(1)
		g.store(0, ptrSlot)
	}
	w := 0
	for _, v := range vals {
		for j := 0; j < v.slot.size; j++ {
			g.load(slot{base: v.slot.base + j, size: 1}, w)
			g.emit(opARG, w, w, 0, 0)
			w++
		}
	}
	if resWords > 1 {
		g.load(ptrSlot, w)
		g.emit(opARG, w, w, 0, 0)
		w++
	}
	g.load(slot{base: callee.base + 1, size: 1}, w)
	g.emit(opARG, w, w, 0, 0)
	w++
	g.load(slot{base: callee.base, size: 1}, 15)
	okl := g.label()
	g.jneImm(15, 0, okl)
	g.emit(opCONST, 9, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(okl)
	g.emit(opCALLR, 15, 0, w, 0)
	g.jmpIfPanic()
	if resWords == 0 {
		return value{}
	}
	if resWords == 1 {
		if g.words(sig.Results().At(0).Type(), x.Pos()) != 1 {
			g.die(x.Pos(), "internal: one-word result has the wrong size")
		}
		s := g.alloc(1)
		g.store(0, s)
		return value{slot: s, typ: sig.Results().At(0).Type()}
	}
	if sig.Results().Len() == 1 {
		t := sig.Results().At(0).Type()
		n := g.words(t, x.Pos())
		s := g.alloc(n)
		for j := 0; j < n; j++ {
			g.load(ptrSlot, 0)
			g.emit(opADDI, 0, j, 0, 1)
			g.emit(opLOADA, 0, 1, g.gsize(), 2)
			g.store(2, slot{base: s.base + j, size: 1})
		}
		return value{slot: s, typ: t}
	}
	var out []value
	off := 0
	for i := 0; i < sig.Results().Len(); i++ {
		t := sig.Results().At(i).Type()
		n := g.words(t, x.Pos())
		s := g.alloc(n)
		for j := 0; j < n; j++ {
			g.load(ptrSlot, 0)
			g.emit(opADDI, 0, off+j, 0, 1)
			g.emit(opLOADA, 0, 1, g.gsize(), 2)
			g.store(2, slot{base: s.base + j, size: 1})
		}
		out = append(out, value{slot: s, typ: t})
		off += n
	}
	return value{multi: out}
}
