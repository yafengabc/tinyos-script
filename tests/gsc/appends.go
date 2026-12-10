package main

type P struct {
	X, Y int
}

func main() {
	s := []int{}
	s = append(s, 1, 2, 3)
	println(len(s))
	println(s[2])
	s = append(s, 4)
	println(len(s))
	println(cap(s))

	t := []int{10, 11}
	s = append(s, t...)
	println(len(s))
	println(cap(s))
	println(s[4] + s[5])

	u := append(t, t...)
	println(len(u))
	println(u[1] + u[3])

	z := append([]int{}, 7, 8, 9, 10, 11)
	println(len(z))
	println(z[4])
	println(cap(z))

	ps := []P{{1, 2}}
	ps = append(ps, P{3, 4}, P{5, 6})
	println(len(ps))
	println(ps[2].X + ps[2].Y)

	a := [][]int{{1, 2}}
	a = append(a, []int{3, 4}, []int{5, 6})
	println(a[2][1])
	b := append(a, a...)
	println(len(b))
	println(b[3][0])
}
