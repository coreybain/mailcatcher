package agent

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
)

const accessFile = "agent-access.json"

// Access lets agents outside this machine connect to a relay. Origin is the
// address they use. The relay cannot trust a Host header to tell it.
type Access struct {
	Origin string `json:"origin"`
}

// ReadAccess returns an empty origin while agent access is off.
func ReadAccess(dir string) (string, error) {
	var a Access
	err := readPrivate(filepath.Join(dir, accessFile), &a)
	if errors.Is(err, os.ErrNotExist) {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	l, err := parseOrigin("the agent access address", a.Origin)
	return l.base, err
}

func agentAccess(args []string, out, errOut io.Writer) int {
	usage := func(code int) int {
		fmt.Fprintln(errOut, "usage: mcatch agent-access enable --url HTTPS_ORIGIN [--data-dir DIR]")
		fmt.Fprintln(errOut, "       mcatch agent-access disable|status [--data-dir DIR]")
		return code
	}
	if len(args) == 0 {
		return usage(2)
	}
	action, args := args[0], args[1:]
	fs := flag.NewFlagSet("agent-access", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("data-dir", "", "private relay directory (default ~/.mcatch/relay)")
	origin := ""
	switch action {
	case "enable":
		fs.StringVar(&origin, "url", "", "the relay's public HTTPS origin")
	case "disable", "status":
	default:
		return usage(2)
	}
	if err := fs.Parse(args); err != nil || fs.NArg() != 0 {
		if errors.Is(err, flag.ErrHelp) {
			return usage(0)
		}
		return usage(2)
	}
	if err := changeAccess(action, *dir, origin, out); err != nil {
		fmt.Fprintln(errOut, "mcatch:", err)
		return 1
	}
	return 0
}

func changeAccess(action, dir, origin string, out io.Writer) error {
	if dir == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return err
		}
		dir = filepath.Join(home, ".mcatch", "relay")
	}
	info, err := os.Stat(dir)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0077 != 0 {
		return errors.New("use the relay's existing private data directory (mode 0700)")
	}
	path := filepath.Join(dir, accessFile)
	switch action {
	case "enable":
		l, err := parseOrigin("--url", origin)
		if err != nil {
			return err
		}
		if err := writePrivate(path, Access{l.base}); err != nil {
			return err
		}
		fmt.Fprintf(out, "Agent access is on. Add this address to Claude or ChatGPT: %s/mcp\n", l.base)
		fmt.Fprintln(out, "Each one shows a code that you approve in Mailcatcher.")
	case "disable":
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		fmt.Fprintln(out, "Agent access is off. Agents you approved stay listed under mcatch devices until you revoke them.")
	case "status":
		current, err := ReadAccess(dir)
		if err != nil {
			return err
		}
		if current == "" {
			fmt.Fprintln(out, "Agent access is off.")
		} else {
			fmt.Fprintf(out, "Agent access is on at %s/mcp\n", current)
		}
	}
	return nil
}
