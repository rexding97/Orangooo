package main

import (
	"encoding/json"
	"testing"
)

// 时光记录随账本同步；不在白名单里的表仍然拒收。
func TestNormalizeRecordAcceptsMoments(t *testing.T) {
	rec := Record{
		Table:     "moments",
		UUID:      "moment-1",
		Rev:       1,
		UpdatedAt: "2026-12-20T07:00:00Z",
		Data:      json.RawMessage(`{"ledger_uuid":"ledger-home","kind":"note","body":"带团子去公园"}`),
	}
	if err := normalizeRecord(&rec, "phone-a"); err != nil {
		t.Fatalf("moments rejected: %v", err)
	}
	if rec.DeviceID != "phone-a" {
		t.Fatalf("device id = %q", rec.DeviceID)
	}
	rec.Table = "diaries"
	if err := normalizeRecord(&rec, "phone-a"); err == nil {
		t.Fatal("unknown table accepted")
	}
}
