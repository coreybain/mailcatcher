package server

import (
	"context"
	"errors"
	"log"
	"maps"
	"math/rand/v2"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"mailcatcher/internal/push"
	"mailcatcher/internal/store"
)

const (
	maxSubscriptions = 128
	maxPushAge       = 5 * time.Minute
)

// The installation UUID identifies the notification destination. Only the
// grant that registered it can update or delete it. Keep tokens and grants
// together in encrypted state, separate from the public device list.
type subscription struct {
	ID           string
	Grant        string
	Registration push.Registration
	Since        time.Time
	ctx          context.Context
	cancel       context.CancelFunc
}

type delivery struct {
	to        *subscription
	messageID string
	expires   time.Time
	retries   int
}

func (s *Server) initPush() error {
	if s.cfg.Push == nil {
		sender, err := push.New(s.cfg.Dir)
		if err != nil {
			log.Printf("push configuration warning: %v", err)
		}
		s.cfg.Push = sender
	}
	s.deliveries = make(chan delivery, 256)
	s.pushRetries = make(chan struct{}, cap(s.deliveries))
	s.polling = make(map[string]bool)
	s.subscriptions = make(map[string]*subscription)
	if err := s.db.Load("subscriptions", &s.subscriptions); err != nil && !errors.Is(err, store.ErrMissing) {
		return err
	}
	// Retire obsolete token-based registrations and normalize the original
	// mixed-case installation UUIDs before passing them to Webbuildr.
	changed := false
	for id, sub := range s.subscriptions {
		if sub == nil || !s.canRegisterPush(sub.Grant) || !sub.Registration.Valid() ||
			!installationID.MatchString(id) || strings.ToLower(sub.ID) != id {
			delete(s.subscriptions, id)
			changed = true
			continue
		}
		if sub.ID != id {
			sub.ID = id
			changed = true
		}
		sub.ctx, sub.cancel = context.WithCancel(s.ctx)
	}
	if changed {
		return s.db.Save("subscriptions", s.subscriptions)
	}
	return nil
}

func (s *Server) canRegisterPush(key string) bool {
	return key == digest(s.owner) || s.devices[key].Role == "reader"
}

// Invalidate both queued deliveries and sends already in progress. The
// caller holds s.mu, and has committed the replacement to encrypted storage.
func (s *Server) replaceSubscriptionsLocked(next map[string]*subscription) {
	for id, sub := range s.subscriptions {
		if next[id] != sub {
			sub.cancel()
		}
	}
	s.subscriptions = next
}

func (s *Server) saveRevocationLocked(key string) error {
	if len(s.subscriptions) == 0 {
		return s.db.Save("devices", s.devices)
	}
	next := maps.Clone(s.subscriptions)
	maps.DeleteFunc(next, func(_ string, sub *subscription) bool { return sub.Grant == key })
	if err := s.db.SaveAccess(s.devices, next); err != nil {
		return err
	}
	s.replaceSubscriptionsLocked(next)
	return nil
}

