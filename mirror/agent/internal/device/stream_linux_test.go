//go:build linux

package device

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func TestFindChangedRegionAndPackRegion(t *testing.T) {
	previous := make([]byte, moveVisibleBytes)
	current := make([]byte, moveVisibleBytes)
	scratch := make([]byte, moveVisibleBytes)

	if region, changed := findChangedRegion(current, previous, false); changed {
		t.Fatalf("expected no change for identical frames, got %#v", region)
	}
	if region, changed := findChangedRegion(current, previous, true); !changed || region.width != moveVisibleWidth || region.height != moveHeight {
		t.Fatalf("forceFull returned (%#v, %t)", region, changed)
	}

	setPixel := func(buf []byte, x, y int, rgba [4]byte) {
		off := y*moveVisibleRowSize + x*4
		copy(buf[off:off+4], rgba[:])
	}
	setPixel(current, 10, 20, [4]byte{1, 2, 3, 255})
	setPixel(current, 14, 22, [4]byte{4, 5, 6, 255})

	region, changed := findChangedRegion(current, previous, false)
	if !changed {
		t.Fatal("expected changed region")
	}
	wantRegion := changedRegion{x: 10, y: 20, width: 5, height: 3}
	if region != wantRegion {
		t.Fatalf("region = %#v, want %#v", region, wantRegion)
	}

	packed := packRegion(current, scratch, region)
	if len(packed) != 5*3*4 {
		t.Fatalf("len(packed) = %d, want %d", len(packed), 5*3*4)
	}
	if !bytes.Equal(packed[:4], []byte{1, 2, 3, 255}) {
		t.Fatalf("packed top-left = %x", packed[:4])
	}
	bottomRight := packed[len(packed)-4:]
	if !bytes.Equal(bottomRight, []byte{4, 5, 6, 255}) {
		t.Fatalf("packed bottom-right = %x", bottomRight)
	}
}

func TestMakeStreamHeaderEncodesRMM1(t *testing.T) {
	region := changedRegion{x: 10, y: 20, width: 100, height: 200}
	header := makeStreamHeader(42, region, true, 100*200*4)
	if string(header[0:4]) != "RMM1" || header[4] != 1 || header[5] != 1 {
		t.Fatalf("header prefix = %x", header[:8])
	}
	if got := binary.LittleEndian.Uint16(header[6:8]); got != streamHeaderBytes {
		t.Fatalf("header bytes = %d", got)
	}
	if got := binary.LittleEndian.Uint64(header[8:16]); got != 42 {
		t.Fatalf("sequence = %d", got)
	}
	if got := binary.LittleEndian.Uint32(header[24:28]); got != 100*200*4 {
		t.Fatalf("payloadBytes = %d", got)
	}
}
