package main

import (
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"go/types"
	"os"
	"sort"
	"strings"
)

const (
	magicRIR3 = 0x33524952 // "RIR3" little-endian
	maxGSize  = 2048
	maxDSize  = 2048
	maxSlots  = 48
	// tagFlagRIR3 marks an image whose dynamic string handles carry
	// arenaTag in bit 30 (RIR3 header hbase).  Untagged images keep
	// hbase unchanged, so old decoders and old images are unaffected.
	tagFlagRIR3 = 0x40000000
)

type compiler struct {
	fset *token.FileSet
	info *types.Info
	file *ast.File

	im    image
	funcs []*ast.FuncDecl
	fid   map[*types.Func]int
	inits []*types.Func
	main  int

	litFid      map[*ast.FuncLit]int
	litDecl     map[*ast.FuncDecl]*ast.FuncLit
	litCaptures map[*ast.FuncLit][]types.Object
	sigOf       map[*ast.FuncDecl]*types.Signature
	captured    map[types.Object]bool

	methodWrappers map[wrapperKey]int
	ifaceWrappers  map[ifaceKey]int
	wrapperList    []wrapperDesc
	typeIDs        []types.Type

	globals     map[types.Object]slot
	globalWords int
	globalInits []globalInit

	tagged bool
}

type globalInit struct {
	obj  types.Object
	expr ast.Expr
}

type wrapperKey struct {
	fn    *types.Func
	deref bool
}

type wrapperDesc struct {
	fn    *types.Func
	deref bool
	iface types.Type
	mi    int
}

type ifaceKey struct {
	fn    *types.Func
	iface types.Type
	mi    int
}

