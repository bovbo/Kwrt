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
	secondStarted := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		if r.URL.Path == "/first" {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		if r.URL.Path == "/second" {
			close(secondStarted)
			<-r.Context().Done()
			return
		}
		http.NotFound(w, r)
	}))
	defer server.Close()

	client := &http.Client{Timeout: 2 * time.Second}
	start := time.Now()
	done := make(chan error, 1)
	go func() {
		_, err := probeAnyURLWinnerBudget(client, 200*time.Millisecond,
			server.URL+"/first", server.URL+"/second")
		done <- err
	}()

	select {
	case <-secondStarted:
	case <-time.After(1 * time.Second):
		t.Fatal("second URL was not attempted")
	}
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("expected shared context deadline to cancel the second URL")
		}
	case <-time.After(1 * time.Second):
		t.Fatal("probe did not stop after the shared deadline")
	}
	if got := requests.Load(); got != 2 {
		t.Fatalf("requests=%d, want both URLs to have been attempted", got)
	}
	if elapsed := time.Since(start); elapsed > time.Second {
		t.Fatalf("shared URL budget was not enforced: elapsed=%v", elapsed)
	}
}
