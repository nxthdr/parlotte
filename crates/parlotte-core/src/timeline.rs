//! Room timeline management built on `matrix-sdk-ui`'s high-level [`Timeline`].
//!
//! The Timeline API maintains an ordered, fully-reconciled view of a room's
//! events: it merges local echoes, applies edits and redactions, aggregates
//! reactions, retries decryption when keys arrive, and exposes the result as a
//! stream of incremental diffs. We subscribe to that stream and, on every
//! batch, emit a *full snapshot* of the renderable messages to the platform
//! layer via [`TimelineListener`]. The UI just replaces its array with the
//! snapshot — no manual append/edit/redact/dedup reconciliation, which is the
//! complex, bug-prone code this module replaces.
//!
//! Only one room timeline is active at a time (the open room). Selecting a new
//! room tears the previous one down. All send operations act on the active
//! timeline so they produce local echoes that flow back through the snapshot.

use crate::stack::BlockOnLargeStack;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use futures_util::{pin_mut, StreamExt};
use matrix_sdk::ruma::events::room::message::{
    RoomMessageEventContent, RoomMessageEventContentWithoutRelation,
};
use matrix_sdk::ruma::events::{AnyMessageLikeEventContent, Mentions};
use matrix_sdk::ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId, UserId};
use matrix_sdk::{Client, Room};
use matrix_sdk_ui::eyeball_im::{Vector, VectorDiff};
use matrix_sdk_ui::timeline::{
    EventSendState, EventTimelineItem, MsgLikeKind, ReactionStatus, RoomExt, Timeline,
    TimelineEventFocusThreadMode, TimelineEventItemId, TimelineFocus, TimelineItem,
    TimelineItemContent,
};

use crate::client::{extract_body_and_formatted, extract_media_info, message_type_str};
use crate::error::{ParlotteError, Result};
use crate::message::{MessageInfo, ReactionInfo, ReadReceipt};

/// Events to back-paginate when the SDK resets the open timeline to empty.
const RESET_REFILL_EVENTS: u16 = 30;

/// Events to load around a message that is jumped to.
const FOCUS_CONTEXT_EVENTS: u16 = 50;

/// Callback trait for timeline updates. `on_timeline_update` is invoked with a
/// complete, ordered (oldest-first) snapshot of the room's renderable messages
/// every time the timeline changes.
pub trait TimelineListener: Send + Sync + 'static {
    fn on_timeline_update(&self, messages: Vec<MessageInfo>);
}

/// One running room timeline subscription. Owned entirely by the manager; its
/// `stop_flag` and task handle are unique to this generation so swapping rooms
/// can never disturb a different one.
struct TimelineGeneration {
    room_id: OwnedRoomId,
    timeline: Arc<Timeline>,
    stop_flag: Arc<AtomicBool>,
    join: tokio::task::JoinHandle<()>,
}

/// Manages the lifecycle of the active room's [`Timeline`].
pub(crate) struct TimelineManager {
    current: Mutex<Option<TimelineGeneration>>,
    /// Counts requests to open or close a timeline, so that a slow `start_at`
    /// can tell that it was overtaken.
    changes: AtomicU64,
}

impl TimelineManager {
    pub fn new() -> Self {
        Self {
            current: Mutex::new(None),
            changes: AtomicU64::new(0),
        }
    }

    /// The currently-open room, if a timeline is active.
    fn active_room_id(&self) -> Option<OwnedRoomId> {
        self.current
            .lock()
            .unwrap()
            .as_ref()
            .map(|g| g.room_id.clone())
    }

    /// The active timeline handle, if it matches `room_id`. Send operations use
    /// this so they act on the room the user actually has open.
    fn timeline_for(&self, room_id: &RoomId) -> Option<Arc<Timeline>> {
        let guard = self.current.lock().unwrap();
        guard
            .as_ref()
            .filter(|g| g.room_id == room_id)
            .map(|g| g.timeline.clone())
    }

