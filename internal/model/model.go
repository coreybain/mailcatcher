package model

import "time"

type Message struct {
	ID          string              `json:"id"`
	Project     string              `json:"project"`
	Workstation string              `json:"workstation"`
	Run         string              `json:"run"`
	RunName     string              `json:"runName"`
	CapturedAt  time.Time           `json:"capturedAt"`
	Subject     string              `json:"subject"`
	From        string              `json:"from"`
	To          string              `json:"to"`
	ReplyTo     string              `json:"replyTo"`
	MailFrom    string              `json:"mailFrom"`
	RcptTo      []string            `json:"rcptTo"`
	Template    string              `json:"template"`
	Experiment  string              `json:"experiment"`
	Tags        []string            `json:"tags"`
	Headers     map[string][]string `json:"headers"`
	Text        string              `json:"text"`
	HTML        string              `json:"html"`
	SourceBytes []byte              `json:"sourceBytes,omitempty"`
	Parts       []MIMEPart          `json:"parts"`
	Source      string              `json:"source"`
	Size        int64               `json:"size"`
	SMTPMillis  int64               `json:"smtpMillis"`
	Links       []string            `json:"links"`
	Images      int                 `json:"images"`
	Attachments []Attachment        `json:"attachments"`
	Findings    []Finding           `json:"findings"`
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
}

type MIMEPart struct {
	Location string `json:"location"`
	Type     string `json:"type"`
	Encoding string `json:"encoding"`
	Charset  string `json:"charset"`
}
