package main

var log [8]int
var n int

func note(v int) {
	log[n] = v
	n++
}

func work(x int) int {
	defer note(10)
	defer note(20)
	if x > 0 {
		defer note(30)
	}
	note(1)
	return x + 1
}

func snapshot() {
	x := 1
	defer note(x)
	x = 2
	note(x)
}

type T struct {
	v int
}

func (t T) Add(x int) {
	note(t.v + x)
}

func (t *T) Set(x int) {
	t.v = x
}

func method() {
	t := T{5}
	defer t.Add(100)
	t.Set(7)
	note(t.v)
}

func multi() (int, int) {
	defer note(99)
	return 3, 4
}

func pair() (int, int) {
	return 8, 9
}

func discard() {
	defer pair()
	note(50)
}

func skip(x int) int {
	if x < 0 {
		defer note(77)
		return -1
	}
	return 0
}

func show(want int) {
	for i := 0; i < want; i++ {
		println(log[i])
	}
}

func main() {
	r := work(5)
	println(r)
	println(n)
	show(4)

	n = 0
	snapshot()
	println(n)
	show(2)

	n = 0
	method()
	println(n)
	show(2)

	n = 0
	a, b := multi()
	println(a + b)
	println(log[0])

	n = 0
	discard()
	println(n)
	println(log[0])

	n = 0
	println(skip(1))
	println(skip(-1))
	println(n)
	println(log[0])
}
