package push

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

// Grant is the non-secret portion needed to authorize a single relay in
// Webbuildr. The cleartext integration key stays in the relay data directory.
type Grant struct {
	Project     string `json:"projectId"`
	Environment string `json:"environment"`
	KeyHash     string `json:"keySha256"`
}

var projectID = regexp.MustCompile(`^[a-zA-Z0-9_-]{1,64}$`)
var environmentKey = regexp.MustCompile(`^[a-z][a-z0-9-]{1,29}$`)
var reserved = regexp.MustCompile(`^(v[0-9]+|preview|admin|api|www|app)$`)

// Setup can safely be rerun to recover the same Webbuildr grant. It never
// rotates an existing key or moves it to a different project.
func Setup(dir, origin, project, environment string) (Grant, error) {
	u, err := originURL(origin)
	if err != nil {
		return Grant{}, err
	}
	if !projectID.MatchString(project) || !environmentKey.MatchString(environment) || reserved.MatchString(environment) ||
		strings.HasSuffix(environment, "-") || strings.Contains(environment, "--") {
		return Grant{}, errors.New("supply a valid Webbuildr project ID and environment key")
	}
	cfg, err := readSettings(dir)
	if errors.Is(err, os.ErrNotExist) {
		state, err := os.Stat(dir)
		if err != nil || !state.IsDir() || state.Mode().Perm()&0077 != 0 {
			return Grant{}, errors.New("use the existing private relay data directory (0700)")
		}
		var raw [32]byte
		rand.Read(raw[:])
		cfg = settings{Origin: u.String(), Key: hex.EncodeToString(raw[:]), Project: project, Environment: environment}
		if err := writeSettings(dir, state, cfg); err != nil {
			return Grant{}, err
		}
	} else if err != nil {
		return Grant{}, err
	}
	if cfg.Origin != u.String() || cfg.Project != project || cfg.Environment != environment {
		return Grant{}, errors.New("webbuildr.json already exists for a different configuration, leaving it unchanged")
	}
	sum := sha256.Sum256([]byte(cfg.Key))
	return Grant{project, environment, hex.EncodeToString(sum[:])}, nil
}

func writeSettings(dir string, state os.FileInfo, cfg settings) error {
	file, err := os.CreateTemp(dir, ".webbuildr-")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	defer file.Close()
	if os.Geteuid() == 0 {
		owner := state.Sys().(*syscall.Stat_t)
		if err := file.Chown(int(owner.Uid), int(owner.Gid)); err != nil {
			return err
		}
	}
	if err := json.NewEncoder(file).Encode(cfg); err != nil {
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	// Hard link for an atomic create without replacing a concurrent setup.
	return os.Link(file.Name(), filepath.Join(dir, "webbuildr.json"))
}

// Check queries only capabilities. No installation or notification is created.
func Check(ctx context.Context, dir string) (Capabilities, error) {
	w, err := New(dir)
	if err != nil {
		return Capabilities{}, err
	}
	if w.client == nil {
		return Capabilities{}, errors.New("webbuildr.json is missing, run notifications init first")
	}
	return w.capabilities(ctx)
}

func (w *webbuildr) capabilities(ctx context.Context) (Capabilities, error) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	var caps Capabilities
	if _, err := w.call(ctx, "capabilities", nil, &caps); err != nil {
		return Capabilities{}, err
	}
	if caps.Version != 1 {
		return Capabilities{}, fmt.Errorf("unsupported notification API version %d", caps.Version)
	}
	return caps, nil
}
