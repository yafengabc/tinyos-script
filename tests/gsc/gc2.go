package main

func main() {
	a := make([]int, 64)
	b := make([]int, 64)
	for i := 0; i < 64; i++ {
		a[i] = i
		b[i] = i * 2
	}
	for i := 0; i < 20000; i++ {
		t := make([]int, 16)
		t[0] = i
		if i%2 == 0 {
			a[i%64] += t[0]
		} else {
			b[i%64] += t[0]
		}
	}
	sum := 0
	for i := 0; i < 64; i++ {
		sum += a[i] + b[i]
	}
	println(sum)
}
