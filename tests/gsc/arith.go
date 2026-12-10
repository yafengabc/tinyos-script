package main

func add(a, b int) int {
	return a + b
}

func fib(n int) int {
	a, b := 0, 1
	for i := 0; i < n; i++ {
		a, b = b, a+b
	}
	return a
}

func main() {
	println(add(20, 22))
	println(fib(20))
	s := 0
	for i := 1; i <= 10; i++ {
		s += i
	}
	println(s)
}
