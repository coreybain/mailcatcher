package server

import (
	"context"
	"errors"
	"math"
	"net/http"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"

	"mailcatcher/internal/agent"
	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
)

const (
	// The picture arrives as base64, so it can be about 4 MB.
	maxFixBytes = 6 << 20
	maxFixers   = 32
	maxFixWaits = 32
)

type fixDesk struct {
	*Server
	mu      sync.Mutex
	changed chan struct{} // Closed and replaced when a request changes.
	waits   chan struct{}
}

func (s *Server) fixRoutes(mux *http.ServeMux) {
	f := &fixDesk{Server: s, changed: make(chan struct{}), waits: make(chan struct{}, maxFixWaits)}
	mux.HandleFunc("POST /v1/fixes", s.allow("reader", f.add))
	mux.HandleFunc("GET /v1/fixes", s.allow("reader fixer", f.list))
	mux.HandleFunc("GET /v1/fixes/{id}", s.allow("reader fixer", f.show))
	mux.HandleFunc("GET /v1/fixes/{id}/email", s.allow("reader fixer", f.email))
	mux.HandleFunc("PATCH /v1/fixes/{id}", s.allow("reader fixer", f.edit))
	mux.HandleFunc("DELETE /v1/fixes/{id}", s.allow("reader", f.remove))
	mux.HandleFunc("POST /v1/fixes/access", s.allow("reader", f.grant))
	// An agent connection can end itself, so turning it off needs no owner.
	mux.HandleFunc("DELETE /v1/fixes/access", s.allow("fixer", s.retireSelf))
	if s.cfg.Relay {
		newAgentGate(f).routes(mux)
	}
}

func (f *fixDesk) announce() {
	f.mu.Lock()
	defer f.mu.Unlock()
	close(f.changed)
	f.changed = make(chan struct{})
}

var (
	elementPath = regexp.MustCompile(`^\d{1,5}(\.\d{1,5}){0,63}$`)
	styleName   = regexp.MustCompile(`^-{0,2}[a-zA-Z][a-zA-Z0-9-]{0,63}$`)
	fixStatuses = []string{"open", "working", "fixed", "declined"}
	fixSent     = []string{"", "t3", "claude", "codex", "copied"}
)

func plain(s string, max int) bool {
	return len(s) <= max && !strings.ContainsFunc(s, func(r rune) bool { return unicode.IsControl(r) })
}

// checkFix bounds what a client says. FillFix replaces most of the rest.
func checkFix(in *model.FixRequest) error {
	in.Comment = strings.TrimSpace(in.Comment)
	sel, view, email := in.Selection, in.View, in.Email
	switch {
	case in.Comment == "" || len(in.Comment) > 4000:
		return errors.New("say what is wrong in up to 4,000 bytes")
	case !slices.Contains(fixSent, in.Sent) || !plain(in.Thread, 512):
		return errors.New("invalid destination")
	case !slices.Contains([]string{"element", "area", "text"}, sel.Kind):
		return errors.New("selection kind must be element, area or text")
	case sel.Path != "" && !elementPath.MatchString(sel.Path) || !plain(sel.Selector, 1000):
		return errors.New("invalid element path or selector")
	case len(sel.Within) > 64 || slices.ContainsFunc(sel.Within, func(p string) bool { return !elementPath.MatchString(p) }):
		return errors.New("an area can name up to 64 elements")
	case len(sel.Styles) > 64:
		return errors.New("a selection can carry up to 64 styles")
	case view.Width < 0 || view.Width > 10000 || view.Zoom < 0 || view.Zoom > 1000 || !slices.Contains([]string{"", "light", "dark"}, view.Look):
		return errors.New("invalid view")
	case !plain(email.Environment, 64) || !plain(email.Template, 256) || email.Version < 0 || len(email.Changes) > 64:
		return errors.New("invalid email facts")
	case len(in.Picture) > 0 && !agent.PictureSize(in.Picture):
		return errors.New("the picture must be a PNG of up to 16 megapixels")
	}
	for _, n := range []float64{sel.X, sel.Y, sel.Width, sel.Height} {
		if math.Abs(n) > 1e6 {
			return errors.New("invalid selection size")
		}
	}
	for name, value := range sel.Styles {
		if !styleName.MatchString(name) || !plain(value, 512) {
			return errors.New("invalid style")
		}
	}
	for _, c := range email.Changes {
		if len(c.ID)+len(c.Title)+len(c.Before)+len(c.After)+len(c.Detail)+len(c.Label)+len(c.Name) > 8<<10 || len(c.Kinds) > 8 {
			return errors.New("a change is too long")
		}
	}
	return nil
}

