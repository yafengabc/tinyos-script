package main

type MyInt int

func main() {
	n := 3
	for i := range n {
		print(i)
	}
	println()
	sum := 0
	for i := range 4 {
		sum += i
	}
	println(sum)
	for range 2 {
		print("x")
	}
	println()
	m := 0
	for i := range -2 {
		m += i
	}
	println(m)
	var k MyInt = 3
	for i := range k {
		print(int(i))
	}
	println()
	for i := range n * 2 {
		print(i)
	}
	println()
}
