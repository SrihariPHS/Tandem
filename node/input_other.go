//go:build !linux && !windows

package main

import "errors"

// On macOS the Tandem app (or MiniCastHost) shares the screen; this node
// only bridges to it.
func newInjector() (Injector, error) {
	return nil, errors.New("not supported here")
}
