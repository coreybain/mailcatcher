package diff

import "slices"

// alike scores two parts from 0, unrelated, to 100, the same.
func alike(a, b *part) int {
	if a.kind != b.kind {
		return 0
	}
	switch a.kind {
	case picture:
		switch {
		case a.key == b.key:
			return 100
		case isLogo(a) != isLogo(b):
			return 0
		case a.text != "" && a.text == b.text:
			return 80
		}
		return 30
	case row:
		if a.text == b.text {
			return 100
		}
		if a.mask == b.mask {
			return 95
		}
		x, y := a.cells[0], b.cells[0]
		if x.text == y.text && x.text != "" {
			return 80
		}
		if n := overlap(wordSet(x.text), wordSet(y.text)); n >= 50 {
			return n * 6 / 10
		}
		return 0
	}
	if a.text == b.text {
		return 100
	}
	if a.mask == b.mask {
		return 95
	}
	n := overlap(a.words, b.words)
	switch {
	case n >= 34:
		return n * 9 / 10
	case a.kind == link && a.links[0].Button() == b.links[0].Button():
		return 28
	case a.node != nil && b.node != nil && heading(a) && a.node.Tag == b.node.Tag:
		return 25
	}
	return 0
}

const (
	maxCells = 160_000
	allCells = 1_000_000
)

type pair struct{ a, b *part }

// align pairs up two versions of a list, in order. The rest was added or removed.
func align(a, b []*part) []pair {
	budget := allCells
	return alignWithin(a, b, &budget)
}

func alignWithin(a, b []*part, budget *int) (pairs []pair) {
	same := func(x, y *part) bool { return x.kind == y.kind && x.text == y.text && x.key == y.key }
	for len(a) > 0 && len(b) > 0 && same(a[0], b[0]) {
		pairs = append(pairs, pair{a[0], b[0]})
		a, b = a[1:], b[1:]
	}
	var tail []pair
	for len(a) > 0 && len(b) > 0 && same(a[len(a)-1], b[len(b)-1]) {
		tail = append(tail, pair{a[len(a)-1], b[len(b)-1]})
		a, b = a[:len(a)-1], b[:len(b)-1]
	}
	slices.Reverse(tail)
	switch cells := len(a) * len(b); {
	case cells == 0:
	case cells <= maxCells && cells <= *budget:
		*budget -= cells
		pairs = append(pairs, bestPairs(a, b)...)
	default:
		pairs = append(pairs, anchored(a, b, budget)...)
	}
	return append(pairs, tail...)
}

func bestPairs(a, b []*part) (pairs []pair) {
	wide := len(b) + 1
	score := make([]int32, (len(a)+1)*wide)
	like := make([]uint8, len(a)*len(b))
	for i := len(a) - 1; i >= 0; i-- {
		for j := len(b) - 1; j >= 0; j-- {
			n := alike(a[i], b[j])
			like[i*len(b)+j] = uint8(n)
			top := max(score[(i+1)*wide+j], score[i*wide+j+1])
			if n > 0 {
				top = max(top, score[(i+1)*wide+j+1]+int32(n))
			}
			score[i*wide+j] = top
		}
	}
	for i, j := 0, 0; i < len(a) && j < len(b); {
		n := int32(like[i*len(b)+j])
		switch {
		case n > 0 && score[i*wide+j] == score[(i+1)*wide+j+1]+n:
			pairs = append(pairs, pair{a[i], b[j]})
			i, j = i+1, j+1
		case score[i*wide+j] == score[(i+1)*wide+j]:
			i++
		default:
			j++
		}
	}
	return pairs
}

// anchored splits a long list at text that appears once on each side.
func anchored(a, b []*part, budget *int) (pairs []pair) {
	type seen struct{ a, b, i, j int }
	at := map[string]*seen{}
	for i, p := range a {
		s := at[p.text]
		if s == nil {
			s = &seen{}
			at[p.text] = s
		}
		s.a, s.i = s.a+1, i
	}
	for j, p := range b {
		if s := at[p.text]; s != nil {
			s.b, s.j = s.b+1, j
		}
	}
	nextA, nextB := 0, 0
	for i, p := range a {
		s := at[p.text]
		if s.a != 1 || s.b != 1 || s.j < nextB || p.kind != b[s.j].kind {
			continue
		}
		if cells := (i - nextA) * (s.j - nextB); cells > 0 && cells <= maxCells && cells <= *budget {
			*budget -= cells
			pairs = append(pairs, bestPairs(a[nextA:i], b[nextB:s.j])...)
		}
		pairs = append(pairs, pair{p, b[s.j]})
		nextA, nextB = i+1, s.j+1
	}
	if cells := (len(a) - nextA) * (len(b) - nextB); cells > 0 && cells <= maxCells && cells <= *budget {
		*budget -= cells
		pairs = append(pairs, bestPairs(a[nextA:], b[nextB:])...)
	}
	return pairs
}
