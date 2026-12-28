package model

import "time"

// Preheader is the text a mail app shows after the subject. Explicit means the
// email sets its own instead of leaving the app to use the first words.
type Preheader struct {
	Text     string `json:"text"`
	Explicit bool   `json:"explicit"`
}

// Action is the one thing a reader probably wants from this email.
type Action struct {
	Code    string `json:"code,omitempty"`
	Link    string `json:"link,omitempty"`
	Label   string `json:"label,omitempty"`
	OneTime bool   `json:"oneTime,omitempty"`
}

// Change describes one difference between two captures. ID names the kind and
// place of the change, so a person can ignore it in later comparisons.
type Change struct {
	ID         string   `json:"id"`
	Op         string   `json:"op"` // removed, changed or added
	Kinds      []string `json:"kinds"`
	Title      string   `json:"title"`
	Before     string   `json:"before,omitempty"`
	After      string   `json:"after,omitempty"`
	Detail     string   `json:"detail,omitempty"`
	Label      string   `json:"label,omitempty"` // short text for an outline
	Name       string   `json:"name"`            // what a list of ignored values calls it
	Path       string   `json:"path,omitempty"`  // element in the newer capture
	BeforePath string   `json:"beforePath,omitempty"`
}

type Template struct {
	ID        string            `json:"id"`
	Project   string            `json:"project"`
	Name      string            `json:"name"`
	Suggested bool              `json:"suggested"`
	Total     int               `json:"total"` // versions, without the ones someone removed
	Versions  []TemplateVersion `json:"versions"`
}

type TemplateVersion struct {
	Number    int       `json:"number"`
	Layout    string    `json:"layout,omitempty"`
	MessageID string    `json:"messageId"` // capture kept for this version
	FirstSeen time.Time `json:"firstSeen"`
	LastSeen  time.Time `json:"lastSeen"`
	Captures  int       `json:"captures"`
	Size      int64     `json:"size"`
	Warnings  int       `json:"warnings"`
	PlainText bool      `json:"plainText"`
	Excluded  bool      `json:"excluded,omitempty"`
}

type Command struct {
	ID          string           `json:"id"`
	Workstation string           `json:"workstation"`
	Kind        string           `json:"kind"`
	Hours       int              `json:"hours,omitempty"`
	State       string           `json:"state"`
	Percent     int              `json:"percent,omitempty"`
	From        string           `json:"from,omitempty"`
	To          string           `json:"to,omitempty"`
	Detail      string           `json:"detail,omitempty"`
	Steps       []DiagnosticStep `json:"steps,omitempty"`
	CreatedAt   time.Time        `json:"createdAt"`
	UpdatedAt   time.Time        `json:"updatedAt"`
}

type DiagnosticStep struct {
	Name   string `json:"name"`  // smtp, capture, space, upload or clock
	State  string `json:"state"` // waiting, running, ok or problem
	Detail string `json:"detail,omitempty"`
	// Hours is set when keeping less mail would fix a lack of space.
	Hours int   `json:"hours,omitempty"`
	Frees int64 `json:"frees,omitempty"`
}

type Simulation struct {
	ID        string            `json:"id"`
	Scenario  string            `json:"scenario"`
	Count     int               `json:"count,omitempty"`
	Seconds   int               `json:"seconds,omitempty"`
	Recipient string            `json:"recipient,omitempty"`
	Host      string            `json:"smtpHost"`
	Port      int               `json:"smtpPort"`
	Left      int               `json:"left"`
	Finished  bool              `json:"finished"`
	ExpiresAt time.Time         `json:"expiresAt"`
	Log       []SimulationEvent `json:"log"`
}

type SimulationEvent struct {
	At   time.Time `json:"at"`
	Text string    `json:"text"`
	Kind string    `json:"kind"` // note, rejected or accepted
}

// FixRequest points an agent at one part of a captured email.
type FixRequest struct {
	ID        string       `json:"id"`
	CreatedAt time.Time    `json:"createdAt"`
	UpdatedAt time.Time    `json:"updatedAt"`
	Status    string       `json:"status"` // open, working, fixed or declined
	Comment   string       `json:"comment"`
	Reply     string       `json:"reply,omitempty"`
	Sent      string       `json:"sent,omitempty"`   // t3, claude, codex, copied
	Thread    string       `json:"thread,omitempty"` // where the agent is working on it
	Email     FixEmail     `json:"email"`
	View      FixView      `json:"view"`
	Selection FixSelection `json:"selection"`
	// Picture is a PNG of the selection with some of its surroundings.
	Picture []byte `json:"picture,omitempty"`
}

type FixEmail struct {
	MessageID   string    `json:"messageId"`
	Project     string    `json:"project"`
	Subject     string    `json:"subject"`
	From        string    `json:"from"`
	To          string    `json:"to"`
	CapturedAt  time.Time `json:"capturedAt"`
	Workstation string    `json:"workstation"`
	Environment string    `json:"environment,omitempty"`
	Run         string    `json:"run,omitempty"`
	RunName     string    `json:"runName,omitempty"`
	RunNumber   int       `json:"runNumber,omitempty"`
	Template    string    `json:"template,omitempty"`
	Version     int       `json:"version,omitempty"`
	Tags        []string  `json:"tags,omitempty"`
	Links       []string  `json:"links,omitempty"`
	Findings    []Finding `json:"findings,omitempty"`
	Changes     []Change  `json:"changes,omitempty"`
}

type FixView struct {
	Width  int    `json:"width"`
	Look   string `json:"look"` // light or dark
	Images bool   `json:"images"`
	Zoom   int    `json:"zoom"`
}

type FixSelection struct {
	Kind     string            `json:"kind"` // element, area or text
	Path     string            `json:"path,omitempty"`
	Selector string            `json:"selector,omitempty"`
	Text     string            `json:"text,omitempty"`
	HTML     string            `json:"html,omitempty"`
	Styles   map[string]string `json:"styles,omitempty"`
	Within   []string          `json:"within,omitempty"` // elements inside a dragged area
	X        float64           `json:"x"`
	Y        float64           `json:"y"`
	Width    float64           `json:"width"`
	Height   float64           `json:"height"`
}
