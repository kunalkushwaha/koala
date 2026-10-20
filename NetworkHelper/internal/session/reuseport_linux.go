package session

// soReusePort is SO_REUSEPORT from Linux's <asm-generic/socket.h>; Go's
// syscall package does not define it for Linux (L01A).
const soReusePort = 15
