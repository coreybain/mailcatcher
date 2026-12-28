package capture

import (
	"fmt"
	"math"
	"strconv"
	"strings"

	"golang.org/x/image/colornames"
)

// Color is a paint a mail app would show. Known is false when the email sets it
// somewhere the preview can't follow, such as a picture or a style block.
type Color struct {
	R, G, B float64 // 0 to 255
	A       float64
	Known   bool
	Picture bool
}

func rgb(r, g, b float64) Color { return Color{R: r, G: g, B: b, A: 1, Known: true} }

func (c Color) Hex() string {
	return fmt.Sprintf("#%02x%02x%02x", int(math.Round(c.R)), int(math.Round(c.G)), int(math.Round(c.B)))
}

// HSL returns the hue in degrees, then saturation and lightness from 0 to 1.
func (c Color) HSL() (h, s, l float64) {
	r, g, b := c.R/255, c.G/255, c.B/255
	hi, lo := max(r, g, b), min(r, g, b)
	l = (hi + lo) / 2
	d := hi - lo
	if d == 0 {
		return 0, 0, l
	}
	s = d / (1 - math.Abs(2*l-1))
	switch hi {
	case r:
		h = math.Mod((g-b)/d, 6)
	case g:
		h = (b-r)/d + 2
	default:
		h = (r-g)/d + 4
	}
	if h < 0 {
		h += 6
	}
	return h * 60, s, l
}

func fromHSL(h, s, l float64) Color {
	h = math.Mod(math.Mod(h, 360)+360, 360) / 60
	c := (1 - math.Abs(2*l-1)) * s
	x, m := c*(1-math.Abs(math.Mod(h, 2)-1)), l-c/2
	p := [][3]float64{{c, x, 0}, {x, c, 0}, {0, c, x}, {0, x, c}, {x, 0, c}, {c, 0, x}}[int(h)%6]
	return rgb(math.Round((p[0]+m)*255), math.Round((p[1]+m)*255), math.Round((p[2]+m)*255))
}

func (c Color) over(under Color) Color {
	if c.A >= 1 || !under.Known {
		if c.A < 1 {
			return under
		}
		return c
	}
	mix := func(a, b float64) float64 { return a*c.A + b*(1-c.A) }
	return rgb(mix(c.R, under.R), mix(c.G, under.G), mix(c.B, under.B))
}

func (c Color) luminance() float64 {
	f := func(v float64) float64 {
		if v /= 255; v <= .04045 {
			return v / 12.92
		}
		return math.Pow((v+.055)/1.055, 2.4)
	}
	return .2126*f(c.R) + .7152*f(c.G) + .0722*f(c.B)
}

// contrast is the WCAG 2 ratio, from 1 to 21.
func contrast(a, b Color) float64 {
	x, y := a.luminance(), b.luminance()
	return (max(x, y) + .05) / (min(x, y) + .05)
}

// passing finds the closest lightness of the same hue that is readable. The app
// repeats this for the appearance on screen, so both step in hundredths.
func passing(text, background Color, need float64) Color {
	h, s, l := text.HSL()
	step, last := .01, rgb(255, 255, 255)
	if background.luminance() > .18 {
		step, last = -.01, rgb(0, 0, 0)
	}
	for i := range 101 {
		t := l + step*float64(i)
		if t < 0 || t > 1 {
			break
		}
		if c := fromHSL(h, s, t); contrast(c, background) >= need {
			return c
		}
	}
	return last
}

// parseColor reads the forms the sanitizer lets through. Transparent is known,
// with no opacity.
func parseColor(value string) (Color, bool) {
	value = strings.ToLower(strings.TrimSpace(value))
	if value == "transparent" {
		return Color{Known: true}, true
	}
	if hex, ok := strings.CutPrefix(value, "#"); ok {
		return parseHex(hex)
	}
	if c, ok := colornames.Map[value]; ok {
		return rgb(float64(c.R), float64(c.G), float64(c.B)), true
	}
	kind, rest, ok := strings.Cut(value, "(")
	if !ok || !strings.HasSuffix(rest, ")") {
		return Color{}, false
	}
	part := strings.FieldsFunc(strings.TrimSuffix(rest, ")"), func(r rune) bool { return r == ',' || r == ' ' || r == '/' })
	if len(part) != 3 && len(part) != 4 {
		return Color{}, false
	}
	var v [4]float64
	v[3] = 1
	for i, p := range part {
		number, percent := strings.CutSuffix(p, "%")
		n, err := strconv.ParseFloat(strings.TrimSuffix(number, "deg"), 64)
		if err != nil || math.IsNaN(n) || math.IsInf(n, 0) {
			return Color{}, false
		}
		switch {
		case percent && (i == 3 || strings.HasPrefix(kind, "hsl")):
			n /= 100
		case percent:
			n *= 2.55
		}
		v[i] = n
	}
	unit := func(n float64) float64 { return min(max(n, 0), 1) }
	var c Color
	switch strings.TrimSuffix(kind, "a") {
	case "rgb":
		c = rgb(unit(v[0]/255)*255, unit(v[1]/255)*255, unit(v[2]/255)*255)
	case "hsl":
		c = fromHSL(v[0], unit(v[1]), unit(v[2]))
	default:
		return Color{}, false
	}
	c.A = unit(v[3])
	return c, true
}

func parseHex(hex string) (Color, bool) {
	if len(hex) == 3 || len(hex) == 4 {
		var wide strings.Builder
		for _, r := range hex {
			wide.WriteString(strings.Repeat(string(r), 2))
		}
		hex = wide.String()
	}
	if len(hex) == 6 {
		hex += "ff"
	}
	n, err := strconv.ParseUint(hex, 16, 32)
	if len(hex) != 8 || err != nil {
		return Color{}, false
	}
	c := rgb(float64(n>>24&255), float64(n>>16&255), float64(n>>8&255))
	c.A = float64(n&255) / 255
	return c, true
}
