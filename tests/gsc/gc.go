package main

func main() {
	total := 0
	for i := 0; i < 20000; i++ {
		s := make([]int, 32)
		s[0] = i
		s[31] = i * 2
		total += s[0] + s[31]
	}
	println(total)
}
