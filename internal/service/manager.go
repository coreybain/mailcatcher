package service

import (
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"mailcatcher/internal/update"
)

type command func(string, ...string) (string, error)

type manager struct {
	config
	out       io.Writer
	exec      command
	automatic bool

	progress func(progress) // set while answering a paired reader
	notice   time.Duration  // how long the listener gets to report a restart
}

type progress struct {
	state, from, to, detail string
	percent                 int
}

func (m manager) tell(p progress) {
	if m.progress != nil {
		m.progress(p)
	}
}

const (
	systemctl = "/usr/bin/systemctl"
	launchctl = "/bin/launchctl"
)

func execute(path string, args ...string) (string, error) {
	cmd := exec.Command(path, args...)
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C", "SYSTEMD_PAGER=cat"}
	b, err := cmd.CombinedOutput()
	output := strings.TrimSpace(string(b))
	if err != nil {
		return output, fmt.Errorf("%s %s: %w: %s", path, strings.Join(args, " "), err, output)
	}
	return output, nil
}

func (m manager) apply(action string, dry bool) error {
	installed := false
	present, managed := 0, 0
	if !dry {
		if action == "install" && m.automatic && !update.Configured() {
			return update.ErrDisabled
		}
		if !m.mac && action == "install" {
			// Fail before creating files on machines without systemd.
			if _, err := m.exec(systemctl, "show", "--property=Version"); err != nil {
				return err
			}
			if err := m.checkStateDir(); err != nil {
				return err
			}
		}
		removing := action == "disable-updates" || action == "disable-management" || action == "uninstall"
		for _, path := range []string{m.file, m.binary} {
			if err := systemDir(filepath.Dir(path), action == "install"); err != nil && !(removing && os.IsNotExist(err)) {
				return err
			}
		}
		var lock *os.File
		var err error
		if action != "status" && action != "check" {
			dir := filepath.Dir(m.binary)
			if removing && !fileExists(dir) {
				dir = filepath.Dir(m.file)
			}
			lock, err = maintenanceLock(dir)
			if err != nil {
				if removing && os.IsNotExist(err) {
					return nil
				}
				return err
			}
			defer lock.Close()
		}
		installed, err = m.installed()
		if err != nil {
			return err
		}
		if !installed && action != "install" && !removing {
			return fmt.Errorf("%s is not installed", m.unit)
		}
		present, err = m.scheduleState()
		if err != nil {
			return err
		}
		managed, err = m.managementState()
		if err != nil {
			return err
		}
		// A separate installed image may have a different repository,
		// verification key or architecture. It takes its own lock.
		if slices.Contains([]string{"check", "update", "enable-updates", "enable-management", answer}, action) {
			external, err := m.externalCLI()
			if err != nil {
				return err
			}
			if external {
				if lock != nil {
					lock.Close()
				}
				return m.delegate(action)
			}
		}
	}
	switch action {
	case "status":
		if !dry {
			fmt.Fprintln(m.out, "Automatic updates:", jobState(present, len(m.schedule()), "configured"))
			if m.mode == "listener" {
				fmt.Fprintln(m.out, "Remote management:", jobState(managed, len(m.management()), "on"))
			}
		}
		return m.status()
	case "install":
		if !dry {
			if present > 0 && !update.Configured() {
				return update.ErrDisabled
			}
			if installed {
				if err := m.checkReinstall(); err != nil {
					return err
				}
			}
		}
		if err := m.install(installed, dry); err != nil {
			return err
		}
		return m.keepJobs(dry, present, managed)
	case "enable-updates", "disable-updates":
		enable := action == "enable-updates"
		if enable && !dry && !update.Configured() {
			return update.ErrDisabled
		}
		return m.setSchedule(enable, dry, present)
	case "enable-management", "disable-management":
		return m.setManagement(action == "enable-management", dry, managed)
	case answer:
		return m.answerRequests(dry)
	case "check", "update":
		return m.updateService(action == "update", dry)
	case "uninstall":
		if err := m.setSchedule(false, dry, present); err != nil {
			return err
		}
		if m.mode == "listener" {
			if err := m.setManagement(false, dry, managed); err != nil {
				return err
			}
		}
		if !dry && !installed {
			fmt.Fprintln(m.out, m.unit, "is not installed")
			return nil
		}
		return m.uninstall(dry)
	default:
		return fmt.Errorf("unknown action %q", action)
	}
}

