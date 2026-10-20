package session

import (
	"net"
	"syscall"
)

// shadowProbes: Linux itself refuses a bind that overlaps a listener on the
// same port in either form (specific or wildcard), and its own probes would
// collide with the final bind, so bindTCP binds directly (L01A).
const shadowProbes = false

// afterExclusiveBind lets connections accepted later on a port-0 TCP
// publication inherit SO_REUSEADDR. Linux refuses a new bind while a closed
// connection without it waits in FIN_WAIT2, so without this a session's dead
// flows would block the port after close. A live listener still blocks every
// other bind, so the publication stays exclusive (L01A).
func afterExclusiveBind(listener net.Listener) error {
	tcp, ok := listener.(*net.TCPListener)
	if !ok {
		return nil
	}
	raw, err := tcp.SyscallConn()
	if err != nil {
		return err
	}
	var failure error
	if err := raw.Control(func(fd uintptr) {
		failure = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_REUSEADDR, 1)
	}); err != nil {
		return err
	}
	return failure
}
