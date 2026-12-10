package main

import (
	"errors"
	"fmt"
)

type MyErr struct{ s string }

func (m *MyErr) Error() string { return m.s }

func wrapChain() {
	inner := errors.New("inner")
	mid := fmt.Errorf("mid: %w", inner)
	outer := fmt.Errorf("outer: %w", mid)
	println(outer.Error())
	u1 := errors.Unwrap(outer)
	println(u1.Error())
	u2 := errors.Unwrap(u1)
	println(u2.Error())
	if errors.Unwrap(u2) == nil {
		println("end")
	}
}

func custom() {
	e := fmt.Errorf("custom: %w", &MyErr{s: "mine"})
	println(e.Error())
	println(errors.Unwrap(e).Error())
}

func verbs() {
	s := "hi"
	println(fmt.Errorf("%s %d %x %X %c %t", s, -7, 255, 255, 90, true).Error())
	println(fmt.Errorf("%04d|%-4d|%05x|%5s|%-5s|", 7, 7, 31, "a", "b").Error())
	println(fmt.Errorf("%3d|%-3d|%03d|%3d", 5, 5, 5, -5).Error())
	println(fmt.Errorf("%2x|%-2x|%02x", 5, 5, 5).Error())
	println(fmt.Errorf("%3c|%-3c|", 65, 66).Error())
	println(fmt.Errorf("%v|%v|%v|%v", 0, -5, true, false).Error())
	println(fmt.Errorf("%d|%d|%x", 0, -2147483648, -1).Error())
	println(fmt.Errorf("100%% %s", "ok").Error())
	println(fmt.Errorf("").Error())
}

func nilWrap() {
	var e error
	x := fmt.Errorf("x: %w", e)
	println(x.Error())
	if errors.Unwrap(x) == nil {
		println("no-unwrap")
	}
}

func main() {
	e := fmt.Errorf("bad %d", 42)
	println(e.Error())
	if errors.Unwrap(e) == nil {
		println("plain")
	}
	wrapChain()
	custom()
	verbs()
	nilWrap()
}
