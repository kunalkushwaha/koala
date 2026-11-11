package session

import (
	"bytes"
	"crypto/tls"
	"io"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"
)

// bytesConn serves data, then EOF; writes fail the fuzz run.
type bytesConn struct {
	reader *bytes.Reader
	t      *testing.T
}

func (c *bytesConn) Read(p []byte) (int, error) { return c.reader.Read(p) }
func (c *bytesConn) Write(p []byte) (int, error) {
	c.t.Fatalf("wrote %d bytes to the guest", len(p))
	return 0, nil
}
func (c *bytesConn) Close() error                     { return nil }
func (c *bytesConn) LocalAddr() net.Addr              { return &net.TCPAddr{} }
func (c *bytesConn) RemoteAddr() net.Addr             { return &net.TCPAddr{} }
func (c *bytesConn) SetDeadline(time.Time) error      { return nil }
func (c *bytesConn) SetReadDeadline(time.Time) error  { return nil }
func (c *bytesConn) SetWriteDeadline(time.Time) error { return nil }

func helloBytes(serverName string) []byte {
	guest, helper := net.Pipe()
	defer helper.Close()
	go func() {
		_ = guest.SetDeadline(time.Now().Add(time.Second))
		_ = tls.Client(guest, &tls.Config{ServerName: serverName, InsecureSkipVerify: true}).Handshake()
		_ = guest.Close()
	}()
	_ = helper.SetReadDeadline(time.Now().Add(time.Second))
	header := make([]byte, 5)
	if _, err := io.ReadFull(helper, header); err != nil {
		return nil
	}
	body := make([]byte, int(header[3])<<8|int(header[4]))
	if _, err := io.ReadFull(helper, body); err != nil {
		return nil
	}
	return append(header, body...)
}

// W19A (S02A1): the first-bytes reader takes any guest bytes without
// panicking or writing to the guest, never records more than its limit,
// returns a name only for a TLS ClientHello, and never an IP literal.
func FuzzDomainPeek(f *testing.F) {
	for _, seed := range [][]byte{
		helloBytes("pypi.org"), helloBytes(""), helloBytes("a.b.example.com"),
		[]byte("GET / HTTP/1.1\r\nHost: pypi.org\r\n\r\n"),
		[]byte("CONNECT pypi.org:443 HTTP/1.1\r\nHost: pypi.org:443\r\n\r\n"),
		[]byte("GET http://pypi.org/ HTTP/1.1\r\nHost: evil.net\r\n\r\n"),
		[]byte("GET / HTTP/1.1\r\nHost: [::1]:80\r\n\r\n"),
		{0x16, 0x03, 0x01, 0x00, 0x05, 0x01, 0x00, 0x00, 0x01, 0x00},
		{0x16}, {}, []byte("SSH-2.0-x\r\n"),
	} {
		f.Add(seed)
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		recorder := &recordingConn{Conn: &bytesConn{reader: bytes.NewReader(data), t: t}, limit: domainPeekLimit}
		name, reason := domainNameFrom(recorder)
		if len(recorder.recorded) > domainPeekLimit {
			t.Fatalf("recorded %d bytes", len(recorder.recorded))
		}
		if !bytes.HasPrefix(data, recorder.recorded) {
			t.Fatal("recorded bytes are not what the guest sent")
		}
		if reason == "" {
			if len(data) == 0 || data[0] != 0x16 {
				t.Fatal("a name from bytes that aren't a TLS record")
			}
			if name == "" {
				t.Fatal("no name and no reason")
			}
			if _, err := netip.ParseAddr(strings.Trim(name, "[]")); err == nil {
				t.Fatalf("an IP literal %q passed", name)
			}
		} else if name != "" {
			t.Fatalf("a refusal %q with a name %q", reason, name)
		}
	})
}