func main() {
	out := flag.String("o", "", "output image")
	heap := flag.Int("heap", 1024, "GC heap words")
	tags := flag.Bool("tags", false, "tagged dynamic strings (needs rvm/x64)")
	flag.Parse()
	if flag.NArg() != 1 || *out == "" {
		fmt.Fprintln(os.Stderr, "usage: gsc -o out.rir [-heap words] [-tags] source.go")
		os.Exit(2)
	}
	if *heap < 16 || *heap > maxGSize-1 {
		fmt.Fprintln(os.Stderr, "gsc: -heap must be 16..2047 words")
		os.Exit(2)
	}

	src, err := os.ReadFile(flag.Arg(0))
	if err != nil {
		fmt.Fprintln(os.Stderr, "gsc:", err)
		os.Exit(1)
	}

	fset := token.NewFileSet()
	file, err := parser.ParseFile(fset, flag.Arg(0), src, parser.ParseComments)
	if err != nil {
		fmt.Fprintln(os.Stderr, "gsc:", err)
		os.Exit(1)
	}
	for _, imp := range file.Imports {
		path := strings.Trim(imp.Path.Value, "\"`")
		if path != "fmt" && path != "errors" {
			fmt.Fprintf(os.Stderr, "gsc: import %q is not supported (only fmt and errors)\n", path)
			os.Exit(1)
		}
	}

	info := &types.Info{
		Types:      make(map[ast.Expr]types.TypeAndValue),
		Defs:       make(map[*ast.Ident]types.Object),
		Uses:       make(map[*ast.Ident]types.Object),
		Selections: make(map[*ast.SelectorExpr]*types.Selection),
		Implicits:  make(map[ast.Node]types.Object),
	}
	conf := types.Config{
		Sizes:     types.SizesFor("gc", "386"),
		GoVersion: "go1.22",
		Importer:  &fmtImporter{},
	}
	if _, err := conf.Check("main", fset, []*ast.File{file}, info); err != nil {
		fmt.Fprintln(os.Stderr, "gsc:", err)
		os.Exit(1)
	}

	c := &compiler{
		fset:    fset,
		info:    info,
		file:    file,
		fid:     make(map[*types.Func]int),
		globals: make(map[types.Object]slot),
	}
	c.im.heapWords = *heap
	c.tagged = *tags

	// Package-level variables live in g[0..hbase).  Initializers run at the
	// start of main, before init().
	for _, d := range file.Decls {
		gd, ok := d.(*ast.GenDecl)
		if !ok || gd.Tok != token.VAR {
			continue
		}
		for _, sp := range gd.Specs {
			vs := sp.(*ast.ValueSpec)
			for i, id := range vs.Names {
				obj, ok := info.Defs[id].(*types.Var)
				if !ok {
					continue
				}
				n := c.words(obj.Type(), id.Pos())
				c.globals[obj] = slot{base: c.globalWords, size: n}
				c.globalWords += n
				if i < len(vs.Values) {
					c.globalInits = append(c.globalInits, globalInit{obj, vs.Values[i]})
				}
			}
		}
	}
	if c.globalWords > 512 {
		c.die(file.Pos(), "package variables need %d words (max 512)", c.globalWords)
	}
	c.im.hbase = c.globalWords
	// offsets: 0 = "\n", 2 = " ", 4 = "%"
	c.im.strpool = []byte{'\n', 0, ' ', 0, '%', 0}
	// offset 0 is the empty string; string literals start at 1.  The last
	// four arena bytes hold the little-endian bump top for STRJOIN/STRSLICE.
	c.im.arena = []byte{0}

	for _, d := range file.Decls {
		fd, ok := d.(*ast.FuncDecl)
		if !ok {
			continue
		}
		if fd.Recv != nil {
			// methods are compiled as ordinary functions with the receiver
			// as their first argument
		}
		if fd.Body == nil {
			c.die(fd.Pos(), "function without a body")
		}
		obj, _ := info.Defs[fd.Name].(*types.Func)
		if obj == nil {
			c.die(fd.Pos(), "internal: no type object for %s", fd.Name.Name)
		}
		c.fid[obj] = len(c.funcs)
		c.funcs = append(c.funcs, fd)
		if fd.Recv == nil && fd.Name.Name == "init" {
			c.inits = append(c.inits, obj)
		}
	}
	if len(c.funcs) == 0 {
		c.die(file.Pos(), "no functions")
	}
	c.litFid = make(map[*ast.FuncLit]int)
	c.litDecl = make(map[*ast.FuncDecl]*ast.FuncLit)
	c.litCaptures = make(map[*ast.FuncLit][]types.Object)
	c.sigOf = make(map[*ast.FuncDecl]*types.Signature)
	c.captured = make(map[types.Object]bool)
	c.methodWrappers = make(map[wrapperKey]int)
	c.ifaceWrappers = make(map[ifaceKey]int)
	named := len(c.funcs)
	var collect func(lit *ast.FuncLit)
	collect = func(lit *ast.FuncLit) {
		name := fmt.Sprintf("$lit%d", len(c.funcs))
		sfd := &ast.FuncDecl{Name: ast.NewIdent(name), Type: lit.Type, Body: lit.Body}
		id := len(c.funcs)
		c.funcs = append(c.funcs, sfd)
		c.litFid[lit] = id
		c.litDecl[sfd] = lit
		c.sigOf[sfd] = c.info.TypeOf(lit).(*types.Signature)
		caps := c.freeVars(lit)
		c.litCaptures[lit] = caps
		for _, o := range caps {
			c.captured[o] = true
		}
		ast.Inspect(lit.Body, func(n ast.Node) bool {
			inner, ok := n.(*ast.FuncLit)
			if !ok {
				return true
			}
			collect(inner)
			return false
		})
	}
	for _, fd := range c.funcs[:named] {
		if fd.Body == nil {
			continue
		}
		ast.Inspect(fd.Body, func(n ast.Node) bool {
			lit, ok := n.(*ast.FuncLit)
			if !ok {
				return true
			}
			collect(lit)
			return false
		})
	}
	c.main = -1
	for i, fd := range c.funcs {
		if fd.Name.Name == "main" && fd.Recv == nil {
			c.main = i
		}
	}
	if c.main < 0 {
		c.die(file.Pos(), "missing func main()")
	}
	c.im.funcPC = make([]int32, len(c.funcs))

	for i, fd := range c.funcs {
		g := &gen{c: c, fd: fd}
		g.compile()
		c.im.funcPC[i] = int32(g.entry)
	}
	for _, w := range c.wrapperList {
		g := &gen{c: c, fd: c.funcs[c.fid[w.fn]]}
		if w.iface != nil {
			g.compileIfaceMethodWrapper(w.fn, w.iface, w.mi)
		} else {
			g.compileMethodWrapper(w.fn, w.deref)
		}
		c.im.funcPC = append(c.im.funcPC, int32(g.entry))
	}
	mainSig, _ := info.Defs[c.funcs[c.main].Name].Type().(*types.Signature)
	if mainSig == nil || mainSig.Params().Len() != 0 || mainSig.Results().Len() != 0 {
		c.die(c.funcs[c.main].Pos(), "main must have no parameters or results")
	}
	c.im.entry = c.im.funcPC[c.main]

	if err := c.write(*out); err != nil {
		fmt.Fprintln(os.Stderr, "gsc:", err)
		os.Exit(1)
	}
}

func (c *compiler) methodWrapperID(fn *types.Func, deref bool) int {
	key := wrapperKey{fn, deref}
	if id, ok := c.methodWrappers[key]; ok {
		return id
	}
	id := len(c.funcs) + len(c.wrapperList)
	c.methodWrappers[key] = id
	c.wrapperList = append(c.wrapperList, wrapperDesc{fn: fn, deref: deref})
	return id
}

