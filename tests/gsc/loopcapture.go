package main

func forClosures() {
	fs := []func() int{}
	for i := 0; i < 3; i++ {
		fs = append(fs, func() int { return i })
	}
	for _, f := range fs {
		println(f())
	}
}

func rangeClosures() {
	gs := []func() int{}
	for _, v := range []int{10, 20, 30} {
		gs = append(gs, func() int { return v })
	}
	for _, f := range gs {
		println(f())
	}
}

func keyValue() {
	ks := []func() int{}
	for k, v := range []int{7, 8} {
		ks = append(ks, func() int { return k*10 + v })
	}
	for _, f := range ks {
		println(f())
	}
}

func mutate() {
	hs := []func() int{}
	for j := 0; j < 2; j++ {
		hs = append(hs, func() int { j++; return j })
	}
	println(hs[0]())
	println(hs[1]())
}

func main() {
	forClosures()
	rangeClosures()
	keyValue()
	mutate()
}
