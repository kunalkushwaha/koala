package contract

import "syscall"

// BrokerChannelSocketType is the socket type of the inherited broker channel.
// On Darwin a datagram socketpair reports the peer's close to a blocked read.
const BrokerChannelSocketType = syscall.SOCK_DGRAM
