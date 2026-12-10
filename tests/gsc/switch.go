package main

func main() {
	for i := 0; i < 4; i++ {
		switch i {
		case 0:
			println(10)
		case 1, 2:
			println(20)
		default:
			println(30)
		}
	}
	s := "b"
	switch s {
	case "a":
		println(1)
	case "b":
		println(2)
	default:
		println(3)
	}
	x := 5
	switch {
	case x < 3:
		println(1)
	case x < 10:
		println(2)
	default:
		println(3)
	}
	switch x {
	case 5:
		println(5)
		break
	default:
		println(0)
	}
}
