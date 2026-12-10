package main

func divmod(a, b int) (q, r int) {
	q = a / b
	r = a % b
	return
}

func pair() (a, b int) {
	return 3, 4
}

func bump(p *int) {
	*p = *p + 1
}

func deferred() (n int) {
	defer bump(&n)
	return 5
}

func bareDeferred() (n int) {
	defer bump(&n)
	n = 7
	return
}

func sliceResult() (s []int, n int) {
	s = []int{1, 2, 3}
	n = len(s)
	return
}

func main() {
	q, r := divmod(7, 2)
	println(q)
	println(r)
	a, b := pair()
	println(a + b)
	println(deferred())
	println(bareDeferred())
	s, n := sliceResult()
	println(n)
	println(s[2])
}
