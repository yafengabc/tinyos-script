package main

var counter = 5
var name = "init"

func init() {
	counter += 10
	println("init")
}

func main() {
	println(counter)
	println(name)
}
