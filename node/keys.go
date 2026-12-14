package main

// macKeys maps macOS virtual key codes (the protocol's key codes) to Linux
// evdev codes and Windows virtual keys. Modifiers are mapped by position:
// Command is the Super/Windows key, Option is Alt.
var macKeys = map[uint16]struct{ evdev, vk uint16 }{
	0: {30, 'A'}, 1: {31, 'S'}, 2: {32, 'D'}, 3: {33, 'F'}, 4: {35, 'H'}, 5: {34, 'G'},
	6: {44, 'Z'}, 7: {45, 'X'}, 8: {46, 'C'}, 9: {47, 'V'}, 10: {86, 0xE2}, 11: {48, 'B'},
	12: {16, 'Q'}, 13: {17, 'W'}, 14: {18, 'E'}, 15: {19, 'R'}, 16: {21, 'Y'}, 17: {20, 'T'},
	18: {2, '1'}, 19: {3, '2'}, 20: {4, '3'}, 21: {5, '4'}, 22: {7, '6'}, 23: {6, '5'},
	24: {13, 0xBB}, 25: {10, '9'}, 26: {8, '7'}, 27: {12, 0xBD}, 28: {9, '8'}, 29: {11, '0'},
	30: {27, 0xDD}, 31: {24, 'O'}, 32: {22, 'U'}, 33: {26, 0xDB}, 34: {23, 'I'}, 35: {25, 'P'},
	36: {28, 0x0D}, 37: {38, 'L'}, 38: {36, 'J'}, 39: {40, 0xDE}, 40: {37, 'K'}, 41: {39, 0xBA},
	42: {43, 0xDC}, 43: {51, 0xBC}, 44: {53, 0xBF}, 45: {49, 'N'}, 46: {50, 'M'}, 47: {52, 0xBE},
	48: {15, 0x09}, 49: {57, 0x20}, 50: {41, 0xC0}, 51: {14, 0x08}, 53: {1, 0x1B},
	57: {58, 0x14},
	65: {83, 0x6E}, 67: {55, 0x6A}, 69: {78, 0x6B}, 71: {69, 0x90}, 75: {98, 0x6F}, 76: {96, 0x0D},
	78: {74, 0x6D}, 81: {117, 0x92},
	82: {82, 0x60}, 83: {79, 0x61}, 84: {80, 0x62}, 85: {81, 0x63}, 86: {75, 0x64}, 87: {76, 0x65},
	88: {77, 0x66}, 89: {71, 0x67}, 91: {72, 0x68}, 92: {73, 0x69},
	96: {63, 0x74}, 97: {64, 0x75}, 98: {65, 0x76}, 99: {61, 0x72}, 100: {66, 0x77}, 101: {67, 0x78},
	103: {87, 0x7A}, 105: {183, 0x7C}, 107: {184, 0x7D}, 109: {68, 0x79}, 111: {88, 0x7B}, 113: {185, 0x7E},
	114: {110, 0x2D}, 115: {102, 0x24}, 116: {104, 0x21}, 117: {111, 0x2E}, 118: {62, 0x73}, 119: {107, 0x23},
	120: {60, 0x71}, 121: {109, 0x22}, 122: {59, 0x70},
	123: {105, 0x25}, 124: {106, 0x27}, 125: {108, 0x28}, 126: {103, 0x26},
}

// Modifier keys arrive as flags on every key event; their own key codes are ignored.
var macModifierCodes = map[uint16]bool{54: true, 55: true, 56: true, 58: true, 59: true, 60: true, 61: true, 62: true, 63: true}

type modifier struct {
	flag      uint32
	evdev, vk uint16
}

var modifiers = []modifier{
	{flagShift, 42, 0x10}, {flagControl, 29, 0x11}, {flagOption, 56, 0x12}, {flagCommand, 125, 0x5B},
}

// Windows keys that need KEYEVENTF_EXTENDEDKEY.
var extendedVK = map[uint16]bool{0x21: true, 0x22: true, 0x23: true, 0x24: true, 0x25: true, 0x26: true,
	0x27: true, 0x28: true, 0x2D: true, 0x2E: true, 0x6F: true, 0x5B: true}

// scrollNotches converts protocol scroll points (18 points per wheel notch on
// the Mac viewer) to 120ths of a notch, the unit Linux hi-res and Windows use.
func scrollNotches(points float32) int32 { return int32(points * 120 / 18) }

// charKey maps typed ASCII to a US-layout key code and whether it needs Shift.
func charKey(r rune) (code uint16, shift bool, ok bool) {
	const plain = "asdfhgzxcv\x00bqweryt123465=97-80]ou[ip\nlj'k;\\,/nm.\t `"
	const shifted = "ASDFHGZXCV\x00BQWERYT!@#$^%+(&_*)}OU{IP\x00LJ\"K:|<?NM>\x00\x00~"
	if r == 0 || r > 127 {
		return 0, false, false
	}
	for i, c := range plain {
		if c == r {
			return uint16(i), false, true
		}
	}
	for i, c := range shifted {
		if c == r {
			return uint16(i), true, true
		}
	}
	return 0, false, false
}
