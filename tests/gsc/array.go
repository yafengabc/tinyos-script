package main

type Buf struct {
	A [2]int
	N int
}

func sum(a [4]int) int {
	s := 0
	for i := 0; i < len(a); i++ {
		s += a[i]
	}
	return s
}

func bump(a [2]int) int {
	a[0] = 99
	return a[0]
}

func copyAll(dst []int, src []int) int {
	return copy(dst, src)
}

func sliceExpr() {
	z := []int{10, 20, 30, 40}
	t := z[1:3]
	println(t[0])
	println(len(t))
	println(cap(t))
	u := t[:1]
	println(u[0])
	v := z[2:]
	println(len(v))
	println(v[1])
	w := z[:2]
	println(len(w))
}

func structArray() {
	var buf Buf
	buf.A[0] = 3
	buf.A[1] = 4
	println(buf.A[0] + buf.A[1])
	buf.A[1]++
	println(buf.A[1])
	total := 0
	for _, v := range buf.A {
		total += v
	}
	println(total)
	lit := Buf{A: [2]int{7, 8}, N: 2}
	println(lit.A[0] + lit.A[1] + lit.N)
}

func main() {
	var a [4]int
	a[0] = 1
	a[1] = 2
	a[2] = 3
	a[3] = 4
	println(a[0] + a[3])
	println(len(a))
	println(cap(a))

	b := a
	b[0] = 10
	println(a[0])
	println(b[0])

	c := [3]int{5, 6, 7}
	println(c[1])
	println(sum(a))

	s := a[1:3]
	println(len(s))
	println(cap(s))
	println(s[0])
	println(s[1])
	s[0] = 20
	println(a[1])

	p := &a
	println(p[2])
	p[2] = 30
	println(a[2])

	n := 0
	for _, v := range a {
		n += v
	}
	println(n)

	d := [...]int{1, 2, 3}
	println(len(d))
	q := &[2]int{8, 9}
	println(q[1])
	println(copyAll(a[:], []int{1, 1, 1, 1}))

	x := [2]int{1, 2}
	println(bump(x))
	println(x[0])

	sliceExpr()
	structArray()
}
