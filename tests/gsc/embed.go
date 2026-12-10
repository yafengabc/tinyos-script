package main

type Base struct {
	A, B int
}

func (b Base) Sum() int { return b.A + b.B }

func (b *Base) SetA(v int) { b.A = v }

func (b Base) Add(k int) int { return b.A + b.B + k }

type Derived struct {
	Base
	C int
}

func (d Derived) Total() int { return d.Sum() + d.C }

type Top struct {
	Derived
}

type Named struct {
	*Base
	Tag int
}

func main() {
	d := Derived{Base{1, 2}, 3}
	println(d.A)
	println(d.Sum())
	d.A = 10
	println(d.Sum())
	println(d.Total())

	d.SetA(7)
	println(d.A)
	println(d.Add(5))

	b := d.Base
	println(b.Sum())

	p := &d
	println(p.A)
	p.A = 8
	println(d.A)
	println(p.Sum())

	var arr [2]Base
	arr[0].A = 4
	arr[1] = Base{5, 6}
	println(arr[0].A + arr[1].B)

	d2 := d
	d2.A = 100
	println(d.A)
	println(d2.A)

	nb := Base{1, 2}
	w := Named{&nb, 9}
	println(w.Sum())
	w.SetA(5)
	println(nb.A)
	println(w.Base.A)

	t := Top{Derived{Base{1, 2}, 3}}
	println(t.A)
	println(t.Sum())
	t.A = 6
	println(t.Sum())
}
