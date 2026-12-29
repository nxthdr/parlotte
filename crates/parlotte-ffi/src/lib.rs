#![recursion_limit = "512"]

uniffi::setup_scaffolding!();

mod devices;

/// Initialize logging with the given level filter (e.g. "debug", "info", "warn").
/// Only the first call has effect; subsequent calls are ignored.
#[uniffi::export]
pub fn init_logging(level: String) {
    use tracing_subscriber::EnvFilter;

    // `RUST_LOG` (e.g. "parlotte_core=debug,matrix_sdk_crypto=debug") wins,
    // so SDK internals can be traced without a rebuild.
    let filter = EnvFilter::try_from_default_env()
        .or_else(|_| EnvFilter::try_new(format!("parlotte_core={level}")))
        .unwrap_or_else(|_| EnvFilter::new("parlotte_core=info"));

    let _ = tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_target(false)
        .try_init();
}

/// An emoji and what it's called.
#[derive(uniffi::Record)]
pub struct EmojiEntry {
    pub emoji: String,
    /// Such as "tada", without the colons; the usual one first.
    pub shortcodes: Vec<String>,
    pub group: EmojiGroup,
}

/// In the order of the Unicode standard.
#[derive(uniffi::Enum)]
pub enum EmojiGroup {
    SmileysAndEmotion,
    PeopleAndBody,
    AnimalsAndNature,
    FoodAndDrink,
    TravelAndPlaces,
    Activities,
    Objects,
    Symbols,
    Flags,
}

impl From<parlotte_core::EmojiGroup> for EmojiGroup {
    fn from(group: parlotte_core::EmojiGroup) -> Self {
        use parlotte_core::EmojiGroup as G;
        match group {
            G::SmileysAndEmotion => Self::SmileysAndEmotion,
            G::PeopleAndBody => Self::PeopleAndBody,
            G::AnimalsAndNature => Self::AnimalsAndNature,
            G::FoodAndDrink => Self::FoodAndDrink,
            G::TravelAndPlaces => Self::TravelAndPlaces,
            G::Activities => Self::Activities,
            G::Objects => Self::Objects,
            G::Symbols => Self::Symbols,
            G::Flags => Self::Flags,
        }
    }
}

/// Every emoji that has a shortcode, in the order of the Unicode standard.
#[uniffi::export]
pub fn all_emoji() -> Vec<EmojiEntry> {
    parlotte_core::all_emoji()
        .into_iter()
        .map(|e| EmojiEntry {
            emoji: e.emoji,
            shortcodes: e.shortcodes,
            group: e.group.into(),
        })
        .collect()
}

/// What Apple's frameworks need to play a message's audio.
#[uniffi::export]
pub fn playable_audio(data: Vec<u8>) -> Result<Vec<u8>, ParlotteError> {
    Ok(parlotte_core::playable_audio(data)?)
}

/// A web page's own summary of itself.
#[derive(uniffi::Record)]
pub struct UrlPreview {
    pub title: String,
    pub description: Option<String>,
    /// mxc:// URI of a picture.
    pub image: Option<String>,
}

/// Custom emoji and stickers that belong together.
#[derive(uniffi::Record)]
pub struct ImagePack {
    pub id: String,
    pub name: String,
    pub images: Vec<PackImage>,
}

#[derive(uniffi::Record)]
pub struct PackImage {
    /// Its name, as in ":name:".
    pub shortcode: String,
    /// Describes what's on it.
    pub body: Option<String>,
    /// mxc:// URI.
    pub url: String,
    /// For use within text.
    pub is_emoticon: bool,
    pub is_sticker: bool,
    /// Its size and type, as the JSON that is sent along with a sticker.
    pub info: Option<String>,
}

impl From<CorePackImage> for PackImage {
    fn from(i: CorePackImage) -> Self {
        Self {
            shortcode: i.shortcode,
            body: i.body,
            url: i.url,
            is_emoticon: i.is_emoticon,
            is_sticker: i.is_sticker,
            info: i.info,
        }
    }
}

impl From<PackImage> for CorePackImage {
    fn from(i: PackImage) -> Self {
        Self {
            shortcode: i.shortcode,
            body: i.body,
            url: i.url,
            is_emoticon: i.is_emoticon,
            is_sticker: i.is_sticker,
            info: i.info,
        }
    }
}

fn core_images(images: Vec<PackImage>) -> Vec<CorePackImage> {
    images.into_iter().map(Into::into).collect()
}

/// A message that matches a search.
#[derive(uniffi::Record)]
pub struct SearchResult {
    pub event_id: String,
    pub room_id: String,
    pub sender: String,
    pub sender_name: Option<String>,
    pub body: String,
    pub timestamp_ms: u64,
}

/// How much of a room's history can be searched.
#[derive(uniffi::Record)]
pub struct SearchCoverage {
    /// Everything since this time; nil if only what happened to be loaded.
    pub since_ms: Option<u64>,
    /// The whole history.
    pub is_complete: bool,
    /// Some messages can't be found because they can't be decrypted (yet).
    pub has_undecrypted: bool,
}

impl From<parlotte_core::SearchCoverage> for SearchCoverage {
    fn from(c: parlotte_core::SearchCoverage) -> Self {
        Self {
            since_ms: c.since_ms,
            is_complete: c.is_complete,
            has_undecrypted: c.has_undecrypted,
        }
    }
}

use parlotte_core::{
    EmojiInfo as CoreEmojiInfo, LoginMethods as CoreLoginMethods,
    MatrixSessionData as CoreMatrixSessionData, MessageBatch as CoreMessageBatch,
    MessageInfo as CoreMessageInfo, OidcSessionData as CoreOidcSessionData,
    PackImage as CorePackImage, ParlotteClient as CoreClient, ParlotteError as CoreError,
    Presence as CorePresence, PublicRoomInfo as CorePublicRoomInfo,
    PublicRoomsPage as CorePublicRoomsPage, ReactionInfo as CoreReactionInfo,
    RecoveryState as CoreRecoveryState, RoomInfo as CoreRoomInfo,
    RoomMemberInfo as CoreRoomMemberInfo, RoomNotificationMode as CoreRoomNotificationMode,
    SessionChangeEvent as CoreSessionChangeEvent, SessionInfo as CoreSessionInfo,
    SsoProvider as CoreSsoProvider, UserProfile as CoreUserProfile,
    UserSearchResult as CoreUserSearchResult,
    VerificationRequestInfo as CoreVerificationRequestInfo,
    VerificationState as CoreVerificationState,
};
use std::fmt;
use std::sync::Arc;

// -- Error type exposed via UniFFI --

