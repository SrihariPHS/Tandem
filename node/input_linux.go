//go:build linux

package main

import (
	"encoding/binary"
	"errors"
	"os"
	"os/exec"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"
)

// Linux input goes through /dev/uinput as two virtual devices: an absolute
// pointer (like a VM tablet, which libinput maps across the screen) and a
// keyboard. Works on Wayland and X11 alike; needs the input group.
const (
	uiDevCreate  = 0x5501
	uiDevDestroy = 0x5502
	uiDevSetup   = 0x405c5503
	uiAbsSetup   = 0x401c5504
	uiSetEvBit   = 0x40045564
	uiSetKeyBit  = 0x40045565
	uiSetRelBit  = 0x40045566
	uiSetAbsBit  = 0x40045567

	evSyn, evKey, evRel, evAbs = 0, 1, 2, 3
	relHWheel, relWheel        = 6, 8
	relWheelHi, relHWheelHi    = 11, 12
	absMax                     = 32767
)

type uinput struct {
	mu       sync.Mutex
	pointer  *os.File
	keyboard *os.File
	buttons  map[uint16]bool
	keys     map[uint16]bool // held non-modifier keys, released when the viewer leaves
	mods     uint32
	wheel    [2]int32 // leftover hi-res units toward the next whole notch
}

func newInjector() (Injector, error) {
	u := &uinput{buttons: map[uint16]bool{}, keys: map[uint16]bool{}}
	var err error
	if u.pointer, err = makeDevice("Tandem Pointer", func(f *os.File) error {
		for _, bit := range [][2]uintptr{{uiSetEvBit, evKey}, {uiSetEvBit, evAbs}, {uiSetEvBit, evRel}, {uiSetEvBit, evSyn},
			{uiSetKeyBit, 0x110}, {uiSetKeyBit, 0x111}, {uiSetKeyBit, 0x112},
			{uiSetRelBit, relWheel}, {uiSetRelBit, relHWheel}, {uiSetRelBit, relWheelHi}, {uiSetRelBit, relHWheelHi},
			{uiSetAbsBit, 0}, {uiSetAbsBit, 1}} {
			if err := ioctl(f, bit[0], bit[1]); err != nil {
				return err
			}
		}
		for code := uint16(0); code < 2; code++ {
			var abs [28]byte
			binary.LittleEndian.PutUint16(abs[0:], code)
			binary.LittleEndian.PutUint32(abs[12:], absMax) // absinfo.maximum
			if err := ioctlPtr(f, uiAbsSetup, unsafe.Pointer(&abs[0])); err != nil {
				return err
			}
		}
		return nil
	}); err != nil {
		return nil, err
	}
	if u.keyboard, err = makeDevice("Tandem Keyboard", func(f *os.File) error {
		ioctl(f, uiSetEvBit, evKey)
		ioctl(f, uiSetEvBit, evSyn)
		for _, k := range macKeys {
			if err := ioctl(f, uiSetKeyBit, uintptr(k.evdev)); err != nil {
				return err
			}
		}
		for _, m := range modifiers {
			ioctl(f, uiSetKeyBit, uintptr(m.evdev))
		}
		return nil
	}); err != nil {
		u.pointer.Close()
		return nil, err
	}
	time.Sleep(300 * time.Millisecond) // let udev and the compositor pick the devices up
	return u, nil
}

func makeDevice(name string, configure func(*os.File) error) (*os.File, error) {
	f, err := os.OpenFile("/dev/uinput", os.O_WRONLY|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, errors.New("cannot open /dev/uinput; add this user to the input group to allow control")
	}
	if err := configure(f); err != nil {
		f.Close()
		return nil, err
	}
	var setup [92]byte
	binary.LittleEndian.PutUint16(setup[0:], 0x06)   // BUS_VIRTUAL
	binary.LittleEndian.PutUint16(setup[2:], 0x7a6e) // vendor
	binary.LittleEndian.PutUint16(setup[4:], 0x0001)
	copy(setup[8:88], name)
	if err := ioctlPtr(f, uiDevSetup, unsafe.Pointer(&setup[0])); err != nil {
		f.Close()
		return nil, err
	}
	if err := ioctl(f, uiDevCreate, 0); err != nil {
		f.Close()
		return nil, err
	}
	return f, nil
}

func ioctl(f *os.File, req, arg uintptr) error {
	if _, _, e := unix.Syscall(unix.SYS_IOCTL, f.Fd(), req, arg); e != 0 {
		return e
	}
	return nil
}
func ioctlPtr(f *os.File, req uintptr, p unsafe.Pointer) error {
	return ioctl(f, req, uintptr(p))
}

