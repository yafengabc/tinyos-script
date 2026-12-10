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
	slot slot
	typ  types.Type
}

type fix struct {
	at    int
	field int // 0=a, 1=b, 2=c
	label int
}

type gen struct {
	c  *compiler
	fd *ast.FuncDecl

	vars     map[types.Object]slot
	params   []types.Object
	localTop int
	tempTop  int
	tempHigh int

	entry  int
	labels map[int]int
	fixups []fix
	nextL  int

	loops []loopCtx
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
	if g.fd.Recv != nil {
		g.die(g.fd.Pos(), "methods are not supported")
	}
	sig, _ := g.c.info.Defs[g.fd.Name].Type().(*types.Signature)
	if sig == nil {
		g.die(g.fd.Pos(), "internal: no signature")
	}
	g.vars = make(map[types.Object]slot)
	g.labels = make(map[int]int)

	// Parameters occupy the first slots, in order; CALL delivered them in r0..
	for i := 0; i < sig.Params().Len(); i++ {
		p := sig.Params().At(i)
		size := g.words(p.Type(), p.Pos())
		if size != 1 {
			g.die(p.Pos(), "parameter %s must be a single-word type", p.Name())
		}
		s := slot{base: g.localTop, size: 1}
		g.localTop++
		g.vars[p] = s
		g.params = append(g.params, p)
	}

	// All local variables get a slot before any code, so temporaries never
	// collide with a variable that is defined later in the body.
	type def struct {
		pos token.Pos
		obj *types.Var
	}
	var defs []def
	for id, obj := range g.c.info.Defs {
		v, ok := obj.(*types.Var)
		if !ok {
			continue
		}
		if id.Pos() < g.fd.Body.Pos() || id.Pos() > g.fd.Body.End() {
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
		s := slot{base: g.localTop, size: size}
		g.localTop += size
		g.vars[d.obj] = s
	}
	if g.localTop > maxSlots {
		g.die(g.fd.Pos(), "locals need %d slots (max %d)", g.localTop, maxSlots)
	}
	g.tempTop = g.localTop

	g.entry = g.pc()
	for i := range g.params {
		g.emit(opSTOREL, i, g.vars[g.params[i]].base, 0, 0)
	}

	g.compileStmt(g.fd.Body)
	g.emit(opCONST, 0, 0, 0, 0)
	g.emit(opRET, 0, 0, 0, 0)
	g.patch()
}

func (g *gen) words(t types.Type, pos token.Pos) int {
	u := t.Underlying()
	if _, ok := u.(*types.Slice); ok {
		return 3
	}
	if b, ok := u.(*types.Basic); ok {
		switch {
		case b.Info()&types.IsInteger != 0, b.Kind() == types.Bool, b.Kind() == types.String:
			return 1
		}
	}
	g.die(pos, "unsupported type %s", t)
	return 0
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
	return ok && b.Kind() == types.String
}

func (g *gen) isIntSlice(t types.Type) bool {
	s, ok := t.Underlying().(*types.Slice)
	if !ok {
		return false
	}
	return g.isInt(s.Elem())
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
	case *ast.ReturnStmt:
		if len(st.Results) > 1 {
			g.die(st.Pos(), "multiple return values are not supported yet")
		}
		if len(st.Results) == 1 {
			v := g.evalExpr(st.Results[0])
			if v.slot.size != 1 {
				g.die(st.Pos(), "only single-word returns are supported")
			}
			g.load(v.slot, 0)
		} else {
			g.emit(opCONST, 0, 0, 0, 0)
		}
		g.emit(opRET, 0, 0, 0, 0)
	case *ast.BranchStmt:
		g.compileBranch(st)
	case *ast.EmptyStmt:
	default:
		g.die(s.Pos(), "unsupported statement %T", s)
	}
}

