package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func writeTagPresetDir(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	preset := `{"groups":[
	 {"name":"购物","children":[{"name":"淘宝"},{"name":"京东"}]},
	 {"name":"场合","children":[{"name":"领证"}]}]}`
	if err := os.WriteFile(filepath.Join(dir, "preset.json"), []byte(preset), 0o644); err != nil {
		t.Fatal(err)
	}
	return dir
}

func pushTag(t *testing.T, st *Store, ledger Ledger, uuid, parent, name string, sort int) {
	t.Helper()
	var p any
	if parent != "" {
		p = parent
	}
	data, _ := json.Marshal(map[string]any{
		"ledger_uuid": ledger.UUID, "parent_uuid": p, "name": name, "color_slot": 0, "sort": sort,
	})
	res, err := st.Push(ledger.ID, []Record{{Table: "tags", UUID: uuid, Rev: 1, UpdatedAt: "2026-12-18T00:00:00.000Z", DeviceID: "phone", Data: data}})
	if err != nil || len(res.Rejected) > 0 {
		t.Fatalf("push: %v %v", err, res.Rejected)
	}
}

func TestImportTagPresetMergesByName(t *testing.T) {
	st := newTestStore(t)
	_, ledger := mustAddUser(t, st, "demo", "Demo", "home", "pw-123456")
	pushTag(t, st, ledger, "t-shop", "", "购物", 3)
	pushTag(t, st, ledger, "t-taobao", "t-shop", "淘宝", 0)
	dir := writeTagPresetDir(t)

	dry, err := st.ImportTagPreset("demo", dir, true)
	if err != nil {
		t.Fatal(err)
	}
	if dry.GroupsCreated != 1 || dry.ChildrenCreated != 2 || dry.Skipped != 1 {
		t.Fatalf("dry-run stats: %+v", dry)
	}
	before, _, _, _ := st.Pull(ledger.ID, 0, 100)
	if _, err := st.ImportTagPreset("demo", dir, true); err != nil {
		t.Fatal(err)
	}
	if after, _, _, _ := st.Pull(ledger.ID, 0, 100); len(after) != len(before) {
		t.Fatalf("dry-run must not write: %d -> %d", len(before), len(after))
	}

	stats, err := st.ImportTagPreset("demo", dir, false)
	if err != nil {
		t.Fatal(err)
	}
	if stats.GroupsCreated != 1 || stats.ChildrenCreated != 2 || stats.Skipped != 1 {
		t.Fatalf("stats: %+v", stats)
	}
	recs, _, _, _ := st.Pull(ledger.ID, 0, 100)
	byName := map[string]map[string]any{}
	for _, r := range recs {
		if r.Table != "tags" {
			continue
		}
		var d map[string]any
		_ = json.Unmarshal(r.Data, &d)
		byName[d["name"].(string)] = d
	}
	if byName["淘宝"]["parent_uuid"] != "t-shop" {
		t.Fatalf("existing child should stay under existing parent: %v", byName["淘宝"])
	}
	if byName["京东"]["parent_uuid"] != "t-shop" || byName["京东"]["sort"].(float64) != 1 {
		t.Fatalf("new child should join existing group after existing children: %v", byName["京东"])
	}
	if byName["场合"]["sort"].(float64) != 4 || byName["场合"]["ledger_uuid"] != ledger.UUID {
		t.Fatalf("new group: %v", byName["场合"])
	}
	parentUUID := byName["场合"]["parent_uuid"]
	if parentUUID != nil {
		t.Fatalf("top tag parent should be null, got %v", parentUUID)
	}
	// 新 group 的子标签挂在新建 group 的 uuid 下。
	newGroupUUID := ""
	for _, r := range recs {
		if r.Table != "tags" {
			continue
		}
		var d map[string]any
		_ = json.Unmarshal(r.Data, &d)
		if d["name"] == "场合" {
			newGroupUUID = r.UUID
		}
	}
	if byName["领证"]["parent_uuid"] != newGroupUUID {
		t.Fatalf("new child should hang under new group %s: %v", newGroupUUID, byName["领证"])
	}

	again, err := st.ImportTagPreset("demo", dir, false)
	if err != nil {
		t.Fatal(err)
	}
	if again.GroupsCreated+again.ChildrenCreated != 0 {
		t.Fatalf("second import should be a no-op: %+v", again)
	}
}

