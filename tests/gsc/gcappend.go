package main

func main() {
	total := 0
	for i := 0; i < 20000; i++ {
		s := []int{}
		s = append(s, i)
		s = append(s, i*2)
		total += s[0] + s[1]
	}
	println(total)
}