func (g *gen) compileAssign(st *ast.AssignStmt) {
	if len(st.Lhs) != len(st.Rhs) {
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
		vals := make([]value, len(st.Rhs))
		for i, rhs := range st.Rhs {
			vals[i] = g.evalExpr(rhs)
		}
		for i, lhs := range st.Lhs {
			if st.Tok == token.DEFINE {
				id, ok := lhs.(*ast.Ident)
				if !ok {
					g.die(lhs.Pos(), ":= needs an identifier")
				}
				obj := g.c.info.Defs[id]
				dst, ok := g.vars[obj]
				if !ok {
					g.die(id.Pos(), "internal: no slot for %s", id.Name)
				}
				g.copyVal(dst, vals[i])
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
			obj := g.c.info.Defs[id]
			dst, ok := g.vars[obj]
			if !ok {
				g.die(id.Pos(), "internal: no slot for %s", id.Name)
			}
			v := g.evalExpr(rhs)
			g.copyVal(dst, v)
			continue
		}
		v := g.evalExpr(rhs)
		g.assignTo(lhs, v)
	}
}

func (g *gen) compileDecl(st *ast.DeclStmt) {
	gd, ok := st.Decl.(*ast.GenDecl)
	if !ok || gd.Tok != token.VAR {
		g.die(st.Pos(), "only var declarations are supported")
	}
	for _, sp := range gd.Specs {
		vs := sp.(*ast.ValueSpec)
		for i, id := range vs.Names {
			obj := g.c.info.Defs[id]
			dst, ok := g.vars[obj]
			if !ok {
				g.die(id.Pos(), "internal: no slot for %s", id.Name)
			}
			if i < len(vs.Values) {
				v := g.evalExpr(vs.Values[i])
				g.copyVal(dst, v)
			} else {
				g.zero(dst)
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

func (g *gen) compileFor(st *ast.ForStmt) {
	if st.Init != nil {
		g.compileStmt(st.Init)
	}
	condL := g.label()
	postL := g.label()
	doneL := g.label()
	g.loops = append(g.loops, loopCtx{breakL: doneL, contL: postL})
	g.mark(condL)
	if st.Cond != nil {
		v := g.evalExpr(st.Cond)
		g.load(v.slot, 0)
		g.jz(0, doneL)
	}
	g.compileStmt(st.Body)
	g.mark(postL)
	if st.Post != nil {
		g.compileStmt(st.Post)
	}
	g.jmp(condL)
	g.mark(doneL)
	g.loops = g.loops[:len(g.loops)-1]
}

func (g *gen) compileBranch(st *ast.BranchStmt) {
	if len(g.loops) == 0 {
		g.die(st.Pos(), "break/continue outside a loop")
	}
	l := g.loops[len(g.loops)-1]
	switch st.Tok {
	case token.BREAK:
		g.jmp(l.breakL)
	case token.CONTINUE:
		g.jmp(l.contL)
	default:
		g.die(st.Pos(), "unsupported branch %s", st.Tok)
	}
}

func (g *gen) assignTo(lhs ast.Expr, v value) {
	switch x := lhs.(type) {
	case *ast.Ident:
		obj := g.c.objOf(x)
		dst, ok := g.vars[obj]
		if !ok {
			g.die(x.Pos(), "assignment to non-local %s", x.Name)
		}
		g.copyVal(dst, v)
	case *ast.IndexExpr:
		if v.slot.size != 1 {
			g.die(x.Pos(), "only word elements can be assigned")
		}
		addr := g.indexAddr(x)
		g.load(v.slot, 0)
		g.load(addr, 1)
		g.emit(opSTOREA, 0, 1, 0, g.gsize())
	default:
		g.die(lhs.Pos(), "unsupported assignment target %T", lhs)
	}
}

func (g *gen) gsize() int { return 1 + g.c.im.heapWords }

func (g *gen) indexAddr(x *ast.IndexExpr) slot {
	if !g.isIntSlice(g.c.typeOf(x.X)) {
		g.die(x.Pos(), "indexing is only supported on []int")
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
	ok := g.label()
	g.jltImm(1, 0, bad)
	g.jge(1, 2, bad)
	g.jmp(ok)
	g.mark(bad)
	g.emit(opCONST, 4, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(ok)
	g.emit(opADD, 0, 1, 0, 3)
	addr := g.alloc(1)
	g.store(3, addr)
	return addr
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
	case *ast.BinaryExpr:
		return g.evalBinary(x)
	case *ast.CallExpr:
		return g.evalCall(x)
	case *ast.IndexExpr:
		addr := g.indexAddr(x)
		s := g.alloc(1)
		g.load(addr, 0)
		g.emit(opLOADA, 0, 0, g.gsize(), 1)
		g.store(1, s)
		return value{slot: s, typ: g.c.typeOf(x)}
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
		return g.constVal(int32(i))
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
		return g.constVal(int32(off))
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
		s, ok := g.vars[o]
		if !ok {
			g.die(x.Pos(), "variable %s has no slot", x.Name)
		}
		return value{slot: s, typ: o.Type()}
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
	}
	g.die(x.Pos(), "unsupported identifier %s", x.Name)
	return value{}
}

func (g *gen) evalUnary(x *ast.UnaryExpr) value {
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
	default:
		g.die(x.Pos(), "unsupported unary %s", x.Op)
	}
	return value{slot: s, typ: g.c.typeOf(x)}
}

func (g *gen) evalBinary(x *ast.BinaryExpr) value {
	if x.Op == token.LAND || x.Op == token.LOR {
		return g.evalShortCircuit(x)
	}
	if g.isString(g.c.typeOf(x.X)) {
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
		op = opADD // only used for ints? reject below
	case token.OR:
		op = opADD
	case token.XOR:
		op = opADD
	case token.SHL:
		op = opSHLI
	case token.SHR:
		op = opSHRI
	default:
		g.die(x.Pos(), "unsupported binary operator %s", x.Op)
	}
	if x.Op == token.AND || x.Op == token.OR || x.Op == token.XOR {
		g.die(x.Pos(), "bitwise operators are not implemented yet")
	}
	s := g.alloc(1)
	g.load(a.slot, 0)
	g.load(b.slot, 1)
	if op == opSHLI || op == opSHRI {
		// SHLI/SHRI take the shift count as an immediate, not a register.
		g.die(x.Pos(), "variable shifts are not implemented yet")
	}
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

func (g *gen) evalCall(x *ast.CallExpr) value {
	if id, ok := x.Fun.(*ast.Ident); ok {
		if b, ok := g.c.info.Uses[id].(*types.Builtin); ok {
			return g.evalBuiltin(x, b.Name())
		}
		if fn, ok := g.c.info.Uses[id].(*types.Func); ok {
			return g.evalUserCall(x, fn)
		}
	}
	g.die(x.Pos(), "unsupported call")
	return value{}
}

func (g *gen) evalBuiltin(x *ast.CallExpr, name string) value {
	switch name {
	case "println", "print":
		if len(x.Args) != 1 {
			g.die(x.Pos(), "%s takes one argument in gsc", name)
		}
		v := g.evalExpr(x.Args[0])
		g.load(v.slot, 0)
		if g.isString(g.c.typeOf(x.Args[0])) {
			g.emit(opPRINTSTR, 0, 0, 0, 0)
			if name == "println" {
				g.emit(opPRINTS, 0, 0, 0, 0) // strpool[0] = "\n\0"
			}
		} else {
			if name == "println" {
				g.emit(opPRINT, 0, 0, 0, 0)
			} else {
				g.emit(opPRINTV, 0, 0, 0, 0)
			}
		}
		return value{}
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
		if !g.isIntSlice(t) {
			g.die(x.Pos(), "%s is only supported on []int and string", name)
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
	default:
		g.die(x.Pos(), "builtin %s is not supported", name)
	}
	return value{}
}

func (g *gen) evalMake(x *ast.CallExpr) value {
	t := g.c.typeOf(x)
	if !g.isIntSlice(t) {
		g.die(x.Pos(), "make is only supported for []int")
	}
	if len(x.Args) < 2 || len(x.Args) > 3 {
		g.die(x.Pos(), "make([]int, len[, cap])")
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
	g.emit(opALLOC, 0, 0, 0, 0)
	ok := g.label()
	g.jneImm(0, 0, ok)
	g.emit(opCONST, 2, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(ok)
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

func (g *gen) evalAppend(x *ast.CallExpr) value {
	if len(x.Args) != 2 || !g.isIntSlice(g.c.typeOf(x.Args[0])) ||
		!g.isInt(g.c.typeOf(x.Args[1])) {
		g.die(x.Pos(), "append is only supported for []int with an int element")
	}
	s := g.evalExpr(x.Args[0])
	e := g.evalExpr(x.Args[1])
	res := g.alloc(3)
	inPlace := g.label()
	done := g.label()

	g.load(s.slot, 0)                               // ptr
	g.load(slot{base: s.slot.base + 1, size: 1}, 1) // len
	g.load(slot{base: s.slot.base + 2, size: 1}, 2) // cap
	g.jlt(1, 2, inPlace)

	// grow: newcap = max(4, cap*2)
	g.emit(opMULI, 2, 2, 0, 6)
	g.emit(opCONST, 4, 0, 0, 3)
	growOK := g.label()
	g.jge(6, 3, growOK)
	g.emit(opMOV, 3, 0, 0, 6)
	g.mark(growOK)
	g.emit(opALLOC, 6, 0, 0, 3) // new data
	ok := g.label()
	g.jneImm(3, 0, ok)
	g.emit(opCONST, 3, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(ok)
	g.emit(opMEMCPY, 3, 0, 1, 0)
	g.emit(opADD, 3, 1, 0, 4)
	g.load(e.slot, 5)
	g.emit(opSTOREA, 0, 4, 5, g.gsize())
	g.emit(opADDI, 1, 1, 0, 7)
	g.store(3, slot{base: res.base, size: 1})
	g.store(7, slot{base: res.base + 1, size: 1})
	g.store(6, slot{base: res.base + 2, size: 1})
	g.jmp(done)

	g.mark(inPlace)
	g.emit(opADD, 0, 1, 0, 3)
	g.load(e.slot, 4)
	g.emit(opSTOREA, 0, 3, 4, g.gsize())
	g.emit(opADDI, 1, 1, 0, 5)
	g.store(0, slot{base: res.base, size: 1})
	g.store(5, slot{base: res.base + 1, size: 1})
	g.store(2, slot{base: res.base + 2, size: 1})
	g.mark(done)
	return value{slot: res, typ: g.c.typeOf(x)}
}

func (g *gen) evalComposite(x *ast.CompositeLit) value {
	t := g.c.typeOf(x)
	if !g.isIntSlice(t) {
		g.die(x.Pos(), "only []int{...} literals are supported")
	}
	n := len(x.Elts)
	g.emit(opCONST, n, 0, 0, 0)
	g.emit(opALLOC, 0, 0, 0, 0)
	ok := g.label()
	g.jneImm(0, 0, ok)
	g.emit(opCONST, 5, 0, 0, 0)
	g.emit(opPANIC, 0, 0, 0, 0)
	g.mark(ok)
	res := g.alloc(3)
	g.store(0, slot{base: res.base, size: 1})
	g.emit(opCONST, n, 0, 0, 1)
	g.store(1, slot{base: res.base + 1, size: 1})
	g.store(1, slot{base: res.base + 2, size: 1})
	for i, elt := range x.Elts {
		v := g.evalExpr(elt)
		g.load(slot{base: res.base, size: 1}, 0)
		g.emit(opADDI, 0, int(i), 0, 1)
		g.load(v.slot, 2)
		g.emit(opSTOREA, 0, 1, 2, g.gsize())
	}
	return value{slot: res, typ: t}
}

func (g *gen) evalUserCall(x *ast.CallExpr, fn *types.Func) value {
	id, ok := g.c.fid[fn]
	if !ok {
		g.die(x.Pos(), "unknown function %s", fn.Name())
	}
	sig := fn.Type().(*types.Signature)
	if sig.Params().Len() != len(x.Args) {
		g.die(x.Pos(), "argument count")
	}
	for i := 0; i < sig.Params().Len(); i++ {
		p := sig.Params().At(i)
		if g.words(p.Type(), p.Pos()) != 1 {
			g.die(x.Pos(), "only single-word parameters are supported")
		}
	}
	for i, arg := range x.Args {
		v := g.evalExpr(arg)
		if v.slot.size != 1 {
			g.die(arg.Pos(), "only single-word arguments are supported")
		}
		g.load(v.slot, i)
		g.emit(opARG, i, i, 0, 0)
	}
	g.emit(opCALL, id, 0, len(x.Args), 0)
	if sig.Results().Len() == 0 {
		return value{}
	}
	if sig.Results().Len() != 1 || g.words(sig.Results().At(0).Type(), x.Pos()) != 1 {
		g.die(x.Pos(), "only a single word result is supported")
	}
	s := g.alloc(1)
	g.store(0, s)
	return value{slot: s, typ: sig.Results().At(0).Type()}
}
