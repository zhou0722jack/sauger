//go:build unix

package main

import (
	"golang.org/x/sys/unix"
	"os"
	"strings"
)

type liveDirectory struct{ fd int }

func openLiveDirectory(path string) (*liveDirectory, error) {
	fd, err := unix.Open(path, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC|unix.O_NOFOLLOW, 0)
	if err != nil {
		return nil, err
	}
	return &liveDirectory{fd}, nil
}

func (d *liveDirectory) close() { unix.Close(d.fd) }

// Resolve each child relative to a pinned directory descriptor. In particular
// never open a validated pathname later via an absolute host path.
func (d *liveDirectory) descend(key string, action func(int, string) error) error {
	parent := d.fd
	defer func() {
		if parent != d.fd {
			unix.Close(parent)
		}
	}()
	for {
		head, tail, more := strings.Cut(key, "/")
		if !more {
			return action(parent, head)
		}
		fd, err := unix.Openat(parent, head, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC|unix.O_NOFOLLOW, 0)
		if err != nil {
			return err
		}
		if parent != d.fd {
			unix.Close(parent)
		}
		parent = fd
		key = tail
	}
}

func (d *liveDirectory) openRelative(key string, flags int) (*os.File, error) {
	var file *os.File
	err := d.descend(key, func(parent int, base string) error {
		fd, err := unix.Openat(parent, base, flags|unix.O_NOFOLLOW|unix.O_CLOEXEC|unix.O_NONBLOCK, 0600)
		if err != nil {
			return err
		}
		file = os.NewFile(uintptr(fd), base)
		return nil
	})
	return file, err
}

func (d *liveDirectory) mkdirRelative(key string) error {
	return d.descend(key, func(parent int, base string) error { return unix.Mkdirat(parent, base, 0700) })
}

func singleLink(f *os.File) bool {
	var info unix.Stat_t
	return unix.Fstat(int(f.Fd()), &info) == nil && info.Nlink == 1
}