    /// Build and subscribe to the timeline for `room_id`, replacing any
    /// previously-active one. Emits an initial snapshot synchronously, then
    /// keeps emitting on every diff batch until torn down.
    pub fn start(
        &self,
        client: &Client,
        runtime: &tokio::runtime::Runtime,
        room_id: &str,
        listener: Arc<dyn TimelineListener>,
    ) -> Result<()> {
        let room_id = parse_room_id(room_id)?;

        // Tear down the previous generation first (awaits its aborted task so
        // the old Timeline — and the Client clone it holds — is released inside
        // the runtime).
        self.stop(runtime);

        // The live timeline paints whatever the (persistent, sync-fed) event
        // cache already holds, so opening a room is instant. We deliberately do
        // NOT trigger a network back-pagination here: this call runs
        // synchronously when the room is selected, so a round-trip would block
        // room-open (the cold-start lag). Older history loads on scroll via
        // `paginate_back`, and live events stream in through the diff loop.
        let generation = runtime.block_on_large_stack(async {
            let timeline =
                room(client, &room_id)?
                    .timeline()
                    .await
                    .map_err(|e| ParlotteError::Room {
                        message: format!("failed to build timeline: {e}"),
                    })?;
            Ok::<_, ParlotteError>(subscribe(room_id, timeline, listener, true).await)
        })?;
        *self.current.lock().unwrap() = Some(generation);
        Ok(())
    }

    /// Replace the open room's timeline with one around `event_id`, which can
    /// be anywhere in its history. It doesn't follow new messages: `start`
    /// goes back to the live one. Until the event is loaded, and if that
    /// fails, the current timeline stays.
    pub fn start_at(
        &self,
        client: &Client,
        runtime: &tokio::runtime::Runtime,
        room_id: &str,
        event_id: &str,
        listener: Arc<dyn TimelineListener>,
    ) -> Result<()> {
        let focus = TimelineFocus::Event {
            target: parse_event_id(event_id)?,
            num_context_events: FOCUS_CONTEXT_EVENTS,
            thread_mode: TimelineEventFocusThreadMode::Automatic {
                hide_threaded_events: false,
            },
        };
        self.start_focused(client, runtime, room_id, focus, listener)
    }

