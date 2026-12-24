package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// 标签方案导入：把一套「一级标签 → 二级标签」直接写进某个用户的共享账本，
// 手机下次同步时自动拿到。可重复执行：按父级 + 名字查重，已有的跳过。

type tagPreset struct {
	Groups []struct {
		Name     string `json:"name"`
		Children []struct {
			Name  string `json:"name"`
			Emoji string `json:"emoji,omitempty"`
		} `json:"children"`
	} `json:"groups"`
}

type tagImportStats struct {
	GroupsCreated   int
	ChildrenCreated int
	EmojiFilled     int
	Skipped         int
}

const tagImportDeviceID = "ledgerd-tag-import"

type tagRec struct {
	rec  Record
	data map[string]any
}

func (t tagRec) str(key string) string {
	v, _ := t.data[key].(string)
	return v
}

func cmdTag(args []string, dataDir string) error {
	if len(args) == 0 || args[0] != "import-preset" {
		return errors.New("usage: ledgerd tag import-preset --username U --dir DIR [--dry-run]")
	}
	fs := newFlagSet("tag import-preset")
	username := fs.String("username", "", "username whose ledger receives the tags")
	dir := fs.String("dir", "", "preset directory (preset.json)")
	dryRun := fs.Bool("dry-run", false, "only print what would change")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	if *username == "" || *dir == "" {
		return errors.New("--username and --dir are required")
	}
	store, err := openStore(dataDir)
	if err != nil {
		return err
	}
	defer store.Close()
	stats, err := store.ImportTagPreset(*username, *dir, *dryRun)
	if err != nil {
		return err
	}
	prefix := ""
	if *dryRun {
		prefix = "[dry-run] "
	}
	fmt.Printf("%sgroups created: %d, children created: %d, emoji filled: %d, skipped: %d\n",
		prefix, stats.GroupsCreated, stats.ChildrenCreated, stats.EmojiFilled, stats.Skipped)
	return nil
}

func (s *Store) ImportTagPreset(username, dir string, dryRun bool) (tagImportStats, error) {
	var stats tagImportStats
	raw, err := os.ReadFile(filepath.Join(dir, "preset.json"))
	if err != nil {
		return stats, err
	}
	var preset tagPreset
	if err := json.Unmarshal(raw, &preset); err != nil {
		return stats, fmt.Errorf("preset.json: %w", err)
	}
	user, err := getUserByUsername(s.db, username)
	if err != nil {
		return stats, err
	}
	ledger, err := getLedgerByID(s.db, user.LedgerID)
	if err != nil {
		return stats, err
	}

	var tags []tagRec
	since := int64(0)
	for {
		page, next, more, err := s.Pull(ledger.ID, since, MaxPullLimit)
		if err != nil {
			return stats, err
		}
		for _, r := range page {
			if r.Table != "tags" || r.DeletedAt != nil {
				continue
			}
			var data map[string]any
			if err := json.Unmarshal(r.Data, &data); err != nil {
				return stats, fmt.Errorf("tag %s: %w", r.UUID, err)
			}
			tags = append(tags, tagRec{rec: r.Record, data: data})
		}
		since = next
		if !more {
			break
		}
	}

	now := nowISO()
	var out []Record
	newRec := func(data map[string]any) (tagRec, error) {
		b, err := json.Marshal(data)
		if err != nil {
			return tagRec{}, err
		}
		r := Record{Table: "tags", UUID: newUUID(), Rev: 1, UpdatedAt: now, DeviceID: tagImportDeviceID, Data: b}
		out = append(out, r)
		return tagRec{rec: r, data: data}, nil
	}
	maxSort := func(parent string) int {
		m := -1
		for _, t := range tags {
			p, _ := t.data["parent_uuid"].(string)
			if p != parent {
				continue
			}
			if v, ok := t.data["sort"].(float64); ok && int(v) > m {
				m = int(v)
			}
		}
		return m
	}

	topSort := maxSort("")
	for gi, g := range preset.Groups {
		name := strings.TrimSpace(g.Name)
		if name == "" {
			continue
		}
		var group *tagRec
		for i := range tags {
			p, _ := tags[i].data["parent_uuid"].(string)
			if p == "" && strings.TrimSpace(tags[i].str("name")) == name {
				group = &tags[i]
				break
			}
		}
		if group == nil {
			topSort++
			t, err := newRec(map[string]any{
				"created_at": now, "ledger_uuid": ledger.UUID, "parent_uuid": nil,
				"name": name, "color_slot": gi % 4, "sort": topSort,
			})
			if err != nil {
				return stats, err
			}
			tags = append(tags, t)
			group = &tags[len(tags)-1]
			stats.GroupsCreated++
		}
		groupUUID := group.rec.UUID
		childSort := maxSort(groupUUID)
		for _, ch := range g.Children {
			childName := strings.TrimSpace(ch.Name)
			if childName == "" {
				continue
			}
			var existing *tagRec
			for i := range tags {
				p, _ := tags[i].data["parent_uuid"].(string)
				if p == groupUUID && strings.TrimSpace(tags[i].str("name")) == childName {
					existing = &tags[i]
					break
				}
			}
			emoji := strings.TrimSpace(ch.Emoji)
			if existing != nil {
				// 已有标签：只在它还没有表情时补上预设表情，用户自己设过的不动。
				if emoji != "" && strings.TrimSpace(existing.str("emoji")) == "" {
					data := make(map[string]any, len(existing.data)+1)
					for k, v := range existing.data {
						data[k] = v
					}
					data["emoji"] = emoji
					b, err := json.Marshal(data)
					if err != nil {
						return stats, err
					}
					r := existing.rec
					r.Rev++
					r.UpdatedAt = now
					r.DeviceID = tagImportDeviceID
					r.Data = b
					out = append(out, r)
					existing.rec = r
					existing.data = data
					stats.EmojiFilled++
					continue
				}
				stats.Skipped++
				continue
			}
			childSort++
			childData := map[string]any{
				"created_at": now, "ledger_uuid": ledger.UUID, "parent_uuid": groupUUID,
				"name": childName, "color_slot": gi % 4, "sort": childSort,
			}
			if emoji != "" {
				childData["emoji"] = emoji
			}
			t, err := newRec(childData)
			if err != nil {
				return stats, err
			}
			tags = append(tags, t)
			stats.ChildrenCreated++
		}
	}
	if dryRun || len(out) == 0 {
		return stats, nil
	}
	for start := 0; start < len(out); start += MaxBatchRecords {
		end := start + MaxBatchRecords
		if end > len(out) {
			end = len(out)
		}
		res, err := s.Push(ledger.ID, out[start:end])
		if err != nil {
			return stats, err
		}
		if len(res.Rejected) > 0 {
			return stats, fmt.Errorf("%d records rejected", len(res.Rejected))
		}
	}
	return stats, nil
}
