package server

import (
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"sync"

	"mailcatcher/internal/capture"
	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
)

func (s *Server) editProject(w http.ResponseWriter, r *http.Request, _ Device) {
	var edit store.ProjectEdit
	// Both settings values can carry a logo and full rule lists.
	if !decode(w, r, &edit, 1<<20) {
		return
	}
	port, previous := 0, 0
	if edit.Settings != nil && !edit.Remove {
		port = edit.Settings.SMTPPort
	}
	if edit.PreviousSettings != nil {
		previous = edit.PreviousSettings.SMTPPort
	}
	if port != 0 && s.cfg.Relay {
		fail(w, 400, "A relay has no SMTP port. Set the project port on the workstation's own listener.")
		return
	}
	s.ports.mu.Lock()
	defer s.ports.mu.Unlock()
	// Claim a new port before saving it, so a successful edit always means the
	// port accepts mail. An unchanged port must not block other edits.
	var reserved net.Listener
	if port != previous && port >= store.MinProjectPort && port <= store.MaxProjectPort && s.ports.open[port] == nil {
		var err error
		if reserved, err = listenProject(port); err != nil {
			fail(w, 400, fmt.Sprintf("SMTP port %d is unavailable. Choose another port.", port))
			return
		}
	}
	projects, settings, err := s.db.EditProject(edit)
	if err != nil && reserved != nil {
		reserved.Close()
	}
	switch {
	case errors.Is(err, store.ErrInvalidProject):
		fail(w, 400, err.Error())
	case errors.Is(err, store.ErrProjectChanged):
		fail(w, 409, err.Error())
	case err != nil:
		fail(w, 500, "Could not save project.")
	default:
		s.updatePortsLocked(settings, reserved)
		respond(w, 200, object{"projects": projects, "projectSettings": settings})
	}
}

func (s *Server) projectAction(w http.ResponseWriter, r *http.Request, _ Device) {
	var in struct {
		Name   string   `json:"name"`
		Action string   `json:"action"`
		IDs    []string `json:"ids"`
	}
	if !decode(w, r, &in, 1<<20) {
		return
	}
	// Uploads and pairing hold this lock while they settle the queue.
	s.syncer.mu.RLock()
	ids, err := s.db.ProjectAction(in.Name, in.Action, in.IDs)
	s.syncer.mu.RUnlock()
	switch {
	case errors.Is(err, store.ErrInvalidAction):
		fail(w, 400, err.Error())
	case errors.Is(err, store.ErrStaleAction):
		fail(w, 409, err.Error())
	case errors.Is(err, store.ErrTooMany):
		fail(w, 413, err.Error())
	case err != nil:
		fail(w, 500, "Could not update these messages.")
	default:
		if in.Action == "restore" {
			s.notify() // Resume any upload that the clear held back.
		}
		respond(w, 200, object{"ids": ids})
	}
}

// projectPorts are the dedicated loopback SMTP listeners, keyed by port.
type projectPorts struct {
	mu     sync.Mutex
	open   map[int]*projectPort
	failed map[int]bool
}
type projectPort struct {
	net.Listener
	project string
}

func listenProject(port int) (net.Listener, error) {
	return net.Listen("tcp4", fmt.Sprintf("127.0.0.1:%d", port))
}

// deliverProject names the project at capture, so uploads carry it to the
// relay. An explicit header in the message still wins.
func (s *Server) deliverProject(name string) func(*model.Message) error {
	next := s.deliver("", "", "")
	return func(m *model.Message) error {
		if !m.ProjectHeader {
			m.Project = name
		}
		return next(m)
	}
}

// updatePorts also retries a port that another program held at startup.
func (s *Server) updatePorts() {
	if s.cfg.Relay {
		return
	}
	s.ports.mu.Lock()
	defer s.ports.mu.Unlock()
	catalog, err := s.db.Catalog()
	if err != nil {
		log.Printf("project SMTP ports: %v", err)
		return
	}
	s.updatePortsLocked(catalog.Settings, nil)
}

func (s *Server) updatePortsLocked(settings store.Settings, reserved net.Listener) {
	wanted := map[int]string{}
	if s.ctx.Err() == nil {
		for name, p := range settings {
			if p.SMTPPort != 0 {
				wanted[p.SMTPPort] = name
			}
		}
	}
	for port, p := range s.ports.open {
		if wanted[port] != p.project {
			p.Close()
			delete(s.ports.open, port)
		}
	}
	for port, name := range wanted {
		if s.ports.open[port] != nil {
			continue
		}
		l := reserved
		if l != nil && l.Addr().(*net.TCPAddr).Port == port {
			reserved = nil
		} else {
			var err error
			if l, err = listenProject(port); err != nil {
				if !s.ports.failed[port] {
					log.Printf("project SMTP port %d is unavailable, retrying: %v", port, err)
				}
				s.ports.failed[port] = true
				continue
			}
		}
		delete(s.ports.failed, port)
		p := &projectPort{l, name}
		s.ports.open[port] = p
		s.wg.Go(func() {
			if err := capture.Serve(p, s.deliverProject(name)); err != nil {
				log.Printf("project SMTP port %d stopped: %v", port, err)
			}
			s.ports.mu.Lock()
			defer s.ports.mu.Unlock()
			if s.ports.open[port] == p {
				delete(s.ports.open, port)
			}
		})
	}
	if reserved != nil {
		reserved.Close()
	}
}

func (s *Server) projectAddresses() map[string]string {
	s.ports.mu.Lock()
	defer s.ports.mu.Unlock()
	addresses := map[string]string{}
	for _, p := range s.ports.open {
		addresses[p.project] = p.Addr().String()
	}
	return addresses
}

func (s *Server) assignProject(w http.ResponseWriter, r *http.Request, d Device) {
	var in store.Assignment
	if !decode(w, r, &in, 1<<20) {
		return
	}
	plan, err := s.db.Assign(d.ID, in)
	switch {
	case errors.Is(err, store.ErrInvalidProject):
		fail(w, 400, err.Error())
	case errors.Is(err, store.ErrStaleAction), errors.Is(err, store.ErrProjectChanged):
		fail(w, 409, err.Error())
	case errors.Is(err, store.ErrTooMany):
		fail(w, 413, err.Error())
	case err != nil:
		fail(w, 500, "Could not update project assignments.")
	default:
		respond(w, 200, plan)
	}
}
