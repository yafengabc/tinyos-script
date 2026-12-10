package main

func main() {
	m := map[string]int{"a": 1}
	v, ok := m["a"]
	println(v)
	println(ok)
	v2, ok2 := m["z"]
	println(v2)
	println(ok2)
	_, ok3 := m["a"]
	println(ok3)
	w := 0
	if x, found := m["a"]; found {
		w = x
	}
	println(w)

	var nilm map[string]int
	n, ok4 := nilm["n"]
	println(n)
	println(ok4)

	a, b := 1, 2
	a, c := b+1, 4
	println(a)
	println(c)
}
