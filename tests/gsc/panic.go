package main

func check() {
	if recover() != nil {
		println("recovered")
	}
}

func note(v int) { println("note", v) }

func zero() int {
	defer check()
	panic(3)
}

func level2() {
	defer note(2)
	panic("boom")
}

func level1() {
	defer note(1)
	level2()
	println("level1 after")
}

func main() {
	println(zero())
	println("after zero")

	defer check()
	println("before")
	level1()
	println("main after")
}
