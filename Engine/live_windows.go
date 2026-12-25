//go:build windows

package main

import (
	"os"
	"strings"
	"syscall"
)

// Windows is used by the host-side integration tests. Apple platforms use
// descriptor-relative no-follow operations in live_unix.go.
type liveDirectory struct{ *os.Root }

func openLiveDirectory(path string) (*liveDirectory, error) {
	root, err := os.OpenRoot(path)
	if err != nil {
		return nil, err
	}
	return &liveDirectory{root}, nil
}
func (d *liveDirectory) close() { d.Close() }
func (d *liveDirectory) check(key string) error {
	names := strings.Split(key, "/")
	for i := range names {
		st, err := d.Lstat(strings.Join(names[:i+1], "/"))
		if i == len(names)-1 && os.IsNotExist(err) {
			return nil
		}
		if err != nil {
			return err
		}
		if st.Mode()&os.ModeSymlink != 0 {
			return os.ErrPermission
		}
	}
	return nil
}
func (d *liveDirectory) openRelative(key string, flags int) (*os.File, error) {
	if err := d.check(key); err != nil {
		return nil, err
	}
	return d.OpenFile(key, flags, 0600)
}
func (d *liveDirectory) mkdirRelative(key string) error {
	if err := d.check(key); err != nil {
		return err
	}
	return d.Mkdir(key, 0700)
}
func singleLink(f *os.File) bool {
	var info syscall.ByHandleFileInformation
	return syscall.GetFileInformationByHandle(syscall.Handle(f.Fd()), &info) == nil && info.NumberOfLinks == 1
}