func emit(f *os.File, events ...[3]int32) {
	buf := make([]byte, 0, 24*(len(events)+1))
	for _, e := range append(events, [3]int32{evSyn, 0, 0}) {
		var ev [24]byte // struct input_event on 64-bit: timeval, type, code, value
		binary.LittleEndian.PutUint16(ev[16:], uint16(e[0]))
		binary.LittleEndian.PutUint16(ev[18:], uint16(e[1]))
		binary.LittleEndian.PutUint32(ev[20:], uint32(e[2]))
		buf = append(buf, ev[:]...)
	}
	f.Write(buf)
}

func (u *uinput) Inject(in Input) {
	u.mu.Lock()
	defer u.mu.Unlock()
	at := func() [][3]int32 {
		return [][3]int32{{evAbs, 0, int32(in.X * absMax)}, {evAbs, 1, int32(in.Y * absMax)}}
	}
	switch in.Kind {
	case msgMouseMove:
		emit(u.pointer, at()...)
	case msgMouseDown, msgMouseUp:
		btn := uint16(0x110 + []int{0, 1, 2}[in.Button]) // left, right, middle
		down := in.Kind == msgMouseDown
		u.buttons[btn] = down
		emit(u.pointer, append(at(), [3]int32{evKey, int32(btn), b2i(down)})...)
	case msgScroll:
		var events [][3]int32
		for i, d := range []float32{in.Y, in.X} {
			units := scrollNotches(d)
			if i == 1 {
				units = -units // positive protocol dx scrolls left; REL_HWHEEL positive is right
			}
			if units == 0 {
				continue
			}
			hi, lo := int32(relWheelHi), int32(relWheel)
			if i == 1 {
				hi, lo = relHWheelHi, relHWheel
			}
			u.wheel[i] += units
			events = append(events, [3]int32{evRel, hi, units})
			if whole := u.wheel[i] / 120; whole != 0 {
				events = append(events, [3]int32{evRel, lo, whole})
				u.wheel[i] -= whole * 120
			}
		}
		if len(events) > 0 {
			emit(u.pointer, events...)
		}
	case msgKeyDown, msgKeyUp:
		if macModifierCodes[in.Code] {
			u.syncMods(in.Flags)
			return
		}
		k, ok := macKeys[in.Code]
		if !ok {
			return
		}
		u.syncMods(in.Flags)
		down := in.Kind == msgKeyDown
		u.keys[k.evdev] = down
		emit(u.keyboard, [3]int32{evKey, int32(k.evdev), b2i(down)})
	case msgText:
		held := u.mods
		for _, r := range in.Text {
			code, shift, ok := charKey(r)
			if !ok {
				typeUnicode(string(r))
				continue
			}
			u.syncMods(map[bool]uint32{true: flagShift}[shift])
			k := macKeys[code].evdev
			emit(u.keyboard, [3]int32{evKey, int32(k), 1})
			emit(u.keyboard, [3]int32{evKey, int32(k), 0})
		}
		u.syncMods(held)
	}
}

// typeUnicode covers characters a US keymap cannot produce (Wayland only).
func typeUnicode(s string) {
	if p, err := exec.LookPath("wtype"); err == nil {
		exec.Command(p, "--", s).Run()
	}
}

// syncMods presses or releases modifier keys so they match the event's flags.
func (u *uinput) syncMods(flags uint32) {
	for _, m := range modifiers {
		want, have := flags&m.flag != 0, u.mods&m.flag != 0
		if want != have {
			emit(u.keyboard, [3]int32{evKey, int32(m.evdev), b2i(want)})
		}
	}
	u.mods = flags & (flagShift | flagControl | flagOption | flagCommand)
}

func (u *uinput) Release() {
	u.mu.Lock()
	defer u.mu.Unlock()
	for btn, down := range u.buttons {
		if down {
			emit(u.pointer, [3]int32{evKey, int32(btn), 0})
		}
	}
	u.buttons = map[uint16]bool{}
	for k, down := range u.keys {
		if down {
			emit(u.keyboard, [3]int32{evKey, int32(k), 0})
		}
	}
	u.keys = map[uint16]bool{}
	u.syncMods(0)
}

func (u *uinput) Close() {
	u.Release()
	for _, f := range []*os.File{u.pointer, u.keyboard} {
		ioctl(f, uiDevDestroy, 0)
		f.Close()
	}
}

func b2i(b bool) int32 {
	if b {
		return 1
	}
	return 0
}
