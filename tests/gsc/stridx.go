package main

func main() {
	s := "abc"
	println(s[0])
	println(s[2])
	n := 0
	for i := 0; i < len(s); i++ {
		n += int(s[i])
	}
	println(n)
}