var installationID = regexp.MustCompile("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
var eventCursor = regexp.MustCompile("^[a-zA-Z0-9_-]{32}$")

func (s *Server) managePush(w http.ResponseWriter, r *http.Request, _ Device) {
	key := strings.ToLower(r.PathValue("installationId"))
	if !installationID.MatchString(key) {
		fail(w, 400, "expected a random installation UUID")
		return
	}
	var registration push.Registration
	var available bool
	if r.Method == http.MethodPut {
		// A JSON encoder may escape each byte of a 2048-byte token.
		if !decode(w, r, &registration, 16<<10) {
			return
		}
		if !registration.Valid() {
			fail(w, 400, "invalid push registration")
			return
		}
		if registration.Platform == push.APNs {
			registration.Token = strings.ToLower(registration.Token)
		}
		// Capabilities can require a remote request. Recheck the grant and
		// installation ownership under the lock after the request completes.
		ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
		stop := context.AfterFunc(s.ctx, cancel)
		available = s.cfg.Push != nil && s.cfg.Push.Available(ctx, registration) && ctx.Err() == nil
		stop()
		cancel()
	}
	grant := digest(bearer(r))
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.canRegisterPush(grant) {
		fail(w, 401, "device revoked")
		return
	}
	current := s.subscriptions[key]
	if current != nil && current.Grant != grant {
		fail(w, 403, "installation belongs to another device")
		return
	}
	next := maps.Clone(s.subscriptions)
	if r.Method == http.MethodDelete {
		delete(next, key)
	} else {
		if !available {
			fail(w, 503, "push provider unavailable")
			return
		}
		if current != nil && current.Registration == registration {
			respond(w, 200, object{"registered": true})
			return
		}
		// A fresh pairing may reuse a native token. Match the whole
		// registration to keep platforms and APNs environments separate.
		// Live installations have no token and remain independent.
		if registration.Token != "" {
			maps.DeleteFunc(next, func(_ string, sub *subscription) bool { return sub.Registration == registration })
		}
		sub := &subscription{ID: key, Grant: grant, Registration: registration, Since: time.Now().UTC()}
		next[key] = sub
		if len(next) > maxSubscriptions {
			fail(w, 429, "too many registered installations")
			return
		}
	}
	if err := s.db.Save("subscriptions", next); err != nil {
		fail(w, 500, "could not save push settings")
		return
	}
	if sub := next[key]; sub != nil {
		sub.ctx, sub.cancel = context.WithCancel(s.ctx)
	}
	s.replaceSubscriptionsLocked(next)
	if r.Method == http.MethodDelete {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	respond(w, 200, object{"registered": true})
}

func (s *Server) liveAccessLocked(key, grant string) (*subscription, int) {
	if !s.canRegisterPush(grant) {
		return nil, http.StatusUnauthorized
	}
	sub := s.subscriptions[key]
	if sub != nil && sub.Grant != grant {
		return nil, http.StatusForbidden
	}
	if sub == nil || sub.Registration.Platform != push.Live {
		return nil, http.StatusNotFound
	}
	return sub, http.StatusOK
}

func (s *Server) liveEvents(w http.ResponseWriter, r *http.Request, _ Device) {
	key := strings.ToLower(r.PathValue("installationId"))
	if !installationID.MatchString(key) {
		fail(w, 400, "expected a random installation UUID")
		return
	}
	query, err := url.ParseQuery(r.URL.RawQuery)
	after := query.Get("after")
	if err != nil || len(query["after"]) > 1 || (after != "" && !eventCursor.MatchString(after)) {
		fail(w, 400, "invalid event cursor")
		return
	}
	grant := digest(bearer(r))
	s.mu.Lock()
	sub, status := s.liveAccessLocked(key, grant)
	if status != http.StatusOK {
		s.mu.Unlock()
		fail(w, status, "live subscription unavailable")
		return
	}
	if s.polling[key] || len(s.polling) >= maxSubscriptions {
		s.mu.Unlock()
		w.Header().Set("Retry-After", "1")
		fail(w, 429, "event poll already in progress")
		return
	}
	s.polling[key] = true
	s.mu.Unlock()

	// The provider waits up to 15 seconds. Allow a little transport overhead
	// and cancel promptly on client disconnect or subscription changes.
	ctx, cancel := context.WithTimeout(r.Context(), 20*time.Second)
	stop := context.AfterFunc(sub.ctx, cancel)
	var events push.Events
	if s.cfg.Push != nil {
		events, err = s.cfg.Push.Wait(ctx, key, after)
	}
	stop()
	failed := s.cfg.Push == nil || err != nil || ctx.Err() != nil
	cancel()

	s.mu.Lock()
	delete(s.polling, key)
	current, status := s.liveAccessLocked(key, grant)
	s.mu.Unlock()
	if r.Context().Err() != nil {
		return
	}
	if status != http.StatusOK {
		fail(w, status, "live subscription unavailable")
		return
	}
	if current != sub {
		fail(w, 404, "live subscription replaced")
		return
	}
	if errors.Is(err, push.ErrInvalidCursor) {
		fail(w, 400, "invalid event cursor")
		return
	}
	if failed {
		fail(w, 503, "event provider unavailable")
		return
	}
	if events.MessageIDs == nil {
		events.MessageIDs = []string{}
	}
	respond(w, 200, events)
}

// Push is best effort. Keep slow providers off the upload request path and
// never queue mail content. The inbox remains authoritative on overflow.
func (s *Server) queuePush(messageID string, captured time.Time) {
	expires := captured.Add(min(maxPushAge, s.cfg.Retention))
	if !time.Now().Before(expires) {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, sub := range s.subscriptions {
		if captured.Before(sub.Since) || s.cfg.Push == nil {
			continue
		}
		select {
		case s.deliveries <- delivery{to: sub, messageID: messageID, expires: expires}:
		default:
			log.Print("push queue full, skipping notifications for this capture")
			return
		}
	}
}

func (s *Server) pushLoop() {
	for {
		select {
		case <-s.ctx.Done():
			return
		case job := <-s.deliveries:
			sub := job.to
			if sub.ctx.Err() != nil || !time.Now().Before(job.expires) {
				continue
			}
			deadline := time.Now().Add(20 * time.Second)
			if job.expires.Before(deadline) {
				deadline = job.expires
			}
			ctx, cancel := context.WithDeadline(sub.ctx, deadline)
			err := s.cfg.Push.Send(ctx, sub.Registration, sub.ID, job.messageID, job.expires)
			cancel()
			if after, ok := errors.AsType[push.RetryAfter](err); ok && s.retryDelivery(job, time.Duration(after)) {
				continue
			}
			if errors.Is(err, push.ErrUnregistered) && sub.Registration.Token != "" {
				s.unregisterStale(sub)
			} else if err != nil && sub.ctx.Err() == nil {
				log.Printf("%s notification could not be delivered", sub.Registration.Platform)
			}
		}
	}
}

// Wait outside the delivery workers so throttling one destination doesn't
// hold up the others. Reuse the original message ID, subscription and expiry.
func (s *Server) retryDelivery(job delivery, after time.Duration) bool {
	if job.retries >= 2 || after <= 0 || after >= maxPushAge || job.to.ctx.Err() != nil {
		return false
	}
	delay := after << job.retries
	delay += rand.N(delay/4 + 1)
	if delay >= time.Until(job.expires) {
		return false
	}
	select {
	case s.pushRetries <- struct{}{}:
	default:
		return false
	}
	job.retries++
	s.wg.Go(func() {
		defer func() { <-s.pushRetries }()
		select {
		case <-job.to.ctx.Done():
		case <-time.After(delay):
			select {
			case s.deliveries <- job:
			default:
				log.Print("push queue full, skipping notification retry")
			}
		}
	})
	return true
}

func (s *Server) unregisterStale(sub *subscription) {
	s.mu.Lock()
	defer s.mu.Unlock()
	key := strings.ToLower(sub.ID)
	if s.subscriptions[key] != sub {
		return // A new token was registered during this send.
	}
	next := maps.Clone(s.subscriptions)
	delete(next, key)
	if err := s.db.Save("subscriptions", next); err != nil {
		log.Print("could not remove stale push registration")
		return
	}
	s.replaceSubscriptionsLocked(next)
}
