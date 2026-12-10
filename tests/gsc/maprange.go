package main

func main() {
	m := map[string]int{"a": 1, "b": 2, "c": 3}
	n := 0
	sum := 0
	found := 0
	for k, v := range m {
		n++
		sum += v
		if k == "a" {
			found = v
		}
	}
	println(n)
	println(sum)
	println(found)

	only := 0
	for k := range m {
		if k != "" {
			only++
		}
	}
	println(only)

	empty := make(map[string]int)
	count := 0
	for range empty {
		count++
	}
	println(count)

	var nilm map[string]int
	total := 0
	for _, v := range nilm {
		total += v
	}
	println(total)

	skipped := 0
	for _, v := range m {
		if v == 2 {
			continue
		}
		skipped++
	}
	println(skipped)
}
