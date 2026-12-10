package main

func main() {
	x := 5
	outer := func(y int) func(int) int {
		return func(z int) int { return x + y + z }
	}
	f := outer(10)
	println(f(100))
	x = 1
	println(f(100))

	mk := func(a int) func() int {
		b := a * 2
		return func() int { b++; return b }
	}
	g := mk(3)
	println(g())
	println(g())

	l1 := func(a int) func(int) func(int) int {
		return func(b int) func(int) int {
			return func(c int) int { return a + b + c }
		}
	}
	println(l1(1)(2)(3))
}
