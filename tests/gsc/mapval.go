package main

type P struct {
	X, Y int
}

func main() {
	m := make(map[string]string)
	m["a"] = "hi"
	println(m["a"])
	pm := map[string]P{"p": {3, 4}}
	q := pm["p"]
	println(q.X + q.Y)
	sm := make(map[string][]int)
	sm["s"] = []int{7, 8}
	t := sm["s"]
	println(t[1])
}
