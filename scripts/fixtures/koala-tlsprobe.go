// koala-tlsprobe: W19B's guest TLS client (busybox's own TLS fails against
// common servers with "bad MAC", even without Koala). Test-only.
//
//	koala-tlsprobe [-addr IPv4] [-sni NAME|-] [-port N] HOST
//
// It connects to HOST (or -addr), does a TLS handshake whose server name is
// -sni (default HOST; "-" sends none), sends GET / with Host: HOST, and
// prints the response's status line. Exit 0 on any HTTP response, 1
// otherwise. Certificates aren't checked: the image has no CA bundle, and
// the harness tests the network path, not the certificate.
package main

import (
	"bufio"
	"crypto/tls"
	"flag"
	"fmt"
	"net"
	"os"
	"strings"
	"time"
)

func main() {
	addr := flag.String("addr", "", "connect to this IPv4 address instead of resolving HOST")
	sni := flag.String("sni", "", "the TLS server name (default HOST; - for none)")
	port := flag.Int("port", 443, "the TCP port")
	flag.Parse()
	if flag.NArg() != 1 {
		fmt.Fprintln(os.Stderr, "usage: koala-tlsprobe [-addr IPv4] [-sni NAME|-] [-port N] HOST")
		os.Exit(2)
	}
	host := flag.Arg(0)
	target := host
	if *addr != "" {
		target = *addr
	}
	serverName := host
	switch *sni {
	case "-":
		serverName = ""
	case "":
	default:
		serverName = *sni
	}
	dialer := &net.Dialer{Timeout: 10 * time.Second}
	raw, err := dialer.Dial("tcp4", net.JoinHostPort(target, fmt.Sprint(*port)))
	if err != nil {
		fmt.Fprintln(os.Stderr, "connect:", err)
		os.Exit(1)
	}
	defer raw.Close()
	_ = raw.SetDeadline(time.Now().Add(15 * time.Second))
	conn := tls.Client(raw, &tls.Config{ServerName: serverName, InsecureSkipVerify: true})
	if err := conn.Handshake(); err != nil {
		fmt.Fprintln(os.Stderr, "handshake:", err)
		os.Exit(1)
	}
	if _, err := fmt.Fprintf(conn, "GET / HTTP/1.1\r\nHost: %s\r\nUser-Agent: koala-tlsprobe\r\nConnection: close\r\n\r\n", host); err != nil {
		fmt.Fprintln(os.Stderr, "request:", err)
		os.Exit(1)
	}
	status, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil || !strings.HasPrefix(status, "HTTP/") {
		fmt.Fprintln(os.Stderr, "response:", err, strings.TrimSpace(status))
		os.Exit(1)
	}
	fmt.Println("ok", strings.TrimSpace(status))
}
