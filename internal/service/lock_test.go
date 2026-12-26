package service

import (
	"testing"
	"time"
)

func TestMaintenanceLock(t *testing.T) {
	dir := t.TempDir()
	first, err := maintenanceLock(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer first.Close()
	trying := make(chan struct{})
	done := make(chan error, 1)
	go func() {
		close(trying)
		second, err := maintenanceLock(dir)
		if err == nil {
			second.Close()
		}
		done <- err
	}()
	<-trying
	select {
	case err := <-done:
		t.Fatal("simultaneous maintenance was allowed", err)
	case <-time.After(50 * time.Millisecond):
	}
	first.Close()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("could not reacquire maintenance lock")
	}
}
