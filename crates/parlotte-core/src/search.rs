//! Searches messages, encrypted ones included, in an index on this device.
//!
//! The index is a SQLite full-text table in the store's directory, next to the
//! SDK's own copy of the same messages. It takes in every message the event
//! cache does: from sync, from scrolling back, or decrypted late. It can also
//! go back through a room's history on its own (`search_older`).

use futures_util::{Stream, StreamExt};
use matrix_sdk::deserialized_responses::TimelineEvent;
use matrix_sdk::event_cache::{DecryptionRetryRequest, RedecryptorReport};
use matrix_sdk::room::MessagesOptions;
use matrix_sdk::ruma::events::room::message::{
    sanitize::remove_plain_reply_fallback, MessageType, Relation, RoomMessageEventContent,
};
use matrix_sdk::ruma::events::room::redaction::SyncRoomRedactionEvent;
use matrix_sdk::ruma::events::{
    AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
};
use matrix_sdk::ruma::{OwnedEventId, OwnedRoomId, UInt};
use matrix_sdk::{Client, Room, RoomState};
use matrix_sdk_base::event_cache::store::{EventCacheStoreLockGuard, EventCacheStoreLockState};
use rusqlite::functions::FunctionFlags;
use rusqlite::{params, Connection, OptionalExtension};
use std::collections::{BTreeSet, HashSet};
use std::path::{Path, PathBuf};
use std::pin::pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::broadcast::{self, error::RecvError};
use tokio::time::Instant;

use crate::error::{ParlotteError, Result};
use crate::event_cache::{event_cache, loaded_events};

/// A message that matches a search.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SearchResult {
    pub event_id: String,
    pub room_id: String,
    pub sender: String,
    pub sender_name: Option<String>,
    pub body: String,
    pub timestamp_ms: u64,
}

/// How much of a room's history can be searched.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SearchCoverage {
    /// Everything since this time, as far as `search_older` went back. `None`
    /// if it wasn't used: only what this device happened to load.
    pub since_ms: Option<u64>,
    /// The whole history.
    pub is_complete: bool,
    /// Some messages can't be found because they can't be decrypted, or not
    /// yet.
    pub has_undecrypted: bool,
}

const FILE_NAME: &str = "parlotte-search.sqlite3";
/// Raise it when the tables change: an older index is built again.
const VERSION: i64 = 1;

/// How long to leave the start of the app alone before looking for messages
/// that arrived while there was no index.
const FULL_PASS_DELAY: Duration = Duration::from_secs(3);
/// Going through everything again after losing track of what arrived.
const RETRY_DELAY: Duration = Duration::from_secs(5);
/// How long to wait for the next keys of a page of history, which are fetched
/// from the backup.
const KEYS_TIMEOUT: Duration = Duration::from_secs(1);

const OLDER_PAGE: u32 = 200;

