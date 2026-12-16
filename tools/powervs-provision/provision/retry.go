package provision

import (
	"context"
	"fmt"
	"time"
)

// RetryPolicy retries an operation while it fails with a Transient error. Permanent errors are
// returned at once. Sleep is injectable so tests do not wait.
type RetryPolicy struct {
	MaxAttempts  int
	InitialDelay time.Duration
	MaxDelay     time.Duration
	Sleep        func(ctx context.Context, d time.Duration) error
}

// DefaultAPIRetry is the policy for individual API calls.
func DefaultAPIRetry() RetryPolicy {
	return RetryPolicy{MaxAttempts: 5, InitialDelay: 2 * time.Second, MaxDelay: 30 * time.Second}
}

// DefaultPoll is the policy for waiting on asynchronous provisioning (about 20 minutes).
func DefaultPoll() RetryPolicy {
	return RetryPolicy{MaxAttempts: 120, InitialDelay: 10 * time.Second, MaxDelay: 10 * time.Second}
}

func contextSleep(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}

func (p RetryPolicy) sleep(ctx context.Context, d time.Duration) error {
	if p.Sleep != nil {
		return p.Sleep(ctx, d)
	}
	return contextSleep(ctx, d)
}

// Do runs op until it succeeds, fails permanently, the attempts are used up or ctx ends.
func (p RetryPolicy) Do(ctx context.Context, op func() error) error {
	attempts := p.MaxAttempts
	if attempts < 1 {
		attempts = 1
	}
	delay := p.InitialDelay
	var err error
	for attempt := 1; attempt <= attempts; attempt++ {
		if cerr := ctx.Err(); cerr != nil {
			return cerr
		}
		if err = op(); err == nil || !IsTransient(err) {
			return err
		}
		if attempt == attempts {
			break
		}
		if serr := p.sleep(ctx, delay); serr != nil {
			return fmt.Errorf("waiting to retry after %v: %w", err, serr)
		}
		delay *= 2
		if p.MaxDelay > 0 && delay > p.MaxDelay {
			delay = p.MaxDelay
		}
	}
	return fmt.Errorf("%w after %d attempts: %w", ErrRetriesExhausted, attempts, err)
}
