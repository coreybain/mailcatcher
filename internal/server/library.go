package server

import (
	"encoding/json"
	"errors"
	"net/http"
	"strconv"

	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
)

func (s *Server) libraryRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /v1/library", s.allow("reader", s.readLibrary))
	mux.HandleFunc("PUT /v1/library/{kind}/{key}", s.allow("reader", s.editLibrary))
	mux.HandleFunc("GET /v1/templates", s.allow("reader", s.listTemplates))
	mux.HandleFunc("PUT /v1/templates/{id}", s.allow("reader", s.editTemplate))
	mux.HandleFunc("DELETE /v1/templates/{id}", s.allow("reader", s.deleteTemplate))
	mux.HandleFunc("GET /v1/templates/{id}/versions/{n}", s.allow("reader", s.readVersion))
}

// libraryStatus adds the revision a client uses to skip unchanged settings.
func (s *Server) libraryStatus(status object) {
	if revision, err := s.db.LibraryRevision(); err == nil {
		status["libraryRevision"] = revision
	}
}

func (s *Server) readLibrary(w http.ResponseWriter, _ *http.Request, _ Device) {
	library, err := s.db.Library()
	if err != nil {
		fail(w, 500, "cannot read shared settings")
		return
	}
	respond(w, 200, library)
}

func (s *Server) editLibrary(w http.ResponseWriter, r *http.Request, _ Device) {
	var in struct {
		Value    json.RawMessage `json:"value"`
		Previous json.RawMessage `json:"previous"`
	}
	// Escapes can make the previous value longer than it was when saved.
	if !decode(w, r, &in, 4*store.MaxSettingBytes+1024) {
		return
	}
	// Null deletes. A missing value is more likely a mistake.
	if in.Value == nil {
		fail(w, 400, "value is required, send null to delete")
		return
	}
	revision, value, err := s.db.EditLibrary(r.PathValue("kind"), r.PathValue("key"), in.Value, in.Previous)
	switch {
	case errors.Is(err, store.ErrMissing):
		fail(w, 404, "unknown kind of setting")
	case errors.Is(err, store.ErrInvalidSetting):
		fail(w, 400, err.Error())
	case errors.Is(err, store.ErrSettingChanged):
		fail(w, 409, err.Error())
	case err != nil:
		fail(w, 500, "Could not save this setting.")
	default:
		respond(w, 200, object{"revision": revision, "value": value})
	}
}

func (s *Server) listTemplates(w http.ResponseWriter, _ *http.Request, _ Device) {
	templates, err := s.db.Templates()
	if err != nil {
		fail(w, 500, "cannot read templates")
		return
	}
	respond(w, 200, object{"templates": templates})
}

func (s *Server) editTemplate(w http.ResponseWriter, r *http.Request, _ Device) {
	var in struct {
		Name    *string `json:"name"`
		Exclude *int    `json:"exclude"`
		Include *int    `json:"include"`
	}
	if !decode(w, r, &in, 4096) {
		return
	}
	id := r.PathValue("id")
	var template model.Template
	var merged bool
	var err error
	switch {
	case in.Name != nil && in.Exclude == nil && in.Include == nil:
		template, merged, err = s.db.NameTemplate(id, *in.Name)
	case in.Name == nil && in.Exclude != nil && in.Include == nil:
		template, err = s.db.ExcludeVersion(id, *in.Exclude, true)
	case in.Name == nil && in.Exclude == nil && in.Include != nil:
		template, err = s.db.ExcludeVersion(id, *in.Include, false)
	default:
		fail(w, 400, "send one of name, exclude or include")
		return
	}
	if err != nil {
		failTemplate(w, err)
		return
	}
	respond(w, 200, object{"template": template, "merged": merged})
}

func (s *Server) deleteTemplate(w http.ResponseWriter, r *http.Request, _ Device) {
	if err := s.db.DeleteTemplate(r.PathValue("id")); err != nil {
		failTemplate(w, err)
		return
	}
	respond(w, 200, object{"ok": true})
}

func failTemplate(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, store.ErrMissing):
		fail(w, 404, "This template or version no longer exists. Refresh and try again.")
	case errors.Is(err, store.ErrInvalidTemplate):
		fail(w, 400, err.Error())
	default:
		fail(w, 500, "Could not update this template.")
	}
}

func (s *Server) readVersion(w http.ResponseWriter, r *http.Request, _ Device) {
	n, err := strconv.Atoi(r.PathValue("n"))
	if err != nil || n < 1 {
		fail(w, 400, "use a version number")
		return
	}
	m, err := s.templateVersion(r.PathValue("id"), n)
	if errors.Is(err, store.ErrMissing) {
		failTemplate(w, err)
		return
	}
	result(w, m, err)
}

// templateVersion returns the capture kept for one version. It still works
// after someone cleared the message or it expired from the inbox.
func (s *Server) templateVersion(id string, n int) (*model.Message, error) {
	return s.db.TemplateVersion(id, n)
}
