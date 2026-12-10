package main

import "errors"

type MyErr struct {
	Code int
}

func (e *MyErr) Error() string { return "my-err" }

func fail(code int) error { return &MyErr{code} }

func take(e error) string { return e.Error() }

func main() {
	e := fail(7)
	println(e != nil)
	println(e.Error())
	println(take(&MyErr{9}))

	var nilE error
	println(nilE == nil)
	println(nilE.Error())

	errs := []error{errors.New("a"), &MyErr{1}}
	println(errs[0].Error())
	println(errs[1].Error())

	m := map[string]error{"x": &MyErr{2}}
	println(m["x"].Error())
}