pub(crate) struct SearchIndex {
    db: Mutex<Connection>,
    path: Option<PathBuf>,
    /// How often `forget_progress` was called.
    gaps: AtomicU64,
    /// Rooms where messages that couldn't be read were just taken in.
    decrypted: broadcast::Sender<OwnedRoomId>,
    /// Keeps the index up to date; see `follow`.
    task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

/// What an event means for the index.
#[derive(Debug, PartialEq, Eq)]
enum Change {
    Add(Entry),
    Edit(Entry),
    Remove { event_id: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Entry {
    event_id: String,
    sender: String,
    body: String,
    timestamp_ms: u64,
}

fn store_error(e: rusqlite::Error) -> ParlotteError {
    ParlotteError::Store {
        message: format!("search index: {e}"),
    }
}

impl SearchIndex {
    /// Open the index in `directory`, or an empty one in memory. Also in
    /// memory if the file can't be used: no reason to keep anyone out.
    pub fn open(directory: Option<&str>) -> Self {
        let path = directory.map(|d| Path::new(d).join(FILE_NAME));
        let db = path.as_deref().and_then(|path| {
            // It can always be built again, so start over if it's damaged.
            connect(path)
                .or_else(|e| {
                    tracing::warn!("rebuilding the search index: {e}");
                    delete(path);
                    connect(path)
                })
                .inspect_err(|e| tracing::error!("no search index on disk: {e}"))
                .ok()
        });
        Self {
            db: Mutex::new(db.unwrap_or_else(in_memory)),
            path,
            gaps: AtomicU64::new(0),
            decrypted: broadcast::channel(100).0,
            task: Mutex::new(None),
        }
    }

    /// Forget everything and stop following, for a logout.
    pub fn wipe(&self) {
        if let Some(task) = self.task.lock().unwrap().take() {
            task.abort();
        }
        let mut db = self.db.lock().unwrap();
        // What the task still holds on to is now an empty index.
        *db = in_memory();
        if let Some(path) = &self.path {
            delete(path);
        }
    }

    /// Stop following and wait until its `Client` is released.
    pub async fn drain(&self) {
        let task = self.task.lock().unwrap().take();
        if let Some(task) = task {
            task.abort();
            let _ = task.await;
        }
    }

    /// The rooms where a search may find more, as late keys arrive.
    pub fn subscribe_to_decrypted(&self) -> broadcast::Receiver<OwnedRoomId> {
        self.decrypted.subscribe()
    }

    /// Start keeping the index up to date. Does nothing if it already is.
    pub fn follow(
        self: &Arc<Self>,
        client: &Client,
        runtime: &tokio::runtime::Runtime,
    ) -> Result<()> {
        let mut task = self.task.lock().unwrap();
        if task.as_ref().is_some_and(|t| !t.is_finished()) {
            return Ok(());
        }
        // Subscribed right here, so that the sync about to start isn't missed.
        let cache = event_cache(client)?;
        let changes = cache.subscribe_to_room_generic_updates();
        let decrypted = cache.subscribe_to_decryption_reports();
        let syncs = client.subscribe_to_all_room_updates();
        let task_client = client.clone();
        *task = Some(runtime.spawn(follow(self.clone(), task_client, changes, decrypted, syncs)));
        Ok(())
    }

    /// The newest messages that have every word of `query`; the words may be
    /// unfinished. Only in `room_id`, if given, and never in rooms that
    /// `is_visible` rejects.
    fn find(
        &self,
        query: &str,
        room_id: Option<&str>,
        limit: usize,
        is_visible: impl Fn(&str) -> bool,
    ) -> Result<Vec<SearchResult>> {
        let Some(pattern) = match_pattern(query) else {
            return Ok(vec![]);
        };
        let db = self.db.lock().unwrap();
        let find = || -> rusqlite::Result<Vec<SearchResult>> {
            let mut statement = db.prepare_cached(
                "SELECT m.event_id, m.room_id, m.sender, m.body, m.sent_at
                 FROM words JOIN messages m ON m.id = words.rowid
                 WHERE words MATCH ?1 AND m.is_known AND (?2 IS NULL OR m.room_id = ?2)
                 ORDER BY m.sent_at DESC",
            )?;
            let mut rows = statement.query(params![pattern, room_id])?;
            let mut found = Vec::new();
            while found.len() < limit {
                let Some(row) = rows.next()? else { break };
                let room_id: String = row.get(1)?;
                if !is_visible(&room_id) {
                    continue;
                }
                found.push(SearchResult {
                    event_id: row.get(0)?,
                    room_id,
                    sender: row.get(2)?,
                    sender_name: None,
                    body: row.get(3)?,
                    timestamp_ms: row.get(4)?,
                });
            }
            Ok(found)
        };
        find().map_err(store_error)
    }

    fn apply(&self, room_id: &str, changes: &[Change]) -> Result<()> {
        if changes.is_empty() {
            return Ok(());
        }
        let mut db = self.db.lock().unwrap();
        let mut apply = || -> rusqlite::Result<()> {
            let transaction = db.transaction()?;
            for change in changes {
                apply_change(&transaction, room_id, change)?;
            }
            transaction.commit()
        };
        apply().map_err(store_error)
    }

    pub async fn coverage(&self, room: &Room) -> Result<SearchCoverage> {
        let (_, mut coverage) = self.progress(room.room_id().as_str())?;
        let encrypted = stored_events(room, "m.room.encrypted").await?;
        coverage.has_undecrypted = encrypted.iter().any(|event| event.kind.is_utd());
        Ok(coverage)
    }

    /// Where `search_older` is to continue from, and what it covered.
    fn progress(&self, room_id: &str) -> Result<(Option<String>, SearchCoverage)> {
        let db = self.db.lock().unwrap();
        db.query_row(
            "SELECT token, since, is_complete FROM older WHERE room_id = ?1",
            [room_id],
            |row| {
                Ok((
                    row.get(0)?,
                    SearchCoverage {
                        since_ms: row.get(1)?,
                        is_complete: row.get(2)?,
                        has_undecrypted: false,
                    },
                ))
            },
        )
        .optional()
        .map(Option::unwrap_or_default)
        .map_err(store_error)
    }

    fn set_progress(
        &self,
        room_id: &str,
        token: Option<&str>,
        coverage: &SearchCoverage,
    ) -> Result<()> {
        let db = self.db.lock().unwrap();
        db.execute(
            "INSERT OR REPLACE INTO older (room_id, token, since, is_complete) VALUES (?1, ?2, ?3, ?4)",
            params![room_id, token, coverage.since_ms, coverage.is_complete],
        )
        .map(|_| ())
        .map_err(store_error)
    }

    /// Messages were skipped (the device was away for long), so a room no
    /// longer counts as covered. `None`: any room.
    fn forget_progress(&self, room_id: Option<&str>) {
        let db = self.db.lock().unwrap();
        self.gaps.fetch_add(1, Ordering::SeqCst);
        let done = db.execute(
            "DELETE FROM older WHERE ?1 IS NULL OR room_id = ?1",
            [room_id],
        );
        if let Err(e) = done {
            tracing::warn!("failed to reset the search progress: {e}");
        }
    }

    /// Search, and fill in the senders' names.
    pub async fn search(
        &self,
        client: &Client,
        query: &str,
        room_id: Option<&str>,
        limit: usize,
    ) -> Result<Vec<SearchResult>> {
        let joined: HashSet<String> = client
            .joined_rooms()
            .iter()
            .map(|room| room.room_id().to_string())
            .collect();
        let mut found = self.find(query, room_id, limit, |id| joined.contains(id))?;
        for result in &mut found {
            let (Ok(room_id), Ok(sender)) = (
                OwnedRoomId::try_from(result.room_id.as_str()),
                matrix_sdk::ruma::OwnedUserId::try_from(result.sender.as_str()),
            ) else {
                continue;
            };
            if let Some(room) = client.get_room(&room_id) {
                if let Ok(Some(member)) = room.get_member_no_sync(&sender).await {
                    result.sender_name = member.display_name().map(ToOwned::to_owned);
                }
            }
        }
        Ok(found)
    }

    /// Fetch and index the page of history before what's covered so far.
    pub async fn search_older(&self, room: &Room) -> Result<SearchCoverage> {
        let room_id = room.room_id().to_string();
        let gaps = self.gaps.load(Ordering::SeqCst);
        let (token, coverage) = self.progress(&room_id)?;
        if coverage.is_complete {
            return self.coverage(room).await;
        }
        let client = room.client();
        let mut reports = Box::pin(event_cache(&client)?.subscribe_to_decryption_reports());
        let mut options = MessagesOptions::backward().from(token.as_deref());
        options.limit = UInt::from(OLDER_PAGE);
        let page = room
            .messages(options)
            .await
            .map_err(|e| ParlotteError::Room {
                message: format!("failed to fetch older messages: {e}"),
            })?;
        let since_ms = page
            .chunk
            .last()
            .and_then(TimelineEvent::timestamp)
            .map(|time| time.0.into())
            .or(coverage.since_ms);
        self.apply(&room_id, &changes(&page.chunk, room))?;
        save_undecrypted(room, &page.chunk).await?;

        // On a new device that's most of them. Wait for the keys, as long as
        // they keep coming; `follow` takes in what comes later.
        let mut locked: BTreeSet<OwnedEventId> = page
            .chunk
            .iter()
            .filter(|event| event.kind.is_utd())
            .filter_map(|event| event.event_id().map(ToOwned::to_owned))
            .collect();
        while !locked.is_empty() {
            let Ok(Some(report)) = tokio::time::timeout(KEYS_TIMEOUT, reports.next()).await else {
                break;
            };
            if let Ok(RedecryptorReport::ResolvedUtds { room_id, events }) = report {
                if room_id == room.room_id() {
                    take_in_decrypted(self, room, &events).await?;
                    locked.retain(|id| !events.contains(id));
                }
            }
        }

        let coverage = SearchCoverage {
            since_ms,
            is_complete: page.end.is_none(),
            has_undecrypted: false,
        };
        // Unless a gap appeared meanwhile.
        if self.gaps.load(Ordering::SeqCst) == gaps {
            self.set_progress(&room_id, page.end.as_deref(), &coverage)?;
        }
        self.coverage(room).await
    }
}

/// Take in what the event cache receives, room by room.
async fn follow<E>(
    index: Arc<SearchIndex>,
    client: Client,
    mut changed: tokio::sync::broadcast::Receiver<
        matrix_sdk::event_cache::RoomEventCacheGenericUpdate,
    >,
    decrypted: impl Stream<Item = std::result::Result<RedecryptorReport, E>>,
    mut syncs: tokio::sync::broadcast::Receiver<matrix_sdk::sync::RoomUpdates>,
) {
    let mut decrypted = pin!(decrypted);
    // Events already taken in, which is most of what a room holds in memory.
    let mut seen: HashSet<OwnedEventId> = HashSet::new();
    // Rooms to go through entirely, and when to start with all of them.
    let mut full: BTreeSet<OwnedRoomId> = BTreeSet::new();
    let mut everything_at = Some(Instant::now() + FULL_PASS_DELAY);
    let retry = || Some(Instant::now() + RETRY_DELAY);

    loop {
        // What's left of a pass goes on right away.
        let next = if full.is_empty() {
            everything_at
        } else {
            Some(Instant::now())
        };
        tokio::select! {
            sync = syncs.recv() => match sync {
                Ok(updates) => {
                    for (room_id, update) in &updates.joined {
                        if update.timeline.limited {
                            index.forget_progress(Some(room_id.as_str()));
                            // What was deleted meanwhile looks different now.
                            seen.clear();
                        }
                    }
                }
                Err(RecvError::Lagged(_)) => {
                    index.forget_progress(None);
                    seen.clear();
                }
                Err(RecvError::Closed) => return,
            },
            change = changed.recv() => match change {
                Ok(update) => {
                    let Some(room) = client.get_room(&update.room_id) else { continue };
                    take_in_loaded(&index, &room, &mut seen).await;
                }
                Err(RecvError::Lagged(_)) => everything_at = retry(),
                Err(RecvError::Closed) => return,
            },
            // Often not in memory, so the updates above don't have them.
            report = decrypted.next() => match report {
                Some(Ok(RedecryptorReport::ResolvedUtds { room_id, events })) => {
                    let Some(room) = client.get_room(&room_id) else { continue };
                    if let Err(e) = take_in_decrypted(&index, &room, &events).await {
                        tracing::warn!("failed to index decrypted messages: {e}");
                    }
                    // Fails when nobody listens.
                    let _ = index.decrypted.send(room_id);
                }
                Some(Ok(RedecryptorReport::BackupAvailable)) => {}
                Some(Ok(RedecryptorReport::Lagging) | Err(_)) => everything_at = retry(),
                None => return,
            },
            () = tokio::time::sleep_until(next.unwrap_or_else(Instant::now)), if next.is_some() => {
                if everything_at.is_some_and(|at| at <= Instant::now()) {
                    everything_at = None;
                    full.extend(client.joined_rooms().iter().map(|r| r.room_id().to_owned()));
                }
                // One at a time, so that new messages needn't wait for all.
                let Some(room) = full.pop_first().and_then(|id| client.get_room(&id)) else { continue };
                if let Err(e) = take_in_everything(&index, &room).await {
                    tracing::warn!("failed to index a room: {e}");
                }
            }
        }
    }
}

/// Take in the new messages among those the event cache has in memory.
async fn take_in_loaded(index: &SearchIndex, room: &Room, seen: &mut HashSet<OwnedEventId>) {
    let Ok(mut events) = loaded_events(room).await else {
        return;
    };
    events.retain(|event| {
        !event.kind.is_utd() && event.event_id().is_some_and(|id| !seen.contains(id))
    });
    let changes = changes(&events, room);
    match tokio::task::block_in_place(|| index.apply(room.room_id().as_str(), &changes)) {
        Ok(()) => seen.extend(
            events
                .iter()
                .filter_map(|event| event.event_id().map(ToOwned::to_owned)),
        ),
        Err(e) => tracing::warn!("failed to index new messages: {e}"),
    }
}

/// Take in every message of the room the event cache has stored.
async fn take_in_everything(index: &SearchIndex, room: &Room) -> Result<()> {
    let mut events = stored_events(room, "m.room.message").await?;
    // Deleted ones may never have been decrypted.
    events.extend(stored_events(room, "m.room.encrypted").await?);
    tokio::task::block_in_place(|| index.apply(room.room_id().as_str(), &changes(&events, room)))
}

/// Take in messages whose keys arrived late.
async fn take_in_decrypted(
    index: &SearchIndex,
    room: &Room,
    ids: &BTreeSet<OwnedEventId>,
) -> Result<()> {
    let mut events = Vec::new();
    {
        let client = room.client();
        let store = client.event_cache_store().lock().await;
        let store = usable(store.map_err(cache_error)?);
        for id in ids {
            let event = store.find_event(room.room_id(), id).await;
            events.extend(event.map_err(cache_error)?);
        }
    }
    tokio::task::block_in_place(|| index.apply(room.room_id().as_str(), &changes(&events, room)))
}

/// Put the messages that can't be read yet in the event cache, which decrypts
/// them once their keys arrive. The SDK only does so for those it loads itself.
async fn save_undecrypted(room: &Room, events: &[TimelineEvent]) -> Result<()> {
    let locked: Vec<_> = events.iter().filter(|e| e.kind.is_utd()).collect();
    if locked.is_empty() {
        return Ok(());
    }
    let client = room.client();
    {
        let store = client.event_cache_store().lock().await;
        let store = usable(store.map_err(cache_error)?);
        for event in &locked {
            let id = event.event_id();
            // Not over one that was decrypted meanwhile.
            if let Some(id) = id {
                let known = store.find_event(room.room_id(), id).await;
                if known.map_err(cache_error)?.is_some() {
                    continue;
                }
            }
            let saved = store.save_event(room.room_id(), (*event).clone()).await;
            saved.map_err(cache_error)?;
        }
    }
    // Keys that came before they were saved have been missed.
    event_cache(&client)?.request_decryption(DecryptionRetryRequest {
        room_id: room.room_id().to_owned(),
        utd_session_ids: locked
            .iter()
            .filter_map(|event| event.kind.session_id().map(ToOwned::to_owned))
            .collect(),
        refresh_info_session_ids: BTreeSet::new(),
    });
    Ok(())
}

async fn stored_events(room: &Room, event_type: &str) -> Result<Vec<TimelineEvent>> {
    let client = room.client();
    let store = client.event_cache_store().lock().await;
    let store = usable(store.map_err(cache_error)?);
    let events = store.get_room_events(room.room_id(), Some(event_type), None);
    events.await.map_err(cache_error)
}

/// "Dirty" only matters to those who keep a copy of the store's data.
fn usable(state: EventCacheStoreLockState) -> EventCacheStoreLockGuard {
    match state {
        EventCacheStoreLockState::Clean(store) | EventCacheStoreLockState::Dirty(store) => store,
    }
}

fn cache_error(e: impl std::fmt::Display) -> ParlotteError {
    ParlotteError::Store {
        message: format!("event cache: {e}"),
    }
}

fn changes(events: &[TimelineEvent], room: &Room) -> Vec<Change> {
    if room.state() != RoomState::Joined {
        return vec![];
    }
    let rules = room.clone_info().room_version_rules_or_default().redaction;
    events
        .iter()
        .filter_map(|event| event.raw().deserialize().ok())
        .filter_map(|event| {
            if let AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomRedaction(e)) =
                &event
            {
                // One that was itself redacted says nothing.
                return match e {
                    SyncRoomRedactionEvent::Original(_) => {
                        e.redacts(&rules).map(|id| Change::Remove {
                            event_id: id.to_string(),
                        })
                    }
                    SyncRoomRedactionEvent::Redacted(_) => None,
                };
            }
            change(event)
        })
        .collect()
}

/// What a message means for the index.
fn change(event: AnySyncTimelineEvent) -> Option<Change> {
    // Deleted before this device could decrypt it, or fetched again since.
    if let AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomEncrypted(
        SyncMessageLikeEvent::Redacted(event),
    )) = &event
    {
        return Some(Change::Remove {
            event_id: event.event_id.to_string(),
        });
    }
    let AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(event)) = event
    else {
        return None;
    };
    let event = match event {
        SyncMessageLikeEvent::Original(event) => event,
        SyncMessageLikeEvent::Redacted(event) => {
            return Some(Change::Remove {
                event_id: event.event_id.to_string(),
            })
        }
    };
    let entry = |event_id: &OwnedEventId, body: String| Entry {
        event_id: event_id.to_string(),
        sender: event.sender.to_string(),
        body,
        timestamp_ms: event.origin_server_ts.0.into(),
    };
    if let Some(Relation::Replacement(edit)) = &event.content.relates_to {
        let body = searchable_text(&edit.new_content.msgtype)?.to_owned();
        return Some(Change::Edit(entry(&edit.event_id, body)));
    }
    let body = body_without_quote(&event.content)?;
    Some(Change::Add(entry(&event.event_id, body)))
}