func (f *fixDesk) add(w http.ResponseWriter, r *http.Request, _ Device) {
	var in model.FixRequest
	if !decode(w, r, &in, maxFixBytes) {
		return
	}
	if err := checkFix(&in); err != nil {
		fail(w, 400, err.Error())
		return
	}
	m, err := f.db.Detail(in.Email.MessageID, "")
	if err != nil {
		result(w, m, err)
		return
	}
	fix, err := f.db.AddFix(store.Fix{Search: agent.FillFix(&in, m), FixRequest: in})
	if errors.Is(err, store.ErrTooManyFixes) {
		fail(w, 409, err.Error())
		return
	}
	if err != nil {
		fail(w, 500, "could not save the fix request")
		return
	}
	f.announce()
	respond(w, 201, fix)
}

// Fixes lists requests without their pictures. With a wait, it holds on until
// one matches.
func (f *fixDesk) Fixes(ctx context.Context, status string, wait time.Duration) ([]store.Fix, error) {
	if wait > 0 {
		select {
		case f.waits <- struct{}{}:
			defer func() { <-f.waits }()
		default:
			return nil, errBusy
		}
	}
	timer := time.NewTimer(wait)
	defer timer.Stop()
	for {
		f.mu.Lock()
		changed := f.changed
		f.mu.Unlock()
		list, err := f.db.Fixes()
		if err != nil {
			return nil, errors.New("cannot read fix requests")
		}
		if status != "" {
			list = slices.DeleteFunc(list, func(fix store.Fix) bool { return fix.Status != status })
		}
		if len(list) > 0 || wait <= 0 {
			return list, nil
		}
		select {
		case <-changed:
		case <-timer.C:
			return list, nil
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-f.ctx.Done():
			return list, nil
		}
	}
}

var errBusy = errors.New("too many agents are waiting. Try again in a minute")

func (f *fixDesk) list(w http.ResponseWriter, r *http.Request, d Device) {
	q := r.URL.Query()
	status, seconds := q.Get("status"), 0
	if q.Has("wait") {
		var err error
		if seconds, err = strconv.Atoi(q.Get("wait")); err != nil || seconds < 0 || seconds > 25 {
			fail(w, 400, "wait must be 0 through 25 seconds")
			return
		}
	}
	if status != "" && !slices.Contains(fixStatuses, status) {
		fail(w, 400, "status must be open, working, fixed or declined")
		return
	}
	list, err := f.Fixes(r.Context(), status, time.Duration(seconds)*time.Second)
	if errors.Is(err, errBusy) {
		fail(w, 429, err.Error())
		return
	}
	if err != nil {
		fail(w, 500, "cannot read fix requests")
		return
	}
	// Someone may have revoked this agent while it waited.
	if seconds > 0 && f.identity(bearer(r)).Role != d.Role {
		fail(w, 401, "device or run token required")
		return
	}
	for i := range list {
		e, sel := &list[i].Email, &list[i].Selection
		e.Links, e.Findings, e.Changes = nil, nil, nil
		sel.HTML, sel.Styles, sel.Within = "", nil, nil
		list[i].Search = nil
	}
	body := object{"fixes": list}
	if d.Role != "fixer" && f.cfg.Relay {
		if origin, _ := agent.ReadAccess(f.cfg.Dir); origin != "" {
			body["connector"] = origin + "/mcp"
		}
	}
	respond(w, 200, body)
}

func (f *fixDesk) Fix(_ context.Context, id string) (store.Fix, error) {
	fix, err := f.db.Fix(id)
	return fix, fixError(err)
}

var (
	errNoFix      = errors.New("fix request not found")
	errFixExpired = errors.New("this email has expired. The fix request still has the chosen part, its picture and the facts about the email")
)

func fixError(err error) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, store.ErrMissing) {
		return errNoFix
	}
	return errors.New("cannot read the fix request")
}

func failFix(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, errNoFix):
		fail(w, 404, err.Error())
	case errors.Is(err, errFixExpired):
		fail(w, http.StatusGone, err.Error())
	default:
		fail(w, 500, err.Error())
	}
}

func (f *fixDesk) show(w http.ResponseWriter, r *http.Request, _ Device) {
	fix, err := f.Fix(r.Context(), r.PathValue("id"))
	if err != nil {
		failFix(w, err)
		return
	}
	respond(w, 200, fix)
}

