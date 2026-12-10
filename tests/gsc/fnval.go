package main

func add(a, b int) int { return a + b }
func mul(a, b int) int { return a * b }

func apply(f func(int, int) int, a, b int) int { return f(a, b) }

func pick(which int) func(int, int) int {
	if which == 0 {
		return add
	}
	return mul
}

func sum(xs ...int) int {
	t := 0
	for _, v := range xs {
		t += v
	}
	return t
}

func greet(name string) { println("hi", name) }
func note(v int)        { println("note", v) }

type Ops struct {
	F func(int, int) int
}

func main() {
	var f func(int, int) int
	println(f == nil)
	f = add
	println(f(2, 3))
	f = mul
	println(f(4, 5))
	println(apply(add, 7, 8))
	println(apply(f, 6, 7))
	g := pick(0)
	println(g(1, 2))
	println(pick(1)(3, 4))
	fs := []func(int, int) int{add, mul}
	println(fs[0](10, 20))
	println(fs[1](3, 5))
	o := Ops{add}
	println(o.F(2, 2))
	m := map[string]func(int, int) int{"a": add}
	println(m["a"](1, 1))
	sv := sum
	println(sv(1, 2, 3))
	if f != nil {
		println("non-nil")
	}
	defer greet("bob")
	g2 := note
	defer g2(5)
}
