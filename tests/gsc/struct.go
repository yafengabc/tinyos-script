package main

type Point struct {
	X, Y int
}

func (p Point) Sum() int {
	return p.X + p.Y
}

func (p Point) Scale(k int) int {
	return p.X*k + p.Y*k
}

func sumPoint(p Point) int {
	return p.X + p.Y
}

func main() {
	p := Point{X: 3, Y: 4}
	println(p.X)
	println(p.Y)
	println(p.Sum())
	q := Point{10, 20}
	p = q
	println(p.Sum())
	p.X = 7
	println(p.Sum())
	r := Point{}
	println(r.Sum())
	println(p.Scale(2))
	println(sumPoint(p))
}
