package main

import (
	"errors"
	"fmt"
)

var ErrSentinel = errors.New("sentinel")

type MyErr struct{ code int }

func (e *MyErr) Error() string { return "my" }

func main() {
	plain := errors.New("x")
	println(errors.Is(plain, plain))
	println(errors.Is(plain, errors.New("x")))
	println(errors.Is(nil, nil))
	println(errors.Is(plain, nil))

	w := fmt.Errorf("wrap %w", ErrSentinel)
	println(errors.Is(w, ErrSentinel))
	println(errors.Is(w, w))
	println(errors.Is(fmt.Errorf("w2 %w", w), ErrSentinel))

	custom := &MyErr{code: 7}
	ce := fmt.Errorf("c %w", custom)
	var target *MyErr
	println(errors.As(ce, &target))
	if target != nil {
		println(target.code)
	}
	println(errors.As(plain, &target))

	var e2 error
	println(errors.As(ce, &e2))
	if e2 != nil {
		println(e2.Error())
	}

	println(errors.As(custom, &target))
	if target != nil {
		println(target.code)
	}
}
