package server

import (
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"

	"mailcatcher/internal/diff"
	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
)

func (s *Server) analysisRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /v1/messages/{id}/changes", s.allow("reader agent", s.changes))
}

type changeSource struct {
	ID         string    `json:"id"`
	Version    int       `json:"version,omitempty"`
	CapturedAt time.Time `json:"capturedAt"`
}

func (s *Server) changes(w http.ResponseWriter, r *http.Request, d Device) {
	since := r.URL.Query().Get("since")
	if since == "" || len(since) > 512 {
		fail(w, 400, "choose a message or template version to compare with")
		return
	}
	template, version, stored, err := versionSource(since)
	if err != nil {
		fail(w, 400, err.Error())
		return
	}
	// A template's history holds mail from every run.
	if stored && d.Role == "agent" {
		fail(w, 403, "a run can only compare its own captures")
		return
	}
	after, err := s.db.Detail(r.PathValue("id"), d.scope())
	if err != nil {
		result(w, nil, err)
		return
	}
	var before *model.Message
	if stored {
		before, err = s.templateVersion(template, version)
	} else {
		before, err = s.db.Detail(since, d.scope())
	}
	if errors.Is(err, store.ErrMissing) {
		fail(w, 404, "the earlier email is no longer available")
		return
	}
	if err != nil {
		fail(w, 500, "cannot read the earlier email")
		return
	}
	changes := diff.Compare(before, after)
	if stored {
		for i := range changes {
			if changes[i].ID == diff.PlainTextRemoved {
				changes[i].Detail = fmt.Sprintf("Version %d had one. Text-only mail apps will show nothing.", version)
			}
		}
	}
	respond(w, 200, object{"since": changeSource{before.ID, version, before.CapturedAt}, "changes": changes})
}

// versionSource reads version:TEMPLATE_ID:N. Anything else is a message ID.
func versionSource(since string) (template string, number int, ok bool, err error) {
	rest, ok := strings.CutPrefix(since, "version:")
	if !ok {
		return "", 0, false, nil
	}
	i := strings.LastIndexByte(rest, ':')
	if i > 0 {
		number, err = strconv.Atoi(rest[i+1:])
	}
	if i <= 0 || err != nil || number < 1 {
		return "", 0, true, errors.New("use version:TEMPLATE_ID:NUMBER")
	}
	return rest[:i], number, true, nil
}
