package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func writePresetDir(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, "icons"), 0o755); err != nil {
		t.Fatal(err)
	}
	for i, name := range []string{"g1.png", "g1_1.png", "g1_2.png", "g2.png", "g2_1.png"} {
		if err := os.WriteFile(filepath.Join(dir, "icons", name), []byte{byte(i), 1, 2, 3}, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	preset := `{"groups":[
	 {"name":"温暖小窝","icon":"g1.png","children":[{"name":"房租","icon":"g1_1.png"},{"name":"物业","icon":"g1_2.png"}]},
	 {"name":"公司","icon":"g2.png","children":[{"name":"打车","icon":"g2_1.png"}]}]}`
	if err := os.WriteFile(filepath.Join(dir, "preset.json"), []byte(preset), 0o644); err != nil {
		t.Fatal(err)
	}
	return dir
}

func pushCategory(t *testing.T, st *Store, ledger Ledger, uuid, parent, name, iconType string, sort int) {
	t.Helper()
	var p any
	if parent != "" {
		p = parent
	}
	data, _ := json.Marshal(map[string]any{
		"ledger_uuid": ledger.UUID, "parent_uuid": p, "kind": "expense", "name": name,
		"icon_type": iconType, "icon_ref": "rent", "color_slot": 1, "sort": sort, "hidden": false,
	})
	res, err := st.Push(ledger.ID, []Record{{Table: "categories", UUID: uuid, Rev: 1, UpdatedAt: "2026-12-18T00:00:00.000Z", DeviceID: "phone", Data: data}})
	if err != nil || len(res.Rejected) > 0 {
		t.Fatalf("push: %v %v", err, res.Rejected)
	}
}

func TestImportCategoryPresetMergesByName(t *testing.T) {
	st := newTestStore(t)
	_, ledger := mustAddUser(t, st, "demo", "Demo", "home", "pw-123456")
	pushCategory(t, st, ledger, "g-warm", "", "温暖小窝", "builtin", 3)
	pushCategory(t, st, ledger, "c-rent", "g-warm", "房租", "custom", 0)
	dir := writePresetDir(t)

	dry, err := st.ImportCategoryPreset("demo", dir, true)
	if err != nil {
		t.Fatal(err)
	}
	if dry.GroupsCreated != 1 || dry.ChildrenCreated != 2 || dry.IconsUpdated != 1 {
		t.Fatalf("dry-run stats: %+v", dry)
	}
	before, _, _, _ := st.Pull(ledger.ID, 0, 100)
	if _, err := st.ImportCategoryPreset("demo", dir, true); err != nil {
		t.Fatal(err)
	}
	if after, _, _, _ := st.Pull(ledger.ID, 0, 100); len(after) != len(before) {
		t.Fatalf("dry-run must not write: %d -> %d", len(before), len(after))
	}

	stats, err := st.ImportCategoryPreset("demo", dir, false)
	if err != nil {
		t.Fatal(err)
	}
	if stats.GroupsCreated != 1 || stats.ChildrenCreated != 2 || stats.IconsUpdated != 1 || stats.BlobsWritten != 5 {
		t.Fatalf("stats: %+v", stats)
	}
	recs, _, _, _ := st.Pull(ledger.ID, 0, 100)
	byName := map[string]map[string]any{}
	for _, r := range recs {
		if r.Table != "categories" {
			continue
		}
		var d map[string]any
		_ = json.Unmarshal(r.Data, &d)
		byName[d["name"].(string)] = d
		if d["name"] == "温暖小窝" && r.Rev != 2 {
			t.Fatalf("existing group should be bumped to rev 2, got %d", r.Rev)
		}
	}
	if byName["温暖小窝"]["icon_type"] != "custom" {
		t.Fatal("builtin icon on existing group should be replaced")
	}
	if byName["房租"]["icon_ref"] != "rent" {
		t.Fatal("existing custom icon must stay")
	}
	if byName["物业"]["parent_uuid"] != "g-warm" || byName["物业"]["sort"].(float64) != 1 {
		t.Fatalf("new child should join existing group after existing children: %v", byName["物业"])
	}
	if byName["公司"]["sort"].(float64) != 4 || byName["公司"]["ledger_uuid"] != ledger.UUID {
		t.Fatalf("new group: %v", byName["公司"])
	}
	sha := byName["打车"]["icon_ref"].(string)
	if _, err := st.BlobStat(sha, false); err != nil {
		t.Fatalf("icon blob missing: %v", err)
	}

	again, err := st.ImportCategoryPreset("demo", dir, false)
	if err != nil {
		t.Fatal(err)
	}
	if again.GroupsCreated+again.ChildrenCreated+again.IconsUpdated+again.BlobsWritten != 0 {
		t.Fatalf("second import should be a no-op: %+v", again)
	}
}

func TestImportCategoryPresetIncome(t *testing.T) {
	st := newTestStore(t)
	_, ledger := mustAddUser(t, st, "demo", "Demo", "home", "pw-123456")
	pushCategory(t, st, ledger, "e-other", "", "其他", "builtin", 5)
	dir := writePresetDir(t)
	write := func(preset string) {
		if err := os.WriteFile(filepath.Join(dir, "preset.json"), []byte(preset), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write(`{"groups":[{"kind":"income","name":"其他","icon":"g1.png"}]}`)
	stats, err := st.ImportCategoryPreset("demo", dir, false)
	if err != nil {
		t.Fatal(err)
	}
	// 支出里的同名分类不能动。
	if stats.GroupsCreated != 1 || stats.IconsUpdated != 0 {
		t.Fatalf("stats: %+v", stats)
	}
	// 大类不写图标：只给它下面加小类，大类自己不变。
	write(`{"groups":[{"kind":"income","name":"其他","children":[{"name":"零花钱","icon":"g2.png"}]}]}`)
	stats, err = st.ImportCategoryPreset("demo", dir, false)
	if err != nil {
		t.Fatal(err)
	}
	if stats.GroupsCreated != 0 || stats.ChildrenCreated != 1 || stats.IconsUpdated != 0 {
		t.Fatalf("stats: %+v", stats)
	}
	write(`{"groups":[{"kind":"income","name":"没有的"}]}`)
	if _, err := st.ImportCategoryPreset("demo", dir, false); err == nil {
		t.Fatal("new category without icon must fail")
	}
}
