package session

import (
	"encoding/json"
	"io"
	"sync"
	"time"
)

type eventSink struct {
	mu sync.Mutex
	w  io.Writer
}

func (s *eventSink) emit(kind string, fields map[string]any) {
	if s == nil || s.w == nil {
		return
	}
	record := map[string]any{"at": time.Now().UTC().Format(time.RFC3339Nano), "kind": kind}
	for key, value := range fields {
		record[key] = value
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	_ = json.NewEncoder(s.w).Encode(record)
}
