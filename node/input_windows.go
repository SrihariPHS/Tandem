//go:build windows

package main

import (
	"encoding/binary"
	"sync"
	"syscall"
	"unicode/utf16"
	"unsafe"
)

var (
	user32      = syscall.NewLazyDLL("user32.dll")
	sendInput   = user32.NewProc("SendInput")
	setDPIAware = user32.NewProc("SetProcessDPIAware")
)

const (
	inputMouse, inputKeyboard  = 0, 1
	mMove, mAbsolute, mVirtual = 0x0001, 0x8000, 0x4000
	mWheel, mHWheel            = 0x0800, 0x1000
	kExtended, kUp, kUnicode   = 0x0001, 0x0002, 0x0004
)

// INPUT on 64-bit Windows: type u32, 4 bytes padding, then a 32-byte union.
type winInput [40]byte

func mouseInput(dx, dy int32, data uint32, flags uint32) winInput {
	var in winInput
	binary.LittleEndian.PutUint32(in[0:], inputMouse)
	binary.LittleEndian.PutUint32(in[8:], uint32(dx))
	binary.LittleEndian.PutUint32(in[12:], uint32(dy))
	binary.LittleEndian.PutUint32(in[16:], data)
	binary.LittleEndian.PutUint32(in[20:], flags)
	return in
}

func keyInput(vk, scan uint16, flags uint32) winInput {
	var in winInput
	binary.LittleEndian.PutUint32(in[0:], inputKeyboard)
	binary.LittleEndian.PutUint16(in[8:], vk)
	binary.LittleEndian.PutUint16(in[10:], scan)
	binary.LittleEndian.PutUint32(in[12:], flags)
	return in
}

func send(inputs ...winInput) {
	if len(inputs) > 0 {
		sendInput.Call(uintptr(len(inputs)), uintptr(unsafe.Pointer(&inputs[0])), unsafe.Sizeof(inputs[0]))
	}
}

type winInjector struct {
	mu      sync.Mutex
	buttons map[byte]bool
	keys    map[uint16]bool // held non-modifier keys, released when the viewer leaves
	mods    uint32
}

func newInjector() (Injector, error) {
	setDPIAware.Call() // physical pixels, matching what gdigrab captures
	return &winInjector{buttons: map[byte]bool{}, keys: map[uint16]bool{}}, nil
}

func (w *winInjector) Inject(in Input) {
	w.mu.Lock()
	defer w.mu.Unlock()
	// Absolute coordinates span the virtual desktop (all monitors), like gdigrab "desktop".
	abs := func() (int32, int32) { return int32(in.X * 65535), int32(in.Y * 65535) }
	switch in.Kind {
	case msgMouseMove:
		x, y := abs()
		send(mouseInput(x, y, 0, mMove|mAbsolute|mVirtual))
	case msgMouseDown, msgMouseUp:
		x, y := abs()
		down := in.Kind == msgMouseDown
		flag := [3][2]uint32{{0x2, 0x4}, {0x8, 0x10}, {0x20, 0x40}}[in.Button][b2u(!down)]
		w.buttons[in.Button] = down
		send(mouseInput(x, y, 0, mMove|mAbsolute|mVirtual), mouseInput(0, 0, 0, flag))
	case msgScroll:
		if dy := scrollNotches(in.Y); dy != 0 {
			send(mouseInput(0, 0, uint32(dy), mWheel))
		}
		if dx := scrollNotches(in.X); dx != 0 {
			send(mouseInput(0, 0, uint32(-dx), mHWheel))
		}
	case msgKeyDown, msgKeyUp:
		w.syncMods(in.Flags)
		if macModifierCodes[in.Code] {
			return
		}
		if k, ok := macKeys[in.Code]; ok {
			w.keys[k.vk] = in.Kind == msgKeyDown
			send(vkInput(k.vk, in.Kind == msgKeyUp))
		}
	case msgText:
		var batch []winInput
		for _, u := range utf16.Encode([]rune(in.Text)) {
			batch = append(batch, keyInput(0, u, kUnicode), keyInput(0, u, kUnicode|kUp))
		}
		send(batch...)
	}
}

func vkInput(vk uint16, up bool) winInput {
	var flags uint32
	if extendedVK[vk] {
		flags |= kExtended
	}
	if up {
		flags |= kUp
	}
	return keyInput(vk, 0, flags)
}

func (w *winInjector) syncMods(flags uint32) {
	for _, m := range modifiers {
		want, have := flags&m.flag != 0, w.mods&m.flag != 0
		if want != have {
			send(vkInput(m.vk, !want))
		}
	}
	w.mods = flags & (flagShift | flagControl | flagOption | flagCommand)
}

func (w *winInjector) Release() {
	w.mu.Lock()
	defer w.mu.Unlock()
	for b, down := range w.buttons {
		if down {
			send(mouseInput(0, 0, 0, [3]uint32{0x4, 0x10, 0x40}[b]))
		}
	}
	w.buttons = map[byte]bool{}
	for vk, down := range w.keys {
		if down {
			send(vkInput(vk, true))
		}
	}
	w.keys = map[uint16]bool{}
	w.syncMods(0)
}

func (w *winInjector) Close() { w.Release() }

func b2u(b bool) int {
	if b {
		return 1
	}
	return 0
}