    /// Open the timeline of a part of a room. The current one stays until it's
    /// loaded, and if that fails.
    pub fn start_focused(
        &self,
        client: &Client,
        runtime: &tokio::runtime::Runtime,
        room_id: &str,
        focus: TimelineFocus,
        listener: Arc<dyn TimelineListener>,
    ) -> Result<()> {
        let room_id = parse_room_id(room_id)?;
        // Also overtakes an earlier request that is still loading.
        let changes = self.changes.fetch_add(1, Ordering::SeqCst) + 1;

        runtime.block_on_large_stack(async {
            let timeline = room(client, &room_id)?
                .timeline_builder()
                .with_focus(focus)
                .build()
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to load messages: {e}"),
                })?;

            let previous = {
                let mut current = self.current.lock().unwrap();
                // The user went elsewhere while it loaded.
                if self.changes.load(Ordering::SeqCst) != changes {
                    return Err(ParlotteError::Room {
                        message: "another timeline was opened".to_owned(),
                    });
                }
                current.take()
            };
            if let Some(previous) = previous {
                previous.end().await;
            }
            let generation = subscribe(room_id, timeline, listener, false).await;
            let mut current = self.current.lock().unwrap();
            if self.changes.load(Ordering::SeqCst) == changes {
                *current = Some(generation);
                return Ok(());
            }
            drop(current);
            generation.end().await;
            Err(ParlotteError::Room {
                message: "another timeline was opened".to_owned(),
            })
        })
    }

    /// Paginate backwards (load older history). New items arrive through the
    /// subscription, producing a fresh snapshot. Returns `true` if the start of
    /// the room has been reached.
    pub fn paginate_back(
        &self,
        runtime: &tokio::runtime::Runtime,
        room_id: &str,
        num_events: u16,
    ) -> Result<bool> {
        let room_id = parse_room_id(room_id)?;
        let timeline = self.require_timeline(&room_id)?;
        runtime.block_on_large_stack(async {
            timeline
                .paginate_backwards(num_events)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to paginate: {e}"),
                })
        })
    }

    /// Load newer messages into a timeline opened by `start_at`. Returns
    /// `true` once there are none left; always, for a live timeline.
    pub fn paginate_forward(
        &self,
        runtime: &tokio::runtime::Runtime,
        room_id: &str,
        num_events: u16,
    ) -> Result<bool> {
        let room_id = parse_room_id(room_id)?;
        let timeline = self.require_timeline(&room_id)?;
        runtime.block_on_large_stack(async {
            timeline
                .paginate_forwards(num_events)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to paginate: {e}"),
                })
        })
    }

    /// Send a plain-text message to the active room as a local echo.
    pub fn send_message(
        &self,
        runtime: &tokio::runtime::Runtime,
        room_id: &str,
        body: &str,
        is_emote: bool,
        mentions: &[String],
    ) -> Result<()> {
        let room_id = parse_room_id(room_id)?;
        let mentions = parse_mentions(mentions)?;
        let timeline = self.require_timeline(&room_id)?;
        let content =
            RoomMessageEventContent::from(message_content(body, is_emote)).add_mentions(mentions);
        let content = AnyMessageLikeEventContent::RoomMessage(content);
        runtime.block_on_large_stack(async {
            timeline
                .send(content)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to send message: {e}"),
                })
        })?;
        Ok(())
    }

    /// Send a reply to `in_reply_to` in the active room as a local echo.
    pub fn send_reply(
        &self,
        runtime: &tokio::runtime::Runtime,
        room_id: &str,
        in_reply_to: &str,
        body: &str,
        is_emote: bool,
        mentions: &[String],
    ) -> Result<()> {
        let room_id = parse_room_id(room_id)?;
        let event_id = parse_event_id(in_reply_to)?;
        let mentions = parse_mentions(mentions)?;
        let timeline = self.require_timeline(&room_id)?;
        let content = message_content(body, is_emote).add_mentions(mentions);
        runtime.block_on_large_stack(async {
            timeline
                .send_reply(content, event_id)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to send reply: {e}"),
                })
        })?;
        Ok(())
    }

    /// Toggle a reaction on a message in the active room. Adds the reaction if
    /// absent, removes it if the current user already reacted with `key`.
    /// Produces a local echo.
    pub fn toggle_reaction(
        &self,
        runtime: &tokio::runtime::Runtime,
        room_id: &str,
        target_event_id: &str,
        key: &str,
    ) -> Result<()> {
        let room_id = parse_room_id(room_id)?;
        let event_id = parse_event_id(target_event_id)?;
        let timeline = self.require_timeline(&room_id)?;
        let item_id = TimelineEventItemId::EventId(event_id);
        runtime.block_on_large_stack(async {
            timeline
                .toggle_reaction(&item_id, key)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to toggle reaction: {e}"),
                })
        })?;
        Ok(())
    }

    fn require_timeline(&self, room_id: &RoomId) -> Result<Arc<Timeline>> {
        self.timeline_for(room_id)
            .ok_or_else(|| ParlotteError::Room {
                message: "no active timeline for this room".to_owned(),
            })
    }

    /// Whether a timeline is currently active for `room_id`.
    pub fn is_active(&self, room_id: &str) -> bool {
        self.active_room_id()
            .is_some_and(|active| active.as_str() == room_id)
    }

    /// Tear down the active generation (synchronously). Signals the task to
    /// stop, aborts it, and awaits it so the Timeline's Client clone is freed
    /// inside the runtime.
    pub fn stop(&self, runtime: &tokio::runtime::Runtime) {
        runtime.block_on_large_stack(self.drain());
    }

    /// Async teardown used from `ParlotteClient::Drop`: awaits the aborted task
    /// so every clone of the room's `Client` (held by the Timeline) is released
    /// inside the runtime, before the SQLite pool is torn down.
    pub async fn drain(&self) {
        let generation = {
            let mut current = self.current.lock().unwrap();
            self.changes.fetch_add(1, Ordering::SeqCst);
            current.take()
        };
        if let Some(generation) = generation {
            generation.end().await;
        }
    }
}

