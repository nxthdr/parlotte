//! Per-room notification mode, stored in the account's push rules so it
//! follows the user to every device.

use matrix_sdk::notification_settings::{
    IsEncrypted, IsOneToOne, NotificationSettings, RoomNotificationMode as SdkMode,
};
use matrix_sdk::{Client, Room};
use tokio::sync::OnceCell;

use crate::error::{ParlotteError, Result};
use crate::timeline::extract_thread_root;

/// What a room notifies about.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RoomNotificationMode {
    /// Every message.
    AllMessages,
    /// Only messages that mention the user (or match one of their keywords).
    MentionsOnly,
    /// Nothing.
    Muted,
}

impl From<SdkMode> for RoomNotificationMode {
    fn from(mode: SdkMode) -> Self {
        match mode {
            SdkMode::AllMessages => Self::AllMessages,
            SdkMode::MentionsAndKeywordsOnly => Self::MentionsOnly,
            SdkMode::Mute => Self::Muted,
        }
    }
}

impl From<RoomNotificationMode> for SdkMode {
    fn from(mode: RoomNotificationMode) -> Self {
        match mode {
            RoomNotificationMode::AllMessages => Self::AllMessages,
            RoomNotificationMode::MentionsOnly => Self::MentionsAndKeywordsOnly,
            RoomNotificationMode::Muted => Self::Mute,
        }
    }
}

/// A room's unread counters, as reported by the server and as computed
/// locally. The server can't read encrypted messages, so it misses mentions
/// there; the local counts fill in when it reports nothing.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct UnreadCounts {
    pub server_notifications: u64,
    pub server_mentions: u64,
    pub local_messages: u64,
    pub local_mentions: u64,
}

impl UnreadCounts {
    pub async fn of(room: &Room, mode: RoomNotificationMode) -> Self {
        let server = room.unread_notification_counts();
        // The SDK leaves threads out of its counts. The server's have them, but
        // for mentions it can't read. (Only looked up if they're to be shown.)
        let needs_threads = mode == RoomNotificationMode::MentionsOnly
            && server.highlight_count == 0
            && room.encryption_state().is_encrypted();
        let in_threads = match needs_threads {
            true => unread_thread_mentions(room).await,
            false => 0,
        };
        Self {
            server_notifications: server.notification_count,
            server_mentions: server.highlight_count,
            local_messages: room.num_unread_messages(),
            local_mentions: room.num_unread_mentions() + in_threads,
        }
    }

    /// The unread count to show for a room in `mode`. Decided here instead of
    /// relying on the push rules alone: the server doesn't recount messages
    /// that arrived before the mode changed.
    pub fn for_mode(self, mode: RoomNotificationMode) -> u64 {
        let first_nonzero = |server, local| if server > 0 { server } else { local };
        match mode {
            RoomNotificationMode::AllMessages => {
                first_nonzero(self.server_notifications, self.local_messages)
            }
            RoomNotificationMode::MentionsOnly => {
                first_nonzero(self.server_mentions, self.local_mentions)
            }
            RoomNotificationMode::Muted => 0,
        }
    }
}

/// Mentions of the user in threads since the last message they read or wrote.
async fn unread_thread_mentions(room: &Room) -> u64 {
    let Ok((cache, _handles)) = room.event_cache().await else {
        return 0;
    };
    let events = cache.events().await.unwrap_or_default();
    let read = room.read_receipts().latest_active.map(|r| r.event_id);
    let mut mentions = 0;
    for event in events.iter().rev() {
        let is_read = read.is_some() && event.event_id() == read;
        if is_read || event.sender().as_deref() == Some(room.own_user_id()) {
            return mentions;
        }
        let actions = event.push_actions().unwrap_or_default();
        if actions.iter().any(|action| action.is_highlight())
            && extract_thread_root(event.raw()).is_some()
        {
            mentions += 1;
        }
    }
    // What was read last isn't loaded: it's older than all of these, or else
    // unknown.
    if read.is_some() {
        mentions
    } else {
        0
    }
}

/// Reads and writes per-room modes.
///
/// Keeps one `NotificationSettings` for the session. It applies our own
/// changes at once and other devices' changes as they sync; a fresh one per
/// call would read the store, which lags behind our own changes until the next
/// sync, and would then skip a quick change back as "already set".
#[derive(Default)]
pub(crate) struct NotificationModes {
    /// Holds a `Client` clone: must be dropped inside the runtime.
    settings: OnceCell<NotificationSettings>,
}

impl NotificationModes {
    async fn settings(&self, client: &Client) -> &NotificationSettings {
        self.settings
            .get_or_init(|| client.notification_settings())
            .await
    }

    /// The mode in effect for a joined room: the user's choice, or the
    /// account's default for this kind of room.
    pub async fn get(&self, room: &Room) -> RoomNotificationMode {
        let settings = self.settings(&room.client()).await;
        if let Some(mode) = settings
            .get_user_defined_room_notification_mode(room.room_id())
            .await
        {
            return mode.into();
        }
        settings
            .get_default_room_notification_mode(
                IsEncrypted::from(room.encryption_state().is_encrypted()),
                // What the push rules call one-to-one: exactly two people.
                IsOneToOne::from(room.active_members_count() == 2),
            )
            .await
            .into()
    }

    pub async fn set(&self, room: &Room, mode: RoomNotificationMode) -> Result<()> {
        self.settings(&room.client())
            .await
            .set_room_notification_mode(room.room_id(), mode.into())
            .await
            .map_err(|e| ParlotteError::Room {
                message: format!("failed to change notifications: {e}"),
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ALL: UnreadCounts = UnreadCounts {
        server_notifications: 5,
        server_mentions: 2,
        local_messages: 7,
        local_mentions: 3,
    };

    #[test]
    fn server_counts_win_when_present() {
        assert_eq!(ALL.for_mode(RoomNotificationMode::AllMessages), 5);
        assert_eq!(ALL.for_mode(RoomNotificationMode::MentionsOnly), 2);
    }

    #[test]
    fn local_counts_fill_in_for_a_silent_server() {
        let counts = UnreadCounts {
            server_notifications: 0,
            server_mentions: 0,
            ..ALL
        };
        assert_eq!(counts.for_mode(RoomNotificationMode::AllMessages), 7);
        assert_eq!(counts.for_mode(RoomNotificationMode::MentionsOnly), 3);
    }

    #[test]
    fn unread_messages_without_a_mention_dont_count_in_mentions_only() {
        let counts = UnreadCounts {
            server_mentions: 0,
            local_mentions: 0,
            ..ALL
        };
        assert_eq!(counts.for_mode(RoomNotificationMode::MentionsOnly), 0);
    }

    #[test]
    fn muted_rooms_never_count() {
        assert_eq!(ALL.for_mode(RoomNotificationMode::Muted), 0);
    }

    #[test]
    fn modes_round_trip_through_the_sdk() {
        for mode in [
            RoomNotificationMode::AllMessages,
            RoomNotificationMode::MentionsOnly,
            RoomNotificationMode::Muted,
        ] {
            assert_eq!(RoomNotificationMode::from(SdkMode::from(mode)), mode);
        }
    }
}
