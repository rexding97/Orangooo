package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"time"
)

// Version is reported by /healthz and logged at startup.
const Version = "0.1.0"

const (
	isoMillisLayout = "2006-01-02T15:04:05.000Z"
	// MaxBlobBytes is the per-file limit for originals and thumbnails (30 MiB).
	MaxBlobBytes = 30 * 1024 * 1024
	// MaxBatchRecords is the maximum number of records accepted in one push.
	MaxBatchRecords = 500
	// MaxPullLimit is the largest page accepted by pull.
	MaxPullLimit = 500
)

var allowedTables = map[string]bool{
	"ledgers":         true,
	"members":         true,
	"categories":      true,
	"tags":            true,
	"bills":           true,
	"bill_tags":       true,
	"refunds":         true,
	"attachments":     true,
	"recurring_rules": true,
	"accounts":        true,
	"budgets":         true,
	"savings_goals":   true,
	"savings_entries": true,
	"item_types":      true,
	"items":           true,
	"item_logs":       true,
	"ai_profiles":     true,
	"ai_rules":        true,
	"ai_memories":     true,
	"moments":         true,
}

var (
	sha256Pattern = regexp.MustCompile(`^[0-9a-fA-F]{64}$`)
	usernameRegex = regexp.MustCompile(`^[A-Za-z0-9_.-]{1,64}$`)
)

// Record is the generic sync record shared by push, pull and rejected responses.
type Record struct {
	Table     string          `json:"table"`
	UUID      string          `json:"uuid"`
	Rev       int64           `json:"rev"`
	UpdatedAt string          `json:"updated_at"`
	DeviceID  string          `json:"device_id"`
	DeletedAt *string         `json:"deleted_at"`
	Data      json.RawMessage `json:"data"`
}

// PulledRecord is a record returned by pull, with its ledger sequence number.
type PulledRecord struct {
	Record
	Seq int64 `json:"seq"`
}

type PushRequest struct {
	DeviceID string   `json:"device_id"`
	Records  []Record `json:"records"`
}

type PushResponse struct {
	Accepted  []string `json:"accepted"`
	Rejected  []Record `json:"rejected"`
	ServerSeq int64    `json:"server_seq"`
}

type PullResponse struct {
	Records   []PulledRecord `json:"records"`
	NextSince int64          `json:"next_since"`
	HasMore   bool           `json:"has_more"`
	// Epoch 是数据库的代号，从备份恢复后会换，手机据此从头对一遍。
	Epoch string `json:"epoch,omitempty"`
}

type LoginRequest struct {
	Username   string `json:"username"`
	Password   string `json:"password"`
	DeviceID   string `json:"device_id"`
	DeviceName string `json:"device_name"`
}

type UserInfo struct {
	UUID       string `json:"uuid"`
	Username   string `json:"username"`
	Display    string `json:"display"`
	MemberUUID string `json:"member_uuid"`
}

type LedgerInfo struct {
	UUID string `json:"uuid"`
	Name string `json:"name"`
}

type LoginResponse struct {
	Token  string     `json:"token"`
	User   UserInfo   `json:"user"`
	Ledger LedgerInfo `json:"ledger"`
}

type RegisterRequest struct {
	Username   string `json:"username"`
	Display    string `json:"display"`
	Password   string `json:"password"`
	LedgerName string `json:"ledger_name"`
	DeviceID   string `json:"device_id"`
	DeviceName string `json:"device_name"`
	// InviteCode 只有要求邀请码的服务才看。
	InviteCode string `json:"invite_code,omitempty"`
}

type LedgerSummary struct {
	UUID        string `json:"uuid"`
	Name        string `json:"name"`
	MemberUUID  string `json:"member_uuid"`
	Role        string `json:"role"`
	MemberCount int    `json:"member_count"`
	Active      bool   `json:"active"`
	BillCount   int    `json:"bill_count"`
}

type LedgerListResponse struct {
	Ledgers []LedgerSummary `json:"ledgers"`
}

type LedgerSessionResponse struct {
	User   UserInfo   `json:"user"`
	Ledger LedgerInfo `json:"ledger"`
}