impl TimelineGeneration {
    /// Stop the task and drop the Timeline, inside the runtime.
    async fn end(self) {
        self.stop_flag.store(true, Ordering::SeqCst);
        self.join.abort();
        let _ = self.join.await;
    }
}

fn parse_room_id(id: &str) -> Result<OwnedRoomId> {
    RoomId::parse(id).map_err(|e| ParlotteError::Room {
        message: format!("invalid room ID: {e}"),
    })
}

fn parse_event_id(id: &str) -> Result<OwnedEventId> {
    EventId::parse(id).map_err(|e| ParlotteError::Room {
        message: format!("invalid event ID: {e}"),
    })
}

fn room(client: &Client, room_id: &RoomId) -> Result<Room> {
    client.get_room(room_id).ok_or_else(|| ParlotteError::Room {
        message: format!("room {room_id} not found"),
    })
}

/// Hand `listener` the timeline's messages, now and after every change.
async fn subscribe(
    room_id: OwnedRoomId,
    timeline: Timeline,
    listener: Arc<dyn TimelineListener>,
    is_live: bool,
) -> TimelineGeneration {
    let timeline = Arc::new(timeline);
    let (mut items, stream) = timeline.subscribe().await;
    listener.on_timeline_update(snapshot(&items));

    let stop_flag = Arc::new(AtomicBool::new(false));
    let loop_stop = stop_flag.clone();
    let loop_timeline = timeline.clone();
    let join = tokio::spawn(async move {
        pin_mut!(stream);
        while let Some(diffs) = stream.next().await {
            if loop_stop.load(Ordering::SeqCst) {
                break;
            }
            let was_reset = diffs
                .iter()
                .any(|d| matches!(d, VectorDiff::Clear | VectorDiff::Reset { .. }));
            for diff in diffs {
                diff.apply(&mut items);
            }
            if loop_stop.load(Ordering::SeqCst) {
                break;
            }
            let messages = snapshot(&items);
            let emptied = messages.is_empty();
            listener.on_timeline_update(messages);
            // The SDK clears the event cache wholesale in some cases —
            // notably when the ignored-users list changes — leaving the
            // open room blank (even the user's own messages) until the
            // user scrolls. Refill it. Only after a reset that left
            // nothing to show, so a genuinely empty room can't loop:
            // its pagination reaches the start without another reset.
            if is_live && was_reset && emptied {
                if let Err(e) = loop_timeline.paginate_backwards(RESET_REFILL_EVENTS).await {
                    tracing::warn!("refill after timeline reset failed: {e}");
                }
            }
        }
    });

    TimelineGeneration {
        room_id,
        timeline,
        stop_flag,
        join,
    }
}

/// `is_emote`: what the sender does, as in "/me waves".
fn message_content(body: &str, is_emote: bool) -> RoomMessageEventContentWithoutRelation {
    if is_emote {
        RoomMessageEventContentWithoutRelation::emote_plain(body)
    } else {
        RoomMessageEventContentWithoutRelation::text_plain(body)
    }
}

/// Always present in what we send, even when empty: without it, receivers fall
/// back to notifying anyone whose name appears in the text.
fn parse_mentions(user_ids: &[String]) -> Result<Mentions> {
    let user_ids = user_ids
        .iter()
        .map(|id| {
            UserId::parse(id).map_err(|e| ParlotteError::Room {
                message: format!("invalid user ID: {e}"),
            })
        })
        .collect::<Result<Vec<_>>>()?;
    Ok(Mentions::with_user_ids(user_ids))
}

