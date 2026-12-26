package provision

import "errors"

// Sentinel errors. Adapters and steps wrap them with %w so callers can use errors.Is.
var (
	// ErrNotFound: a required resource does not exist.
	ErrNotFound = errors.New("not found")
	// ErrAmbiguous: a lookup that must identify exactly one resource matched several.
	ErrAmbiguous = errors.New("ambiguous match")
	// ErrAlreadyExists: a create call was rejected because the resource exists. Adapters return it
	// for the HTTP 409 / "already exists" case so steps can re-check instead of failing.
	ErrAlreadyExists = errors.New("already exists")
	// ErrConflict: an existing resource clashes with the desired one and is NOT silently replaced.
	ErrConflict = errors.New("conflicting resource")
	// ErrInvalidInput: the configuration or an input value is unusable.
	ErrInvalidInput = errors.New("invalid input")
	// ErrRetriesExhausted: a retry or poll policy ran out of attempts.
	ErrRetriesExhausted = errors.New("retries exhausted")
	// ErrTimeout: an expected state was not reached in time.
	ErrTimeout = errors.New("timed out")
)

type transientError struct{ err error }

func (e *transientError) Error() string { return e.err.Error() }
func (e *transientError) Unwrap() error { return e.err }

// Transient marks err as retryable (network error, HTTP 429/5xx, resource still provisioning).
// Adapters decide what is transient; everything not marked is treated as permanent.
func Transient(err error) error {
	if err == nil {
		return nil
	}
	return &transientError{err: err}
}

// IsTransient reports whether err, or an error it wraps, was marked with Transient.
func IsTransient(err error) bool {
	var t *transientError
	return errors.As(err, &t)
}
