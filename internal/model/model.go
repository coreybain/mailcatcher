package model

import "time"

type Message struct {
	ID            string              `json:"id"`
	Project       string              `json:"project"`
	ProjectSender string              `json:"projectSender,omitempty"`
	ProjectHeader bool                `json:"projectHeader,omitempty"`
	Workstation   string              `json:"workstation"`
	Run           string              `json:"run"`
	RunName       string              `json:"runName"`
	CapturedAt    time.Time           `json:"capturedAt"`
	Subject       string              `json:"subject"`
	From          string              `json:"from"`
	To            string              `json:"to"`
	ReplyTo       string              `json:"replyTo"`
	MailFrom      string              `json:"mailFrom"`
	RcptTo        []string            `json:"rcptTo"`
	Template      string              `json:"template"`
	Experiment    string              `json:"experiment"`
	Tags          []string            `json:"tags"`
	Headers       map[string][]string `json:"headers"`
	Text          string              `json:"text"`
	HTML          string              `json:"html"`
	SourceBytes   []byte              `json:"sourceBytes,omitempty"`
	Parts         []MIMEPart          `json:"parts"`
	Source        string              `json:"source"`
	Size          int64               `json:"size"`
	SMTPMillis    int64               `json:"smtpMillis"`
	Links         []string            `json:"links"`
	ImageHosts    []string            `json:"imageHosts"`
	Images        int                 `json:"images"`
	Attachments   []Attachment        `json:"attachments"`
	Findings      []Finding           `json:"findings"`
	MessageID     string              `json:"messageID,omitempty"`
	Preheader     *Preheader          `json:"preheader,omitempty"`
	Digest        string              `json:"digest,omitempty"`
	Layout        string              `json:"layout,omitempty"`
	Action        *Action             `json:"action,omitempty"`
	RunNumber     int                 `json:"runNumber,omitempty"`
	// Styles is worked out when an app opens the email. It is never stored.
	Styles *Styles `json:"styles,omitempty"`
}

// Styles is what the email's own style blocks and body tag add to the preview.
type Styles struct {
	CSS string `json:"css,omitempty"`
	// Dark holds the rules the email has for dark mode.
	Dark string `json:"dark,omitempty"`
	// Body is the body tag's own attributes.
	Body map[string]string `json:"body,omitempty"`
}

type Attachment struct {
	Name string `json:"name"`
	Type string `json:"type"`
	Size int64  `json:"size"`
	CID  string `json:"cid"`
	Data []byte `json:"data"`
}
type Finding struct {
	Rule     string `json:"rule"`
	Severity string `json:"severity"`
	Location string `json:"location"`
	Message  string `json:"message"`
	Fix      string `json:"fix"`
	// Path is the affected element in the sanitized HTML.
	Path   string            `json:"path,omitempty"`
	Detail map[string]string `json:"detail,omitempty"`
}

type MIMEPart struct {
	Location string `json:"location"`
	Type     string `json:"type"`
	Encoding string `json:"encoding"`
	Charset  string `json:"charset"`
}