#[derive(Debug, uniffi::Error)]
pub enum ParlotteError {
    Auth { message: String },
    Network { message: String },
    Room { message: String },
    Store { message: String },
    Sync { message: String },
    Unknown { message: String },
}

impl fmt::Display for ParlotteError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Auth { message } => write!(f, "authentication failed: {message}"),
            Self::Network { message } => write!(f, "network error: {message}"),
            Self::Room { message } => write!(f, "room error: {message}"),
            Self::Store { message } => write!(f, "store error: {message}"),
            Self::Sync { message } => write!(f, "sync error: {message}"),
            Self::Unknown { message } => write!(f, "unknown error: {message}"),
        }
    }
}

impl From<CoreError> for ParlotteError {
    fn from(err: CoreError) -> Self {
        match err {
            CoreError::Auth { message } => ParlotteError::Auth { message },
            CoreError::Network { message } => ParlotteError::Network { message },
            CoreError::Room { message } => ParlotteError::Room { message },
            CoreError::Store { message } => ParlotteError::Store { message },
            CoreError::Sync { message } => ParlotteError::Sync { message },
            CoreError::Unknown { message } => ParlotteError::Unknown { message },
        }
    }
}

// -- Record types --

#[derive(uniffi::Record)]
pub struct RoomInfo {
    pub id: String,
    pub display_name: String,
    pub is_encrypted: bool,
    pub is_public: bool,
    pub is_direct: bool,
    pub topic: Option<String>,
    pub is_invited: bool,
    pub unread_count: u64,
    /// Timestamp (ms since the Unix epoch) of the room's latest known event.
    /// `None` when no event is known yet. The room list is returned sorted
    /// most-recent-first using this value.
    #[uniffi(default = None)]
    pub last_activity_ts: Option<u64>,
    /// What this room notifies about. `None` for invites.
    #[uniffi(default = None)]
    pub notification_mode: Option<RoomNotificationMode>,
    #[uniffi(default = [])]
    pub pinned_event_ids: Vec<String>,
    /// In a direct message: whether the other person is around.
    #[uniffi(default = None)]
    pub presence: Option<Presence>,
}

impl From<CoreRoomInfo> for RoomInfo {
    fn from(r: CoreRoomInfo) -> Self {
        Self {
            id: r.id,
            display_name: r.display_name,
            is_encrypted: r.is_encrypted,
            is_public: r.is_public,
            is_direct: r.is_direct,
            topic: r.topic,
            is_invited: r.is_invited,
            unread_count: r.unread_count,
            last_activity_ts: r.last_activity_ts,
            notification_mode: r.notification_mode.map(Into::into),
            pinned_event_ids: r.pinned_event_ids,
            presence: r.presence.map(Into::into),
        }
    }
}

/// Whether someone is around; `None` where this is used means offline or
/// unknown.
#[derive(uniffi::Enum)]
pub enum Presence {
    Online,
    /// Connected, but not at their device.
    Away,
}

impl From<CorePresence> for Presence {
    fn from(p: CorePresence) -> Self {
        match p {
            CorePresence::Online => Self::Online,
            CorePresence::Away => Self::Away,
        }
    }
}

impl From<Presence> for CorePresence {
    fn from(p: Presence) -> Self {
        match p {
            Presence::Online => Self::Online,
            Presence::Away => Self::Away,
        }
    }
}

/// What a room notifies about.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum RoomNotificationMode {
    AllMessages,
    MentionsOnly,
    Muted,
}

impl From<CoreRoomNotificationMode> for RoomNotificationMode {
    fn from(m: CoreRoomNotificationMode) -> Self {
        match m {
            CoreRoomNotificationMode::AllMessages => Self::AllMessages,
            CoreRoomNotificationMode::MentionsOnly => Self::MentionsOnly,
            CoreRoomNotificationMode::Muted => Self::Muted,
        }
    }
}

impl From<RoomNotificationMode> for CoreRoomNotificationMode {
    fn from(m: RoomNotificationMode) -> Self {
        match m {
            RoomNotificationMode::AllMessages => Self::AllMessages,
            RoomNotificationMode::MentionsOnly => Self::MentionsOnly,
            RoomNotificationMode::Muted => Self::Muted,
        }
    }
}

#[derive(uniffi::Record)]
pub struct ReactionInfo {
    pub event_id: String,
    pub key: String,
    pub sender: String,
}

impl From<CoreReactionInfo> for ReactionInfo {
    fn from(r: CoreReactionInfo) -> Self {
        Self {
            event_id: r.event_id,
            key: r.key,
            sender: r.sender,
        }
    }
}

/// Up to where someone has read.
#[derive(uniffi::Record)]
pub struct ReadReceipt {
    pub user_id: String,
    pub timestamp_ms: Option<u64>,
}

#[derive(uniffi::Record)]
pub struct MessageInfo {
    pub item_id: String,
    pub send_state: String,
    pub event_id: String,
    pub sender: String,
    pub body: String,
    pub formatted_body: Option<String>,
    pub message_type: String,
    pub timestamp_ms: u64,
    pub is_edited: bool,
    pub replied_to_event_id: Option<String>,
    pub media_source: Option<String>,
    pub media_mime_type: Option<String>,
    pub media_width: Option<u32>,
    pub media_height: Option<u32>,
    pub media_size: Option<u64>,
    pub reactions: Vec<ReactionInfo>,
    /// The people for whom this is the latest message they've read.
    #[uniffi(default = [])]
    pub read_by: Vec<ReadReceipt>,
    /// The replies to this message in a thread of its own.
    #[uniffi(default = None)]
    pub thread: Option<ThreadInfo>,
    /// For "audio" and "voice" messages.
    #[uniffi(default = None)]
    pub audio: Option<AudioInfo>,
}

/// What a message says about the sound it carries.
#[derive(uniffi::Record)]
pub struct AudioInfo {
    pub duration_ms: Option<u64>,
    /// Levels from 0 to 1 to draw; empty if it has none.
    pub waveform: Vec<f32>,
}

/// What a message shows of the thread it started.
#[derive(uniffi::Record)]
pub struct ThreadInfo {
    pub reply_count: u32,
    /// Who wrote the latest reply, and what; if it's known.
    pub latest_sender: Option<String>,
    pub latest_body: Option<String>,
}

