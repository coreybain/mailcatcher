package service

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

const dscl = "/usr/bin/dscl"

func (m manager) prepareMacData() error {
	if err := systemDir(filepath.Dir(m.data), false); err != nil {
		return err
	}
	info, err := os.Lstat(m.data)
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	if info != nil && (!info.IsDir() || info.Mode().Perm() != 0700) {
		return fmt.Errorf("expected a private directory (0700) at %s", m.data)
	}

	id, exists, err := m.macID()
	if err != nil {
		return err
	}
	if info != nil && (!exists || owner(info) != id) {
		return fmt.Errorf("expected %s to own %s", m.user, m.data)
	}
	if !exists {
		if err := m.createAccount(strconv.Itoa(id)); err != nil {
			return err
		}
	}
	if info == nil {
		if err := os.Mkdir(m.data, 0700); err != nil {
			return err
		}
		if err := os.Chown(m.data, id, id); err != nil {
			os.Remove(m.data)
			return err
		}
	}
	return nil
}

// Reserve the same unused number for the local user and its private group.
// Check the search node for conflicts but only accept a local account on reuse.
func (m manager) macID() (int, bool, error) {
	used := make(map[int]bool)
	ids := make([]int, 3)
	for i, field := range [][]string{{"/Users", "UniqueID"}, {"/Groups", "PrimaryGroupID"}, {"/Users", "PrimaryGroupID"}} {
		list, err := m.exec(dscl, "/Search", "-list", field[0], field[1])
		if err != nil {
			return 0, false, err
		}
		for row := range strings.SplitSeq(list, "\n") {
			parts := strings.Fields(row)
			if len(parts) == 0 {
				continue
			}
			id, err := strconv.Atoi(parts[len(parts)-1])
			if parts[0] == m.user {
				if err != nil || id < 400 || id > 499 {
					return 0, false, fmt.Errorf("unexpected account or group %s", m.user)
				}
				ids[i] = id
			} else if err == nil {
				used[id] = true
			}
		}
	}
	if ids[0] != 0 || ids[1] != 0 || ids[2] != 0 {
		id := ids[0]
		if id == 0 || id != ids[1] || id != ids[2] || used[id] {
			return 0, false, fmt.Errorf("conflicting user or group %s", m.user)
		}
		user, err := m.exec(dscl, ".", "-read", "/Users/"+m.user, "UserShell", "IsHidden", "NFSHomeDirectory")
		if err != nil {
			return 0, false, err
		}
		if !strings.Contains(user, "UserShell: /usr/bin/false") || !strings.Contains(user, "IsHidden: 1") ||
			!strings.Contains(user, "NFSHomeDirectory: /var/empty") {
			return 0, false, fmt.Errorf("refusing to reuse an unrelated account %s", m.user)
		}
		return id, true, nil
	}
	for id := 499; id >= 400; id-- {
		if !used[id] {
			return id, false, nil
		}
	}
	return 0, false, errors.New("no free service account ID in 400-499")
}

func (m manager) createAccount(id string) (err error) {
	group, user := "/Groups/"+m.user, "/Users/"+m.user
	// Only remove records created during this attempt if setup fails.
	for _, path := range []string{group, user} {
		if _, err = m.exec(dscl, ".", "-create", path); err != nil {
			return err
		}
		defer func() {
			if err != nil {
				m.exec(dscl, ".", "-delete", path)
			}
		}()
	}
	for _, attr := range [][]string{
		{group, "PrimaryGroupID", id}, {group, "Password", "*"},
		{user, "IsHidden", "1"}, {user, "Password", "*"},
		{user, "UserShell", "/usr/bin/false"}, {user, "NFSHomeDirectory", "/var/empty"},
		{user, "PrimaryGroupID", id}, {user, "UniqueID", id},
	} {
		if _, err = m.exec(dscl, append([]string{".", "-create"}, attr...)...); err != nil {
			return err
		}
	}
	return nil
}
