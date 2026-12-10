package main

type Shape interface {
	Area() int
	Perim() int
}

type Square struct{ s int }

func (q Square) Area() int  { return q.s * q.s }
func (q Square) Perim() int { return 4 * q.s }

type Rect struct {
	w, h int
}

func (r *Rect) Area() int  { return r.w * r.h }
func (r *Rect) Perim() int { return 2 * (r.w + r.h) }

type AreaOnly interface {
	Area() int
}

type Pair interface {
	Both() (int, int)
}

type Two struct{ a, b int }

func (t Two) Both() (int, int) { return t.a, t.b }

func report(s Shape) {
	println(s.Area())
	println(s.Perim())
}

func newRect(w, h int) Shape { return &Rect{w: w, h: h} }

func basic() {
	var a Shape = Square{s: 3}
	report(a)

	b := newRect(2, 5)
	report(b)

	var c AreaOnly = a
	println(c.Area())
	var d AreaOnly = b
	println(d.Area())

	var p Pair = Two{a: 7, b: 9}
	x, y := p.Both()
	println(x)
	println(y)
}

func assertions() {
	var a any = 42
	v, ok := a.(int)
	println(v)
	if ok {
		println("int-ok")
	}
	if s, ok := a.(string); ok {
		println(s)
	} else {
		println("not-string")
	}

	a = "hello"
	if s, ok := a.(string); ok {
		println(s)
	}

	var b any = Square{s: 4}
	if q, ok := b.(Square); ok {
		println(q.Area())
	}

	var c any = any(9)
	n, ok2 := c.(int)
	println(n)
	if ok2 {
		println("conv-int")
	}
}

func nils() {
	var s Shape
	if s == nil {
		println("shape-nil")
	}
	var a any
	if a == nil {
		println("any-nil")
	}
	a = Square{s: 1}
	if a == nil {
		println("a-nil")
	} else {
		println("a-set")
	}
	var r *Rect
	var s2 Shape = r
	if s2 == nil {
		println("typed-nil-iface-nil")
	} else {
		println("typed-nil-iface-set")
	}
	if _, ok := any(s2).(*Rect); ok {
		println("rect-ok")
	}
}

func main() {
	basic()
	assertions()
	nils()
}
