//! What the SDK's event cache knows: the events of each room, on disk and in
//! memory.

use matrix_sdk::deserialized_responses::TimelineEvent;
use matrix_sdk::event_cache::EventCache;
use matrix_sdk::{Client, Room};

use crate::error::{ParlotteError, Result};

/// The client's event cache, which is on unless turned off while building it.
pub(crate) fn event_cache(client: &Client) -> Result<&EventCache> {
    client.event_cache().ok_or_else(|| ParlotteError::Store {
        message: "the event cache is off".to_owned(),
    })
}

/// The events of the room that are in memory, those in threads included,
/// oldest first.
pub(crate) async fn loaded_events(room: &Room) -> Result<Vec<TimelineEvent>> {
    let failed = |e| ParlotteError::Store {
        message: format!("event cache: {e}"),
    };
    let client = room.client();
    let (cache, _handles) = event_cache(&client)?
        .room(room.room_id())
        .await
        .map_err(failed)?;
    cache.events().await.map_err(failed)
}