/// Map the timeline's current items to renderable `MessageInfo`s, oldest first.
/// Virtual items (date dividers, read markers) and non-message events
/// (membership/state changes, polls, stickers) are skipped. The read receipts
/// of those go to the message before them.
fn snapshot(items: &Vector<Arc<TimelineItem>>) -> Vec<MessageInfo> {
    let mut messages: Vec<MessageInfo> = Vec::new();
    for item in items {
        messages.extend(timeline_item_to_message(item));
        let (Some(event), Some(last)) = (item.as_event(), messages.last_mut()) else {
            continue;
        };
        last.read_by.extend(read_receipts(event, &last.sender));
    }
    messages
}

fn timeline_item_to_message(item: &TimelineItem) -> Option<MessageInfo> {
    let ev = item.as_event()?;
    let item_id = item.unique_id().0.clone();

    let send_state = match ev.send_state() {
        None => String::new(),
        Some(EventSendState::NotSentYet { .. }) => "sending".to_owned(),
        Some(EventSendState::SendingFailed { .. }) => "failed".to_owned(),
        Some(EventSendState::Sent { .. }) => "sent".to_owned(),
    };

    let event_id = ev.event_id().map(|e| e.to_string()).unwrap_or_default();
    let sender = ev.sender().to_string();
    let timestamp_ms: u64 = ev.timestamp().0.into();

    match ev.content() {
        TimelineItemContent::MsgLike(msglike) => {
            let replied_to_event_id = msglike.in_reply_to.as_ref().map(|d| d.event_id.to_string());
            let reactions = collect_reactions(msglike);

            match &msglike.kind {
                MsgLikeKind::Message(message) => {
                    let msgtype = message.msgtype();
                    let (body, formatted_body) = extract_body_and_formatted(msgtype);
                    let message_type = message_type_str(msgtype).to_owned();
                    let (media_source, media_mime_type, media_width, media_height, media_size) =
                        extract_media_info(msgtype);
                    Some(MessageInfo {
                        item_id,
                        send_state,
                        event_id,
                        sender,
                        body,
                        formatted_body,
                        message_type,
                        timestamp_ms,
                        is_edited: message.is_edited(),
                        replied_to_event_id,
                        media_source,
                        media_mime_type,
                        media_width,
                        media_height,
                        media_size,
                        reactions,
                        read_by: vec![],
                    })
                }
                MsgLikeKind::UnableToDecrypt(_) => Some(MessageInfo {
                    item_id,
                    send_state,
                    event_id,
                    sender,
                    body: "Unable to decrypt message".to_owned(),
                    message_type: "encrypted".to_owned(),
                    timestamp_ms,
                    replied_to_event_id,
                    reactions,
                    ..Default::default()
                }),
                // Redacted messages, stickers, polls, locations and other
                // message-like kinds are not rendered by the current UI.
                _ => None,
            }
        }
        // State changes, membership changes, call events, etc. are not shown.
        _ => None,
    }
}

fn read_receipts<'a>(
    event: &'a EventTimelineItem,
    message_sender: &'a str,
) -> impl Iterator<Item = ReadReceipt> + 'a {
    event
        .read_receipts()
        .iter()
        .filter(move |(user_id, _)| *user_id != message_sender)
        .map(|(user_id, receipt)| ReadReceipt {
            user_id: user_id.to_string(),
            timestamp_ms: receipt.ts.map(|ts| ts.0.into()),
        })
}

/// Flatten the timeline's reaction aggregation (key -> sender -> info) into our
/// flat `ReactionInfo` list. Remote reactions carry the reaction event id
/// (needed for redaction); local echoes don't have one yet.
fn collect_reactions(msglike: &matrix_sdk_ui::timeline::MsgLikeContent) -> Vec<ReactionInfo> {
    let mut out = Vec::new();
    for (key, by_user) in msglike.reactions.iter() {
        for (user_id, info) in by_user.iter() {
            let event_id = match &info.status {
                ReactionStatus::RemoteToRemote(eid) => eid.to_string(),
                _ => String::new(),
            };
            out.push(ReactionInfo {
                event_id,
                key: key.clone(),
                sender: user_id.to_string(),
            });
        }
    }
    out
}
