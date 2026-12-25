package main

import (
	"bytes"
	"context"
	"io"
	"strings"
	"sync"
	"unicode/utf8"
)

type snapshot struct {
	Waiting bool
	Output  string
}

// Each program gets one stdin queue. The Swift caller only supplies input
// while a guest read is pending. A queued line does not retain a C pointer.
type console struct {
	mu       sync.Mutex
	output   bytes.Buffer
	input    chan string
	waiting  bool
	received int
}

func newConsole() *console { return &console{input: make(chan string, 1)} }

func (c *console) append(b []byte) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.output.Write(b)
}

func (c *console) poll() snapshot {
	c.mu.Lock()
	defer c.mu.Unlock()
	text := c.output.String()
	// The JavaScript launcher removes this internal completion line before
	// producing the final result. Don't surface it in the polling UI.
	if i := strings.LastIndex(text, "__SAUGER_COMPLETED_"); i >= 0 {
		text = text[:i]
	}
	return snapshot{Waiting: c.waiting, Output: text}
}

func (c *console) send(s string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if !c.waiting || len(s) > (1<<20)-c.received || !utf8.ValidString(s) {
		return false
	}
	c.waiting = false
	c.received += len(s)
	c.input <- s
	return true
}

type interactiveReader struct {
	ctx     context.Context
	console *console
	pending *strings.Reader
	eof     bool
}

func (out *capture) reader(ctx context.Context, initial string) io.Reader {
	if !out.interactive || out.console == nil {
		return strings.NewReader(initial)
	}
	return &interactiveReader{ctx: ctx, console: out.console, pending: strings.NewReader(initial)}
}

func (r *interactiveReader) Read(buf []byte) (int, error) {
	if len(buf) == 0 {
		return 0, nil
	}
	if r.eof {
		return 0, io.EOF
	}
	if r.ctx.Err() != nil {
		return 0, r.ctx.Err()
	}
	if r.pending.Len() == 0 {
		c := r.console
		c.mu.Lock()
		c.waiting = true
		c.mu.Unlock()
		select {
		case <-r.ctx.Done():
			c.mu.Lock()
			c.waiting = false
			c.mu.Unlock()
			return 0, r.ctx.Err()
		case s := <-c.input:
			if s == "" {
				r.eof = true
				return 0, io.EOF
			}
			r.pending.Reset(s)
		}
	}
	return r.pending.Read(buf)
}
