package main

func main() {
	s := make([]int, 4)
	s[0] = 10
	s[1] = 20
	s[2] = 30
	s[3] = 40
	println(len(s))
	println(cap(s))
	t := append(s, 50)
	println(len(t))
	println(t[4])
	println(t[0])
	total := 0
	for i := 0; i < len(t); i++ {
		total += t[i]
	}
	println(total)
	u := []int{7, 8, 9}
	println(u[1])
	println(len(u))
}
