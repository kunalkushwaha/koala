package contract

import "syscall"

// BrokerChannelSocketType is the socket type of the inherited broker channel.
// A Linux datagram socketpair never reports the peer's close to a blocked
// read, so the helper would not notice koala-broker dying; a sequenced-packet
// pair keeps message boundaries and descriptor passing and reads EOF (L01A).
const BrokerChannelSocketType = syscall.SOCK_SEQPACKET
