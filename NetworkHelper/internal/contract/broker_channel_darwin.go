package contract

import "syscall"

// BrokerChannelSocketType is the socket type of the inherited broker channel.
// Darwin has no sequenced-packet Unix sockets, so the channel is a datagram
// socketpair. Its read fails at once ("connection reset by peer") when the
// peer has already closed, but a read that is already blocked is never woken
// by the peer's close (#491). The helper then finds the loss on its next send
// to the broker, which fails the same way, so a lost channel still refuses a
// connection at once; a connection already waiting for its ack waits out
// session.BrokerAckTimeout.
const BrokerChannelSocketType = syscall.SOCK_DGRAM