func (c *compiler) ifaceWrapperID(fn *types.Func, iface types.Type, mi int) int {
	key := ifaceKey{fn, iface, mi}
	if id, ok := c.ifaceWrappers[key]; ok {
		return id
	}
	id := len(c.funcs) + len(c.wrapperList)
	c.ifaceWrappers[key] = id
	c.wrapperList = append(c.wrapperList, wrapperDesc{fn: fn, iface: iface, mi: mi})
	return id
}

func (c *compiler) typeID(t types.Type) int {
	for i, x := range c.typeIDs {
		if types.Identical(x, t) {
			return i + 1
		}
	}
	c.typeIDs = append(c.typeIDs, t)
	return len(c.typeIDs)
}

// ifaceMethods returns the methods of an interface in a stable order.
func ifaceMethods(t types.Type) []*types.Func {
	iface, ok := t.Underlying().(*types.Interface)
	if !ok {
		return nil
	}
	ms := make([]*types.Func, 0, iface.NumMethods())
	for i := 0; i < iface.NumMethods(); i++ {
		ms = append(ms, iface.Method(i))
	}
	sort.Slice(ms, func(i, j int) bool { return ms[i].Name() < ms[j].Name() })
	return ms
}

func (c *compiler) die(pos token.Pos, format string, args ...interface{}) {
	p := c.fset.Position(pos)
	fmt.Fprintf(os.Stderr, "gsc: %s:%d:%d: %s\n", p.Filename, p.Line, p.Column,
		fmt.Sprintf(format, args...))
	os.Exit(1)
}

func (c *compiler) write(path string) error {
	gsize := c.im.hbase + 1 + c.im.heapWords
	if gsize > maxGSize {
		return fmt.Errorf("global+heap words %d exceed %d", gsize, maxGSize)
	}
	if len(c.im.strpool) > 65535 || len(c.im.arena) > maxDSize-4 {
		return fmt.Errorf("string data too large (arena %d bytes, max %d)",
			len(c.im.arena), maxDSize-4)
	}
	// Fill the image's arena to the maximum size; the bytes after the
	// literals are the managed dynamic-string region.
	used := len(c.im.arena)
	if used < 1 {
		return fmt.Errorf("internal: string arena header missing")
	}
	target := maxDSize
	if target < used+4 {
		return fmt.Errorf("string data too large (arena %d bytes, max %d)", used, maxDSize)
	}
	if len(c.im.arena) < target {
		c.im.arena = append(c.im.arena, make([]byte, target-len(c.im.arena))...)
	}
	binary.LittleEndian.PutUint32(c.im.arena[target-4:target], uint32(used))
	var hdr [8]int32
	hdr[0] = magicRIR3
	hdr[1] = int32(len(c.im.code))
	hdr[2] = int32(gsize)
	hdr[3] = c.im.entry
	hdr[4] = int32(len(c.im.funcPC))
	hdr[5] = int32(len(c.im.strpool))
	hdr[6] = int32(len(c.im.arena))
	hdr[7] = int32(c.im.hbase)
	if c.tagged {
		hdr[7] |= tagFlagRIR3
	}

	f, err := os.Create(path)
	if err != nil {
		return err
	}
	defer f.Close()
	le := binary.LittleEndian
	for _, v := range hdr {
		if err := binary.Write(f, le, v); err != nil {
			return err
		}
	}
	for _, q := range c.im.code {
		for _, v := range []int32{q.op, q.a, q.b, q.c, q.d} {
			if err := binary.Write(f, le, v); err != nil {
				return err
			}
		}
	}
	for _, v := range c.im.funcPC {
		if err := binary.Write(f, le, v); err != nil {
			return err
		}
	}
	if _, err := f.Write(c.im.strpool); err != nil {
		return err
	}
	if _, err := f.Write(c.im.arena); err != nil {
		return err
	}
	return nil
}

func (c *compiler) typeOf(e ast.Expr) types.Type {
	return c.info.TypeOf(e)
}

func (c *compiler) isErrorType(t types.Type) bool {
	return t != nil && types.Identical(t, types.Universe.Lookup("error").Type())
}

func (c *compiler) objOf(id *ast.Ident) types.Object {
	if o := c.info.Defs[id]; o != nil {
		return o
	}
	return c.info.Uses[id]
}

