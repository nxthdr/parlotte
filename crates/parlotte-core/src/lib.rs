#![recursion_limit = "512"]

mod checkpoint;
pub mod client;
pub mod devices;
pub mod emoji;
pub mod error;
mod event_cache;
pub mod image_packs;
pub mod message;
pub mod notifications;
pub mod presence;
pub mod recovery;
pub mod room;
pub mod search;
pub mod session;
mod stack;
pub mod sync;
pub mod timeline;
mod url_preview;
pub mod verification;
mod voice;

pub use client::ParlotteClient;
pub use devices::{DeviceInfo, SignOutAuth, SignOutOutcome};
pub use emoji::{all_emoji, EmojiEntry, EmojiGroup};
pub use error::ParlotteError;
pub use image_packs::{ImagePack, PackImage};
pub use message::{
    AudioInfo, EventAtTime, LoginMethods, MatrixSessionData, MessageBatch, MessageInfo,
    OidcSessionData, ReactionInfo, SessionInfo, SsoProvider, ThreadInfo, UserProfile,
};
pub use notifications::RoomNotificationMode;
pub use presence::Presence;
pub use recovery::RecoveryState;
pub use room::{PublicRoomInfo, PublicRoomsPage, RoomInfo, RoomMemberInfo, UserSearchResult};
pub use search::{SearchCoverage, SearchResult};
pub use session::{SessionChangeEvent, SessionChangeListener};
pub use sync::SyncListener;
pub use timeline::TimelineListener;
pub use url_preview::UrlPreview;
pub use verification::{
    EmojiInfo, VerificationListener, VerificationRequestInfo, VerificationState,
};
pub use voice::playable_audio;