impl From<CoreMessageInfo> for MessageInfo {
    fn from(m: CoreMessageInfo) -> Self {
        Self {
            item_id: m.item_id,
            send_state: m.send_state,
            event_id: m.event_id,
            sender: m.sender,
            body: m.body,
            formatted_body: m.formatted_body,
            message_type: m.message_type,
            timestamp_ms: m.timestamp_ms,
            is_edited: m.is_edited,
            replied_to_event_id: m.replied_to_event_id,
            media_source: m.media_source,
            media_mime_type: m.media_mime_type,
            media_width: m.media_width,
            media_height: m.media_height,
            media_size: m.media_size,
            reactions: m.reactions.into_iter().map(Into::into).collect(),
            read_by: m
                .read_by
                .into_iter()
                .map(|r| ReadReceipt {
                    user_id: r.user_id,
                    timestamp_ms: r.timestamp_ms,
                })
                .collect(),
            thread: m.thread.map(|t| ThreadInfo {
                reply_count: t.reply_count,
                latest_sender: t.latest_sender,
                latest_body: t.latest_body,
            }),
            audio: m.audio.map(|a| AudioInfo {
                duration_ms: a.duration_ms,
                waveform: a.waveform,
            }),
        }
    }
}

#[derive(uniffi::Record)]
pub struct EventAtTime {
    pub event_id: String,
    pub timestamp_ms: u64,
}

#[derive(uniffi::Record)]
pub struct MessageBatch {
    pub messages: Vec<MessageInfo>,
    pub end_token: Option<String>,
}

impl From<CoreMessageBatch> for MessageBatch {
    fn from(b: CoreMessageBatch) -> Self {
        Self {
            messages: b.messages.into_iter().map(Into::into).collect(),
            end_token: b.end_token,
        }
    }
}

#[derive(uniffi::Record)]
pub struct SessionInfo {
    pub user_id: String,
    pub device_id: String,
}

impl From<CoreSessionInfo> for SessionInfo {
    fn from(s: CoreSessionInfo) -> Self {
        Self {
            user_id: s.user_id,
            device_id: s.device_id,
        }
    }
}

#[derive(uniffi::Record)]
pub struct MatrixSessionData {
    pub user_id: String,
    pub device_id: String,
    pub access_token: String,
}

impl From<CoreMatrixSessionData> for MatrixSessionData {
    fn from(s: CoreMatrixSessionData) -> Self {
        Self {
            user_id: s.user_id,
            device_id: s.device_id,
            access_token: s.access_token,
        }
    }
}

impl From<MatrixSessionData> for CoreMatrixSessionData {
    fn from(s: MatrixSessionData) -> Self {
        Self {
            user_id: s.user_id,
            device_id: s.device_id,
            access_token: s.access_token,
        }
    }
}

#[derive(uniffi::Record)]
pub struct OidcSessionData {
    pub user_id: String,
    pub device_id: String,
    pub access_token: String,
    pub refresh_token: Option<String>,
    pub client_id: String,
}

impl From<CoreOidcSessionData> for OidcSessionData {
    fn from(s: CoreOidcSessionData) -> Self {
        Self {
            user_id: s.user_id,
            device_id: s.device_id,
            access_token: s.access_token,
            refresh_token: s.refresh_token,
            client_id: s.client_id,
        }
    }
}

impl From<OidcSessionData> for CoreOidcSessionData {
    fn from(s: OidcSessionData) -> Self {
        Self {
            user_id: s.user_id,
            device_id: s.device_id,
            access_token: s.access_token,
            refresh_token: s.refresh_token,
            client_id: s.client_id,
        }
    }
}

#[derive(uniffi::Record)]
pub struct PublicRoomInfo {
    pub id: String,
    pub name: Option<String>,
    pub topic: Option<String>,
    pub member_count: u64,
    pub alias: Option<String>,
}

impl From<CorePublicRoomInfo> for PublicRoomInfo {
    fn from(r: CorePublicRoomInfo) -> Self {
        Self {
            id: r.id,
            name: r.name,
            topic: r.topic,
            member_count: r.member_count,
            alias: r.alias,
        }
    }
}

#[derive(uniffi::Record)]
pub struct PublicRoomsPage {
    pub rooms: Vec<PublicRoomInfo>,
    pub next_batch: Option<String>,
}

impl From<CorePublicRoomsPage> for PublicRoomsPage {
    fn from(p: CorePublicRoomsPage) -> Self {
        Self {
            rooms: p.rooms.into_iter().map(Into::into).collect(),
            next_batch: p.next_batch,
        }
    }
}

#[derive(uniffi::Record)]
pub struct RoomMemberInfo {
    pub user_id: String,
    pub display_name: Option<String>,
    pub avatar_url: Option<String>,
    pub power_level: i64,
    pub role: String,
    #[uniffi(default = None)]
    pub presence: Option<Presence>,
}

impl From<CoreRoomMemberInfo> for RoomMemberInfo {
    fn from(m: CoreRoomMemberInfo) -> Self {
        Self {
            user_id: m.user_id,
            display_name: m.display_name,
            avatar_url: m.avatar_url,
            power_level: m.power_level,
            role: m.role,
            presence: m.presence.map(Into::into),
        }
    }
}

#[derive(uniffi::Record)]
pub struct UserSearchResult {
    pub user_id: String,
    pub display_name: Option<String>,
    pub avatar_url: Option<String>,
}

impl From<CoreUserSearchResult> for UserSearchResult {
    fn from(u: CoreUserSearchResult) -> Self {
        Self {
            user_id: u.user_id,
            display_name: u.display_name,
            avatar_url: u.avatar_url,
        }
    }
}

#[derive(uniffi::Record)]
pub struct SsoProvider {
    pub id: String,
    pub name: String,
}

impl From<CoreSsoProvider> for SsoProvider {
    fn from(p: CoreSsoProvider) -> Self {
        Self {
            id: p.id,
            name: p.name,
        }
    }
}

#[derive(uniffi::Record)]
pub struct LoginMethods {
    pub supports_password: bool,
    pub supports_sso: bool,
    pub sso_providers: Vec<SsoProvider>,
    pub supports_oidc: bool,
}

impl From<CoreLoginMethods> for LoginMethods {
    fn from(m: CoreLoginMethods) -> Self {
        Self {
            supports_password: m.supports_password,
            supports_sso: m.supports_sso,
            sso_providers: m.sso_providers.into_iter().map(Into::into).collect(),
            supports_oidc: m.supports_oidc,
        }
    }
}

#[derive(uniffi::Record)]
pub struct UserProfile {
    pub display_name: Option<String>,
    pub avatar_url: Option<String>,
}

