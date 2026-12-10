package main

type K struct {
	A, B int
}

type A2 [2]int

type P struct {
	X int
	Y *int
}

type Inner struct{ Z int }

type Outer struct {
	I Inner
	W int
}

func main() {
	m := make(map[K]string)
	k1 := K{1, 2}
	m[k1] = "x"
	println(m[K{1, 2}])
	println(m[K{1, 3}] == "")
	println(len(m))
	v, ok := m[k1]
	println(v)
	println(ok)
	delete(m, K{1, 2})
	println(len(m))

	n := map[A2]int{{3, 4}: 9}
	println(n[A2{3, 4}])
	println(n[A2{4, 3}])

	mm := map[K]int{{1, 2}: 5, {3, 4}: 7}
	sum := 0
	for k, v := range mm {
		sum += v + k.A
	}
	println(sum)

	p := 5
	q := 5
	pm := make(map[P]int)
	pm[P{1, &p}] = 11
	println(pm[P{1, &p}])
	println(pm[P{1, &q}])

	om := map[Outer]int{{Inner{2}, 3}: 4}
	println(om[Outer{Inner{2}, 3}])
}
