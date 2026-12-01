//go:build linux

package device

import (
	"os"
	"path/filepath"
	"runtime"
	"syscall"
	"testing"
	"time"
)

func TestQueryFramebufferConfigNormalReply(t *testing.T) {
	dir := t.TempDir()
	inFIFO := filepath.Join(dir, "in")
	outFIFO := filepath.Join(dir, "out")
	if err := syscall.Mkfifo(inFIFO, 0o600); err != nil {
		t.Fatalf("mkfifo in: %v", err)
	}
	if err := syscall.Mkfifo(outFIFO, 0o600); err != nil {
		t.Fatalf("mkfifo out: %v", err)
	}

	// Open input FIFO non-blocking synchronously before invoking the client so a
	// reader FD is guaranteed present in the kernel before O_WRONLY|O_NONBLOCK.
	inFD, err := syscall.Open(inFIFO, syscall.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		t.Fatalf("open in fifo: %v", err)
	}
	inFile := os.NewFile(uintptr(inFD), inFIFO)

	// Simulate xovi-message-broker listening on input FIFO and replying slowly on output FIFO.
	brokerDone := make(chan struct{})
	go func() {
		defer close(brokerDone)
		defer inFile.Close()
		_ = inFile.SetReadDeadline(time.Now().Add(2 * time.Second))
		buf := make([]byte, 256)
		_, _ = inFile.Read(buf)

		time.Sleep(25 * time.Millisecond)
		outFile, err := os.OpenFile(outFIFO, os.O_WRONLY, 0)
		if err != nil {
			return
		}
		_, _ = outFile.WriteString("0x7f1234560000,960,1696,2,3840,0\n")
		_ = outFile.Close()
	}()

	cfg, err := queryFramebufferConfigPaths(inFIFO, outFIFO, time.Second)
	<-brokerDone
	if err != nil {
		t.Fatalf("queryFramebufferConfigPaths returned error: %v", err)
	}
	if cfg.address != 0x7f1234560000 {
		t.Fatalf("cfg.address = %#x, want 0x7f1234560000", cfg.address)
	}
}

func TestQueryFramebufferConfigInputUnavailableDoesNotLeakGoroutine(t *testing.T) {
	dir := t.TempDir()
	inFIFO := filepath.Join(dir, "in")
	outFIFO := filepath.Join(dir, "out")
	if err := syscall.Mkfifo(inFIFO, 0o600); err != nil {
		t.Fatalf("mkfifo in: %v", err)
	}
	if err := syscall.Mkfifo(outFIFO, 0o600); err != nil {
		t.Fatalf("mkfifo out: %v", err)
	}

	before := runtime.NumGoroutine()
	_, err := queryFramebufferConfigPaths(inFIFO, outFIFO, time.Second)
	if ErrorCode(err) != "broker_input_open_failed" {
		t.Fatalf("error = %v (code %q), want broker_input_open_failed", err, ErrorCode(err))
	}

	// Give any goroutine a moment to settle; verify no leaked reader remains.
	deadline := time.Now().Add(200 * time.Millisecond)
	for time.Now().Before(deadline) {
		if runtime.NumGoroutine() <= before {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("goroutines before=%d after=%d (reader leaked)", before, runtime.NumGoroutine())
}

func TestQueryFramebufferConfigTimeoutOnStalledBrokerDoesNotLeakGoroutine(t *testing.T) {
	dir := t.TempDir()
	inFIFO := filepath.Join(dir, "in")
	outFIFO := filepath.Join(dir, "out")
	if err := syscall.Mkfifo(inFIFO, 0o600); err != nil {
		t.Fatalf("mkfifo in: %v", err)
	}
	if err := syscall.Mkfifo(outFIFO, 0o600); err != nil {
		t.Fatalf("mkfifo out: %v", err)
	}

	inFD, err := syscall.Open(inFIFO, syscall.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		t.Fatalf("open in fifo: %v", err)
	}
	inFile := os.NewFile(uintptr(inFD), inFIFO)

	releaseBroker := make(chan struct{})
	brokerDone := make(chan struct{})
	go func() {
		defer close(brokerDone)
		defer inFile.Close()
		_ = inFile.SetReadDeadline(time.Now().Add(2 * time.Second))
		buf := make([]byte, 256)
		_, _ = inFile.Read(buf)

		// Open output FIFO for writing and intentionally stall without writing/closing.
		outFile, err := os.OpenFile(outFIFO, os.O_WRONLY, 0)
		if err != nil {
			return
		}
		defer outFile.Close()
		<-releaseBroker
	}()

	before := runtime.NumGoroutine()
	_, err = queryFramebufferConfigPaths(inFIFO, outFIFO, 80*time.Millisecond)
	if ErrorCode(err) != "broker_timeout" {
		close(releaseBroker)
		<-brokerDone
		t.Fatalf("error = %v (code %q), want broker_timeout", err, ErrorCode(err))
	}

	// Reader goroutine must exit via read deadline / abort without waiting on releaseBroker.
	deadline := time.Now().Add(350 * time.Millisecond)
	leaked := true
	for time.Now().Before(deadline) {
		if runtime.NumGoroutine() <= before+1 {
			leaked = false
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	close(releaseBroker)
	<-brokerDone
	if leaked {
		t.Fatalf("stalled broker timeout leaked reader goroutine (before=%d after=%d)", before, runtime.NumGoroutine())
	}
}
