package main

import (
	"errors"
	"fmt"
)

// This case only runs with `gsc -tags`.  The untagged encoding stores the
// message handle as `offset+1`, which the conservative collector cannot match
// against a block payload, so the message can be freed and reused while the
// error value is still live.  Tagged images store the handle directly and the
// collector masks the tag before marking.
func main() {
	msg := "stable " + "message " + "12345"
	e := errors.New(msg)
	e2 := fmt.Errorf("value=%d", 7)
	s := ""
	for i := 0; i < 200; i++ {
		s = s + "ab"
	}
	println(e.Error())
	println(e2.Error())
	println(len(s))
}
