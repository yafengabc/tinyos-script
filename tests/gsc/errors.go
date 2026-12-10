package main

import (
	"errors"
	"fmt"
)

func mayFail(ok bool) error {
	if ok {
		return nil
	}
	return errors.New("boom")
}

func describe(e error) string {
	if e == nil {
		return "nil"
	}
	return e.Error()
}

func main() {
	err := mayFail(false)
	if err != nil {
		println("error:", err.Error())
	}
	e2 := mayFail(true)
	println(e2 == nil)
	e3 := errors.New("")
	println(e3 != nil)
	println(e3.Error() == "")
	fmt.Println(err.Error())
	println(describe(err))
	println(describe(nil))
}