type CreateLedgerRequest struct {
	Name string `json:"name"`
}

type SwitchLedgerRequest struct {
	LedgerUUID string `json:"ledger_uuid"`
}

type JoinLedgerRequest struct {
	Code string `json:"code"`
}

type ShareLedgerResponse struct {
	Code       string `json:"code"`
	LedgerUUID string `json:"ledger_uuid"`
}

type HealthResponse struct {
	Ok         bool   `json:"ok"`
	Version    string `json:"version"`
	DBOK       bool   `json:"db_ok"`
	BlobsDirOK bool   `json:"blobs_dir_ok"`
}

type ErrorResponse struct {
	Error string `json:"error"`
}

// normalizeTimestamp parses RFC3339 (with any fraction/offset) and returns the
// canonical UTC millisecond form, "2006-01-02T15:04:05.000Z".
func normalizeTimestamp(s string) (string, error) {
	t, err := time.Parse(time.RFC3339Nano, strings.TrimSpace(s))
	if err != nil {
		return "", err
	}
	return t.UTC().Format(isoMillisLayout), nil
}

func normalizeSHA(s string) (string, error) {
	if !sha256Pattern.MatchString(s) {
		return "", errors.New("invalid sha256")
	}
	return strings.ToLower(s), nil
}

// normalizeRecord validates a record and canonicalizes timestamps, device id
// fallback and data JSON (must be an object; empty/null becomes {}).
func normalizeRecord(rec *Record, fallbackDeviceID string) error {
	if !allowedTables[rec.Table] {
		return fmt.Errorf("table %q is not allowed", rec.Table)
	}
	rec.UUID = strings.TrimSpace(rec.UUID)
	if rec.UUID == "" || len(rec.UUID) > 200 {
		return errors.New("uuid is required")
	}
	if strings.TrimSpace(rec.UpdatedAt) == "" {
		return errors.New("updated_at is required")
	}
	updatedAt, err := normalizeTimestamp(rec.UpdatedAt)
	if err != nil {
		return fmt.Errorf("updated_at: %w", err)
	}
	rec.UpdatedAt = updatedAt

	if rec.DeletedAt != nil {
		raw := strings.TrimSpace(*rec.DeletedAt)
		if raw == "" {
			rec.DeletedAt = nil
		} else {
			deletedAt, err := normalizeTimestamp(raw)
			if err != nil {
				return fmt.Errorf("deleted_at: %w", err)
			}
			rec.DeletedAt = &deletedAt
		}
	}
	rec.DeviceID = strings.TrimSpace(rec.DeviceID)
	if rec.DeviceID == "" {
		rec.DeviceID = strings.TrimSpace(fallbackDeviceID)
	}
	if rec.DeviceID == "" {
		return errors.New("device_id is required")
	}

	data := bytes.TrimSpace(rec.Data)
	if len(data) == 0 || bytes.Equal(data, []byte("null")) {
		data = []byte("{}")
	}
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(data, &obj); err != nil || obj == nil {
		return errors.New("data must be a JSON object")
	}
	var compact bytes.Buffer
	if err := json.Compact(&compact, data); err != nil {
		return fmt.Errorf("data: %w", err)
	}
	rec.Data = json.RawMessage(append([]byte(nil), compact.Bytes()...))
	return nil
}

// compareRecords implements the record-level LWW rule:
// compare (updated_at, device_id) lexicographically. Returns 1 when incoming
// is newer, -1 when existing is newer and 0 when they are identical.
func compareRecords(existing, incoming Record) int {
	if incoming.UpdatedAt != existing.UpdatedAt {
		if incoming.UpdatedAt > existing.UpdatedAt {
			return 1
		}
		return -1
	}
	if incoming.DeviceID != existing.DeviceID {
		if incoming.DeviceID > existing.DeviceID {
			return 1
		}
		return -1
	}
	// 时间只到秒：同一台设备同一秒里又改了一次，靠版本号分先后，不能当成重复丢掉。
	if incoming.Rev > existing.Rev {
		return 1
	}
	return 0
}
