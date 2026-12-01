package device

import (
	"bytes"
	"testing"
)

func TestParseFramebufferConfigAcceptsExactMoveTuple(t *testing.T) {
	cfg, err := parseFramebufferConfig("0x7f1234560000,960,1696,2,3840,0\n")
	if err != nil {
		t.Fatalf("parseFramebufferConfig returned unexpected error: %v", err)
	}
	if cfg.address != 0x7f1234560000 || cfg.width != 960 || cfg.height != 1696 || cfg.pixelType != 2 || cfg.bytesPerLine != 3840 || cfg.requiresReload {
		t.Fatalf("parsed config = %#v", cfg)
	}
}

func TestParseFramebufferConfigRejectsNullAndMismatchedTuples(t *testing.T) {
	if _, err := parseFramebufferConfig("NULL\n"); ErrorCode(err) != "not_ready" {
		t.Fatalf("NULL error = %v, want not_ready", err)
	}
	for _, invalid := range []string{
		"",
		"0x0,960,1696,2,3840,0",
		"0x1000,960,1696,2,3840",
		"0x1000,960,1696,2,3840,2",
		"0x1000,960,1696,2,3840,1",
		"0x1000,954,1696,2,3840,0",
	} {
		if _, err := parseFramebufferConfig(invalid); err == nil {
			t.Fatalf("parseFramebufferConfig(%q) unexpectedly succeeded", invalid)
		}
	}
}

func TestCropMoveFrameDropsPaddingPixelsPerRow(t *testing.T) {
	backing := make([]byte, moveBackingBytes)
	for row := 0; row < moveHeight; row++ {
		rowStart := row * moveBytesPerLine
		for x := 0; x < moveVisibleWidth; x++ {
			offset := rowStart + x*4
			backing[offset] = byte(x & 0xff)
			backing[offset+1] = byte(row & 0xff)
			backing[offset+2] = 0xaa
			backing[offset+3] = 0xff
		}
		for x := moveVisibleWidth; x < moveBackingWidth; x++ {
			offset := rowStart + x*4
			backing[offset] = 0xde
			backing[offset+1] = 0xad
			backing[offset+2] = 0xbe
			backing[offset+3] = 0xef
		}
	}

	visible, err := cropMoveFrame(backing)
	if err != nil {
		t.Fatalf("cropMoveFrame returned error: %v", err)
	}
	if len(visible) != moveVisibleBytes {
		t.Fatalf("len(visible) = %d, want %d", len(visible), moveVisibleBytes)
	}
	if !bytes.Equal(visible[:4], []byte{0, 0, 0xaa, 0xff}) {
		t.Fatalf("first pixel = %x", visible[:4])
	}
	lastRowStart := (moveHeight - 1) * moveVisibleRowSize
	lastPixel := visible[lastRowStart+(moveVisibleWidth-1)*4 : lastRowStart+moveVisibleWidth*4]
	wantLast := []byte{byte((moveVisibleWidth - 1) & 0xff), byte((moveHeight - 1) & 0xff), 0xaa, 0xff}
	if !bytes.Equal(lastPixel, wantLast) {
		t.Fatalf("last pixel = %x, want %x", lastPixel, wantLast)
	}
	if _, err := cropMoveFrame(backing[:moveBackingBytes-1]); ErrorCode(err) != "short_backing_frame" {
		t.Fatalf("short frame error = %v, want short_backing_frame", err)
	}
}
