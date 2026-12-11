package obolt

import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"

// Batch_Call is one pending submission to db_batch. The caller waits on the
// condition variable until the batch run delivers a result.
Batch_Call :: struct {
	fn:        tx_proc,
	user_data: rawptr,
	result:    Error,
	solo:      bool,
	done:      bool,
	mu:        sync.Mutex,
	cv:        sync.Cond,
}

// Batch combines concurrent submissions into single transactions. Every
// batch owns one background thread that sleeps for Max_Batch_Delay and then
// runs, mirroring bbolt's time.AfterFunc trigger.
Batch :: struct {
	db:     ^DB,
	calls:  [dynamic]^Batch_Call,
	closed: bool,
	mu:     sync.Mutex,
	cv:     sync.Cond,
}

// Batch_Run_Ctx carries the call list and the failure index of one batch
// update attempt.
Batch_Run_Ctx :: struct {
	calls:    ^[dynamic]^Batch_Call,
	fail_idx: ^int,
}

// db_batch calls fn as part of a batch. Concurrent calls can be combined
// into a single transaction and fn may run multiple times, so its side
// effects must be idempotent. When a batch member fails, its submitter
// re-runs fn solo and the rest of the batch continues.
db_batch :: proc(db: ^DB, fn: tx_proc, user_data: rawptr) -> Error {
	call, aerr := new(Batch_Call)
	if aerr != nil {
		return .NO_MEMORY
	}
	call.fn = fn
	call.user_data = user_data

	for {
		sync.mutex_lock(&db.batch_mu)
		if db.batch_quit {
			sync.mutex_unlock(&db.batch_mu)
			runtime.mem_free(rawptr(call), context.allocator)
			return .DATABASE_NOT_OPEN
		}

		b: ^Batch
		if db.batch == nil {
			nb, berr := new(Batch)
			if berr != nil {
				sync.mutex_unlock(&db.batch_mu)
				runtime.mem_free(rawptr(call), context.allocator)
				return .NO_MEMORY
			}
			nb.db = db
			nb.calls.allocator = context.allocator
			db.batch = nb
			t := thread.create_and_start_with_data(nb, batch_timer_thread, nil, .Normal, false)
			append(&db.batch_threads, t)
			b = nb
		} else {
			b = db.batch
		}

		sync.mutex_lock(&b.mu)
		if b.closed {
			sync.mutex_unlock(&b.mu)
			sync.mutex_unlock(&db.batch_mu)
			continue
		}
		if len(b.calls) >= db.max_batch_size {
			db.batch = nil
			sync.mutex_unlock(&b.mu)
			sync.mutex_unlock(&db.batch_mu)
			continue
		}
		append(&b.calls, call)
		full := len(b.calls) >= db.max_batch_size
		if full {
			sync.cond_broadcast(&b.cv)
		}
		sync.mutex_unlock(&b.mu)
		sync.mutex_unlock(&db.batch_mu)
		break
	}

	sync.mutex_lock(&call.mu)
	for !call.done {
		sync.cond_wait(&call.cv, &call.mu)
	}
	result := call.result
	solo := call.solo
	sync.mutex_unlock(&call.mu)

	runtime.mem_free(rawptr(call), context.allocator)

	if solo {
		return db_update(db, fn, user_data)
	}
	return result
}

// batch_timer_thread waits until the batch is full or the delay expires and
// then runs it, mirroring bbolt's batch trigger.
batch_timer_thread :: proc(data: rawptr) {
	b := cast(^Batch)(data)
	db := b.db

	sync.mutex_lock(&b.mu)
	delay := db.max_batch_delay
	deadline := time.time_add(time.now(), delay)
	for {
		if b.closed || db.batch_quit || len(b.calls) >= db.max_batch_size {
			break
		}
		remaining := time.diff(time.now(), deadline)
		if remaining <= 0 {
			break
		}
		sync.cond_wait_with_timeout(&b.cv, &b.mu, remaining)
	}
	sync.mutex_unlock(&b.mu)

	batch_run(b)
}

// batch_run performs the transactions in the batch and delivers results to
// every submitter.
batch_run :: proc(b: ^Batch) {
	db := b.db

	sync.mutex_lock(&db.batch_mu)
	if db.batch == b {
		db.batch = nil
	}
	sync.mutex_unlock(&db.batch_mu)

	sync.mutex_lock(&b.mu)
	b.closed = true
	calls: [dynamic]^Batch_Call
	calls.allocator = context.allocator
	append(&calls, ..b.calls[:])
	b.calls = nil
	sync.mutex_unlock(&b.mu)

	if len(calls) > 0 {
		for len(calls) > 0 {
			fail_idx := -1
			ctx := Batch_Run_Ctx {
				calls    = &calls,
				fail_idx = &fail_idx,
			}
			err := db_update(db, batch_update_cb, rawptr(&ctx))

			if fail_idx >= 0 {
				c := calls[fail_idx]
				last := len(calls) - 1
				calls[fail_idx], calls[last] = calls[last], calls[fail_idx]
				pop(&calls)
				batch_call_finish(c, .NONE, true)
				continue
			}

			for c in calls {
				batch_call_finish(c, err, false)
			}
			break
		}
	}

	delete(calls)
	runtime.mem_free(rawptr(b), context.allocator)
}

// batch_update_cb runs every pending call inside one transaction.
batch_update_cb :: proc(tx: ^Tx, user_data: rawptr) -> Error {
	ctx := cast(^Batch_Run_Ctx)(user_data)
	for c, i in ctx.calls^ {
		err := c.fn(tx, c.user_data)
		if err != .NONE {
			ctx.fail_idx^ = i
			return err
		}
	}
	return .NONE
}

// batch_call_finish delivers a result to one waiting submitter.
batch_call_finish :: proc(c: ^Batch_Call, result: Error, solo: bool) {
	sync.mutex_lock(&c.mu)
	c.result = result
	c.solo = solo
	c.done = true
	sync.cond_signal(&c.cv)
	sync.mutex_unlock(&c.mu)
}

// db_batch_quiesce stops the batch machinery before the database closes. It
// wakes every waiting batch thread and joins them, so no thread touches
// database memory after db_close returns.
db_batch_quiesce :: proc(db: ^DB) {
	sync.mutex_lock(&db.batch_mu)
	db.batch_quit = true
	if db.batch != nil {
		sync.mutex_lock(&db.batch.mu)
		sync.cond_broadcast(&db.batch.cv)
		sync.mutex_unlock(&db.batch.mu)
	}
	threads := db.batch_threads
	db.batch_threads = nil
	sync.mutex_unlock(&db.batch_mu)

	for t in threads {
		thread.join(t)
		thread.destroy(t)
	}
	delete(threads)
}
