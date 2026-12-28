package agent

import (
	"bytes"
	"image"
	"image/jpeg"
	"image/png"

	"golang.org/x/image/draw"
)

const (
	// Models scale larger pictures down to about this, and some reject more.
	maxPictureEdge = 1568
	maxPicturePix  = 16_000_000
)

// Decoding costs up to 64 MB, so only two run at once.
var decoding = make(chan struct{}, 2)

// PictureSize checks a stored picture without decoding all of it.
func PictureSize(data []byte) bool {
	config, err := png.DecodeConfig(bytes.NewReader(data))
	return err == nil && config.Width > 0 && config.Height > 0 && config.Width <= 16384 && config.Height <= 16384 && config.Width*config.Height <= maxPicturePix
}

// fitPicture returns the picture unchanged when it already fits. Otherwise it
// shrinks it, and prefers JPEG over losing more detail.
func fitPicture(data []byte, limit int) ([]byte, string) {
	if !PictureSize(data) {
		return nil, ""
	}
	decoding <- struct{}{}
	defer func() { <-decoding }()
	source, err := png.Decode(bytes.NewReader(data))
	if err != nil {
		return nil, ""
	}
	size := source.Bounds().Size()
	if max(size.X, size.Y) <= maxPictureEdge && len(data) <= limit {
		return data, "image/png"
	}
	for edge := float64(maxPictureEdge); edge >= 200; edge *= 0.75 {
		scale := min(1, edge/float64(max(size.X, size.Y)))
		target := image.NewRGBA(image.Rect(0, 0, max(1, int(float64(size.X)*scale)), max(1, int(float64(size.Y)*scale))))
		draw.Draw(target, target.Bounds(), image.White, image.Point{}, draw.Src)
		draw.CatmullRom.Scale(target, target.Bounds(), source, source.Bounds(), draw.Over, nil)
		var out bytes.Buffer
		if png.Encode(&out, target) == nil && out.Len() <= limit {
			return out.Bytes(), "image/png"
		}
		out.Reset()
		if jpeg.Encode(&out, target, &jpeg.Options{Quality: 80}) == nil && out.Len() <= limit {
			return out.Bytes(), "image/jpeg"
		}
	}
	return nil, ""
}
