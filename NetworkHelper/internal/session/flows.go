package session

import (
	"errors"
	"io"
	"sync"
)

type flowSet struct {
	mu    sync.Mutex
	max   int
	next  uint64
	flows map[uint64]io.Closer
}

func newFlowSet(max int) *flowSet { return &flowSet{max: max, flows: make(map[uint64]io.Closer)} }

func (f *flowSet) add(closer io.Closer) (uint64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.flows) >= f.max {
		return 0, errors.New("active flow quota reached")
	}
	f.next++
	f.flows[f.next] = closer
	return f.next, nil
}

func (f *flowSet) remove(id uint64) {
	f.mu.Lock()
	delete(f.flows, id)
	f.mu.Unlock()
}

func (f *flowSet) closeAll() int {
	f.mu.Lock()
	current := f.flows
	f.flows = make(map[uint64]io.Closer)
	f.mu.Unlock()
	for _, closer := range current {
		_ = closer.Close()
	}
	return len(current)
}

func (f *flowSet) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.flows)
}