fn searchable_text(message: &MessageType) -> Option<&str> {
    // Between the devices of a verification, not for people.
    (!matches!(message, MessageType::VerificationRequest(_))).then(|| message.body())
}

/// Without the copy of the message it replies to, which some clients add.
fn body_without_quote(content: &RoomMessageEventContent) -> Option<String> {
    let body = searchable_text(&content.msgtype)?;
    Some(match content.relates_to {
        Some(Relation::Reply { .. }) => remove_plain_reply_fallback(body).to_owned(),
        _ => body.to_owned(),
    })
}

/// Written without spaces between the words, so each character counts as one.
fn is_unspaced(c: char) -> bool {
    matches!(c, '\u{3040}'..='\u{30FF}' | '\u{3400}'..='\u{4DBF}' | '\u{4E00}'..='\u{9FFF}'
        | '\u{F900}'..='\u{FAFF}' | '\u{20000}'..='\u{3FFFF}')
}

fn split_unspaced(text: &str) -> String {
    let mut split = String::with_capacity(text.len());
    for c in text.chars() {
        if is_unspaced(c) {
            split.extend([' ', c, ' ']);
        } else {
            split.push(c);
        }
    }
    split
}

/// The full-text query for what the user typed: every word, each one possibly
/// unfinished. `None` when there is no word in it.
fn match_pattern(query: &str) -> Option<String> {
    let words: Vec<String> = query
        .split(|c: char| !c.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .map(|word| format!("\"{}\"*", split_unspaced(word).trim()))
        .collect();
    (!words.is_empty()).then(|| words.join(" "))
}

fn in_memory() -> Connection {
    Connection::open_in_memory()
        .and_then(prepare)
        .expect("SQLite works in memory")
}

fn connect(path: &Path) -> rusqlite::Result<Connection> {
    let db = Connection::open(path)?;
    let version: i64 = db.query_row("PRAGMA user_version", [], |row| row.get(0))?;
    if version != 0 && version != VERSION {
        drop(db);
        delete(path);
        return prepare(Connection::open(path)?);
    }
    prepare(db)
}

fn delete(path: &Path) {
    for suffix in ["", "-wal", "-shm"] {
        let mut file = path.as_os_str().to_owned();
        file.push(suffix);
        let _ = std::fs::remove_file(file);
    }
}

fn prepare(db: Connection) -> rusqlite::Result<Connection> {
    db.create_scalar_function(
        "split_unspaced",
        1,
        FunctionFlags::SQLITE_UTF8 | FunctionFlags::SQLITE_DETERMINISTIC,
        |context| Ok(split_unspaced(&context.get::<String>(0)?)),
    )?;
    // Deleted messages must not linger in the file's free space.
    db.execute_batch(&format!(
        "PRAGMA journal_mode = WAL;
         PRAGMA synchronous = NORMAL;
         PRAGMA secure_delete = ON;
         CREATE TABLE IF NOT EXISTS messages (
             id INTEGER PRIMARY KEY,
             event_id TEXT NOT NULL UNIQUE,
             room_id TEXT NOT NULL,
             sender TEXT NOT NULL,
             body TEXT NOT NULL,
             sent_at INTEGER NOT NULL,
             -- When the edit it shows was sent; 0 if never edited.
             edited_at INTEGER NOT NULL DEFAULT 0,
             -- False while only an edit of it was seen.
             is_known INTEGER NOT NULL
         );
         CREATE VIRTUAL TABLE IF NOT EXISTS words USING fts5(
             body, content = 'messages', content_rowid = 'id', prefix = '2 3',
             tokenize = 'unicode61 remove_diacritics 2'
         );
         CREATE TRIGGER IF NOT EXISTS added AFTER INSERT ON messages BEGIN
             INSERT INTO words (rowid, body) VALUES (new.id, split_unspaced(new.body));
         END;
         CREATE TRIGGER IF NOT EXISTS removed AFTER DELETE ON messages BEGIN
             INSERT INTO words (words, rowid, body) VALUES ('delete', old.id, split_unspaced(old.body));
         END;
         CREATE TRIGGER IF NOT EXISTS changed AFTER UPDATE OF body ON messages BEGIN
             INSERT INTO words (words, rowid, body) VALUES ('delete', old.id, split_unspaced(old.body));
             INSERT INTO words (rowid, body) VALUES (new.id, split_unspaced(new.body));
         END;
         -- Edits of deleted messages may still turn up.
         CREATE TABLE IF NOT EXISTS deleted (
             event_id TEXT NOT NULL, room_id TEXT NOT NULL, PRIMARY KEY (event_id, room_id)
         ) WITHOUT ROWID;
         CREATE TABLE IF NOT EXISTS older (
             room_id TEXT PRIMARY KEY, token TEXT, since INTEGER, is_complete INTEGER NOT NULL
         );
         INSERT INTO words (words, rank) VALUES ('secure-delete', 1);
         PRAGMA user_version = {VERSION};"
    ))?;
    Ok(db)
}

fn apply_change(db: &Connection, room_id: &str, change: &Change) -> rusqlite::Result<()> {
    if let Change::Add(e) | Change::Edit(e) = change {
        let is_deleted = db
            .prepare_cached("SELECT 1 FROM deleted WHERE event_id = ?1 AND room_id = ?2")?
            .exists([e.event_id.as_str(), room_id])?;
        if is_deleted {
            return Ok(());
        }
    }
    match change {
        Change::Remove { event_id } => {
            db.prepare_cached("INSERT OR IGNORE INTO deleted (event_id, room_id) VALUES (?1, ?2)")?
                .execute([event_id.as_str(), room_id])?;
            db.prepare_cached("DELETE FROM messages WHERE event_id = ?1 AND room_id = ?2")?
                .execute([event_id.as_str(), room_id])?;
        }
        Change::Add(e) => {
            // An edit seen before the message itself counts only if it's from
            // the same person.
            db.prepare_cached(
                "DELETE FROM messages WHERE event_id = ?1 AND NOT is_known
                 AND (sender != ?2 OR room_id != ?3)",
            )?
            .execute([e.event_id.as_str(), e.sender.as_str(), room_id])?;
            db.prepare_cached(
                "INSERT INTO messages (event_id, room_id, sender, body, sent_at, is_known)
                 VALUES (?1, ?2, ?3, ?4, ?5, 1)
                 ON CONFLICT (event_id) DO UPDATE SET sent_at = excluded.sent_at, is_known = 1
                 WHERE NOT is_known",
            )?
            .execute(params![
                e.event_id,
                room_id,
                e.sender,
                e.body,
                e.timestamp_ms
            ])?;
        }
        Change::Edit(e) => {
            db.prepare_cached(
                "INSERT INTO messages (event_id, room_id, sender, body, sent_at, edited_at, is_known)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?5, 0)
                 ON CONFLICT (event_id) DO UPDATE SET body = excluded.body, edited_at = excluded.edited_at
                 WHERE sender = excluded.sender AND room_id = excluded.room_id
                   AND edited_at < excluded.edited_at",
            )?
            .execute(params![e.event_id, room_id, e.sender, e.body, e.timestamp_ms])?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::serde::Raw;
    use serde_json::json;

    const ROOM: &str = "!a:x.com";

    fn entry(id: &str, sender: &str, body: &str, timestamp_ms: u64) -> Entry {
        Entry {
            event_id: id.into(),
            sender: sender.into(),
            body: body.into(),
            timestamp_ms,
        }
    }

    fn index(changes: &[Change]) -> SearchIndex {
        let index = SearchIndex::open(None);
        index.apply(ROOM, changes).unwrap();
        index
    }

    fn found(index: &SearchIndex, query: &str) -> Vec<String> {
        let found = index.find(query, None, 10, |_| true).unwrap();
        found.into_iter().map(|r| r.event_id).collect()
    }

    fn body(index: &SearchIndex, id: &str) -> Option<String> {
        let db = index.db.lock().unwrap();
        db.query_row(
            "SELECT body FROM messages WHERE event_id = ?1 AND is_known",
            [id],
            |r| r.get(0),
        )
        .optional()
        .unwrap()
    }

    fn message(value: serde_json::Value) -> Option<Change> {
        change(
            Raw::new(&value)
                .unwrap()
                .cast_unchecked::<AnySyncTimelineEvent>()
                .deserialize()
                .unwrap(),
        )
    }

    #[test]
    fn finds_every_word_newest_first() {
        let index = index(&[
            Change::Add(entry("$1", "@a:x", "The Café is open", 1)),
            Change::Add(entry("$2", "@a:x", "open the window", 2)),
        ]);
        assert_eq!(found(&index, "open"), ["$2", "$1"]);
        assert_eq!(found(&index, "OP the"), ["$2", "$1"]);
        assert_eq!(found(&index, "cafe open"), ["$1"]);
        assert_eq!(found(&index, "pen"), [""; 0]);
        // Whatever is typed is text, never query syntax.
        for query in ["", "  ", "\"", "* ^", "a OR", "body:open", "(open", "-"] {
            index.find(query, None, 10, |_| true).unwrap();
        }
        assert_eq!(found(&index, "\"open*"), ["$2", "$1"]);
    }

    #[test]
    fn finds_words_written_without_spaces() {
        let index = index(&[
            Change::Add(entry("$1", "@a:x", "你好世界, see v2今天开会", 1)),
            Change::Add(entry("$2", "@a:x", "カフェで会いましょう", 2)),
        ]);
        for query in ["你好", "世界", "界", "开会", "v2 今天"] {
            assert_eq!(found(&index, query), ["$1"], "{query}");
        }
        assert_eq!(found(&index, "会い"), ["$2"]);
        // In that order.
        assert!(found(&index, "界世").is_empty());
        index
            .apply(ROOM, &[Change::Edit(entry("$1", "@a:x", "再见", 2))])
            .unwrap();
        assert!(found(&index, "世界").is_empty());
    }

    #[test]
    fn limits_by_room_and_count() {
        let index = index(&[Change::Add(entry("$1", "@a:x", "hello", 1))]);
        let other = [
            Change::Add(entry("$2", "@a:x", "hello", 2)),
            Change::Add(entry("$3", "@a:x", "hello", 3)),
        ];
        index.apply("!b:x.com", &other).unwrap();
        let ids = |room, limit, visible: &dyn Fn(&str) -> bool| -> Vec<String> {
            let found = index.find("hello", room, limit, visible).unwrap();
            found.into_iter().map(|r| r.event_id).collect()
        };
        assert_eq!(ids(None, 2, &|_| true), ["$3", "$2"]);
        assert_eq!(ids(Some(ROOM), 2, &|_| true), ["$1"]);
        // Rooms that were left don't use up the limit.
        assert_eq!(ids(None, 1, &|room| room == ROOM), ["$1"]);
    }

    #[test]
    fn follows_edits_in_any_order() {
        let original = || Change::Add(entry("$1", "@a:x", "first", 1));
        let edit = |body: &str, time| Change::Edit(entry("$1", "@a:x", body, time));
        for changes in [
            [original(), edit("second", 2), edit("third", 3)],
            [edit("third", 3), edit("second", 2), original()],
            [edit("third", 3), original(), edit("second", 2)],
        ] {
            let index = index(&changes);
            assert_eq!(body(&index, "$1").as_deref(), Some("third"));
            assert_eq!(found(&index, "third"), ["$1"]);
            assert!(found(&index, "first").is_empty());
            // Seen again, it stays as it is, with its own date.
            index.apply(ROOM, &[original()]).unwrap();
            let result = &index.find("third", None, 1, |_| true).unwrap()[0];
            assert_eq!(result.timestamp_ms, 1);
        }
    }

    #[test]
    fn ignores_edits_by_others_and_of_unknown_messages() {
        let forged = || Change::Edit(entry("$1", "@evil:x", "forged", 2));
        let original = || Change::Add(entry("$1", "@a:x", "real", 1));
        assert!(found(&index(&[forged()]), "forged").is_empty());
        for changes in [[forged(), original()], [original(), forged()]] {
            let index = index(&changes);
            assert_eq!(body(&index, "$1").as_deref(), Some("real"));
            assert!(found(&index, "forged").is_empty());
        }
    }

    #[test]
    fn forgets_removed_messages() {
        let index = index(&[Change::Add(entry("$1", "@a:x", "secret", 1))]);
        let remove = [Change::Remove {
            event_id: "$1".into(),
        }];
        // Not from another room.
        index.apply("!b:x.com", &remove).unwrap();
        assert_eq!(found(&index, "secret"), ["$1"]);
        index.apply(ROOM, &remove).unwrap();
        assert!(found(&index, "secret").is_empty());

        // An edit that turns up later leaves nothing behind.
        let edit = [Change::Edit(entry("$1", "@a:x", "secret", 2))];
        index.apply(ROOM, &edit).unwrap();
        let count = "SELECT count(*) FROM messages";
        let db = index.db.lock().unwrap();
        assert_eq!(db.query_row(count, [], |r| r.get(0)), Ok(0));
    }

    #[test]
    fn reads_messages() {
        let event = |content: serde_json::Value| {
            message(json!({
                "type": "m.room.message", "event_id": "$2", "sender": "@a:x.com",
                "origin_server_ts": 5, "content": content,
            }))
        };
        assert_eq!(
            event(json!({ "msgtype": "m.text", "body": "hi" })),
            Some(Change::Add(entry("$2", "@a:x.com", "hi", 5)))
        );
        // Without the quoted message of a reply.
        assert_eq!(
            event(json!({
                "msgtype": "m.text", "body": "> <@b:x.com> quoted\n\nanswer",
                "m.relates_to": { "m.in_reply_to": { "event_id": "$1" } },
            })),
            Some(Change::Add(entry("$2", "@a:x.com", "answer", 5)))
        );
        assert_eq!(
            event(json!({
                "msgtype": "m.text", "body": "* new", "m.new_content": { "msgtype": "m.text", "body": "new" },
                "m.relates_to": { "rel_type": "m.replace", "event_id": "$1" },
            })),
            Some(Change::Edit(entry("$1", "@a:x.com", "new", 5)))
        );
        // Deleted, whether or not it could ever be read.
        for kind in ["m.room.message", "m.room.encrypted"] {
            let deleted = message(json!({
                "type": kind, "event_id": "$2", "sender": "@a:x.com",
                "origin_server_ts": 5, "content": {},
                "unsigned": { "redacted_because": {
                    "type": "m.room.redaction", "event_id": "$3", "sender": "@a:x.com",
                    "origin_server_ts": 6, "redacts": "$2", "content": { "redacts": "$2" },
                } },
            }));
            assert_eq!(
                deleted,
                Some(Change::Remove {
                    event_id: "$2".into()
                })
            );
        }
    }

    #[test]
    fn survives_a_restart_and_damage_but_not_a_wipe() {
        let dir = std::env::temp_dir().join(format!("parlotte-search-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let open = || SearchIndex::open(dir.to_str());

        let coverage = SearchCoverage {
            since_ms: Some(1),
            ..Default::default()
        };
        let first = open();
        first
            .apply(ROOM, &[Change::Add(entry("$1", "@a:x", "kept", 1))])
            .unwrap();
        first.set_progress(ROOM, Some("t1"), &coverage).unwrap();
        drop(first);
        let second = open();
        assert_eq!(found(&second, "kept"), ["$1"]);
        assert_eq!(second.progress(ROOM).unwrap().1, coverage);
        second.forget_progress(Some(ROOM));
        assert_eq!(second.progress(ROOM).unwrap(), Default::default());

        second.wipe();
        assert!(found(&second, "kept").is_empty());
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0);

        std::fs::write(dir.join(FILE_NAME), "this is not a database, not at all").unwrap();
        assert!(found(&open(), "kept").is_empty());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
