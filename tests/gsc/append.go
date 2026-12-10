package main

func main() {
	s := []int{}
	for i := 0; i < 200; i++ {
		s = append(s, i)
	}
	sum := 0
	for i := 0; i < len(s); i++ {
		sum += s[i]
	}
	println(len(s))
	println(sum)
}
