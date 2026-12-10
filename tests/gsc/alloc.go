package main

func main() {
	a := make([]int, 4)
	println(len(a))
	b := make([]int, 8)
	println(len(b))
	b[0] = 7
	println(b[0])
}
