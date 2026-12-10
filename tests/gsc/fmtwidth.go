package main

import "fmt"

func main() {
	fmt.Printf("%d|%4d|%04d|%-4d|\n", 42, 42, 42, 42)
	fmt.Printf("%d|%4d|%05d|%06d|\n", -42, -42, -42, -42)
	fmt.Printf("%x|%X|%08x|%4x|\n", 255, 255, 255, 255)
	fmt.Printf("%x|%08x|\n", -1, -1)
	fmt.Printf("%c%c%c|%3c|%-3c|\n", 97, 98, 99, 90, 90)
	fmt.Printf("%s|%6s|%-6s|\n", "hi", "hi", "hi")
	fmt.Printf("%d %s %v %t %%\n", 7, "x", 9, true)
	fmt.Printf("%02x %02x %02x\n", 1, 15, 16)
	fmt.Printf("%d|%d|%d\n", 0, 2147483647, -2147483648)
}
