package main

func main() {
	m := make(map[string]int)
	m["a"] = 1
	m["b"] = 2
	m["a"] += 10
	println(m["a"])
	println(m["b"])
	println(m["c"])
	println(len(m))
	delete(m, "b")
	println(len(m))
	println(m["b"])
	n := map[string]int{"x": 7, "y": 8}
	println(n["x"] + n["y"])
	println(len(n))
	var z map[string]int
	println(z["q"])
	println(len(z))
}
