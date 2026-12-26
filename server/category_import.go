package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// 分类方案导入：把一套「大类 → 小类 + 自定义图标」直接写进某个用户的共享账本，
// 手机下次同步时自动拿到分类并下载图标，不需要在 App 里打包图标。
//
// 规则（可重复执行）：
//   - 按名字查重：大类按「同为支出或收入 + 一级 + 同名」，小类按「同一大类下同名」；已有的不重建。
//   - 已有的同名分类如果还是内置图标，换成方案里的图标；已经是自定义图标的不动。
//   - 新建的排在现有分类后面。

type categoryPreset struct {
	Groups []struct {
		// 支出（默认）还是收入。
		Kind string `json:"kind"`
		Name string `json:"name"`
		// 大类可以不写图标：只是为了找到它下面的小类。
		Icon     string `json:"icon"`
		Children []struct {
			Name string `json:"name"`
			Icon string `json:"icon"`
		} `json:"children"`
	} `json:"groups"`
}

type categoryImportStats struct {
	GroupsCreated   int
	ChildrenCreated int
	IconsUpdated    int
	BlobsWritten    int
}

const categoryImportDeviceID = "ledgerd-category-import"

type catRec struct {
	rec  Record
	data map[string]any
}

func (c catRec) str(key string) string {
	v, _ := c.data[key].(string)
	return v
}

func cmdCategory(args []string, dataDir string) error {
	if len(args) == 0 || args[0] != "import-preset" {
		return errors.New("usage: ledgerd category import-preset --username U --dir DIR [--dry-run]")
	}
	fs := newFlagSet("category import-preset")
	username := fs.String("username", "", "username whose ledger receives the categories")
	dir := fs.String("dir", "", "preset directory (preset.json + icons/)")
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
	stats, err := store.ImportCategoryPreset(*username, *dir, *dryRun)
	if err != nil {
		return err
	}
	prefix := ""
	if *dryRun {
		prefix = "[dry-run] "
	}
	fmt.Printf("%sgroups created: %d, children created: %d, icons updated: %d, blobs written: %d\n",
		prefix, stats.GroupsCreated, stats.ChildrenCreated, stats.IconsUpdated, stats.BlobsWritten)
	return nil
}

