//! Recovers the messages an abrupt exit would lose.
//!
//! The SDK saves its sync position first and the messages that came with it
//! afterwards, in the background. For our own messages it even deletes the
//! copies it already had, then writes them back. If the app dies in between,
//! those messages are missing from the room for good: the next sync starts
//! after them, and nothing marks the hole.
//!
//! So we keep a second position, old enough that everything before it has been
//! stored, and go back to it when restoring a session. The server then repeats
//! the last few seconds, which the SDK is built to deduplicate.

use matrix_sdk::Client;
use matrix_sdk_base::{StateStoreDataKey, StateStoreDataValue};
use std::collections::VecDeque;
use std::sync::Mutex;
use std::time::Duration;
use tokio::time::Instant;

const KEY: &[u8] = b"parlotte.sync_checkpoint";

/// How long the SDK gets to store what a sync brought. It takes milliseconds;
/// being generous only means repeating a little more after a relaunch.
const STORED_AFTER: Duration = Duration::from_secs(5);

/// Positions reached but not yet old enough to go back to, oldest first.
#[derive(Default)]
pub(crate) struct SyncCheckpoint {
    recent: Mutex<VecDeque<(Instant, String)>>,
}

impl SyncCheckpoint {
    /// Note that sync reached `position`.
    pub fn reached(&self, position: &str) {
        self.reached_at(position, Instant::now());
    }

    fn reached_at(&self, position: &str, now: Instant) {
        let mut recent = self.recent.lock().unwrap();
        // An idle server repeats the position: it dates from the first time.
        if recent.back().is_none_or(|(_, last)| last != position) {
            recent.push_back((now, position.to_owned()));
        }
    }

    /// Save positions as they become safe, until dropped. On a timer rather
    /// than with each sync: in a quiet room the next one can be 30 seconds
    /// away, or never come if the app quits first.
    pub async fn keep_saving(&self, client: &Client) {
        // Where the first sync, which happens before the sync loop, got to.
        let current = client
            .state_store()
            .get_kv_data(StateStoreDataKey::SyncToken)
            .await;
        if let Ok(Some(StateStoreDataValue::SyncToken(position))) = current {
            self.reached(&position);
        }
        loop {
            tokio::time::sleep(STORED_AFTER).await;
            let Some(safe) = self.take_safe(Instant::now()) else {
                continue;
            };
            if let Err(e) = client
                .state_store()
                .set_custom_value(KEY, safe.into_bytes())
                .await
            {
                tracing::warn!("failed to save the sync checkpoint: {e}");
            }
        }
    }

    /// The newest position that is old enough, forgetting those before it.
    fn take_safe(&self, now: Instant) -> Option<String> {
        let mut recent = self.recent.lock().unwrap();
        let mut safe = None;
        while let Some((reached, _)) = recent.front() {
            if now.duration_since(*reached) < STORED_AFTER {
                break;
            }
            safe = recent.pop_front().map(|(_, position)| position);
        }
        safe
    }
}

/// Go back to the last checkpoint. Call before restoring a session, which is
/// when the SDK reads the position. Without a checkpoint (first run, new login)
/// the SDK's own position stands.
pub(crate) async fn rewind(client: &Client) {
    let store = client.state_store();
    let result = async {
        let Some(saved) = store.get_custom_value(KEY).await? else {
            return Ok(());
        };
        let Ok(position) = String::from_utf8(saved) else {
            return Ok(());
        };
        store
            .set_kv_data(
                StateStoreDataKey::SyncToken,
                StateStoreDataValue::SyncToken(position),
            )
            .await
    }
    .await;
    if let Err(e) = result {
        let e: matrix_sdk::StoreError = e;
        tracing::warn!("failed to go back to the sync checkpoint: {e}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_position_is_safe_only_once_it_has_aged() {
        let checkpoint = SyncCheckpoint::default();
        let start = Instant::now();
        let at = |s| start + Duration::from_secs(s);

        checkpoint.reached_at("s1", at(0));
        checkpoint.reached_at("s2", at(1));
        checkpoint.reached_at("s3", at(4));
        assert_eq!(checkpoint.take_safe(at(4)), None);
        // s1 and s2 are both old enough: only the newest matters.
        assert_eq!(checkpoint.take_safe(at(6)).as_deref(), Some("s2"));
        assert_eq!(checkpoint.take_safe(at(7)), None);
        assert_eq!(checkpoint.take_safe(at(9)).as_deref(), Some("s3"));
    }

    #[test]
    fn repeating_a_position_does_not_make_it_younger() {
        let checkpoint = SyncCheckpoint::default();
        let start = Instant::now();
        checkpoint.reached_at("s1", start);
        checkpoint.reached_at("s1", start + Duration::from_secs(4));
        let later = start + Duration::from_secs(5);
        assert_eq!(checkpoint.take_safe(later).as_deref(), Some("s1"));
    }
}
