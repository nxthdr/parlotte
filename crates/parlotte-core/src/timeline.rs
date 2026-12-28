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
//! Only one room timeline is active at a time (the open room), next to one for
//! the open thread, whose messages the room's timeline leaves out. Selecting a
//! new room tears the previous one down. All send operations act on the active
//! timeline so they produce local echoes that flow back through the snapshot.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use futures_util::{pin_mut, StreamExt};
use matrix_sdk::ruma::events::relation::{Reply, Thread};
use matrix_sdk::ruma::events::room::message::{
    Relation, RoomMessageEventContent, RoomMessageEventContentWithoutRelation,
};
use matrix_sdk::ruma::events::{AnyMessageLikeEventContent, AnySyncTimelineEvent, Mentions};
use matrix_sdk::ruma::serde::Raw;
use matrix_sdk::ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId, UserId};
use matrix_sdk::{Client, Room};
use matrix_sdk_ui::eyeball_im::{Vector, VectorDiff};
use matrix_sdk_ui::timeline::{
    EventSendState, EventTimelineItem, MsgLikeKind, ReactionStatus, RoomExt, ThreadSummary,
    Timeline, TimelineDetails, TimelineEventFocusThreadMode, TimelineEventItemId, TimelineFocus,
    TimelineItem, TimelineItemContent,
};

