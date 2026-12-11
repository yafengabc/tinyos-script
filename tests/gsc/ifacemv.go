package main

type Reader interface{ Read() int }
type Writer interface{ Write(int) int }
type RW interface {
	Reader
	Writer
}

type Box struct{ n int }

func (b *Box) Read() int       { return b.n }
func (b *Box) Write(d int) int { b.n += d; return b.n }

type Holder struct {
	F func() int
}

func main() {
	a := &Box{n: 3}
	b := &Box{n: 10}
	var rw RW = a

	f := rw.Read
	println(f())
	w := rw.Write
	println(w(2))
	println(f())

	var r Reader = b
	g := r.Read
	println(g())

	h := Holder{F: rw.Read}
	println(h.F())

	fs := []func() int{rw.Read, r.Read}
	println(fs[0]())
	println(fs[1]())
}
