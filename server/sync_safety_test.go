package main

import (
	"encoding/json"
	"path/filepath"
	"testing"
)

func safetyRecord(rev int, note string) Record {
	return Record{
		Table: "bills", UUID: "bill-1", Rev: int64(rev), DeviceID: "phone-a",
		UpdatedAt: "2026-12-20T10:00:00Z", Data: json.RawMessage(`{"note":"` + note + `"}`),
	}
}

// 时间只到秒：同一台手机一秒内改两次，第二次不能被当成重复丢掉。
func TestSameSecondEditIsKept(t *testing.T) {
	store, err := openStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	_, ledger, err := store.AddUser("chengzi", "橙子", "home", "password-123")
	if err != nil {
		t.Fatal(err)
	}
	for rev, note := range []string{"first", "second"} {
		if _, err := store.Push(ledger.ID, []Record{safetyRecord(rev+1, note)}); err != nil {
			t.Fatal(err)
		}
	}
	got, _, _, err := store.Pull(ledger.ID, 0, 10)
	if err != nil {
		t.Fatal(err)
	}
	for _, r := range got {
		if r.UUID == "bill-1" {
			if string(r.Data) != `{"note":"second"}` || r.Rev != 2 {
				t.Fatalf("stored rev %d %s", r.Rev, r.Data)
			}
			return
		}
	}
	t.Fatal("record missing")
}

func TestRestoreChangesEpoch(t *testing.T) {
	data := t.TempDir()
	store, err := openStore(data)
	if err != nil {
		t.Fatal(err)
	}
	before := store.Epoch()
	if before == "" {
		t.Fatal("no epoch")
	}
	backup := filepath.Join(t.TempDir(), "backup")
	if _, err := store.BackupTo(backup); err != nil {
		t.Fatal(err)
	}
	store.Close()
	if err := cmdRestore([]string{backup, "--force"}, data); err != nil {
		t.Fatal(err)
	}
	store, err = openStore(data)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if after := store.Epoch(); after == "" || after == before {
		t.Fatalf("epoch %q -> %q", before, after)
	}
}