func TestTagPresetFileHasNineGroups(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "tools", "tag_preset", "preset.json"))
	if os.IsNotExist(err) {
		t.Skip("private tag preset not present (not shipped in the public repo)")
	}
	if err != nil {
		t.Fatal(err)
	}
	var preset tagPreset
	if err := json.Unmarshal(raw, &preset); err != nil {
		t.Fatal(err)
	}
	if len(preset.Groups) != 9 {
		t.Fatalf("want 9 groups, got %d", len(preset.Groups))
	}
	want := map[string]int{
		"购物": 33, "场合": 6, "奶茶": 44, "吃饭饭": 22, "蛋糕甜品": 26, "护肤": 19,
		"使用成员": 9, "记账人": 2, "地点": 5,
	}
	total := 0
	for _, g := range preset.Groups {
		n, ok := want[g.Name]
		if !ok || len(g.Children) != n {
			t.Fatalf("group %s: want %d children, got %d", g.Name, n, len(g.Children))
		}
		total += len(g.Children)
	}
	if total != 166 {
		t.Fatalf("want 166 children, got %d", total)
	}
}

func TestImportTagPresetFillsOnlyEmptyEmoji(t *testing.T) {
	st := newTestStore(t)
	_, ledger := mustAddUser(t, st, "demo", "Demo", "home", "pw-123456")
	pushTag(t, st, ledger, "t-shop", "", "购物", 0)
	pushTag(t, st, ledger, "t-taobao", "t-shop", "淘宝", 0)
	pushTag(t, st, ledger, "t-jd", "t-shop", "京东", 1)
	// 京东已有用户自己设的表情，不能被覆盖。
	jdData, _ := json.Marshal(map[string]any{"ledger_uuid": ledger.UUID, "parent_uuid": "t-shop", "name": "京东", "sort": 1, "emoji": "🐕"})
	if res, err := st.Push(ledger.ID, []Record{{Table: "tags", UUID: "t-jd", Rev: 2, UpdatedAt: "2026-12-18T00:00:01.000Z", DeviceID: "phone", Data: jdData}}); err != nil || len(res.Rejected) > 0 {
		t.Fatalf("push jd: %v %v", err, res.Rejected)
	}
	dir := t.TempDir()
	preset := `{"groups":[{"name":"购物","children":[{"name":"淘宝","emoji":"🛒"},{"name":"京东","emoji":"🐶"},{"name":"盒马","emoji":"🦛"}]}]}`
	if err := os.WriteFile(filepath.Join(dir, "preset.json"), []byte(preset), 0o600); err != nil {
		t.Fatal(err)
	}

	stats, err := st.ImportTagPreset("demo", dir, false)
	if err != nil {
		t.Fatal(err)
	}
	if stats.EmojiFilled != 1 || stats.ChildrenCreated != 1 || stats.Skipped != 1 {
		t.Fatalf("stats: %+v", stats)
	}
	recs, _, _, _ := st.Pull(ledger.ID, 0, 100)
	got := map[string]PulledRecord{}
	for _, r := range recs {
		got[r.UUID] = r
	}
	var taobao map[string]any
	_ = json.Unmarshal(got["t-taobao"].Data, &taobao)
	if taobao["emoji"] != "🛒" || got["t-taobao"].Rev != 2 || taobao["name"] != "淘宝" || taobao["parent_uuid"] != "t-shop" {
		t.Fatalf("taobao should get emoji with rev bump and keep fields: rev=%d %v", got["t-taobao"].Rev, taobao)
	}
	var jd map[string]any
	_ = json.Unmarshal(got["t-jd"].Data, &jd)
	if jd["emoji"] != "🐕" || got["t-jd"].Rev != 2 {
		t.Fatalf("user emoji must stay: rev=%d %v", got["t-jd"].Rev, jd)
	}

	again, err := st.ImportTagPreset("demo", dir, false)
	if err != nil {
		t.Fatal(err)
	}
	if again.EmojiFilled != 0 || again.ChildrenCreated != 0 {
		t.Fatalf("second import should be a no-op: %+v", again)
	}
}
