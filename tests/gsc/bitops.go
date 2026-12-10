package main

func main() {
	a := 0xF0
	b := 0x0F
	println(a & b)
	println(a | b)
	println(a ^ b)
	println(a &^ b)
	println(^a)

	println(1 << 4)
	println(256 >> 4)
	println(-8 >> 1)
	n := 4
	println(1 << n)
	m := 1
	big := 32
	println(m << big)
	println(-8 >> big)
	println(-8 >> m)

	x := 6
	x &= 3
	println(x)
	x |= 8
	println(x)
	x ^= 1
	println(x)
	x <<= 2
	println(x)
	x >>= 1
	println(x)
	x &^= 2
	println(x)
}