use crate::client::{
    extract_audio_info, extract_body_and_formatted, extract_media_info, message_type_str,
    sticker_message,
};
use crate::error::{ParlotteError, Result};
use crate::image_packs::{self, PackImage};
use crate::message::{MessageInfo, ReactionInfo, ReadReceipt, ThreadInfo};
use crate::stack::BlockOnLargeStack;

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
    /// The first message of the thread it shows, if it's one.
    thread: Option<OwnedEventId>,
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

    /// The active timeline handle, if it matches the room and thread. Send
    /// operations use this so they act on what the user actually has open.
    fn timeline_for(&self, room_id: &RoomId, thread: Option<&str>) -> Option<Arc<Timeline>> {
        let guard = self.current.lock().unwrap();
        guard
            .as_ref()
            .filter(|g| g.room_id == room_id && g.thread.as_ref().map(|t| t.as_str()) == thread)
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
            // Threads are shown apart, from the message they start with.
            let timeline = room(client, &room_id)?
                .timeline_builder()
                .with_focus(TimelineFocus::Live {
                    hide_threaded_events: true,
                })
                .build()
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to build timeline: {e}"),
                })?;
            Ok::<_, ParlotteError>(subscribe(room_id, None, timeline, listener, true).await)
        })?;
        *self.current.lock().unwrap() = Some(generation);
        Ok(())
    }

    /// Replace the open room's timeline with one around `event_id`, which can
    /// be anywhere in its history. It doesn't follow new messages: `start`
    /// goes back to the live one. Until the event is loaded, and if that
    /// fails, the current timeline stays. It also stays if the event is in a
    /// thread, whose first message is returned then.
    pub fn start_at(
        &self,
        client: &Client,
        runtime: &tokio::runtime::Runtime,
        room_id: &str,
        event_id: &str,
        listener: Arc<dyn TimelineListener>,
    ) -> Result<Option<OwnedEventId>> {
        let target = parse_event_id(event_id)?;
        let changes = self.next_change();
        let thread = runtime.block_on_large_stack(async {
            let room = room(client, &parse_room_id(room_id)?)?;
            Ok::<_, ParlotteError>(thread_root(&room, &target).await)
        })?;
        if thread.is_some() {
            return Ok(thread);
        }
        let focus = TimelineFocus::Event {
            target,
            num_context_events: FOCUS_CONTEXT_EVENTS,
            thread_mode: TimelineEventFocusThreadMode::Automatic {
                hide_threaded_events: true,
            },
        };
        self.open(client, runtime, room_id, focus, listener, changes)?;
        Ok(None)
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
        let changes = self.next_change();
        self.open(client, runtime, room_id, focus, listener, changes)
    }

    /// Overtakes earlier requests that are still loading.
    fn next_change(&self) -> u64 {
        self.changes.fetch_add(1, Ordering::SeqCst) + 1
    }

    fn open(
        &self,
        client: &Client,
        runtime: &tokio::runtime::Runtime,
        room_id: &str,
        focus: TimelineFocus,
        listener: Arc<dyn TimelineListener>,
        changes: u64,
    ) -> Result<()> {
        let room_id = parse_room_id(room_id)?;
        let thread = match &focus {
            TimelineFocus::Thread { root_event_id } => Some(root_event_id.clone()),
            _ => None,
        };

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
            // Of these, only a thread follows new messages.
            let is_live = thread.is_some();
            let generation = subscribe(room_id, thread, timeline, listener, is_live).await;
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
        thread: Option<&str>,
        num_events: u16,
    ) -> Result<bool> {
        let room_id = parse_room_id(room_id)?;
        let timeline = self.require_timeline(&room_id, thread)?;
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
        let timeline = self.require_timeline(&room_id, None)?;
        runtime.block_on_large_stack(async {
            timeline
                .paginate_forwards(num_events)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to paginate: {e}"),
                })
        })
    }

    /// Send a text message to the active room as a local echo.
    #[allow(clippy::too_many_arguments)]
    pub fn send_message(
        &self,
        runtime: &tokio::runtime::Runtime,
        room_id: &str,
        thread: Option<&str>,
        body: &str,
        is_emote: bool,
        mentions: &[String],
        images: &[PackImage],
    ) -> Result<()> {
        let room_id = parse_room_id(room_id)?;
        let mentions = parse_mentions(mentions)?;
        let timeline = self.require_timeline(&room_id, thread)?;
        let content = RoomMessageEventContent::from(message_content(body, is_emote, images))
            .add_mentions(mentions);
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
    #[allow(clippy::too_many_arguments)]
    pub fn send_reply(
        &self,
        runtime: &tokio::runtime::Runtime,
        room_id: &str,
        thread: Option<&str>,
        in_reply_to: &str,
        body: &str,
        is_emote: bool,
        mentions: &[String],
        images: &[PackImage],
    ) -> Result<()> {
        let room_id = parse_room_id(room_id)?;
        let event_id = parse_event_id(in_reply_to)?;
        let mentions = parse_mentions(mentions)?;
        let timeline = self.require_timeline(&room_id, thread)?;
        let content = message_content(body, is_emote, images).add_mentions(mentions);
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

    /// Send a sticker to the active room as a local echo.
    pub fn send_sticker(
        &self,
        runtime: &tokio::runtime::Runtime,
        room_id: &str,
        thread: Option<&str>,
        in_reply_to: Option<&str>,
        image: &PackImage,
    ) -> Result<()> {
        let room_id = parse_room_id(room_id)?;
        let mut content = image_packs::sticker(image)?;
        if let Some(event_id) = in_reply_to {
            let event_id = parse_event_id(event_id)?;
            content.relates_to = Some(match thread {
                Some(root) => Relation::Thread(Thread::reply(parse_event_id(root)?, event_id)),
                None => Relation::Reply(Reply::with_event_id(event_id)),
            });
        }
        let timeline = self.require_timeline(&room_id, thread)?;
        runtime.block_on_large_stack(async {
            // Puts it in the thread, if it isn't a reply.
            timeline
                .send(AnyMessageLikeEventContent::Sticker(content))
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to send sticker: {e}"),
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
        thread: Option<&str>,
        target_event_id: &str,
        key: &str,
    ) -> Result<()> {
        let room_id = parse_room_id(room_id)?;
        let event_id = parse_event_id(target_event_id)?;
        let timeline = self.require_timeline(&room_id, thread)?;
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

    fn require_timeline(&self, room_id: &RoomId, thread: Option<&str>) -> Result<Arc<Timeline>> {
        self.timeline_for(room_id, thread)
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

pub(crate) fn parse_event_id(id: &str) -> Result<OwnedEventId> {
    EventId::parse(id).map_err(|e| ParlotteError::Room {
        message: format!("invalid event ID: {e}"),
    })
}

fn room(client: &Client, room_id: &RoomId) -> Result<Room> {
    client.get_room(room_id).ok_or_else(|| ParlotteError::Room {
        message: format!("room {room_id} not found"),
    })
}

/// The first message of the thread that `event_id` is in, if it is and can be
/// loaded.
pub(crate) async fn thread_root(room: &Room, event_id: &EventId) -> Option<OwnedEventId> {
    let event = room.load_or_fetch_event(event_id, None).await.ok()?;
    extract_thread_root(event.raw())
}

/// Hand `listener` the timeline's messages, now and after every change.
async fn subscribe(
    room_id: OwnedRoomId,
    thread: Option<OwnedEventId>,
    timeline: Timeline,
    listener: Arc<dyn TimelineListener>,
    is_live: bool,
) -> TimelineGeneration {
    let timeline = Arc::new(timeline);
    let (mut items, stream) = timeline.subscribe().await;
    let shows_threads = thread.is_none();
    let replies = match shows_threads {
        true => ThreadReplies::load(timeline.room()).await,
        false => ThreadReplies::default(),
    };
    listener.on_timeline_update(snapshot(&items, &replies));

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
            let replies = match shows_threads {
                true => ThreadReplies::load(loop_timeline.room()).await,
                false => ThreadReplies::default(),
            };
            let messages = snapshot(&items, &replies);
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
        thread,
        timeline,
        stop_flag,
        join,
    }
}

/// `is_emote`: what the sender does, as in "/me waves". The `images` take the
/// place of their ":name:" in the text.
pub(crate) fn message_content(
    body: &str,
    is_emote: bool,
    images: &[PackImage],
) -> RoomMessageEventContentWithoutRelation {
    type Content = RoomMessageEventContentWithoutRelation;
    match (image_packs::html_with_images(body, images), is_emote) {
        (Some(html), true) => Content::emote_html(body, html),
        (Some(html), false) => Content::text_html(body, html),
        (None, true) => Content::emote_plain(body),
        (None, false) => Content::text_plain(body),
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

/// The replies in threads among the events loaded, by the ID of the thread's
/// first message. The SDK's own summaries miss threads whose replies weren't
/// synced live (they came while the app was closed, or before it knew about
/// threads) and those of deleted messages, and as the room leaves the replies
/// out, nothing would lead to them.
#[derive(Default)]
struct ThreadReplies(HashMap<OwnedEventId, ThreadInfo>);

impl ThreadReplies {
    async fn load(room: &Room) -> Self {
        let events = match room.event_cache().await {
            Ok((cache, _handles)) => cache.events().await.unwrap_or_default(),
            Err(_) => vec![],
        };
        Self::count(events.iter().map(|event| event.raw()))
    }

    fn count<'a>(events: impl Iterator<Item = &'a Raw<AnySyncTimelineEvent>>) -> Self {
        let mut threads: HashMap<_, ThreadInfo> = HashMap::new();
        for event in events {
            // Most events aren't replies: don't parse those.
            if !event.json().get().contains("m.thread") {
                continue;
            }
            let Some(root) = extract_thread_root(event) else {
                continue;
            };
            let info = threads.entry(root).or_insert(ThreadInfo {
                reply_count: 0,
                latest_sender: None,
                latest_body: None,
            });
            info.reply_count += 1;
            info.latest_body = event
                .get_field::<serde_json::Value>("content")
                .ok()
                .flatten()
                .and_then(|content| Some(content.get("body")?.as_str()?.to_owned()));
            info.latest_sender = event.get_field("sender").ok().flatten();
        }
        Self(threads)
    }

    /// What to show for `root`, given the SDK's summary.
    fn info(&self, root: Option<&EventId>, summary: Option<ThreadInfo>) -> Option<ThreadInfo> {
        let counted = root.and_then(|root| self.0.get(root));
        match (summary, counted) {
            // It may know from the server of replies that aren't loaded, and
            // of the latest one's edits.
            (Some(mut summary), Some(counted)) => {
                summary.reply_count = summary.reply_count.max(counted.reply_count);
                if summary.latest_body.is_none() {
                    summary.latest_sender.clone_from(&counted.latest_sender);
                    summary.latest_body.clone_from(&counted.latest_body);
                }
                Some(summary)
            }
            (summary, counted) => summary.or_else(|| counted.cloned()),
        }
    }
}

/// The first message of the thread an event is in.
pub(crate) fn extract_thread_root(event: &Raw<AnySyncTimelineEvent>) -> Option<OwnedEventId> {
    let content: serde_json::Value = event.get_field("content").ok()??;
    let relation = content.get("m.relates_to")?;
    if relation.get("rel_type")? != "m.thread" {
        return None;
    }
    EventId::parse(relation.get("event_id")?.as_str()?).ok()
}

/// Map the timeline's current items to renderable `MessageInfo`s, oldest first.
/// Virtual items (date dividers, read markers) and non-message events
/// (membership/state changes, polls) are skipped. The read receipts
/// of those go to the message before them.
fn snapshot(items: &Vector<Arc<TimelineItem>>, replies: &ThreadReplies) -> Vec<MessageInfo> {
    let mut messages: Vec<MessageInfo> = Vec::new();
    for item in items {
        messages.extend(timeline_item_to_message(item, replies));
        let (Some(event), Some(last)) = (item.as_event(), messages.last_mut()) else {
            continue;
        };
        last.read_by.extend(read_receipts(event, &last.sender));
    }
    messages
}

fn timeline_item_to_message(item: &TimelineItem, replies: &ThreadReplies) -> Option<MessageInfo> {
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
            let thread = replies.info(
                ev.event_id(),
                msglike.thread_summary.as_ref().and_then(thread_info),
            );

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
                        thread,
                        audio: extract_audio_info(msgtype),
                    })
                }
                MsgLikeKind::Sticker(sticker) => Some(MessageInfo {
                    item_id,
                    send_state,
                    event_id,
                    sender,
                    timestamp_ms,
                    replied_to_event_id,
                    reactions,
                    thread,
                    ..sticker_message(sticker.content())
                }),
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
                    thread,
                    ..Default::default()
                }),
                // Still leads to its thread.
                MsgLikeKind::Redacted if thread.is_some() => Some(MessageInfo {
                    item_id,
                    send_state,
                    event_id,
                    sender,
                    body: "Deleted message".to_owned(),
                    message_type: "deleted".to_owned(),
                    timestamp_ms,
                    thread,
                    ..Default::default()
                }),
                // Redacted messages, polls, locations and other
                // message-like kinds are not rendered by the current UI.
                _ => None,
            }
        }
        // State changes, membership changes, call events, etc. are not shown.
        _ => None,
    }
}

