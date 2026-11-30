package systems

import (
	"context"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
)

func TestDoReqRetriesRequestTimeout(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if requests.Add(1) == 1 {
			w.WriteHeader(http.StatusRequestTimeout)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()

	_, status, retries, err := doReq(context.Background(), http.MethodPost, server.URL, "application/json", []byte(`{}`))
	if err != nil {
		t.Fatalf("doReq returned an error after a successful retry: %v", err)
	}
	if status != http.StatusNoContent {
		t.Fatalf("status = %d; want %d", status, http.StatusNoContent)
	}
	if retries != 1 {
		t.Fatalf("retries = %d; want 1", retries)
	}
	if got := requests.Load(); got != 2 {
		t.Fatalf("requests = %d; want 2", got)
	}
}

func TestRetryableStatus(t *testing.T) {
	for _, status := range []int{408, 429, 502, 503, 504} {
		if !isRetryableStatus(status) {
			t.Errorf("status %d should be retryable", status)
		}
	}
	for _, status := range []int{400, 401, 404, 409, 500, 501} {
		if isRetryableStatus(status) {
			t.Errorf("status %d should not be retryable", status)
		}
	}
}
