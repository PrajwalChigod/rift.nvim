package main

import (
	"fmt"
	"strings"

	"github.com/google/uuid"
)

// Greet is here for the definition and hover cases.
func Greet(name string) string {
	return "hello " + strings.ToUpper(name)
}

func main() {
	id := uuid.New()
	fmt.Println(Greet("rift"), id.String())

	// Planted on purpose: the suite asserts gopls reports it.
	undefinedFunction()
}
