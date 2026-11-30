//! Run futures to completion on a thread with a large stack.
//!
//! The public API is synchronous (`block_on`), so futures are polled on the
//! *caller's* thread. Callers are FFI threads we don't control — on Apple, GCD
//! worker threads with a ~512 KiB stack — and matrix-sdk futures are deep
//! (`recursion_limit = 512`), especially in debug builds. `send_attachment`
//! and `edit_message` overflowed that stack (SIGBUS in the SQLite store), so
//! every `block_on` goes through here instead.

use std::future::Future;
use tokio::runtime::Runtime;

/// Generous: only pages actually touched are committed.
const STACK_SIZE: usize = 16 * 1024 * 1024;

pub(crate) trait BlockOnLargeStack {
    /// Like `Runtime::block_on`, but polls `future` on a scoped thread with a
    /// [`STACK_SIZE`] stack, blocking the caller until it completes.
    fn block_on_large_stack<F>(&self, future: F) -> F::Output
    where
        F: Future + Send,
        F::Output: Send;
}

impl BlockOnLargeStack for Runtime {
    fn block_on_large_stack<F>(&self, future: F) -> F::Output
    where
        F: Future + Send,
        F::Output: Send,
    {
        std::thread::scope(|scope| {
            std::thread::Builder::new()
                .name("parlotte-block-on".into())
                .stack_size(STACK_SIZE)
                .spawn_scoped(scope, || self.block_on(future))
                .expect("failed to spawn block_on thread")
                .join()
                .unwrap_or_else(|panic| std::panic::resume_unwind(panic))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn survives_stack_use_beyond_a_gcd_thread() {
        // ~2 MiB of stack inside the future: overflows a 512 KiB thread,
        // fits in STACK_SIZE.
        fn deep(n: u32) -> u64 {
            let buf = [n as u8; 1024];
            std::hint::black_box(&buf);
            if n == 0 {
                0
            } else {
                1 + deep(n - 1)
            }
        }
        let rt = Runtime::new().unwrap();
        let small = std::thread::Builder::new().stack_size(512 * 1024);
        let out = small
            .spawn(move || rt.block_on_large_stack(async { deep(2048) }))
            .unwrap()
            .join()
            .unwrap();
        assert_eq!(out, 2048);
    }
}
