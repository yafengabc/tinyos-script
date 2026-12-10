package main

import "fmt"

func main() {
	var last error
	for i := 0; i < 500; i++ {
		last = fmt.Errorf("item %d: %s", i, "ok")
	}
	println(last.Error())
}
