package main

func sum(xs ...int) int {
	t := 0
	for _, v := range xs {
		t += v
	}
	return t
}

func joinCount(prefix string, xs ...string) int {
	n := len(prefix)
	for _, s := range xs {
		n += len(s)
	}
	return n
}

func show(label string, vals ...int) {
	print(label)
	for _, v := range vals {
		print(" ")
		print(v)
	}
	println()
}

type Acc struct{ n int }

func (a *Acc) Add(vs ...int) int {
	for _, v := range vs {
		a.n += v
	}
	return a.n
}

func multi(a int, xs ...int) (int, int) {
	return a + sum(xs...), len(xs)
}

func main() {
	println(sum())
	println(sum(1, 2, 3))
	s := []int{4, 5, 6}
	println(sum(s...))
	println(joinCount("ab", "cd", "ef"))
	show("x")
	show("x", 1, 2)
	a := &Acc{}
	println(a.Add(1, 2, 3))
	println(a.Add(s...))
	x, n := multi(10, 1, 2)
	println(x)
	println(n)
	defer show("done", 9, 8)
}
