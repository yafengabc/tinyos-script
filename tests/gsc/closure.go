package main

func addn(base int) func(int) int {
	return func(y int) int { return base + y }
}

func call2(f func(int, int) int, a, b int) int { return f(a, b) }

func main() {
	x := 10
	f := func(y int) int { return x + y }
	println(f(5))
	x = 20
	println(f(5))

	g := func() { x++ }
	g()
	g()
	println(x)

	println(func(a int) int { return a * 2 }(7))

	h := addn(100)
	println(h(1))
	println(h(2))

	sum := 0
	apply := func(n int) {
		for i := 0; i < n; i++ {
			sum += i
		}
	}
	apply(4)
	println(sum)

	op := func(a, b int) int { return a * b }
	println(call2(op, 6, 7))
}
