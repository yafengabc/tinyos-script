package main

func main() {
	keep := "hi" + "there"
	s := ""
	for i := 0; i < 300; i++ {
		s = s + "ab"
	}
	println(len(s))
	println(s[0:4])
	println(s[596:600])
	println(keep)
}
