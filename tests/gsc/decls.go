package main

func main() {
	type Local struct {
		X, Y int
	}
	l := Local{3, 4}
	println(l.X + l.Y)

	const k = 3
	const s = "hi"
	println(k)
	println(s)
	const (
		M = 1 << 3
		N = k * 2
	)
	println(M + N)

	println(1, 2, "x")
	print("a", 1)
	println()
	print(1, 2)
	println("!")
	println()
	println("s", "t")
}
