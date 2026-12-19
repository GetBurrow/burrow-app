package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"regexp"
	"strconv"
	"strings"
)

// Pipe protocol (see packages/burrow_engine/lib/src/desktop/
// wg_helper_protocol.dart for the client side):
//
//	BRW1 <command> len=<body bytes> [key=value ...]\n<body>
//
// answered by one JSON object, after which the service closes the pipe.

type request struct {
	Command string
	Args    map[string]string
	Body    string
}

type reply struct {
	OK        bool   `json:"ok"`
	Code      string `json:"code,omitempty"`
	Error     string `json:"error,omitempty"`
	Running   bool   `json:"running"`
	Mine      bool   `json:"mine"`
	State     string `json:"state,omitempty"`
	Handshake int64  `json:"handshake"` // epoch ms, 0 = none
	Rx        uint64 `json:"rx"`
	Tx        uint64 `json:"tx"`
}

// Error codes understood by the app (VpnErrorCode).
const (
	codeConfigInvalid = "config_invalid"
	codeEngineMissing = "engine_missing"
	codePermission    = "permission_denied"
	codeUnreachable   = "network_unreachable"
	codeTimeout       = "timeout"
	codeUnknown       = "unknown"
	maxHeaderBytes    = 256
	protocolMagic     = "BRW1"
)

var (
	reCommand = regexp.MustCompile(`^[a-z]{1,16}$`)
	reArg     = regexp.MustCompile(`^([a-z]{1,16})=([a-z0-9]{0,16})$`)
)

func failure(code, msg string) reply { return reply{OK: false, Code: code, Error: msg} }

func (r reply) encode() []byte {
	b, _ := json.Marshal(r)
	return append(b, '\n')
}

func readRequest(r io.Reader) (*request, error) {
	br := bufio.NewReaderSize(r, maxHeaderBytes+1)
	var header []byte
	for {
		b, err := br.ReadByte()
		if err != nil {
			return nil, errors.New("truncated request header")
		}
		if b == '\n' {
			break
		}
		header = append(header, b)
		if len(header) > maxHeaderBytes {
			return nil, errors.New("request header too long")
		}
	}
	fields := strings.Split(string(header), " ")
	if len(fields) < 3 || fields[0] != protocolMagic || !reCommand.MatchString(fields[1]) {
		return nil, errors.New("malformed request header")
	}
	req := &request{Command: fields[1], Args: map[string]string{}}
	length := -1
	for _, f := range fields[2:] {
		m := reArg.FindStringSubmatch(f)
		if m == nil {
			return nil, errors.New("malformed request argument")
		}
		if _, dup := req.Args[m[1]]; dup {
			return nil, errors.New("duplicate request argument")
		}
		req.Args[m[1]] = m[2]
		if m[1] == "len" {
			n, err := strconv.Atoi(m[2])
			if err != nil || n < 0 || n > maxConfigBytes {
				return nil, errors.New("bad body length")
			}
			length = n
		}
	}
	if length < 0 {
		return nil, errors.New("missing body length")
	}
	body := make([]byte, length)
	if _, err := io.ReadFull(br, body); err != nil {
		return nil, errors.New("truncated request body")
	}
	req.Body = string(body)
	return req, nil
}
