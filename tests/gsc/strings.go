package main

func note(s string) {
	println(s)
}

func main() {
	a := "foo"
	b := "bar"
	c := a + b
	println(c)
	println(len(c))
	println(c == "foobar")
	println(c[3])

	s := "hello world"
	println(s[0:5])
	println(s[6:])
	println(s[:5])
	println(len(s[0:0]))

	t := "a" + "b" + "c"
	println(t)
	d := s[0:5] + "!"
	println(d)
	n := 2
	println(t[n:])

	m := make(map[string]int)
	m[a+b] = 7
	println(m["foobar"])

	acc := ""
	for i := 0; i < 3; i++ {
		acc = acc + "x"
	}
	println(acc)
	println(len(acc))

	u := ""
	for i := 0; i < 3; i++ {
		u += "y"
	}
	println(u)
	println(len(u))

	var z string
	println(z)
	println(len(z))
	println(z == "")
	println(z + "q")
	println("q" + z)
	z += "z"
	println(z)
	println(len(z))

	defer note(a + "-done")
}