impl From<CoreUserProfile> for UserProfile {
    fn from(p: CoreUserProfile) -> Self {
        Self {
            display_name: p.display_name,
            avatar_url: p.avatar_url,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum RecoveryState {
    Unknown,
    Enabled,
    Disabled,
    Incomplete,
}

impl From<CoreRecoveryState> for RecoveryState {
    fn from(s: CoreRecoveryState) -> Self {
        match s {
            CoreRecoveryState::Unknown => RecoveryState::Unknown,
            CoreRecoveryState::Enabled => RecoveryState::Enabled,
            CoreRecoveryState::Disabled => RecoveryState::Disabled,
            CoreRecoveryState::Incomplete => RecoveryState::Incomplete,
        }
    }
}

// -- Verification types --

#[derive(Debug, Clone, uniffi::Record)]
pub struct VerificationRequestInfo {
    pub flow_id: String,
    pub other_user_id: String,
    pub is_self_verification: bool,
    pub we_started: bool,
}

impl From<CoreVerificationRequestInfo> for VerificationRequestInfo {
    fn from(i: CoreVerificationRequestInfo) -> Self {
        Self {
            flow_id: i.flow_id,
            other_user_id: i.other_user_id,
            is_self_verification: i.is_self_verification,
            we_started: i.we_started,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct VerificationEmoji {
    pub symbol: String,
    pub description: String,
}

impl From<CoreEmojiInfo> for VerificationEmoji {
    fn from(e: CoreEmojiInfo) -> Self {
        Self {
            symbol: e.symbol,
            description: e.description,
        }
    }
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum VerificationState {
    Pending,
    Ready,
    SasStarted,
    SasReadyToCompare { emojis: Vec<VerificationEmoji> },
    SasConfirmed,
    Done,
    Cancelled { reason: String },
}

impl From<CoreVerificationState> for VerificationState {
    fn from(s: CoreVerificationState) -> Self {
        match s {
            CoreVerificationState::Pending => VerificationState::Pending,
            CoreVerificationState::Ready => VerificationState::Ready,
            CoreVerificationState::SasStarted => VerificationState::SasStarted,
            CoreVerificationState::SasReadyToCompare { emojis } => {
                VerificationState::SasReadyToCompare {
                    emojis: emojis.into_iter().map(Into::into).collect(),
                }
            }
            CoreVerificationState::SasConfirmed => VerificationState::SasConfirmed,
            CoreVerificationState::Done => VerificationState::Done,
            CoreVerificationState::Cancelled { reason } => VerificationState::Cancelled { reason },
        }
    }
}

// -- Callback interfaces --

/// Callback for incoming verification requests from another device.
#[uniffi::export(callback_interface)]
pub trait ParlotteVerificationListener: Send + Sync {
    fn on_verification_request(&self, info: VerificationRequestInfo);
}

struct VerificationListenerBridge {
    inner: Box<dyn ParlotteVerificationListener>,
}

impl parlotte_core::VerificationListener for VerificationListenerBridge {
    fn on_verification_request(&self, info: CoreVerificationRequestInfo) {
        self.inner.on_verification_request(info.into());
    }
}

/// Callback for persistent sync updates.
/// Called after each successful sync response.
#[uniffi::export(callback_interface)]
pub trait ParlotteSyncListener: Send + Sync {
    fn on_sync_update(&self);
    fn on_typing_update(&self, room_id: String, user_ids: Vec<String>);
    /// Called when messages of a room that couldn't be read before were
    /// decrypted, and can now be found by a search.
    fn on_messages_decrypted(&self, room_id: String);
    /// Called when the sync loop has stopped. `error` is `None` for a clean
    /// stop and `Some(message)` if it gave up after repeated failures.
    fn on_sync_stopped(&self, error: Option<String>);
}

/// Bridge from the FFI callback to the core SyncListener trait.
struct SyncListenerBridge {
    inner: Box<dyn ParlotteSyncListener>,
}

impl parlotte_core::SyncListener for SyncListenerBridge {
    fn on_sync_update(&self) {
        self.inner.on_sync_update();
    }

    fn on_typing_update(&self, room_id: String, user_ids: Vec<String>) {
        self.inner.on_typing_update(room_id, user_ids);
    }

    fn on_messages_decrypted(&self, room_id: String) {
        self.inner.on_messages_decrypted(room_id);
    }

    fn on_sync_stopped(&self, error: Option<String>) {
        self.inner.on_sync_stopped(error);
    }
}

/// Callback for room timeline updates. `on_timeline_update` is invoked with a
/// complete, ordered (oldest-first) snapshot of the active room's messages on
/// every change.
#[uniffi::export(callback_interface)]
pub trait ParlotteTimelineListener: Send + Sync {
    fn on_timeline_update(&self, messages: Vec<MessageInfo>);
}

/// Bridge from the FFI callback to the core TimelineListener trait.
struct TimelineListenerBridge {
    inner: Box<dyn ParlotteTimelineListener>,
}

impl parlotte_core::TimelineListener for TimelineListenerBridge {
    fn on_timeline_update(&self, messages: Vec<CoreMessageInfo>) {
        self.inner
            .on_timeline_update(messages.into_iter().map(Into::into).collect());
    }
}

/// A session-level event emitted by the matrix-sdk. See
/// [`ParlotteSessionChangeListener`].
#[derive(uniffi::Enum)]
pub enum SessionChangeEvent {
    /// OIDC tokens were rotated. Persist `session` immediately.
    TokensRefreshed { session: OidcSessionData },
    /// The server returned `M_UNKNOWN_TOKEN`. User must sign in again.
    UnknownToken { soft_logout: bool },
}

impl From<CoreSessionChangeEvent> for SessionChangeEvent {
    fn from(e: CoreSessionChangeEvent) -> Self {
        match e {
            CoreSessionChangeEvent::TokensRefreshed { session } => {
                SessionChangeEvent::TokensRefreshed {
                    session: session.into(),
                }
            }
            CoreSessionChangeEvent::UnknownToken { soft_logout } => {
                SessionChangeEvent::UnknownToken { soft_logout }
            }
        }
    }
}

/// Callback fired whenever OIDC tokens refresh or the server invalidates
/// our token. Register once after login/restore so rotated refresh tokens
/// can be persisted.
#[uniffi::export(callback_interface)]
pub trait ParlotteSessionChangeListener: Send + Sync {
    fn on_session_change(&self, event: SessionChangeEvent);
}

struct SessionChangeListenerBridge {
    inner: Box<dyn ParlotteSessionChangeListener>,
}

impl parlotte_core::SessionChangeListener for SessionChangeListenerBridge {
    fn on_session_change(&self, event: CoreSessionChangeEvent) {
        self.inner.on_session_change(event.into());
    }
}

// -- Main client object --

#[derive(uniffi::Object)]
pub struct ParlotteClientFFI {
    pub(crate) inner: CoreClient,
}

#[uniffi::export]
impl ParlotteClientFFI {
    #[uniffi::constructor]
    pub fn new(homeserver_url: String, store_path: Option<String>) -> Result<Self, ParlotteError> {
        let client = CoreClient::new(&homeserver_url, store_path.as_deref())?;
        Ok(Self { inner: client })
    }

    pub fn login(&self, username: String, password: String) -> Result<SessionInfo, ParlotteError> {
        Ok(self.inner.login(&username, &password)?.into())
    }

    pub fn session(&self) -> Option<MatrixSessionData> {
        self.inner.session().map(Into::into)
    }

    pub fn restore_session(&self, session_data: MatrixSessionData) -> Result<(), ParlotteError> {
        Ok(self.inner.restore_session(session_data.into())?)
    }

    pub fn logout(&self) -> Result<(), ParlotteError> {
        Ok(self.inner.logout()?)
    }

    pub fn rooms(&self) -> Result<Vec<RoomInfo>, ParlotteError> {
        Ok(self.inner.rooms()?.into_iter().map(Into::into).collect())
    }

    pub fn send_message(&self, room_id: String, body: String) -> Result<String, ParlotteError> {
        Ok(self.inner.send_message(&room_id, &body)?)
    }

    pub fn send_reply(
        &self,
        room_id: String,
        event_id: String,
        body: String,
    ) -> Result<String, ParlotteError> {
        Ok(self.inner.send_reply(&room_id, &event_id, &body)?)
    }

    pub fn messages(
        &self,
        room_id: String,
        limit: u64,
        from: Option<String>,
    ) -> Result<MessageBatch, ParlotteError> {
        Ok(self
            .inner
            .messages(&room_id, limit, from.as_deref())?
            .into())
    }

    pub fn sync_once(&self) -> Result<(), ParlotteError> {
        Ok(self.inner.sync_once()?)
    }

    pub fn create_room(&self, name: String, is_public: bool) -> Result<String, ParlotteError> {
        Ok(self.inner.create_room(&name, is_public)?)
    }

    pub fn create_dm(&self, user_id: String) -> Result<String, ParlotteError> {
        Ok(self.inner.create_dm(&user_id)?)
    }

    pub fn search_users(
        &self,
        term: String,
        limit: u64,
    ) -> Result<Vec<UserSearchResult>, ParlotteError> {
        Ok(self
            .inner
            .search_users(&term, limit)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    pub fn public_rooms(
        &self,
        search: String,
        since: Option<String>,
        limit: u32,
    ) -> Result<PublicRoomsPage, ParlotteError> {
        Ok(self
            .inner
            .public_rooms(&search, since.as_deref(), limit)?
            .into())
    }

    pub fn invite_user(&self, room_id: String, user_id: String) -> Result<(), ParlotteError> {
        Ok(self.inner.invite_user(&room_id, &user_id)?)
    }

    /// Search the messages this device knows, newest first; in all rooms if
    /// `room_id` is nil.
    pub fn search_messages(
        &self,
        query: String,
        room_id: Option<String>,
        limit: u32,
    ) -> Result<Vec<SearchResult>, ParlotteError> {
        let found = self
            .inner
            .search_messages(&query, room_id.as_deref(), limit as usize)?;
        Ok(found
            .into_iter()
            .map(|r| SearchResult {
                event_id: r.event_id,
                room_id: r.room_id,
                sender: r.sender,
                sender_name: r.sender_name,
                body: r.body,
                timestamp_ms: r.timestamp_ms,
            })
            .collect())
    }

    /// How much of a room's history `search_messages` covers.
    pub fn search_coverage(&self, room_id: String) -> Result<SearchCoverage, ParlotteError> {
        Ok(self.inner.search_coverage(&room_id)?.into())
    }

    /// Extend `search_messages` to the next page of a room's history.
    pub fn search_older_messages(&self, room_id: String) -> Result<SearchCoverage, ParlotteError> {
        Ok(self.inner.search_older_messages(&room_id)?.into())
    }

    /// Join a room by its ID or alias. Returns its ID.
    pub fn join_room(&self, room: String) -> Result<String, ParlotteError> {
        Ok(self.inner.join_room(&room)?)
    }

    pub fn leave_room(&self, room_id: String) -> Result<(), ParlotteError> {
        Ok(self.inner.leave_room(&room_id)?)
    }

    pub fn set_user_power_level(
        &self,
        room_id: String,
        user_id: String,
        level: i64,
    ) -> Result<(), ParlotteError> {
        Ok(self.inner.set_user_power_level(&room_id, &user_id, level)?)
    }

    pub fn kick_user(
        &self,
        room_id: String,
        user_id: String,
        reason: Option<String>,
    ) -> Result<(), ParlotteError> {
        Ok(self.inner.kick_user(&room_id, &user_id, reason)?)
    }

    pub fn ban_user(
        &self,
        room_id: String,
        user_id: String,
        reason: Option<String>,
    ) -> Result<(), ParlotteError> {
        Ok(self.inner.ban_user(&room_id, &user_id, reason)?)
    }

    pub fn unban_user(
        &self,
        room_id: String,
        user_id: String,
        reason: Option<String>,
    ) -> Result<(), ParlotteError> {
        Ok(self.inner.unban_user(&room_id, &user_id, reason)?)
    }

    pub fn room_members(&self, room_id: String) -> Result<Vec<RoomMemberInfo>, ParlotteError> {
        Ok(self
            .inner
            .room_members(&room_id)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    pub fn send_read_receipt(
        &self,
        room_id: String,
        event_id: String,
    ) -> Result<(), ParlotteError> {
        Ok(self.inner.send_read_receipt(&room_id, &event_id)?)
    }

    /// Tell others whether the user is around, with every sync that follows, and
    /// also right away if `now`. `None` shows them as offline.
    pub fn set_presence(&self, presence: Option<Presence>, now: bool) -> Result<(), ParlotteError> {
        Ok(self.inner.set_presence(presence.map(Into::into), now)?)
    }

    pub fn send_typing_notice(
        &self,
        room_id: String,
        is_typing: bool,
    ) -> Result<(), ParlotteError> {
        Ok(self.inner.send_typing_notice(&room_id, is_typing)?)
    }

    /// `recording`: Opus in a CAF file.
    pub fn send_voice_message(
        &self,
        room_id: String,
        thread: Option<String>,
        in_reply_to: Option<String>,
        recording: Vec<u8>,
        duration_ms: u64,
        waveform: Vec<f32>,
    ) -> Result<String, ParlotteError> {
        Ok(self.inner.send_voice_message(
            &room_id,
            thread.as_deref(),
            in_reply_to.as_deref(),
            &recording,
            duration_ms,
            &waveform,
        )?)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn send_attachment(
        &self,
        room_id: String,
        thread: Option<String>,
        filename: String,
        mime_type: String,
        data: Vec<u8>,
        width: Option<u32>,
        height: Option<u32>,
    ) -> Result<String, ParlotteError> {
        Ok(self.inner.send_attachment(
            &room_id,
            thread.as_deref(),
            &filename,
            &mime_type,
            data,
            width,
            height,
        )?)
    }

    pub fn download_media(&self, mxc_uri: String) -> Result<Vec<u8>, ParlotteError> {
        Ok(self.inner.download_media(&mxc_uri)?)
    }

    pub fn download_thumbnail(
        &self,
        mxc_uri: String,
        pixels: u32,
    ) -> Result<Vec<u8>, ParlotteError> {
        Ok(self.inner.download_thumbnail(&mxc_uri, pixels)?)
    }

    /// Ask the homeserver about a link in a room; nil if there is nothing to
    /// show. Refused in encrypted rooms.
    pub fn url_preview(
        &self,
        room_id: String,
        url: String,
    ) -> Result<Option<UrlPreview>, ParlotteError> {
        let preview = self.inner.url_preview(&room_id, &url)?;
        Ok(preview.map(|p| UrlPreview {
            title: p.title,
            description: p.description,
            image: p.image,
        }))
    }

    pub fn edit_message(
        &self,
        room_id: String,
        event_id: String,
        new_body: String,
        images: Vec<PackImage>,
    ) -> Result<(), ParlotteError> {
        Ok(self
            .inner
            .edit_message(&room_id, &event_id, &new_body, &core_images(images))?)
    }

    pub fn redact_message(&self, room_id: String, event_id: String) -> Result<(), ParlotteError> {
        Ok(self.inner.redact_message(&room_id, &event_id)?)
    }

    pub fn report_content(
        &self,
        room_id: String,
        event_id: String,
        reason: Option<String>,
    ) -> Result<(), ParlotteError> {
        Ok(self.inner.report_content(&room_id, &event_id, reason)?)
    }

    pub fn send_reaction(
        &self,
        room_id: String,
        event_id: String,
        key: String,
    ) -> Result<String, ParlotteError> {
        Ok(self.inner.send_reaction(&room_id, &event_id, &key)?)
    }

    pub fn redact_reaction(
        &self,
        room_id: String,
        reaction_event_id: String,
    ) -> Result<(), ParlotteError> {
        Ok(self.inner.redact_reaction(&room_id, &reaction_event_id)?)
    }

    pub fn login_methods(&self) -> Result<LoginMethods, ParlotteError> {
        Ok(self.inner.login_methods()?.into())
    }

    pub fn sso_login_url(
        &self,
        redirect_url: String,
        idp_id: Option<String>,
    ) -> Result<String, ParlotteError> {
        Ok(self.inner.sso_login_url(&redirect_url, idp_id.as_deref())?)
    }

    pub fn login_sso_callback(&self, callback_url: String) -> Result<SessionInfo, ParlotteError> {
        Ok(self.inner.login_sso_callback(&callback_url)?.into())
    }

    pub fn oidc_login_url(&self, redirect_uri: String) -> Result<String, ParlotteError> {
        Ok(self.inner.oidc_login_url(&redirect_uri)?)
    }

    pub fn oidc_finish_login(&self, callback_url: String) -> Result<SessionInfo, ParlotteError> {
        Ok(self.inner.oidc_finish_login(&callback_url)?.into())
    }

    pub fn oidc_session(&self) -> Option<OidcSessionData> {
        self.inner.oidc_session().map(Into::into)
    }

    pub fn oidc_restore_session(&self, session_data: OidcSessionData) -> Result<(), ParlotteError> {
        Ok(self.inner.oidc_restore_session(session_data.into())?)
    }

    pub fn set_session_change_listener(&self, listener: Box<dyn ParlotteSessionChangeListener>) {
        self.inner
            .set_session_change_listener(Arc::new(SessionChangeListenerBridge { inner: listener }));
    }

    pub fn get_profile(&self) -> Result<UserProfile, ParlotteError> {
        Ok(self.inner.get_profile()?.into())
    }

    pub fn set_display_name(&self, name: String) -> Result<(), ParlotteError> {
        Ok(self.inner.set_display_name(&name)?)
    }

    pub fn set_avatar(&self, mime_type: String, data: Vec<u8>) -> Result<String, ParlotteError> {
        Ok(self.inner.set_avatar(&mime_type, data)?)
    }

    pub fn remove_avatar(&self) -> Result<(), ParlotteError> {
        Ok(self.inner.remove_avatar()?)
    }

    pub fn ignore_user(&self, user_id: String) -> Result<(), ParlotteError> {
        Ok(self.inner.ignore_user(&user_id)?)
    }

    pub fn unignore_user(&self, user_id: String) -> Result<(), ParlotteError> {
        Ok(self.inner.unignore_user(&user_id)?)
    }

    pub fn ignored_users(&self) -> Result<Vec<String>, ParlotteError> {
        Ok(self.inner.ignored_users()?)
    }

    pub fn set_room_name(&self, room_id: String, name: String) -> Result<(), ParlotteError> {
        Ok(self.inner.set_room_name(&room_id, &name)?)
    }

    pub fn set_room_topic(&self, room_id: String, topic: String) -> Result<(), ParlotteError> {
        Ok(self.inner.set_room_topic(&room_id, &topic)?)
    }

    pub fn set_room_notification_mode(
        &self,
        room_id: String,
        mode: RoomNotificationMode,
    ) -> Result<(), ParlotteError> {
        Ok(self
            .inner
            .set_room_notification_mode(&room_id, mode.into())?)
    }

    pub fn start_sync(&self, listener: Box<dyn ParlotteSyncListener>) -> Result<(), ParlotteError> {
        let bridge = Arc::new(SyncListenerBridge { inner: listener });
        Ok(self.inner.start_sync(bridge)?)
    }

    pub fn stop_sync(&self) {
        self.inner.stop_sync();
    }

    pub fn is_syncing(&self) -> bool {
        self.inner.is_syncing()
    }

    // -- Timeline (active room) --

    pub fn start_timeline(
        &self,
        room_id: String,
        listener: Box<dyn ParlotteTimelineListener>,
    ) -> Result<(), ParlotteError> {
        let bridge = Arc::new(TimelineListenerBridge { inner: listener });
        Ok(self.inner.start_timeline(&room_id, bridge)?)
    }

    pub fn stop_timeline(&self) {
        self.inner.stop_timeline();
    }

    pub fn is_timeline_active(&self, room_id: String) -> bool {
        self.inner.is_timeline_active(&room_id)
    }

    pub fn paginate_timeline_back(
        &self,
        room_id: String,
        num_events: u16,
    ) -> Result<bool, ParlotteError> {
        Ok(self.inner.paginate_timeline_back(&room_id, num_events)?)
    }

    pub fn start_timeline_at(
        &self,
        room_id: String,
        event_id: String,
        listener: Box<dyn ParlotteTimelineListener>,
    ) -> Result<Option<String>, ParlotteError> {
        let bridge = Arc::new(TimelineListenerBridge { inner: listener });
        Ok(self.inner.start_timeline_at(&room_id, &event_id, bridge)?)
    }

    pub fn start_thread(
        &self,
        room_id: String,
        root_event_id: String,
        listener: Box<dyn ParlotteTimelineListener>,
    ) -> Result<(), ParlotteError> {
        let bridge = Arc::new(TimelineListenerBridge { inner: listener });
        Ok(self.inner.start_thread(&room_id, &root_event_id, bridge)?)
    }

    pub fn stop_thread(&self) {
        self.inner.stop_thread();
    }

    pub fn paginate_thread_back(
        &self,
        room_id: String,
        root_event_id: String,
        num_events: u16,
    ) -> Result<bool, ParlotteError> {
        Ok(self
            .inner
            .paginate_thread_back(&room_id, &root_event_id, num_events)?)
    }

    pub fn latest_message_id(&self, room_id: String) -> Result<Option<String>, ParlotteError> {
        Ok(self.inner.latest_message_id(&room_id)?)
    }

    pub fn paginate_timeline_forward(
        &self,
        room_id: String,
        num_events: u16,
    ) -> Result<bool, ParlotteError> {
        Ok(self.inner.paginate_timeline_forward(&room_id, num_events)?)
    }

    pub fn start_pinned_timeline(
        &self,
        room_id: String,
        listener: Box<dyn ParlotteTimelineListener>,
    ) -> Result<(), ParlotteError> {
        let bridge = Arc::new(TimelineListenerBridge { inner: listener });
        Ok(self.inner.start_pinned_timeline(&room_id, bridge)?)
    }

    pub fn set_message_pinned(
        &self,
        room_id: String,
        event_id: String,
        pinned: bool,
    ) -> Result<(), ParlotteError> {
        Ok(self.inner.set_message_pinned(&room_id, &event_id, pinned)?)
    }

    pub fn can_pin_messages(&self, room_id: String) -> Result<bool, ParlotteError> {
        Ok(self.inner.can_pin_messages(&room_id)?)
    }

    pub fn event_at_time(
        &self,
        room_id: String,
        timestamp_ms: u64,
    ) -> Result<Option<EventAtTime>, ParlotteError> {
        let found = self.inner.event_at_time(&room_id, timestamp_ms)?;
        Ok(found.map(|e| EventAtTime {
            event_id: e.event_id,
            timestamp_ms: e.timestamp_ms,
        }))
    }

    pub fn timeline_send_message(
        &self,
        room_id: String,
        thread: Option<String>,
        body: String,
        is_emote: bool,
        mentions: Vec<String>,
        images: Vec<PackImage>,
    ) -> Result<(), ParlotteError> {
        Ok(self.inner.timeline_send_message(
            &room_id,
            thread.as_deref(),
            &body,
            is_emote,
            &mentions,
            &core_images(images),
        )?)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn timeline_send_reply(
        &self,
        room_id: String,
        thread: Option<String>,
        in_reply_to: String,
        body: String,
        is_emote: bool,
        mentions: Vec<String>,
        images: Vec<PackImage>,
    ) -> Result<(), ParlotteError> {
        Ok(self.inner.timeline_send_reply(
            &room_id,
            thread.as_deref(),
            &in_reply_to,
            &body,
            is_emote,
            &mentions,
            &core_images(images),
        )?)
    }

    pub fn timeline_send_sticker(
        &self,
        room_id: String,
        thread: Option<String>,
        in_reply_to: Option<String>,
        image: PackImage,
    ) -> Result<(), ParlotteError> {
        Ok(self.inner.timeline_send_sticker(
            &room_id,
            thread.as_deref(),
            in_reply_to.as_deref(),
            &image.into(),
        )?)
    }

    pub fn image_packs(&self, room_id: String) -> Result<Vec<ImagePack>, ParlotteError> {
        let packs = self.inner.image_packs(&room_id)?.into_iter();
        Ok(packs
            .map(|pack| ImagePack {
                id: pack.id,
                name: pack.name,
                images: pack.images.into_iter().map(Into::into).collect(),
            })
            .collect())
    }

    pub fn timeline_toggle_reaction(
        &self,
        room_id: String,
        thread: Option<String>,
        target_event_id: String,
        key: String,
    ) -> Result<(), ParlotteError> {
        Ok(self.inner.timeline_toggle_reaction(
            &room_id,
            thread.as_deref(),
            &target_event_id,
            &key,
        )?)
    }

    pub fn recovery_state(&self) -> RecoveryState {
        self.inner.recovery_state().into()
    }

    pub fn enable_recovery(&self, passphrase: Option<String>) -> Result<String, ParlotteError> {
        Ok(self.inner.enable_recovery(passphrase.as_deref())?)
    }

    pub fn disable_recovery(&self) -> Result<(), ParlotteError> {
        Ok(self.inner.disable_recovery()?)
    }

    pub fn recover(&self, recovery_key: String) -> Result<(), ParlotteError> {
        Ok(self.inner.recover(&recovery_key)?)
    }

    pub fn reset_recovery_key(&self) -> Result<String, ParlotteError> {
        Ok(self.inner.reset_recovery_key()?)
    }

    pub fn download_room_keys(&self, room_id: String) -> Result<(), ParlotteError> {
        Ok(self.inner.download_room_keys(&room_id)?)
    }

    pub fn begin_reset_identity(&self) -> Result<Option<String>, ParlotteError> {
        Ok(self.inner.begin_reset_identity()?)
    }

    pub fn finish_reset_identity(&self) -> Result<String, ParlotteError> {
        Ok(self.inner.finish_reset_identity()?)
    }

    pub fn cancel_reset_identity(&self) {
        self.inner.cancel_reset_identity();
    }

    pub fn is_last_device(&self) -> Result<Option<bool>, ParlotteError> {
        Ok(self.inner.is_last_device()?)
    }

    // -- Verification --

    pub fn set_verification_listener(&self, listener: Box<dyn ParlotteVerificationListener>) {
        self.inner
            .set_verification_listener(Arc::new(VerificationListenerBridge { inner: listener }));
    }

    pub fn request_self_verification(&self) -> Result<VerificationRequestInfo, ParlotteError> {
        Ok(self.inner.request_self_verification()?.into())
    }

    pub fn accept_verification(&self) -> Result<(), ParlotteError> {
        Ok(self.inner.accept_verification()?)
    }

    pub fn start_sas_verification(&self) -> Result<(), ParlotteError> {
        Ok(self.inner.start_sas_verification()?)
    }

    pub fn confirm_sas_verification(&self) -> Result<(), ParlotteError> {
        Ok(self.inner.confirm_sas_verification()?)
    }

    pub fn sas_mismatch(&self) -> Result<(), ParlotteError> {
        Ok(self.inner.sas_mismatch()?)
    }

    pub fn cancel_verification(&self) -> Result<(), ParlotteError> {
        Ok(self.inner.cancel_verification()?)
    }

    pub fn verification_state(&self) -> Option<VerificationState> {
        self.inner.verification_state().map(Into::into)
    }

    pub fn clear_verification(&self) {
        self.inner.clear_verification();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // -- RoomInfo round-trip --

    // -- MessageInfo round-trip --

    // -- ReactionInfo round-trip --

    // -- MessageBatch round-trip --

    // -- SessionInfo round-trip --

    // -- MatrixSessionData round-trip (bidirectional) --

    // -- PublicRoomInfo round-trip --

    // -- RoomMemberInfo round-trip --

    // -- SsoProvider round-trip --

    // -- LoginMethods round-trip --

    // -- UserProfile round-trip --

    // -- RecoveryState round-trip --

    #[test]
    fn recovery_state_converts_all_variants() {
        assert_eq!(
            RecoveryState::from(CoreRecoveryState::Unknown),
            RecoveryState::Unknown
        );
        assert_eq!(
            RecoveryState::from(CoreRecoveryState::Enabled),
            RecoveryState::Enabled
        );
        assert_eq!(
            RecoveryState::from(CoreRecoveryState::Disabled),
            RecoveryState::Disabled
        );
        assert_eq!(
            RecoveryState::from(CoreRecoveryState::Incomplete),
            RecoveryState::Incomplete
        );
    }

    // -- Error conversion --

    #[test]
    fn error_converts_all_variants() {
        let cases = vec![
            (
                CoreError::Auth {
                    message: "bad".into(),
                },
                "Auth",
            ),
            (
                CoreError::Network {
                    message: "timeout".into(),
                },
                "Network",
            ),
            (
                CoreError::Room {
                    message: "gone".into(),
                },
                "Room",
            ),
            (
                CoreError::Store {
                    message: "corrupt".into(),
                },
                "Store",
            ),
            (
                CoreError::Sync {
                    message: "failed".into(),
                },
                "Sync",
            ),
            (
                CoreError::Unknown {
                    message: "wat".into(),
                },
                "Unknown",
            ),
        ];

        for (core_err, expected_variant) in cases {
            let msg = match &core_err {
                CoreError::Auth { message } => message.clone(),
                CoreError::Network { message } => message.clone(),
                CoreError::Room { message } => message.clone(),
                CoreError::Store { message } => message.clone(),
                CoreError::Sync { message } => message.clone(),
                CoreError::Unknown { message } => message.clone(),
            };
            let ffi_err: ParlotteError = core_err.into();
            let debug = format!("{:?}", ffi_err);
            assert!(
                debug.contains(expected_variant),
                "expected {expected_variant} in {debug}"
            );
            assert!(debug.contains(&msg), "expected message '{msg}' in {debug}");
        }
    }

    #[test]
    fn error_preserves_message_content() {
        let core = CoreError::Auth {
            message: "invalid credentials for @user:matrix.org".into(),
        };
        let ffi: ParlotteError = core.into();
        assert_eq!(
            ffi.to_string(),
            "authentication failed: invalid credentials for @user:matrix.org"
        );
    }

    // -- OidcSessionData round-trip (carries access + refresh tokens) --

    #[test]
    fn oidc_session_data_round_trips_both_directions() {
        let core = CoreOidcSessionData {
            user_id: "@me:x.com".into(),
            device_id: "DEV".into(),
            access_token: "access-abc".into(),
            refresh_token: Some("refresh-xyz".into()),
            client_id: "client-123".into(),
        };
        let ffi: OidcSessionData = core.clone().into();
        assert_eq!(ffi.user_id, "@me:x.com");
        assert_eq!(ffi.device_id, "DEV");
        assert_eq!(ffi.access_token, "access-abc");
        assert_eq!(ffi.refresh_token.as_deref(), Some("refresh-xyz"));
        assert_eq!(ffi.client_id, "client-123");

        // Round-trip back to core: a field swap here would corrupt persisted
        // sessions, so assert every field survives both directions.
        let back: CoreOidcSessionData = ffi.into();
        assert_eq!(back.user_id, core.user_id);
        assert_eq!(back.device_id, core.device_id);
        assert_eq!(back.access_token, core.access_token);
        assert_eq!(back.refresh_token, core.refresh_token);
        assert_eq!(back.client_id, core.client_id);
    }

    #[test]
    fn oidc_session_data_handles_no_refresh_token() {
        let core = CoreOidcSessionData {
            user_id: "@me:x.com".into(),
            device_id: "DEV".into(),
            access_token: "a".into(),
            refresh_token: None,
            client_id: "c".into(),
        };
        let ffi: OidcSessionData = core.into();
        assert_eq!(ffi.refresh_token, None);
    }

    // -- Verification conversions --

    #[test]
    fn verification_state_maps_emoji_vector_in_order() {
        let core = CoreVerificationState::SasReadyToCompare {
            emojis: vec![
                CoreEmojiInfo {
                    symbol: "🐶".into(),
                    description: "Dog".into(),
                },
                CoreEmojiInfo {
                    symbol: "🐱".into(),
                    description: "Cat".into(),
                },
            ],
        };
        let ffi: VerificationState = core.into();
        match ffi {
            VerificationState::SasReadyToCompare { emojis } => {
                assert_eq!(emojis.len(), 2);
                assert_eq!(emojis[0].symbol, "🐶");
                assert_eq!(emojis[0].description, "Dog");
                assert_eq!(emojis[1].symbol, "🐱");
            }
            other => panic!("expected SasReadyToCompare, got {other:?}"),
        }
    }

    #[test]
    fn verification_state_maps_simple_variants() {
        assert!(matches!(
            VerificationState::from(CoreVerificationState::Pending),
            VerificationState::Pending
        ));
        assert!(matches!(
            VerificationState::from(CoreVerificationState::Done),
            VerificationState::Done
        ));
        match VerificationState::from(CoreVerificationState::Cancelled {
            reason: "user rejected".into(),
        }) {
            VerificationState::Cancelled { reason } => assert_eq!(reason, "user rejected"),
            other => panic!("expected Cancelled, got {other:?}"),
        }
    }
}