// keepJobs leaves both choices as they were on a reinstall. A managed listener
// gets this version's definition of the helper.
func (m manager) keepJobs(dry bool, present, managed int) error {
	if m.automatic {
		if err := m.setSchedule(true, dry, present); err != nil {
			return err
		}
	}
	if managed == 0 {
		return nil
	}
	return m.setManagement(true, dry, managed)
}

func jobState(present, expected int, on string) string {
	switch present {
	case 0:
		return "off"
	case expected:
		return on
	default:
		return "incomplete"
	}
}

func (m manager) install(installed, dry bool) error {
	var body string
	if m.mac {
		body = m.launchd()
	} else {
		body = m.systemd()
	}
	if dry {
		fmt.Fprintf(m.out, "Install executable at %s\nRun as %s with private state in %s\nWrite %s\n%s", m.binary, m.user, m.data, m.file, body)
	} else if err := m.installFiles(body, installed); err != nil {
		return err
	}
	if m.mac {
		if installed || dry {
			if err := m.bootout(dry); err != nil {
				return err
			}
		}
		if _, err := m.exec(launchctl, "enable", "system/"+m.unit); err != nil {
			return err
		}
		_, err := m.exec(launchctl, "bootstrap", "system", m.file)
		return err
	}
	if _, err := m.exec(systemctl, "daemon-reload"); err != nil {
		return err
	}
	if _, err := m.exec(systemctl, "enable", m.unit); err != nil {
		return err
	}
	// restart also starts a new unit and picks up upgrades on reinstall.
	_, err := m.exec(systemctl, "restart", m.unit)
	return err
}

func (m manager) uninstall(dry bool) error {
	if m.mac {
		if err := m.bootout(dry); err != nil {
			return err
		}
	} else if _, err := m.exec(systemctl, "disable", "--now", m.unit); err != nil {
		return err
	}
	for _, path := range []string{m.binary, m.file} {
		if dry {
			fmt.Fprintln(m.out, "Remove", path)
		} else if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	if !m.mac {
		_, err := m.exec(systemctl, "daemon-reload")
		return err
	}
	return nil
}

// A previous bootstrap may have failed, or an admin may have unloaded the job.
func (m manager) bootout(dry bool) error {
	target := "system/" + m.unit
	if dry {
		fmt.Fprint(m.out, "If already loaded: ")
	} else if output, err := m.exec(launchctl, "print", target); err != nil {
		if strings.Contains(output, "Could not find service") {
			return nil
		}
		return err
	}
	_, err := m.exec(launchctl, "bootout", target)
	return err
}

func (m manager) status() error {
	if !m.mac {
		state, err := m.exec(systemctl, "show", "--property=UnitFileState,ActiveState,SubState,MainPID,Result", m.unit)
		if err == nil && state != "" {
			fmt.Fprintln(m.out, state)
		}
		return err
	}
	state, err := m.exec(launchctl, "print", "system/"+m.unit)
	if err != nil {
		return err
	}
	// launchctl also prints the job's environment. Show only process details.
	for line := range strings.SplitSeq(state, "\n") {
		// Nested dictionaries include separate state fields for coalitions.
		if strings.HasPrefix(line, "\t\t") {
			continue
		}
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "state = ") || strings.HasPrefix(line, "pid = ") || strings.HasPrefix(line, "last exit code = ") {
			fmt.Fprintln(m.out, line)
		}
	}
	return nil
}
