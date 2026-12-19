package main

import (
	"strings"
	"testing"
)

func TestReadRequest(t *testing.T) {
	req, err := readRequest(strings.NewReader("BRW1 up len=6 killswitch=on\nabc€"))
	if err != nil {
		t.Fatal(err)
	}
	if req.Command != "up" || req.Args["killswitch"] != "on" || req.Body != "abc€" {
		t.Fatalf("%+v", req)
	}
	req, err = readRequest(strings.NewReader("BRW1 status len=0\n"))
	if err != nil || req.Command != "status" || req.Body != "" {
		t.Fatalf("%+v %v", req, err)
	}
	for _, bad := range []string{
		"",
		"BRW1 up\n",
		"BRW2 up len=0\n",
		"BRW1 up len=10\nshort",
		"BRW1 up len=-1\n",
		"BRW1 up len=99999\n",
		"BRW1 UP len=0\n",
		"BRW1 up len=0 len=0\n",
		"BRW1 up len=0 x=../..\n",
		"BRW1 up len=0 " + strings.Repeat("a", 300) + "\n",
		"BRW1 up len=0",
	} {
		if _, err := readRequest(strings.NewReader(bad)); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
}

func TestReplyJSON(t *testing.T) {
	got := string(reply{OK: true, Running: true, Mine: true, State: "running", Handshake: 1764763200000, Rx: 10, Tx: 20}.encode())
	want := `{"ok":true,"running":true,"mine":true,"state":"running","handshake":1764763200000,"rx":10,"tx":20}` + "\n"
	if got != want {
		t.Fatalf("got %s", got)
	}
	got = string(failure(codeConfigInvalid, "nope").encode())
	if got != `{"ok":false,"code":"config_invalid","error":"nope","running":false,"mine":false,"handshake":0,"rx":0,"tx":0}`+"\n" {
		t.Fatalf("got %s", got)
	}
}
