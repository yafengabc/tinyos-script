package main

func main() {
	m := make(map[int]string)
	m[3] = "c"
	m[1] = "a"
	println(m[3])
	println(m[2] == "")
	println(len(m))
	v, ok := m[1]
	println(v)
	println(ok)
	_, ok2 := m[9]
	println(ok2)
	delete(m, 3)
	println(len(m))
	println(m[3] == "")

	b := map[bool]int{true: 7, false: 2}
	println(b[true] + b[false])
	cnt := 0
	sum := 0
	for _, x := range b {
		cnt++
		sum += x
	}
	println(cnt)
	println(sum)

	n := 5
	pm := make(map[*int]int)
	pm[&n] = 9
	println(pm[&n])
	println(pm[nil])
}
