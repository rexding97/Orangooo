package main

import (
	"fmt"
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
