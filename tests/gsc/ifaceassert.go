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

func main() {
	b := &Box{n: 3}
	var rw RW = b

	r, ok := rw.(Reader)
	println(ok)
	println(r.Read())

	w := rw.(Writer)
	println(w.Write(2))

	switch v := rw.(type) {
	case RW:
		println("rw")
		println(v.Read())
	case Reader:
		println("reader")
	}

	switch v := rw.(type) {
	case Reader:
		println("reader-first")
		println(v.Read())
	case Writer:
		println("writer-first")
	}
}
