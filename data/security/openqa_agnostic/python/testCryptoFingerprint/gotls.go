// gotls: report the TLS group crypto/tls negotiates with default settings.
//
//	gotls pair CERT KEY      in-process server+client, both default config
//	gotls client HOST:PORT   default client against an external server
package main

import (
	"crypto/tls"
	"fmt"
	"io"
	"os"
)

func main() {
	if len(os.Args) < 3 || (os.Args[1] == "pair" && len(os.Args) < 4) {
		fmt.Fprintln(os.Stderr, "usage: gotls pair CERT KEY | gotls client HOST:PORT")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "pair":
		cert, err := tls.LoadX509KeyPair(os.Args[2], os.Args[3])
		check(err)
		ln, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{cert}})
		check(err)
		go func() {
			c, err := ln.Accept()
			if err == nil {
				c.(*tls.Conn).Handshake()
				io.Copy(io.Discard, c)
				c.Close()
			}
		}()
		report(ln.Addr().String())
	case "client":
		report(os.Args[2])
	}
}

func report(addr string) {
	c, err := tls.Dial("tcp", addr, &tls.Config{InsecureSkipVerify: true})
	check(err)
	st := c.ConnectionState()
	fmt.Printf("version=%s curve=%s\n", tls.VersionName(st.Version), st.CurveID)
	c.Close()
}

func check(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		os.Exit(1)
	}
}