// FixEmail is the only way an agent reaches a captured email. The request names
// the email, so an agent cannot ask for any other.
func (f *fixDesk) FixEmail(ctx context.Context, id string) (agent.FixEmail, error) {
	fix, err := f.Fix(ctx, id)
	if err != nil {
		return agent.FixEmail{}, err
	}
	m, err := f.db.Detail(fix.Email.MessageID, "")
	if errors.Is(err, store.ErrMissing) {
		return agent.FixEmail{}, errFixExpired
	}
	if err != nil {
		return agent.FixEmail{}, errors.New("cannot read the email")
	}
	return agent.EmailForFix(fix.FixRequest, m), nil
}

func (f *fixDesk) email(w http.ResponseWriter, r *http.Request, _ Device) {
	m, err := f.FixEmail(r.Context(), r.PathValue("id"))
	if err != nil {
		failFix(w, err)
		return
	}
	respond(w, 200, m)
}

func (f *fixDesk) UpdateFix(_ context.Context, id, status, reply string) (store.Fix, error) {
	fix, err := f.db.UpdateFix(id, func(fix *model.FixRequest) {
		fix.Status = status
		if reply != "" {
			fix.Reply = reply
		}
	})
	if err == nil {
		f.announce()
	}
	return fix, fixError(err)
}

func (f *fixDesk) edit(w http.ResponseWriter, r *http.Request, d Device) {
	var in struct {
		Status *string `json:"status"`
		Reply  *string `json:"reply"`
		Thread *string `json:"thread"`
		Sent   *string `json:"sent"`
	}
	if !decode(w, r, &in, 16<<10) {
		return
	}
	switch {
	case in.Status == nil && in.Reply == nil && in.Thread == nil && in.Sent == nil:
		fail(w, 400, "nothing to change")
	case d.Role == "fixer" && (in.Thread != nil || in.Sent != nil):
		fail(w, 403, "an agent can change only the status and the reply")
	case in.Status != nil && !slices.Contains(fixStatuses, *in.Status):
		fail(w, 400, "status must be open, working, fixed or declined")
	case in.Reply != nil && !plain(*in.Reply, 500):
		fail(w, 400, "keep the reply to one line, up to 500 bytes")
	case in.Thread != nil && !plain(*in.Thread, 512) || in.Sent != nil && !slices.Contains(fixSent, *in.Sent):
		fail(w, 400, "invalid destination")
	default:
		fix, err := f.db.UpdateFix(r.PathValue("id"), func(fix *model.FixRequest) {
			for _, change := range []struct{ from, to *string }{{in.Status, &fix.Status}, {in.Reply, &fix.Reply}, {in.Thread, &fix.Thread}, {in.Sent, &fix.Sent}} {
				if change.from != nil {
					*change.to = *change.from
				}
			}
		})
		if err != nil {
			failFix(w, fixError(err))
			return
		}
		f.announce()
		respond(w, 200, fix)
	}
}

func (f *fixDesk) remove(w http.ResponseWriter, r *http.Request, _ Device) {
	if err := f.db.DeleteFix(r.PathValue("id")); err != nil {
		failFix(w, fixError(err))
		return
	}
	f.announce()
	respond(w, 200, object{"ok": true})
}

func (s *Server) fixersLocked() (count int) {
	for _, d := range s.devices {
		if d.Role == "fixer" {
			count++
		}
	}
	return
}

func (f *fixDesk) grant(w http.ResponseWriter, r *http.Request, _ Device) {
	var in struct{ Name string }
	if !decode(w, r, &in, 4096) {
		return
	}
	in.Name = strings.TrimSpace(in.Name)
	if in.Name == "" || !plain(in.Name, 128) {
		fail(w, 400, "invalid agent name")
		return
	}
	f.Server.mu.Lock()
	defer f.Server.mu.Unlock()
	if f.fixersLocked() >= maxFixers {
		fail(w, 409, "remove an agent under Devices first")
		return
	}
	token := store.Random(32)
	key := digest(token)
	d := Device{ID: store.Random(16), Name: in.Name, Role: "fixer"}
	f.devices[key] = d
	if err := f.db.Save("devices", f.devices); err != nil {
		delete(f.devices, key)
		fail(w, 500, "could not grant access")
		return
	}
	respond(w, 201, object{"id": d.ID, "name": d.Name, "role": d.Role, "token": token})
}

// agentRoute reports whether a browser or remote agent may call this address.
// Everything else is for native clients only.
func (s *Server) agentRoute(r *http.Request) bool {
	if !s.cfg.Relay || !agentPath(r.URL.Path) {
		return false
	}
	origin, err := agent.ReadAccess(s.cfg.Dir)
	return err == nil && origin != ""
}
