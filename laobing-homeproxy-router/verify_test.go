package main

import "testing"

func TestVerifyAttemptLimit(t *testing.T) {
	cases := []struct {
		candidates int
		want       int
	}{
		{candidates: 0, want: 0},
		{candidates: 1, want: 1},
		{candidates: 3, want: 3},
		{candidates: 6, want: 3},
		{candidates: 14, want: 3},
	}
	for _, tc := range cases {
		if got := verifyAttemptLimit(tc.candidates); got != tc.want {
			t.Errorf("verifyAttemptLimit(%d)=%d, want %d", tc.candidates, got, tc.want)
		}
	}
}
