package main

var gs = []int{1, 2, 3}

func main() {
	for i := 0; i < 2000; i++ {
		s := make([]int, 32)
		s[0] = i
	}
	println(gs[0] + gs[1] + gs[2])
	println(len(gs))
}
