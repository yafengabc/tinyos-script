package main

func main() {
	s := []int{1, 2, 3, 4}
	sum := 0
	for i, v := range s {
		sum += i * v
	}
	println(sum)
	str := "abc"
	n := 0
	for i := range str {
		n += i
	}
	println(n)
	for _, v := range s {
		n += v
	}
	println(n)
}