func (s *Store) ImportCategoryPreset(username, dir string, dryRun bool) (categoryImportStats, error) {
	var stats categoryImportStats
	raw, err := os.ReadFile(filepath.Join(dir, "preset.json"))
	if err != nil {
		return stats, err
	}
	var preset categoryPreset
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

	// 读出账本里现有的分类（最新版本）。
	var cats []catRec
	since := int64(0)
	for {
		page, next, more, err := s.Pull(ledger.ID, since, MaxPullLimit)
		if err != nil {
			return stats, err
		}
		for _, r := range page {
			if r.Table != "categories" || r.DeletedAt != nil {
				continue
			}
			var data map[string]any
			if err := json.Unmarshal(r.Data, &data); err != nil {
				return stats, fmt.Errorf("category %s: %w", r.UUID, err)
			}
			cats = append(cats, catRec{rec: r.Record, data: data})
		}
		since = next
		if !more {
			break
		}
	}

	// 图标：内容 sha256 当作 blob 名（和 App 上传自定义图标的规则一致）。
	iconSha := map[string]string{}
	loadIcon := func(file string) (string, error) {
		if sha, ok := iconSha[file]; ok {
			return sha, nil
		}
		b, err := os.ReadFile(filepath.Join(dir, "icons", file))
		if err != nil {
			return "", err
		}
		sum := sha256.Sum256(b)
		sha := hex.EncodeToString(sum[:])
		if _, err := s.BlobStat(sha, false); err != nil {
			if !dryRun {
				if err := s.PutBlob(sha, b, false); err != nil {
					return "", err
				}
			}
			stats.BlobsWritten++
		}
		if !dryRun {
			if err := s.AssociateBlob(ledger.ID, sha); err != nil {
				return "", err
			}
		}
		iconSha[file] = sha
		return sha, nil
	}

	now := nowISO()
	var out []Record
	newRec := func(data map[string]any) (catRec, error) {
		b, err := json.Marshal(data)
		if err != nil {
			return catRec{}, err
		}
		r := Record{Table: "categories", UUID: newUUID(), Rev: 1, UpdatedAt: now, DeviceID: categoryImportDeviceID, Data: b}
		out = append(out, r)
		return catRec{rec: r, data: data}, nil
	}
	updateIcon := func(c catRec, sha string) error {
		if c.str("icon_type") == "custom" {
			return nil
		}
		data := map[string]any{}
		for k, v := range c.data {
			data[k] = v
		}
		data["icon_type"] = "custom"
		data["icon_ref"] = sha
		b, err := json.Marshal(data)
		if err != nil {
			return err
		}
		out = append(out, Record{Table: "categories", UUID: c.rec.UUID, Rev: c.rec.Rev + 1, UpdatedAt: now, DeviceID: categoryImportDeviceID, Data: b})
		stats.IconsUpdated++
		return nil
	}
	maxSort := func(parent, kind string) int {
		m := -1
		for _, c := range cats {
			p, _ := c.data["parent_uuid"].(string)
			if p != parent || (parent == "" && c.str("kind") != kind) {
				continue
			}
			if v, ok := c.data["sort"].(float64); ok && int(v) > m {
				m = int(v)
			}
		}
		return m
	}

	topSort := map[string]int{"expense": maxSort("", "expense"), "income": maxSort("", "income")}
	for gi, g := range preset.Groups {
		colorSlot := gi % 4
		kind := g.Kind
		if kind == "" {
			kind = "expense"
		}
		if _, ok := topSort[kind]; !ok {
			return stats, fmt.Errorf("%s: unknown kind %q", g.Name, kind)
		}
		gsha := ""
		if g.Icon != "" {
			if gsha, err = loadIcon(g.Icon); err != nil {
				return stats, err
			}
		}
		var group *catRec
		for i := range cats {
			p, _ := cats[i].data["parent_uuid"].(string)
			if p == "" && cats[i].str("kind") == kind && strings.TrimSpace(cats[i].str("name")) == g.Name {
				group = &cats[i]
				break
			}
		}
		if group == nil {
			if gsha == "" {
				return stats, fmt.Errorf("%s: new category needs an icon", g.Name)
			}
			topSort[kind]++
			c, err := newRec(map[string]any{
				"created_at": now, "ledger_uuid": ledger.UUID, "parent_uuid": nil,
				"kind": kind, "name": g.Name, "icon_type": "custom", "icon_ref": gsha,
				"color_slot": colorSlot, "sort": topSort[kind], "hidden": false,
			})
			if err != nil {
				return stats, err
			}
			cats = append(cats, c)
			group = &cats[len(cats)-1]
			stats.GroupsCreated++
		} else if gsha != "" {
			if err := updateIcon(*group, gsha); err != nil {
				return stats, err
			}
		}
		groupUUID := group.rec.UUID
		childSort := maxSort(groupUUID, kind)
		for _, ch := range g.Children {
			sha, err := loadIcon(ch.Icon)
			if err != nil {
				return stats, err
			}
			var existing *catRec
			for i := range cats {
				p, _ := cats[i].data["parent_uuid"].(string)
				if p == groupUUID && strings.TrimSpace(cats[i].str("name")) == ch.Name {
					existing = &cats[i]
					break
				}
			}
			if existing != nil {
				if err := updateIcon(*existing, sha); err != nil {
					return stats, err
				}
				continue
			}
			childSort++
			c, err := newRec(map[string]any{
				"created_at": now, "ledger_uuid": ledger.UUID, "parent_uuid": groupUUID,
				"kind": kind, "name": ch.Name, "icon_type": "custom", "icon_ref": sha,
				"color_slot": colorSlot, "sort": childSort, "hidden": false,
			})
			if err != nil {
				return stats, err
			}
			cats = append(cats, c)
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