func (c *compiler) freeVars(lit *ast.FuncLit) []types.Object {
	defined := make(map[types.Object]bool)
	if sig, ok := c.info.TypeOf(lit).(*types.Signature); ok {
		for i := 0; i < sig.Params().Len(); i++ {
			defined[sig.Params().At(i)] = true
		}
		for i := 0; i < sig.Results().Len(); i++ {
			defined[sig.Results().At(i)] = true
		}
	}
	ast.Inspect(lit.Body, func(n ast.Node) bool {
		if id, ok := n.(*ast.Ident); ok {
			if o := c.info.Defs[id]; o != nil {
				defined[o] = true
			}
		}
		return true
	})
	var out []types.Object
	seen := make(map[types.Object]bool)
	ast.Inspect(lit.Body, func(n ast.Node) bool {
		id, ok := n.(*ast.Ident)
		if !ok {
			return true
		}
		o := c.info.Uses[id]
		v, ok := o.(*types.Var)
		if !ok || v.IsField() || defined[o] || seen[o] {
			return true
		}
		if _, global := c.globals[o]; global {
			return true
		}
		seen[o] = true
		out = append(out, o)
		return true
	})
	return out
}

// fmtImporter exposes fake fmt/errors packages with only the calls gsc lowers.
type fmtImporter struct {
	pkg    *types.Package
	errPkg *types.Package
}

func (im *fmtImporter) Import(path string) (*types.Package, error) {
	switch path {
	case "fmt":
		if im.pkg != nil {
			return im.pkg, nil
		}
		pkg := types.NewPackage("fmt", "fmt")
		empty := types.NewInterfaceType(nil, nil)
		empty.Complete()
		args := types.NewTuple(types.NewVar(token.NoPos, pkg, "args",
			types.NewSlice(empty)))
		for _, name := range []string{"Print", "Println", "Printf"} {
			sig := types.NewSignatureType(nil, nil, nil, args, nil, true)
			pkg.Scope().Insert(types.NewFunc(token.NoPos, pkg, name, sig))
		}
		errType := types.Universe.Lookup("error").Type()
		efArgs := types.NewTuple(
			types.NewVar(token.NoPos, pkg, "format", types.Typ[types.String]),
			types.NewVar(token.NoPos, pkg, "args", types.NewSlice(empty)),
		)
		efRes := types.NewTuple(types.NewVar(token.NoPos, pkg, "", errType))
		efSig := types.NewSignatureType(nil, nil, nil, efArgs, efRes, true)
		pkg.Scope().Insert(types.NewFunc(token.NoPos, pkg, "Errorf", efSig))
		pkg.MarkComplete()
		im.pkg = pkg
		return pkg, nil
	case "errors":
		if im.errPkg != nil {
			return im.errPkg, nil
		}
		pkg := types.NewPackage("errors", "errors")
		errType := types.Universe.Lookup("error").Type()
		args := types.NewTuple(types.NewVar(token.NoPos, pkg, "text",
			types.Typ[types.String]))
		res := types.NewTuple(types.NewVar(token.NoPos, pkg, "", errType))
		sig := types.NewSignatureType(nil, nil, nil, args, res, false)
		pkg.Scope().Insert(types.NewFunc(token.NoPos, pkg, "New", sig))
		unArgs := types.NewTuple(types.NewVar(token.NoPos, pkg, "err", errType))
		unRes := types.NewTuple(types.NewVar(token.NoPos, pkg, "", errType))
		unSig := types.NewSignatureType(nil, nil, nil, unArgs, unRes, false)
		pkg.Scope().Insert(types.NewFunc(token.NoPos, pkg, "Unwrap", unSig))
		boolType := types.Typ[types.Bool]
		isArgs := types.NewTuple(
			types.NewVar(token.NoPos, pkg, "err", errType),
			types.NewVar(token.NoPos, pkg, "target", errType),
		)
		isRes := types.NewTuple(types.NewVar(token.NoPos, pkg, "", boolType))
		isSig := types.NewSignatureType(nil, nil, nil, isArgs, isRes, false)
		pkg.Scope().Insert(types.NewFunc(token.NoPos, pkg, "Is", isSig))
		empty := types.NewInterfaceType(nil, nil)
		empty.Complete()
		asArgs := types.NewTuple(
			types.NewVar(token.NoPos, pkg, "err", errType),
			types.NewVar(token.NoPos, pkg, "target", empty),
		)
		asRes := types.NewTuple(types.NewVar(token.NoPos, pkg, "", boolType))
		asSig := types.NewSignatureType(nil, nil, nil, asArgs, asRes, false)
		pkg.Scope().Insert(types.NewFunc(token.NoPos, pkg, "As", asSig))
		pkg.MarkComplete()
		im.errPkg = pkg
		return pkg, nil
	}
	return nil, errors.New("import not supported: " + path)
}
