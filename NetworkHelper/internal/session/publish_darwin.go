package session

import "net"

// shadowProbes: Darwin lets a specific and a wildcard bind with address reuse
// share a port, so bindTCP holds probes on the other form to detect a holder.
const shadowProbes = true

// afterExclusiveBind is a no-op on Darwin, where a closed connection does not
// block rebinding its port (see publish_linux.go).
func afterExclusiveBind(net.Listener) error { return nil }
