package main

func main() {
	for x := 1; x <= 3; x++ {
		switch x {
		case 1:
			println(1)
			fallthrough
		case 2:
			println(2)
		case 3:
			println(3)
			fallthrough
		default:
			println(9)
		}
	}
}
