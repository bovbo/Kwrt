package main

import (
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

func TestSpeedtestCandidateLimit(t *testing.T) {
	cases := []struct {
		avail int
		want  int
	}{
		{avail: 0, want: 3},
		{avail: 12, want: 3},
		{avail: 33, want: 3},
		{avail: 11, want: 2},
		{avail: 7, want: 2},
	}
	for _, tc := range cases {
		if got := speedtestCandidateLimit(tc.avail); got != tc.want {
			t.Errorf("speedtestCandidateLimit(%d)=%d, want %d", tc.avail, got, tc.want)
		}
	}
}

func TestSpeedtestCandidateWindowRotatesWithoutDroppingPriority(t *testing.T) {
	nodes := []NodeMeta{
		{Tag: "n0"}, {Tag: "n1"}, {Tag: "n2"}, {Tag: "n3"},
		{Tag: "n4"}, {Tag: "n5"}, {Tag: "n6"},
	}
	tests := []struct {
		at   time.Time
		want []string
	}{
		{at: time.Unix(0, 0), want: []string{"n0", "n1", "n2"}},
		{at: time.Unix(600, 0), want: []string{"n0", "n3", "n4"}},
		{at: time.Unix(1200, 0), want: []string{"n0", "n5", "n6"}},
	}
	for _, tc := range tests {
		got := speedtestCandidateWindow(nodes, 3, tc.at)
		if len(got) != len(tc.want) {
			t.Fatalf("window length=%d, want %d", len(got), len(tc.want))
		}
		for i := range tc.want {
			if got[i].Tag != tc.want[i] {
				t.Errorf("window[%d]=%q, want %q", i, got[i].Tag, tc.want[i])
			}
		}
	}
}

func TestProbeAnyURLWinnerBudgetSharesDeadline(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		select {
		case <-time.After(300 * time.Millisecond):
			w.WriteHeader(http.StatusNoContent)
		case <-r.Context().Done():
			return
		}
	}))
	defer server.Close()

	client := &http.Client{Timeout: 2 * time.Second}
	start := time.Now()
	_, err := probeAnyURLWinnerBudget(client, 450*time.Millisecond,
		server.URL+"/first", server.URL+"/second")
	elapsed := time.Since(start)
	if err == nil {
		t.Fatal("expected the shared deadline to expire before both URLs finish")
	}
	if got := requests.Load(); got != 2 {
		t.Fatalf("requests=%d, want both URLs to have been attempted", got)
	}
	if elapsed > 750*time.Millisecond {
		t.Fatalf("shared URL budget was not enforced: elapsed=%v", elapsed)
	}
}
