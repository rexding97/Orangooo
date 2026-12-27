package main

import (
	"fmt"
	"net/http"
	"os"
	"sort"
	"sync"
	"testing"
	"time"
)

// One operation is a wave of one push/pull pair per family.
func BenchmarkFamilies(b *testing.B) {
	for _, n := range []int{1, 8, 32} {
		b.Run(fmt.Sprint(n), func(b *testing.B) {
			s, err := openStore(b.TempDir())
			if err != nil {
				b.Fatal(err)
			}
			defer s.Close()
			ids := make([]int64, n)
			for i := range ids {
				tx, err := s.db.Begin()
				if err != nil {
					b.Fatal(err)
				}
				l, err := ensureLedgerTx(tx, fmt.Sprintf("family%d", i))
				if err != nil {
					tx.Rollback()
					b.Fatal(err)
				}
				if err = tx.Commit(); err != nil {
					b.Fatal(err)
				}
				ids[i] = l.ID
			}
			samples := make([]time.Duration, n*b.N)
			before := s.db.Stats()
			var wg sync.WaitGroup
			b.ResetTimer()
			for i, id := range ids {
				wg.Add(1)
				go func(i int, id int64) {
					defer wg.Done()
					var since int64
					for j := 0; j < b.N; j++ {
						records := make([]Record, 10)
						for k := range records {
							records[k] = mustRecord("bills", fmt.Sprintf("b-%d-%d-%d", i, j, k), 1, "2026-12-18T12:00:00.000Z", "device", nil, map[string]any{"amount": 1200})
						}
						start := time.Now()
						if _, err := s.Push(id, records); err != nil {
							b.Error(err)
							return
						}
						rows, next, more, err := s.Pull(id, since, 500)
						samples[i*b.N+j] = time.Since(start)
						if err != nil || more || len(rows) != len(records) || next <= since {
							b.Errorf("family %d rows=%d next=%d more=%v err=%v", i, len(rows), next, more, err)
							return
						}
						for k, row := range rows {
							if row.UUID != records[k].UUID || row.Seq <= since {
								b.Errorf("unexpected row %s seq %d", row.UUID, row.Seq)
								return
							}
							since = row.Seq
						}
						since = next
					}
				}(i, id)
			}
			wg.Wait()
			b.StopTimer()
			sort.Slice(samples, func(i, j int) bool { return samples[i] < samples[j] })
			b.ReportMetric(float64(samples[(len(samples)*95-1)/100])/1e6, "ms/p95")
			b.ReportMetric(float64(len(samples))/b.Elapsed().Seconds(), "pairs/s")
			b.ReportMetric(float64(s.db.Stats().WaitCount-before.WaitCount)/float64(len(samples)), "waits/pair")
		})
	}
}

// Run with LEDGER_HTTP_LOAD=1 and -parallel 32. Each family owns its
// cursor. Login and the initial member pull are outside the timed section.
func TestFamiliesHTTP(t *testing.T) {
	if os.Getenv("LEDGER_HTTP_LOAD") != "1" {
		t.Skip("opt-in loopback load test")
	}
	const rounds = 20
	for _, n := range []int{1, 8, 32} {
		t.Run(fmt.Sprint(n), func(t *testing.T) {
			st, srv, _ := newTestHTTPServer(t)
			client := srv.Client()
			client.Timeout = 15 * time.Second
			samples := make([]time.Duration, n*rounds)
			var once sync.Once
			var start time.Time
			var waits int64
			var waitTime time.Duration
			t.Run("load", func(t *testing.T) {
				for i := range n {
					t.Run(fmt.Sprint(i), func(t *testing.T) {
						name := fmt.Sprintf("family%d", i)
						device := "phone-" + name
						mustAddUser(t, st, name, name, name, "demo-password")
						session := loginViaHTTP(t, client, srv.URL, name, "demo-password", device, device)
						seed := pullViaHTTP(t, client, srv.URL, session.Token, 0, 500)
						if len(seed.Records) != 1 || seed.Records[0].Table != "members" || seed.HasMore {
							t.Fatal("unexpected initial member list")
						}
						since := seed.NextSince
						t.Parallel()
						once.Do(func() {
							stats := st.db.Stats()
							waits, waitTime = stats.WaitCount, stats.WaitDuration
							start = time.Now()
						})
						for j := range rounds {
							since, samples[i*rounds+j] = familyHTTPPair(t, client, srv.URL, session.Token, device, i, j, since)
						}
					})
				}
			})
			if t.Failed() || start.IsZero() {
				return
			}
			elapsed := time.Since(start)
			sort.Slice(samples, func(i, j int) bool { return samples[i] < samples[j] })
			stats := st.db.Stats()
			t.Logf("families=%d pairs=%d p95=%.3fms pairs/s=%.1f waits/pair=%.2f wait_ms/pair=%.3f", n, len(samples), float64(samples[(len(samples)*95-1)/100])/1e6, float64(len(samples))/elapsed.Seconds(), float64(stats.WaitCount-waits)/float64(len(samples)), float64(stats.WaitDuration-waitTime)/1e6/float64(len(samples)))
		})
	}
}

func familyHTTPPair(t *testing.T, client *http.Client, url, token, device string, i, j int, since int64) (int64, time.Duration) {
	t.Helper()
	records := make([]Record, 10)
	for k := range records {
		records[k] = mustRecord("bills", fmt.Sprintf("b-%d-%d-%d", i, j, k), 1, "2026-12-18T12:00:00.000Z", device, nil, map[string]any{"amount": 1200})
	}
	then := time.Now()
	status, push, _ := pushViaHTTP(t, client, url, token, PushRequest{DeviceID: device, Records: records})
	if status != http.StatusOK || len(push.Accepted) != len(records) || len(push.Rejected) != 0 {
		t.Fatalf("round %d status=%d accepted=%d rejected=%d", j, status, len(push.Accepted), len(push.Rejected))
	}
	// Mix single-page reads with paginated pulls.
	limit := 500
	if (i+j)%2 == 0 {
		limit = 6
	}
	for offset := 0; offset < len(records); {
		page := pullViaHTTP(t, client, url, token, since, limit)
		if len(page.Records) != min(limit, len(records)-offset) {
			t.Fatalf("round %d offset %d rows=%d", j, offset, len(page.Records))
		}
		for _, row := range page.Records {
			if row.UUID != records[offset].UUID || row.Seq <= since {
				t.Fatalf("round %d offset %d unexpected %s seq=%d", j, offset, row.UUID, row.Seq)
			}
			since = row.Seq
			offset++
		}
		if page.NextSince != since || page.HasMore != (offset < len(records)) {
			t.Fatalf("round %d incorrect pagination", j)
		}
	}
	if since != push.ServerSeq {
		t.Fatalf("round %d cursor=%d server=%d", j, since, push.ServerSeq)
	}
	return since, time.Since(then)
}