fn thread_info(summary: &ThreadSummary) -> Option<ThreadInfo> {
    if summary.num_replies == 0 {
        return None;
    }
    let latest = match &summary.latest_event {
        TimelineDetails::Ready(event) => Some(event),
        _ => None,
    };
    Some(ThreadInfo {
        reply_count: summary.num_replies,
        latest_sender: latest.map(|event| event.sender.to_string()),
        latest_body: latest
            .and_then(|event| event.content.as_message())
            .map(|message| extract_body_and_formatted(message.msgtype()).0),
    })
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn thread_replies_are_counted_by_their_first_message() {
        let event = |sender: &str, body: &str, content: serde_json::Value| {
            let mut content = content;
            content["body"] = body.into();
            let event = serde_json::json!({ "sender": sender, "content": content });
            Raw::new(&event).unwrap().cast_unchecked()
        };
        let thread = |root: &str| serde_json::json!({ "m.relates_to": { "rel_type": "m.thread", "event_id": root } });
        let events: Vec<Raw<AnySyncTimelineEvent>> = vec![
            event("@a:x", "about m.thread", serde_json::json!({})),
            event("@a:x", "one", thread("$root")),
            event("@b:x", "other", thread("$other")),
            event("@b:x", "two", thread("$root")),
        ];
        let replies = ThreadReplies::count(events.iter());
        let id = |id: &str| EventId::parse(id).unwrap();
        let info = |reply_count, sender: &str, body: &str| ThreadInfo {
            reply_count,
            latest_sender: Some(sender.to_owned()),
            latest_body: Some(body.to_owned()),
        };
        assert_eq!(replies.0.len(), 2);
        assert_eq!(
            replies.info(Some(&id("$root")), None),
            Some(info(2, "@b:x", "two"))
        );
        assert_eq!(replies.info(Some(&id("$none")), None), None);
        // The server knows of more; or of fewer, as far as the SDK says.
        for (sdk, shown) in [(9, 9), (1, 2)] {
            assert_eq!(
                replies.info(Some(&id("$root")), Some(info(sdk, "@b:x", "edited"))),
                Some(info(shown, "@b:x", "edited"))
            );
        }
    }
}
