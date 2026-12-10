package main

type Animal interface {
	Name() string
}

type Dog struct{ n string }

func (d Dog) Name() string { return d.n }

type Cat struct{ n string }

func (c Cat) Name() string { return c.n }

func kind(a Animal) {
	switch v := a.(type) {
	case Dog:
		println("dog")
		println(v.Name())
	case Cat:
		println("cat")
		println(v.Name())
	}
}

func nested(a any) {
	switch v := a.(type) {
	case int:
		switch w := any(v).(type) {
		case int:
			println(w + 1)
		}
	case string:
		println(v)
	}
}

func capture(a any) {
	switch v := a.(type) {
	case int:
		f := func() int { return v + 1 }
		println(f())
	case string:
		f := func() string { return v + "!" }
		println(f())
	}
}

func multi(a any) {
	switch v := a.(type) {
	case nil, int:
		println("nil-or-int")
		if v != nil {
			println("has-value")
		}
	case bool, string:
		println("bool-or-string")
	default:
		println("default")
	}
}

func breaking(a any) {
	switch a.(type) {
	case int:
		println("before")
		break
		println("after")
	default:
		println("def")
	}
	println("done")
}

func inLit(a any) {
	f := func(x any) {
		switch v := x.(type) {
		case int:
			println(v * 2)
		}
	}
	f(a)
}

func typedNil() {
	var p *Dog
	var a any = p
	switch v := a.(type) {
	case *Dog:
		if v == nil {
			println("nil-dog")
		}
	case nil:
		println("nil-iface")
	}

	var b any = 1
	switch v := b.(type) {
	case any:
		if v != nil {
			println("any")
		}
	}

	var c any
	switch c.(type) {
	case int:
		println("int")
	default:
		println("nil-default")
	}
}

func main() {
	kind(Dog{n: "rex"})
	kind(Cat{n: "tom"})
	nested(5)
	nested("hi")
	capture(7)
	capture("x")
	multi(nil)
	multi(3)
	multi(true)
	multi([]int{1})
	breaking(1)
	breaking("s")
	inLit(6)
	typedNil()
}
