// probe opens a Tandem device through a node's web bridge, like the web app
// does, and saves what it receives so ffprobe can check it decodes.
//
//	go run ./tools/probe -node http://localhost:48480 -target phone:SERIAL -frames 90 -out /tmp/x.h264
//	  [-move 0.5,0.5] [-click 0.5,0.5] [-text hi] [-nav 1]
package main

import (
	"context"
	"encoding/binary"
	"flag"
	"fmt"
	"math"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/coder/websocket"
)

func main() {
	node := flag.String("node", "http://localhost:48480", "node URL")
	target := flag.String("target", "", "device id from /api/devices")
	frames := flag.Int("frames", 60, "frames to receive")
	out := flag.String("out", "", "save Annex-B stream here")
	move := flag.String("move", "", "x,y to move the pointer to after the first frame")
	click := flag.String("click", "", "x,y to click after the first frame")
	text := flag.String("text", "", "text to type after the first frame")
	nav := flag.Int("nav", -1, "phone nav key after the first frame")
	swipe := flag.String("swipe", "", "x1,y1,x2,y2 drag after the first frame")
	keyCode := flag.Int("key", -1, "mac key code to press (with Shift) after the first frame")
	flag.Parse()
	key := os.Getenv("TANDEM_KEY")
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
	defer cancel()
	url := strings.Replace(*node, "http", "ws", 1) + "/ws/view?target=" + *target
	start := time.Now()
	c, _, err := websocket.Dial(ctx, url, &websocket.DialOptions{HTTPHeader: http.Header{"X-Tandem-Key": {key}}})
	if err != nil {
		fail(err)
	}
	defer c.CloseNow()
	c.SetReadLimit(64 << 20)
	var f *os.File
	if *out != "" {
		f, _ = os.Create(*out)
		defer f.Close()
	}
	got, keys, bytes := 0, 0, 0
	var first time.Duration
	for got < *frames {
		typ, data, err := c.Read(ctx)
		if err != nil {
			fail(fmt.Errorf("after %d frames: %w", got, err))
		}
		if typ == websocket.MessageText {
			fmt.Println("status:", string(data))
			if strings.Contains(string(data), `"error"`) {
				os.Exit(1)
			}
			continue
		}
		if got == 0 {
			first = time.Since(start)
		}
		got++
		bytes += len(data)
		if data[0] == 0x01 {
			keys++
		}
		if f != nil {
			f.Write(data[9:])
		}
		if got == 1 {
			send := func(t byte, p []byte) { c.Write(ctx, websocket.MessageBinary, append([]byte{t}, p...)) }
			if *move != "" {
				x, y := xy(*move)
				send(0x20, f32(x, y))
			}
			if *click != "" {
				x, y := xy(*click)
				send(0x20, f32(x, y))
				send(0x21, append(append([]byte{0}, f32(x, y)...), 1))
				send(0x22, append(append([]byte{0}, f32(x, y)...), 1))
			}
			if *text != "" {
				send(0x30, []byte(*text))
			}
			if *swipe != "" {
				p := strings.Split(*swipe, ",")
				x1, y1 := xy(p[0] + "," + p[1])
				x2, y2 := xy(p[2] + "," + p[3])
				send(0x20, f32(x1, y1))
				send(0x21, append(append([]byte{0}, f32(x1, y1)...), 1))
				for i := 1; i <= 12; i++ {
					k := float32(i) / 12
					time.Sleep(16 * time.Millisecond)
					send(0x20, f32(x1+(x2-x1)*k, y1+(y2-y1)*k))
				}
				send(0x22, append(append([]byte{0}, f32(x2, y2)...), 1))
			}
			if *keyCode >= 0 {
				k := make([]byte, 8)
				binary.BigEndian.PutUint16(k, uint16(*keyCode))
				binary.BigEndian.PutUint32(k[2:], 1<<17)
				send(0x24, k)
				send(0x25, k[:6])
			}
			if *nav >= 0 {
				send(0x31, []byte{byte(*nav)})
			}
		}
	}
	el := time.Since(start) - first
	fmt.Printf("ok: %d frames (%d key) %.1f KB, first frame after %v, %.1f fps\n", got, keys, float64(bytes)/1024,
		first.Round(time.Millisecond), float64(got-1)/el.Seconds())
}

func xy(s string) (float32, float32) {
	a, b, _ := strings.Cut(s, ",")
	x, _ := strconv.ParseFloat(a, 32)
	y, _ := strconv.ParseFloat(b, 32)
	return float32(x), float32(y)
}

func f32(vals ...float32) []byte {
	b := make([]byte, 4*len(vals))
	for i, v := range vals {
		binary.BigEndian.PutUint32(b[i*4:], math.Float32bits(v))
	}
	return b
}

func fail(err error) {
	fmt.Fprintln(os.Stderr, "probe:", err)
	os.Exit(1)
}
