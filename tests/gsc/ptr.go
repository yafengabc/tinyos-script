package main

func inc(p *int) {
	*p = *p + 1
}

type P struct {
	X, Y int
}

func (p *P) SetX(v int) {
	p.X = v
}

func (p *P) Sum() int {
	return p.X + p.Y
}

var gp = P{1, 2}

func main() {
	x := 3
	inc(&x)
	println(x)
	p := &P{1, 2}
	p.SetX(7)
	println(p.Sum())
	println(p.X)
	q := P{3, 4}
	q.SetX(9)
	println(q.X)
	println(q.Sum())
	s := []int{1, 2, 3}
	e := &s[1]
	*e = 20
	println(s[1])
	var z *int
	println(z == nil)
	n := new(int)
	*n = 5
	println(*n)
	pg := &gp
	pg.X = 11
	println(gp.X)
	r := &q.Y
	*r = 15
	println(q.Y)
}
