//! Who is around: read from what the SDK stored of the server's presence
//! events, so there is nothing to follow or to reset here.

use std::collections::HashMap;

use matrix_sdk::ruma::events::presence::PresenceEvent;
use matrix_sdk::ruma::events::room::member::MembershipState;
use matrix_sdk::ruma::presence::PresenceState;
use matrix_sdk::ruma::OwnedUserId;
use matrix_sdk::{Client, Room};

/// Whether someone is around. Offline isn't told apart from unknown: many
/// servers don't share presence, or leave out who is offline.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Presence {
    Online,
    /// Connected, but not at their device.
    Away,
}

impl Presence {
    fn from_state(state: &PresenceState) -> Option<Self> {
        match state {
            PresenceState::Online => Some(Self::Online),
            PresenceState::Unavailable => Some(Self::Away),
            _ => None,
        }
    }
}

/// The presence of those of `user_ids` who are around.
pub(crate) async fn known_presences(
    client: &Client,
    user_ids: &[OwnedUserId],
) -> HashMap<OwnedUserId, Presence> {
    let events = client
        .state_store()
        .get_presence_events(user_ids)
        .await
        .unwrap_or_else(|e| {
            tracing::warn!("failed to read presence: {e}");
            Vec::new()
        });
    events
        .iter()
        .filter_map(|raw| {
            let PresenceEvent { content, sender } = raw.deserialize().ok()?;
            Some((sender, Presence::from_state(&content.presence)?))
        })
        .collect()
}

/// The other person of a direct message, unless they left: the server then
/// stops telling us about them.
pub(crate) async fn direct_partner(room: &Room) -> Option<OwnedUserId> {
    let targets = room.direct_targets();
    let mut targets = targets.iter();
    let (Some(target), None) = (targets.next(), targets.next()) else {
        return None;
    };
    let user_id = target.as_user_id()?;
    if user_id == room.own_user_id() {
        return None;
    }
    // Not the room's member count: servers may leave it out.
    let member = room.get_member_no_sync(user_id).await.ok()??;
    (*member.membership() == MembershipState::Join).then(|| user_id.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_people_who_are_around_have_a_presence() {
        let of = |state: &str| Presence::from_state(&PresenceState::from(state));
        assert_eq!(of("online"), Some(Presence::Online));
        assert_eq!(of("unavailable"), Some(Presence::Away));
        assert_eq!(of("offline"), None);
        assert_eq!(of("org.example.custom"), None);
    }
}
