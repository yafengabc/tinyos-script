package main

type Counter struct {
	n int
}

func (c *Counter) Add(d int) int {
	c.n += d
	return c.n
}

func (c Counter) Get() int { return c.n }

type Pair struct {
	a, b int
}

func (p Pair) Sum() (int, int) { return p.a + p.b, p.a * p.b }

func (p *Pair) Move(dx, dy int) {
	p.a += dx
	p.b += dy
}

func (p Pair) Mix(prefix int, rest ...int) int {
	t := prefix + p.a + p.b
	for _, v := range rest {
		t += v
	}
	return t
}

type Base struct {
	n int
}

func (b *Base) Bump() int { b.n++; return b.n }

type Outer struct {
	Base
}

func main() {
	c := &Counter{n: 3}
	add := c.Add
	println(add(4))
	println(add(5))
	println(c.n)

	v := Counter{n: 9}
	vg := v.Get
	println(vg())

	vv := v.Add
	println(vv(2))
	println(v.n)

	p := Pair{a: 2, b: 5}
	sum := p.Sum
	a, b := sum()
	println(a)
	println(b)

	mv := p.Move
	mv(1, 2)
	println(p.a)
	println(p.b)

	mix := p.Mix
	println(mix(100))
	println(mix(100, 1, 2, 3))

	o := Outer{Base: Base{n: 10}}
	ob := o.Bump
	println(ob())
	println(o.n)

	fs := []func(int) int{c.Add, vv}
	println(fs[0](1))
	println(fs[1](3))

	if add == nil {
		println("nil")
	} else {
		println("non-nil")
	}
}

