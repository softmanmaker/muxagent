//go:build darwin || linux || windows

package localkey

import (
	"github.com/zalando/go-keyring"
)

func (b osKeychainBackend) Get() (string, error) {
	return keyring.Get(b.service, keychainAccount)
}

func (b osKeychainBackend) Set(value string) error {
	return keyring.Set(b.service, keychainAccount, value)
}

func (b osKeychainBackend) Delete() error {
	return keyring.Delete(b.service, keychainAccount)
}

func (b osKeychainBackend) IsNotFound(err error) bool {
	return err == keyring.ErrNotFound
}
