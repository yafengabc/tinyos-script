package main

func fact(n int) int {
	if n <= 1 {
		return 1
	}
	return n * fact(n-1)
}

func main() {
	println(fact(5))
	s := "hello"
	println(s)
	println(len(s))
	if s == "hello" {
		println(1)
	} else {
		println(0)
	}
	println(!false)
	println(true)
}
