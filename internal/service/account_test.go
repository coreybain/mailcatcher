package service

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestChooseMacID(t *testing.T) {
	c := configuration("darwin", "listener", "Mac")
	for _, tc := range []struct {
		desc, users, groups, primary, shell string
		want                                int
	}{
		{"skip occupied IDs", "other 499", "staff 498", "guest 497", "", 496},
		{"reuse", "_mcatchlistener 450", "_mcatchlistener 450", "_mcatchlistener 450", "/usr/bin/false", 450},
		{"interactive user", "_mcatchlistener 450", "_mcatchlistener 450", "_mcatchlistener 450", "/bin/zsh", 0},
		{"duplicate ID", "_mcatchlistener 450\nother 450", "_mcatchlistener 450", "_mcatchlistener 450", "/usr/bin/false", 0},
		{"existing group", "root 0", "_mcatchlistener 450", "root 0", "", 0},
		{"privileged user", "_mcatchlistener 0", "wheel 0", "_mcatchlistener 0", "", 0},
	} {
		t.Run(tc.desc, func(t *testing.T) {
			m := manager{config: c}
			m.exec = func(path string, args ...string) (string, error) {
				if path != dscl {
					t.Fatalf("unexpected executable %q", path)
				}
				switch strings.Join(args[:4], " ") {
				case "/Search -list /Users UniqueID":
					return tc.users, nil
				case "/Search -list /Groups PrimaryGroupID":
					return tc.groups, nil
				case "/Search -list /Users PrimaryGroupID":
					return tc.primary, nil
				case ". -read /Users/_mcatchlistener UserShell":
					return "UserShell: " + tc.shell + "\nIsHidden: 1\nNFSHomeDirectory: /var/empty", nil
				default:
					t.Fatalf("unexpected arguments %q", args)
					return "", nil
				}
			}
			id, existing, err := m.macID()
			if id != tc.want || (err != nil) != (tc.want == 0) || existing != (tc.desc == "reuse") {
				t.Fatalf("ID %d existing %v error %v", id, existing, err)
			}
		})
	}
}

func TestCreateMacAccount(t *testing.T) {
	for _, fail := range []bool{false, true} {
		var calls []string
		m := manager{config: configuration("darwin", "relay", "Relay")}
		m.exec = func(path string, args ...string) (string, error) {
			if path != dscl {
				t.Fatal(path)
			}
			calls = append(calls, strings.Join(args, " "))
			if fail && slices.Contains(args, "UniqueID") {
				return "", io.ErrUnexpectedEOF
			}
			return "", nil
		}
		err := m.createAccount("499")
		if fail != errors.Is(err, io.ErrUnexpectedEOF) {
			t.Fatalf("failure injected %v, error %v", fail, err)
		}
		output := strings.Join(calls, "\n")
		contains(t, output, "/Users/_mcatchrelay IsHidden 1", "/Users/_mcatchrelay UserShell /usr/bin/false",
			"/Users/_mcatchrelay Password *", "/Users/_mcatchrelay UniqueID 499",
			"/Groups/_mcatchrelay PrimaryGroupID 499", "/Users/_mcatchrelay PrimaryGroupID 499")
		if fail {
			contains(t, output, "-delete /Users/_mcatchrelay", "-delete /Groups/_mcatchrelay")
		} else if strings.Contains(output, "-delete") {
			t.Fatal("deleted a valid account")
		}
	}
}

func TestLinuxDataConflict(t *testing.T) {
	c := configuration("linux", "listener", "Linux")
	c.data = filepath.Join(t.TempDir(), c.user)
	if err := c.checkStateDir(); err != nil {
		t.Fatalf("fresh install: %v", err)
	}
	if err := os.Mkdir(c.data, 0700); err != nil {
		t.Fatal(err)
	}
	if c.checkStateDir() == nil {
		t.Error("accepted a pre-existing private directory")
	}
	for _, target := range []string{"private/" + c.user, "unrelated"} {
		if err := os.Remove(c.data); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(target, c.data); err != nil {
			t.Fatal(err)
		}
		if err := c.checkStateDir(); (err == nil) != (target == "private/"+c.user) {
			t.Errorf("state link %q: %v", target, err)
		}
	}
}

func TestUnreachableManagerDoesNotInstall(t *testing.T) {
	m := manager{config: configuration("linux", "listener", "Linux")}
	m.file = filepath.Join(t.TempDir(), "units", m.unit)
	m.binary = filepath.Join(t.TempDir(), "bin", m.user)
	offline := errors.New("manager unavailable")
	m.exec = func(path string, args ...string) (string, error) {
		if path != systemctl || args[0] != "show" {
			t.Fatalf("unexpected command %q %q", path, args)
		}
		return "", offline
	}
	if err := m.apply("install", false); !errors.Is(err, offline) {
		t.Fatalf("install error = %v", err)
	}
	for _, path := range []string{m.file, m.binary} {
		if _, err := os.Stat(filepath.Dir(path)); !os.IsNotExist(err) {
			t.Fatalf("unexpected install directory for %s: %v", path, err)
		}
	}
}
