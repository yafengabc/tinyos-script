package main

type P struct {
	X int
}

func main() {
	ss := []string{"a", "b"}
	println(ss[0])
	println(len(ss))
	ss = append(ss, "c")
	println(ss[2])
	bs := make([]byte, 3)
	bs[0] = 65
	println(bs[0])
	println(len(bs))
	ps := []P{{1}, {2}}
	println(ps[1].X)
	ps[0].X = 7
	println(ps[0].X)
	ns := [][]int{{1}, {2, 3}}
	println(ns[1][1])
	println(len(ns))
	for i, v := range ss {
		println(i)
		println(v)
	}
	cp := make([]int, 5)
	n := copy(cp, []int{4, 5, 6})
	println(n)
	println(cp[2])
}
