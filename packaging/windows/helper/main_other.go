//go:build !windows

package main

import (
	"fmt"
	"os"
)

// The helper only runs on Windows; this keeps `go test` / `go vet` working
// for the portable parts (config validation, pipe protocol) elsewhere.
func main() {
	fmt.Fprintln(os.Stderr, "burrow-helper runs on Windows only")
	os.Exit(1)
}
