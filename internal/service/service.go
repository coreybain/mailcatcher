package service

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const usage = `Usage:
  mcatch service install --name NAME [--auto-update] [--mode listener|relay] [--dry-run]
  mcatch service check|update [--mode listener|relay] [--dry-run]
  mcatch service enable-updates|disable-updates [--mode listener|relay] [--dry-run]
  mcatch service enable-management|disable-management [--dry-run]
  mcatch service status|uninstall [--mode listener|relay] [--dry-run]

Listener is the default. Changes require root. Check and status are read-only.
Automatic updates are opt-in. So is management, which lets readers paired with
your relay update this listener, run diagnostics and change how long it keeps
mail. It only installs newer signed releases. Uninstall keeps the private data directory.
`

// Main takes the arguments after "mcatch service" and returns an exit code.
func Main(args []string) int {
	return run(args, runtime.GOOS, os.Geteuid(), os.Stdout, os.Stderr)
}

func run(args []string, platform string, uid int, out, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprint(stderr, usage)
		return 2
	}
	action := args[0]
	switch action {
	case "help", "-h", "--help":
		fmt.Fprint(out, usage)
		return 0
	case "install", "status", "uninstall", "check", "update", "enable-updates", "disable-updates",
		"enable-management", "disable-management", answer:
	default:
		fmt.Fprint(stderr, usage)
		return 2
	}
	fs := flag.NewFlagSet("service "+action, flag.ContinueOnError)
	fs.SetOutput(stderr)
	fs.Usage = func() { fmt.Fprint(stderr, usage) }
	mode := fs.String("mode", "listener", "listener or relay")
	dry := fs.Bool("dry-run", false, "print planned changes only")
	var name string
	var automatic bool
	if action == "install" {
		fs.StringVar(&name, "name", "", "workstation or relay name")
		fs.BoolVar(&automatic, "auto-update", false, "enable automatic signed updates")
	}
	if err := fs.Parse(args[1:]); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 2
	}
	if fs.NArg() != 0 || (*mode != "listener" && *mode != "relay") {
		fs.Usage()
		return 2
	}
	if *mode != "listener" && (strings.HasSuffix(action, "-management") || action == answer) {
		fmt.Fprintln(stderr, "management is only for a listener")
		return 2
	}
	if action == "install" && (strings.TrimSpace(name) == "" || strings.HasPrefix(name, "-") || !utf8.ValidString(name) ||
		strings.ContainsFunc(name, unicode.IsControl)) {
		fmt.Fprintln(stderr, "provide a non-empty, single-line --name that does not start with '-'")
		return 2
	}
	if platform != "linux" && platform != "darwin" {
		fmt.Fprintln(stderr, "mcatch service requires macOS or Linux with systemd")
		return 1
	}
	if !*dry && action != "status" && action != "check" && uid != 0 {
		fmt.Fprintf(stderr, "run service %s with sudo or use --dry-run\n", action)
		return 1
	}

	c := configuration(platform, *mode, name)
	fmt.Fprintf(out, "Service: %s\nData directory: %s\nHTTP: http://%s\n", c.unit, c.data, c.http)
	if c.smtp != "" {
		fmt.Fprintln(out, "SMTP:", c.smtp)
	}
	m := manager{config: c, out: out, exec: execute, automatic: automatic, notice: 1500 * time.Millisecond}
	if *dry {
		fmt.Fprintln(out, "Dry run. No changes will be made.")
		m.exec = func(path string, args ...string) (string, error) {
			fmt.Fprintln(out, path, strings.Join(args, " "))
			return "", nil
		}
	}
	if err := m.apply(action, *dry); err != nil {
		fmt.Fprintln(stderr, "service "+action+":", err)
		return 1
	}
	if !*dry && action == "install" {
		fmt.Fprintln(out, "Installed for automatic startup at boot. Check with mcatch service status --mode", c.mode)
	}
	if action == "uninstall" {
		fmt.Fprintln(out, "Preserving", c.data)
	}
	return 0
}
