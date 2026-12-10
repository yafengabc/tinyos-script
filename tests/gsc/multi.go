package main

func divmod(a, b int) (int, int) {
	return a / b, a % b
}

func pair() (string, int) {
	return "x", 7
}

func mk() []int {
	return []int{1, 2}
}

func main() {
	q, r := divmod(17, 5)
	println(q)
	println(r)
	s, n := pair()
	println(s)
	println(n)
	a := mk()
	println(len(a))
	println(a[1])
}
