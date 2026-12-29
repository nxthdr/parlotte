use crate::stack::BlockOnLargeStack;
use matrix_sdk::attachment::{AttachmentConfig, AttachmentInfo};
use matrix_sdk::authentication::matrix::MatrixSession;
use matrix_sdk::authentication::oauth::registration::{
    ApplicationType, ClientMetadata, Localized, OAuthGrantType,
};
use matrix_sdk::authentication::oauth::{ClientId, OAuthSession, UserSession};
use matrix_sdk::encryption::recovery::IdentityResetHandle;
use matrix_sdk::encryption::{
    BackupDownloadStrategy, CrossSigningResetAuthType, EncryptionSettings,
};
use matrix_sdk::media::{MediaFormat, MediaRequestParameters, MediaThumbnailSettings};
use matrix_sdk::room::reply::{EnforceThread, Reply};
use matrix_sdk::room::MessagesOptions;
use matrix_sdk::ruma::api::client::receipt::create_receipt::v3::ReceiptType;
use matrix_sdk::ruma::api::client::room::get_event_by_timestamp;
use matrix_sdk::ruma::api::error::ErrorKind;
use matrix_sdk::ruma::api::Direction;
use matrix_sdk::ruma::events::receipt::ReceiptThread;
use matrix_sdk::ruma::events::room::message::{
    AddMentions, ReplyWithinThread, RoomMessageEventContent,
};
use matrix_sdk::ruma::events::room::pinned_events::RoomPinnedEventsEventContent;
use matrix_sdk::ruma::events::room::MediaSource;
use matrix_sdk::ruma::events::sticker::StickerEventContent;
use matrix_sdk::ruma::events::{AnySyncTimelineEvent, StateEventType};
use matrix_sdk::ruma::presence::PresenceState;
use matrix_sdk::ruma::serde::Raw;
use matrix_sdk::ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedMxcUri, OwnedUserId, RoomId, RoomOrAliasId, UInt,
};
use matrix_sdk::store::RoomLoadSettings;
use matrix_sdk::utils::UrlOrQuery;
use matrix_sdk::{Client, Room, SessionMeta, SessionTokens};
use matrix_sdk_ui::timeline::TimelineFocus;
use std::collections::HashMap;
use std::sync::Arc;

use crate::checkpoint;
use crate::error::{ParlotteError, Result};
use crate::event_cache::loaded_events;
use crate::image_packs::{ImagePack, PackImage};
use crate::message::{
    AudioInfo, EventAtTime, LoginMethods, MatrixSessionData, MessageBatch, MessageInfo,
    OidcSessionData, ReactionInfo, SessionInfo, SsoProvider, UserProfile,
};
use crate::notifications::{NotificationModes, RoomNotificationMode, UnreadCounts};
use crate::presence::{direct_partner, known_presences, Presence};
use crate::recovery::RecoveryState;
use crate::room::{PublicRoomInfo, PublicRoomsPage, RoomInfo, RoomMemberInfo, UserSearchResult};
use crate::search::{SearchCoverage, SearchIndex, SearchResult};
use crate::session::{SessionChangeEvent, SessionChangeListener};
use crate::sync::{SyncListener, SyncManager};
use crate::timeline::{message_content, parse_event_id, TimelineListener, TimelineManager};
use crate::verification::{
    self, ActiveVerification, SharedActive, VerificationListener, VerificationRequestInfo,
    VerificationState,
};
use matrix_sdk::encryption::verification::VerificationRequestState as SdkRequestState;

/// The main Parlotte client wrapping the Matrix SDK.
pub struct ParlotteClient {
    /// Wrapped in Option so Drop can take ownership and drop it inside the runtime.
    inner: Option<Client>,
    pub(crate) runtime: tokio::runtime::Runtime,
    sync_manager: SyncManager,
    /// Manages the active room's matrix-sdk Timeline (the open room). Drives
    /// message display, local echoes, edits/redactions/reactions aggregation,
    /// and back-pagination via snapshots emitted to a `TimelineListener`.
    timeline_manager: TimelineManager,
    /// The open room's pinned messages.
    pinned_timeline: TimelineManager,
    /// The thread that is open next to the room.
    thread_timeline: TimelineManager,
    active_verification: SharedActive,
    /// In-progress cross-signing identity reset. Populated by
    /// `begin_reset_identity` when the server requires OAuth/UIAA approval,
    /// consumed by `finish_reset_identity` or `cancel_reset_identity`.
    active_reset: Arc<tokio::sync::Mutex<Option<IdentityResetHandle>>>,
    /// Event-handler handle for the current verification-request listener, so
    /// re-registering replaces it instead of stacking a second handler.
    verification_handle: std::sync::Mutex<Option<matrix_sdk::event_handler::EventHandlerHandle>>,
    /// Task running the current session-change subscription loop, aborted when
    /// the listener is replaced so old listeners stop receiving events.
    session_change_task: std::sync::Mutex<Option<tokio::task::JoinHandle<()>>>,
    /// The current session-change listener, read by the SDK's save-session
    /// callback (which can only be installed once, before the listener exists).
    session_change_listener: SharedSessionListener,
    notification_modes: NotificationModes,
    /// Held while the pinned messages of a room are being changed.
    changing_pins: tokio::sync::Mutex<()>,
    search_index: Arc<SearchIndex>,
}

type SharedSessionListener = Arc<std::sync::Mutex<Option<Arc<dyn SessionChangeListener>>>>;

/// Tell the server that everything up to our joining `room` is read.
///
/// An invite is a notification. Synapse means to leave it out once we joined,
/// but its running totals, updated every 30 seconds, have it: until something
/// in the room is read, the unread count is one too high.
async fn mark_invite_read(room: &Room) -> matrix_sdk::Result<()> {
    // Our join is the newest event, unless someone wrote in the meantime; that
    // stays unread. It may not have synced yet, so ask for it.
    let newest = room.messages(MessagesOptions::backward()).await?;
    let join = newest.chunk.iter().find(|event| {
        let field = |name| event.raw().get_field::<String>(name).ok().flatten();
        field("type").as_deref() == Some("m.room.member")
            && field("state_key").as_deref() == Some(room.own_user_id().as_str())
    });
    if let Some(event_id) = join.and_then(|event| event.event_id()) {
        // Private: the others don't have to see it.
        room.send_single_receipt(
            ReceiptType::ReadPrivate,
            ReceiptThread::Unthreaded,
            event_id.to_owned(),
        )
        .await?;
    }
    Ok(())
}

fn oidc_session_data(client: &Client) -> Option<OidcSessionData> {
    let session = client.oauth().full_session()?;
    Some(OidcSessionData {
        user_id: session.user.meta.user_id.to_string(),
        device_id: session.user.meta.device_id.to_string(),
        access_token: session.user.tokens.access_token,
        refresh_token: session.user.tokens.refresh_token,
        client_id: session.client_id.as_str().to_owned(),
    })
}

/// Hand refreshed tokens to `listener` synchronously, inside the refresh: the
/// server has already revoked the old refresh token, so until the app saves
/// the new one, quitting would lose the session.
fn install_token_saver(client: &Client, listener: SharedSessionListener) -> Result<()> {
    client
        .set_session_callbacks(
            // Only for refreshes coordinated across processes, which we don't do.
            Box::new(|client| {
                client
                    .session_tokens()
                    .ok_or_else(|| "no session to reload".into())
            }),
            Box::new(move |client| {
                let listener = listener.lock().unwrap().clone();
                match (listener, oidc_session_data(&client)) {
                    (Some(listener), Some(session)) => {
                        listener.on_session_change(SessionChangeEvent::TokensRefreshed { session })
                    }
                    (None, _) => tracing::error!("tokens refreshed with no listener to save them"),
                    (_, None) => tracing::warn!("tokens refreshed on a non-OIDC session"),
                }
                Ok(())
            }),
        )
        .map_err(|e| ParlotteError::Unknown {
            message: format!("failed to install session callbacks: {e}"),
        })
}

/// How many replies in threads to skip when looking for a room's message at a
/// certain time.
const MAX_THREADED_AT_TIME: usize = 20;

impl ParlotteClient {
    /// Access the inner client, panicking if already shut down.
    pub(crate) fn client(&self) -> &Client {
        self.inner.as_ref().expect("client already shut down")
    }

    /// Create a new client connected to the given homeserver.
    ///
    /// `store_path` is the directory where the SQLite database will be stored.
    /// Pass `None` to use an in-memory store (useful for tests).
    pub fn new(homeserver_url: &str, store_path: Option<&str>) -> Result<Self> {
        let runtime = tokio::runtime::Runtime::new().map_err(|e| ParlotteError::Unknown {
            message: format!("failed to create tokio runtime: {e}"),
        })?;

        let client = runtime.block_on_large_stack(async {
            let mut builder = Client::builder()
                .homeserver_url(homeserver_url)
                .handle_refresh_tokens()
                // Counts the replies in threads, and keeps them apart.
                .with_threading_support(matrix_sdk::ThreadingSupport::Enabled {
                    with_subscriptions: false,
                })
                // matrix-sdk defaults to `Manual`: room keys are never pulled
                // from the server-side backup, so after entering the recovery
                // key on a new device (or reinstall) old encrypted history
                // stayed "Unable to decrypt" forever. Fetch a room's key from
                // backup when one of its events fails to decrypt — lazy, so a
                // large backup isn't downloaded wholesale.
                .with_encryption_settings(EncryptionSettings {
                    backup_download_strategy: BackupDownloadStrategy::AfterDecryptionFailure,
                    ..Default::default()
                });

            if let Some(path) = store_path {
                builder = builder.sqlite_store(path, None);
            }

            let client = builder.build().await.map_err(|e| ParlotteError::Network {
                message: e.to_string(),
            })?;

            Ok::<_, ParlotteError>(client)
        })?;

        let session_change_listener = SharedSessionListener::default();
        install_token_saver(&client, session_change_listener.clone())?;

        Ok(Self {
            inner: Some(client),
            runtime,
            sync_manager: SyncManager::new(),
            timeline_manager: TimelineManager::new(),
            pinned_timeline: TimelineManager::new(),
            thread_timeline: TimelineManager::new(),
            active_verification: Arc::new(tokio::sync::Mutex::new(ActiveVerification::default())),
            active_reset: Arc::new(tokio::sync::Mutex::new(None)),
            verification_handle: std::sync::Mutex::new(None),
            session_change_task: std::sync::Mutex::new(None),
            session_change_listener,
            notification_modes: NotificationModes::default(),
            changing_pins: tokio::sync::Mutex::new(()),
            search_index: Arc::new(SearchIndex::open(store_path)),
        })
    }

    /// Query the homeserver for supported login methods.
    pub fn login_methods(&self) -> Result<LoginMethods> {
        use matrix_sdk::ruma::api::client::session::get_login_types::v3::LoginType;

        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let response =
                client
                    .matrix_auth()
                    .get_login_types()
                    .await
                    .map_err(|e| ParlotteError::Auth {
                        message: format!("failed to get login types: {e}"),
                    })?;

            let mut supports_password = false;
            let mut supports_sso = false;
            let mut sso_providers = Vec::new();

            for flow in &response.flows {
                match flow {
                    LoginType::Password(_) => supports_password = true,
                    LoginType::Sso(sso) => {
                        supports_sso = true;
                        for idp in &sso.identity_providers {
                            sso_providers.push(SsoProvider {
                                id: idp.id.clone(),
                                name: idp.name.clone(),
                            });
                        }
                    }
                    _ => {}
                }
            }

            let supports_oidc = client.oauth().server_metadata().await.is_ok();

            Ok(LoginMethods {
                supports_password,
                supports_sso,
                sso_providers,
                supports_oidc,
            })
        })
    }

    /// Get the URL to redirect the user to for SSO login.
    /// After authentication, the homeserver redirects to `redirect_url` with a `loginToken` parameter.
    pub fn sso_login_url(&self, redirect_url: &str, idp_id: Option<&str>) -> Result<String> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            client
                .matrix_auth()
                .get_sso_login_url(redirect_url, idp_id)
                .await
                .map_err(|e| ParlotteError::Auth {
                    message: format!("failed to get SSO login URL: {e}"),
                })
        })
    }

    /// Complete SSO login using the callback URL containing the loginToken.
    pub fn login_sso_callback(&self, callback_url: &str) -> Result<SessionInfo> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let url = url::Url::parse(callback_url).map_err(|e| ParlotteError::Auth {
                message: format!("invalid callback URL: {e}"),
            })?;

            client
                .matrix_auth()
                .login_with_sso_callback(UrlOrQuery::Url(url))
                .map_err(|e| ParlotteError::Auth {
                    message: format!("SSO callback failed: {e}"),
                })?
                .initial_device_display_name("Parlotte")
                .await
                .map_err(|e| ParlotteError::Auth {
                    message: format!("SSO login failed: {e}"),
                })?;

            let user_id = client
                .user_id()
                .ok_or_else(|| ParlotteError::Auth {
                    message: "no user_id after SSO login".to_string(),
                })?
                .to_string();

            let device_id = client
                .device_id()
                .ok_or_else(|| ParlotteError::Auth {
                    message: "no device_id after SSO login".to_string(),
                })?
                .to_string();

            Ok(SessionInfo { user_id, device_id })
        })
    }

    /// Log in with username and password.
    pub fn login(&self, username: &str, password: &str) -> Result<SessionInfo> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            client
                .matrix_auth()
                .login_username(username, password)
                .initial_device_display_name("Parlotte")
                .send()
                .await
                .map_err(|e| ParlotteError::Auth {
                    message: e.to_string(),
                })?;

            let user_id = client
                .user_id()
                .ok_or_else(|| ParlotteError::Auth {
                    message: "no user_id after login".to_string(),
                })?
                .to_string();

            let device_id = client
                .device_id()
                .ok_or_else(|| ParlotteError::Auth {
                    message: "no device_id after login".to_string(),
                })?
                .to_string();

            Ok(SessionInfo { user_id, device_id })
        })
    }

    /// Get the current session data for persistence.
    /// Returns None if not logged in.
    pub fn session(&self) -> Option<MatrixSessionData> {
        let session = self.client().matrix_auth().session()?;
        Some(MatrixSessionData {
            user_id: session.meta.user_id.to_string(),
            device_id: session.meta.device_id.to_string(),
            access_token: session.tokens.access_token,
        })
    }

    /// Restore a previously saved session.
    pub fn restore_session(&self, session_data: MatrixSessionData) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let user_id = matrix_sdk::ruma::UserId::parse(&session_data.user_id).map_err(|e| {
                ParlotteError::Auth {
                    message: format!("invalid user ID: {e}"),
                }
            })?;
            let device_id: matrix_sdk::ruma::OwnedDeviceId = session_data.device_id.into();

            let session = MatrixSession {
                meta: SessionMeta { user_id, device_id },
                tokens: SessionTokens {
                    access_token: session_data.access_token,
                    refresh_token: None,
                },
            };

            checkpoint::rewind(client).await;
            client
                .matrix_auth()
                .restore_session(session, RoomLoadSettings::default())
                .await
                .map_err(|e| ParlotteError::Auth {
                    message: format!("failed to restore session: {e}"),
                })?;

            Ok(())
        })
    }

    /// Begin an MSC3861 OIDC login. Dynamically registers the client with the
    /// homeserver's auth service, then returns an authorization URL for the
    /// user to open in a browser. `redirect_uri` must be a custom-scheme URL
    /// the app can catch (e.g. `dev.nxthdr.parlotte:/oauth-callback`).
    pub fn oidc_login_url(&self, redirect_uri: &str) -> Result<String> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let redirect = url::Url::parse(redirect_uri).map_err(|e| ParlotteError::Auth {
                message: format!("invalid redirect URI: {e}"),
            })?;

            let metadata = build_client_metadata(redirect.clone())?;

            let data = client
                .oauth()
                .login(
                    redirect,
                    None,
                    Some(
                        Raw::new(&metadata)
                            .map_err(|e| ParlotteError::Auth {
                                message: format!("failed to serialize client metadata: {e}"),
                            })?
                            .into(),
                    ),
                    None,
                )
                .build()
                .await
                .map_err(|e| ParlotteError::Auth {
                    message: format!("failed to build OIDC login URL: {e}"),
                })?;

            Ok(data.url.to_string())
        })
    }

    /// Complete the OIDC login with the full redirect URL the browser was sent
    /// to (including the `code` and `state` query parameters).
    pub fn oidc_finish_login(&self, callback_url: &str) -> Result<SessionInfo> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let url = url::Url::parse(callback_url).map_err(|e| ParlotteError::Auth {
                message: format!("invalid callback URL: {e}"),
            })?;

            client
                .oauth()
                .finish_login(UrlOrQuery::Url(url))
                .await
                .map_err(|e| ParlotteError::Auth {
                    message: format!("OIDC finish_login failed: {e}"),
                })?;

            let user_id = client
                .user_id()
                .ok_or_else(|| ParlotteError::Auth {
                    message: "no user_id after OIDC login".to_string(),
                })?
                .to_string();

            let device_id = client
                .device_id()
                .ok_or_else(|| ParlotteError::Auth {
                    message: "no device_id after OIDC login".to_string(),
                })?
                .to_string();

            Ok(SessionInfo { user_id, device_id })
        })
    }

    /// Get the current OIDC session for persistence. Returns None if not
    /// logged in via OIDC.
    pub fn oidc_session(&self) -> Option<OidcSessionData> {
        oidc_session_data(self.client())
    }

    /// Register the listener for refreshed OIDC tokens and `M_UNKNOWN_TOKEN`
    /// logouts, replacing any previous one.
    ///
    /// Call it right after login/restore, *before* the first request: that's
    /// when an expired access token gets refreshed, and the server revokes the
    /// previous refresh token once a new one is minted. `TokensRefreshed` is
    /// delivered synchronously from inside the refresh, so the listener must
    /// save the tokens before returning and must not call back into the client.
    pub fn set_session_change_listener(&self, listener: Arc<dyn SessionChangeListener>) {
        *self.session_change_listener.lock().unwrap() = Some(listener.clone());

        // Subscribe here, not in the task, so nothing is missed before it runs.
        let mut rx = self.client().subscribe_to_session_changes();
        let search_index = self.search_index.clone();
        let task = self.runtime.spawn(async move {
            loop {
                match rx.recv().await {
                    Ok(matrix_sdk::SessionChange::UnknownToken(data)) => {
                        // Logged out by the server: as in `logout`.
                        search_index.wipe();
                        listener.on_session_change(SessionChangeEvent::UnknownToken {
                            soft_logout: data.soft_logout,
                        });
                    }
                    // Delivered by `install_token_saver`.
                    Ok(matrix_sdk::SessionChange::TokensRefreshed) => {}
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                }
            }
        });

        // Replace any previous subscription so old listeners stop firing and
        // their tasks don't accumulate across re-registration (re-login).
        if let Some(previous) = self.session_change_task.lock().unwrap().replace(task) {
            previous.abort();
        }
    }

    /// Restore a previously-saved OIDC session.
    pub fn oidc_restore_session(&self, data: OidcSessionData) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let user_id = matrix_sdk::ruma::UserId::parse(&data.user_id).map_err(|e| {
                ParlotteError::Auth {
                    message: format!("invalid user ID: {e}"),
                }
            })?;
            let device_id: matrix_sdk::ruma::OwnedDeviceId = data.device_id.into();

            let session = OAuthSession {
                client_id: ClientId::new(data.client_id),
                user: UserSession {
                    meta: SessionMeta { user_id, device_id },
                    tokens: SessionTokens {
                        access_token: data.access_token,
                        refresh_token: data.refresh_token,
                    },
                },
            };

            checkpoint::rewind(client).await;
            client
                .oauth()
                .restore_session(session, RoomLoadSettings::default())
                .await
                .map_err(|e| ParlotteError::Auth {
                    message: format!("failed to restore OIDC session: {e}"),
                })?;

            Ok(())
        })
    }

    /// Get the profile (display name and avatar URL) of the logged-in user.
    pub fn get_profile(&self) -> Result<UserProfile> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let account = client.account();
            let display_name =
                account
                    .get_display_name()
                    .await
                    .map_err(|e| ParlotteError::Network {
                        message: format!("failed to get display name: {e}"),
                    })?;
            let avatar_url = account
                .get_avatar_url()
                .await
                .map_err(|e| ParlotteError::Network {
                    message: format!("failed to get avatar URL: {e}"),
                })?
                .map(|u| u.to_string());

            Ok(UserProfile {
                display_name,
                avatar_url,
            })
        })
    }

    /// Set the display name of the logged-in user.
    pub fn set_display_name(&self, name: &str) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            client
                .account()
                .set_display_name(Some(name))
                .await
                .map_err(|e| ParlotteError::Network {
                    message: format!("failed to set display name: {e}"),
                })
        })
    }

    /// Upload avatar image data and set it as the logged-in user's avatar.
    /// `mime_type` must be a valid image media type (e.g. `"image/png"`).
    /// `data` is the raw image bytes.
    pub fn set_avatar(&self, mime_type: &str, data: Vec<u8>) -> Result<String> {
        let mime: mime::Mime =
            mime_type
                .parse()
                .map_err(|e: mime::FromStrError| ParlotteError::Unknown {
                    message: format!("invalid MIME type {mime_type:?}: {e}"),
                })?;

        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let mxc_url = client
                .account()
                .upload_avatar(&mime, data)
                .await
                .map_err(|e| ParlotteError::Network {
                    message: format!("failed to upload avatar: {e}"),
                })?;

            Ok(mxc_url.to_string())
        })
    }

    /// Remove the logged-in user's avatar.
    pub fn remove_avatar(&self) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            client
                .account()
                .set_avatar_url(None)
                .await
                .map_err(|e| ParlotteError::Network {
                    message: format!("failed to remove avatar: {e}"),
                })
        })
    }

    /// Ignore a user globally (`m.ignored_user_list`). Their events are
    /// filtered out of sync responses by the server.
    pub fn ignore_user(&self, user_id: &str) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let user_id =
                matrix_sdk::ruma::UserId::parse(user_id).map_err(|e| ParlotteError::Unknown {
                    message: format!("invalid user ID: {e}"),
                })?;

            tracing::debug!(%user_id, "ignoring user");
            client
                .account()
                .ignore_user(&user_id)
                .await
                .map_err(|e| ParlotteError::Network {
                    message: format!("failed to ignore user: {e}"),
                })
        })
    }

    /// Remove a user from the global ignore list.
    pub fn unignore_user(&self, user_id: &str) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let user_id =
                matrix_sdk::ruma::UserId::parse(user_id).map_err(|e| ParlotteError::Unknown {
                    message: format!("invalid user ID: {e}"),
                })?;

            tracing::debug!(%user_id, "unignoring user");
            client
                .account()
                .unignore_user(&user_id)
                .await
                .map_err(|e| ParlotteError::Network {
                    message: format!("failed to unignore user: {e}"),
                })
        })
    }

    /// Get the list of ignored user IDs from `m.ignored_user_list` account data.
    pub fn ignored_users(&self) -> Result<Vec<String>> {
        use matrix_sdk::ruma::events::ignored_user_list::IgnoredUserListEventContent;

        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let raw = client
                .account()
                .account_data::<IgnoredUserListEventContent>()
                .await
                .map_err(|e| ParlotteError::Store {
                    message: format!("failed to read ignored user list: {e}"),
                })?;

            let Some(raw) = raw else {
                return Ok(Vec::new());
            };

            let content = raw.deserialize().map_err(|e| ParlotteError::Store {
                message: format!("failed to parse ignored user list: {e}"),
            })?;

            Ok(content
                .ignored_users
                .keys()
                .map(|user_id| user_id.to_string())
                .collect())
        })
    }

    /// Log out and invalidate the current session.
    ///
    /// Uses `Client::logout`, which dispatches to the active auth API: a plain
    /// `/logout` for password/SSO sessions, or OAuth token revocation for OIDC
    /// (MSC3861) sessions. The previous `matrix_auth().logout()` left OIDC
    /// access/refresh tokens un-revoked at the provider.
    pub fn logout(&self) -> Result<()> {
        let client = self.client();
        // Before asking the server, which may not answer.
        self.search_index.wipe();
        self.runtime.block_on_large_stack(async {
            self.sync_manager.stop();
            client.logout().await.map_err(|e| ParlotteError::Auth {
                message: e.to_string(),
            })?;
            Ok(())
        })
    }

    /// Get a list of all joined and invited rooms.
    pub fn rooms(&self) -> Result<Vec<RoomInfo>> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let joined = client.joined_rooms();
            let invited = client.invited_rooms();
            tracing::debug!(
                joined = joined.len(),
                invited = invited.len(),
                "listing rooms"
            );
            let mut rooms = Vec::with_capacity(joined.len() + invited.len());
            let mut partners = Vec::with_capacity(joined.len());
            for room in &joined {
                partners.push(direct_partner(room).await);
            }
            let presences = self
                .presences(&partners.iter().flatten().cloned().collect::<Vec<_>>())
                .await;

            for (room, partner) in joined.into_iter().zip(partners) {
                let display_name = room
                    .display_name()
                    .await
                    .map(|dn| dn.to_string())
                    .unwrap_or_else(|_| "Unknown".to_string());

                let topic = room.topic();
                let is_encrypted = matches!(
                    room.encryption_state(),
                    matrix_sdk::EncryptionState::Encrypted
                );

                let is_public = room.is_public().unwrap_or(false);
                let is_direct = room.is_direct().await.unwrap_or(false);

                let notification_mode = self.notification_modes.get(&room).await;
                let unread_count = UnreadCounts::of(&room, notification_mode)
                    .await
                    .for_mode(notification_mode);

                rooms.push(RoomInfo {
                    id: room.room_id().to_string(),
                    display_name,
                    is_encrypted,
                    is_public,
                    is_direct,
                    topic,
                    is_invited: false,
                    unread_count,
                    last_activity_ts: room.latest_event_timestamp().map(|ts| ts.0.into()),
                    notification_mode: Some(notification_mode),
                    pinned_event_ids: room
                        .pinned_event_ids()
                        .unwrap_or_default()
                        .iter()
                        .map(ToString::to_string)
                        .collect(),
                    presence: partner.and_then(|p| presences.get(&p).copied()),
                });
            }

            for room in invited {
                let display_name = room
                    .display_name()
                    .await
                    .map(|dn| dn.to_string())
                    .unwrap_or_else(|_| "Unknown".to_string());

                let topic = room.topic();
                let is_encrypted = matches!(
                    room.encryption_state(),
                    matrix_sdk::EncryptionState::Encrypted
                );

                let is_public = room.is_public().unwrap_or(false);
                let is_direct = room.is_direct().await.unwrap_or(false);

                rooms.push(RoomInfo {
                    id: room.room_id().to_string(),
                    display_name,
                    is_encrypted,
                    is_public,
                    is_direct,
                    topic,
                    is_invited: true,
                    unread_count: 0,
                    last_activity_ts: room.latest_event_timestamp().map(|ts| ts.0.into()),
                    notification_mode: None,
                    pinned_event_ids: Vec::new(),
                    presence: None,
                });
            }

            crate::room::sort_rooms_by_recency(&mut rooms);
            Ok(rooms)
        })
    }

    /// Send a text message to a room.
    /// Send a plain-text message. Returns the event ID assigned by the server
    /// so the UI can match the optimistic placeholder to its real echo.
    pub fn send_message(&self, room_id: &str, body: &str) -> Result<String> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            let content = RoomMessageEventContent::text_plain(body);
            let response = room.send(content).await.map_err(|e| ParlotteError::Room {
                message: format!("failed to send message: {e}"),
            })?;

            Ok(response.response.event_id.to_string())
        })
    }

    /// Send a reply to a specific message in a room. Returns the new event's ID.
    pub fn send_reply(&self, room_id: &str, event_id: &str, body: &str) -> Result<String> {
        use matrix_sdk::room::reply::{EnforceThread, Reply};
        use matrix_sdk::ruma::events::room::message::{
            AddMentions, RoomMessageEventContentWithoutRelation,
        };
        use matrix_sdk::ruma::EventId;

        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            let event_id = <&EventId>::try_from(event_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid event ID: {e}"),
            })?;

            let content = RoomMessageEventContentWithoutRelation::text_plain(body);
            let reply_content = room
                .make_reply_event(
                    content,
                    Reply {
                        event_id: event_id.to_owned(),
                        enforce_thread: EnforceThread::Unthreaded,
                        add_mentions: AddMentions::Yes,
                    },
                )
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to create reply: {e}"),
                })?;

            let response = room
                .send(reply_content)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to send reply: {e}"),
                })?;

            Ok(response.response.event_id.to_string())
        })
    }

    /// Get recent messages from a room, most recent last.
    /// Pass `from` as `None` to fetch the latest messages, or provide a pagination
    /// token from a previous `MessageBatch::end_token` to load older history.
    pub fn messages(&self, room_id: &str, limit: u64, from: Option<&str>) -> Result<MessageBatch> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            let mut options = MessagesOptions::backward();
            options.limit =
                matrix_sdk::ruma::UInt::new(limit).unwrap_or(matrix_sdk::ruma::UInt::MAX);
            if let Some(token) = from {
                options.from = Some(token.to_owned());
            }

            let response = room
                .messages(options)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to fetch messages: {e}"),
                })?;

            use matrix_sdk::ruma::events::room::message::Relation;

            let mut messages = Vec::new();
            // Track edit candidates: original_event_id -> replacements in
            // newest-first order (the batch is iterated newest-first).
            let mut edits: HashMap<String, Vec<EditCandidate>> = HashMap::new();
            // Track reactions: target_event_id -> Vec<ReactionInfo>
            let mut reactions_map: HashMap<String, Vec<ReactionInfo>> = HashMap::new();

            for event in response.chunk {
                let raw = event.raw();
                let Ok(deserialized) = raw.deserialize() else {
                    continue;
                };

                // Collect m.reaction events
                if let AnySyncTimelineEvent::MessageLike(
                    matrix_sdk::ruma::events::AnySyncMessageLikeEvent::Reaction(
                        matrix_sdk::ruma::events::SyncMessageLikeEvent::Original(original),
                    ),
                ) = &deserialized
                {
                    let annotation = &original.content.relates_to;
                    reactions_map
                        .entry(annotation.event_id.to_string())
                        .or_default()
                        .push(ReactionInfo {
                            event_id: original.event_id.to_string(),
                            key: annotation.key.clone(),
                            sender: original.sender.to_string(),
                        });
                }

                // Events the SDK couldn't decrypt arrive as `m.room.encrypted`.
                // Surface them as an explicit placeholder instead of silently
                // dropping them, so the timeline doesn't look like messages
                // went missing.
                if let AnySyncTimelineEvent::MessageLike(
                    matrix_sdk::ruma::events::AnySyncMessageLikeEvent::RoomEncrypted(
                        matrix_sdk::ruma::events::SyncMessageLikeEvent::Original(original),
                    ),
                ) = &deserialized
                {
                    messages.push(MessageInfo {
                        item_id: original.event_id.to_string(),
                        send_state: String::new(),
                        event_id: original.event_id.to_string(),
                        sender: original.sender.to_string(),
                        body: "Unable to decrypt message".to_owned(),
                        message_type: "encrypted".to_owned(),
                        timestamp_ms: original.origin_server_ts.0.into(),
                        ..Default::default()
                    });
                    continue;
                }

                if let AnySyncTimelineEvent::MessageLike(
                    matrix_sdk::ruma::events::AnySyncMessageLikeEvent::Sticker(
                        matrix_sdk::ruma::events::SyncMessageLikeEvent::Original(original),
                    ),
                ) = &deserialized
                {
                    messages.push(MessageInfo {
                        item_id: original.event_id.to_string(),
                        event_id: original.event_id.to_string(),
                        sender: original.sender.to_string(),
                        timestamp_ms: original.origin_server_ts.0.into(),
                        ..sticker_message(&original.content)
                    });
                    continue;
                }

                if let AnySyncTimelineEvent::MessageLike(
                    matrix_sdk::ruma::events::AnySyncMessageLikeEvent::RoomMessage(msg),
                ) = deserialized
                {
                    let original = match msg {
                        matrix_sdk::ruma::events::SyncMessageLikeEvent::Original(o) => o,
                        // Redacted events are skipped
                        _ => continue,
                    };

                    // Check if this is an edit (replacement) event
                    if let Some(Relation::Replacement(replacement)) = &original.content.relates_to {
                        let (body, formatted) =
                            extract_body_and_formatted(&replacement.new_content.msgtype);
                        edits
                            .entry(replacement.event_id.to_string())
                            .or_default()
                            .push(EditCandidate {
                                body,
                                formatted_body: formatted,
                                sender: original.sender.to_string(),
                            });
                        continue;
                    }

                    let replied_to_event_id = match &original.content.relates_to {
                        Some(Relation::Reply(reply)) => {
                            Some(reply.in_reply_to.event_id.to_string())
                        }
                        _ => None,
                    };

                    let (body, formatted_body) =
                        extract_body_and_formatted(&original.content.msgtype);
                    let message_type = message_type_str(&original.content.msgtype).to_owned();
                    let (media_source, media_mime_type, media_width, media_height, media_size) =
                        extract_media_info(&original.content.msgtype);

                    messages.push(MessageInfo {
                        item_id: original.event_id.to_string(),
                        send_state: String::new(),
                        event_id: original.event_id.to_string(),
                        sender: original.sender.to_string(),
                        body,
                        formatted_body,
                        message_type,
                        timestamp_ms: original.origin_server_ts.0.into(),
                        is_edited: false,
                        replied_to_event_id,
                        media_source,
                        media_mime_type,
                        media_width,
                        media_height,
                        media_size,
                        ..Default::default()
                    });
                }
            }

            // Apply edits to original messages
            apply_edits(&mut messages, edits);

            // Attach reactions to their target messages
            for msg in &mut messages {
                if let Some(rxns) = reactions_map.remove(&msg.event_id) {
                    msg.reactions = rxns;
                }
            }

            // Reverse so oldest is first, newest last
            messages.reverse();
            Ok(MessageBatch {
                messages,
                end_token: response.end,
            })
        })
    }

    /// Edit an existing message. Only the sender can edit their own messages.
    pub fn edit_message(
        &self,
        room_id: &str,
        event_id: &str,
        new_body: &str,
        images: &[PackImage],
    ) -> Result<()> {
        use matrix_sdk::room::edit::EditedContent;
        use matrix_sdk::ruma::events::room::message::MessageType;
        use matrix_sdk::ruma::events::{AnySyncMessageLikeEvent, SyncMessageLikeEvent};
        use matrix_sdk::ruma::EventId;

        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            let event_id = <&EventId>::try_from(event_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid event ID: {e}"),
            })?;

            // What "/me" sent stays that way.
            let original = room.load_or_fetch_event(event_id, None).await.ok();
            let is_emote = matches!(
                original.and_then(|event| event.raw().deserialize().ok()),
                Some(AnySyncTimelineEvent::MessageLike(
                    AnySyncMessageLikeEvent::RoomMessage(SyncMessageLikeEvent::Original(e)),
                )) if matches!(e.content.msgtype, MessageType::Emote(_))
            );
            let new_content = message_content(new_body, is_emote, images);
            let edit_content = room
                .make_edit_event(event_id, EditedContent::RoomMessage(new_content))
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to create edit: {e}"),
                })?;

            room.send(edit_content)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to send edit: {e}"),
                })?;

            Ok(())
        })
    }

    /// Redact (delete) a message. Users can redact their own messages, and
    /// moderators/admins can redact anyone's messages.
    pub fn redact_message(&self, room_id: &str, event_id: &str) -> Result<()> {
        use matrix_sdk::ruma::EventId;

        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            let event_id = <&EventId>::try_from(event_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid event ID: {e}"),
            })?;

            room.redact(event_id, None, None)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to redact message: {e}"),
                })?;

            Ok(())
        })
    }

    /// Report a message to the homeserver's administrators (spec
    /// `POST /rooms/{roomId}/report/{eventId}`). App Store guideline 1.2
    /// requires apps with user-generated content to offer this.
    pub fn report_content(
        &self,
        room_id: &str,
        event_id: &str,
        reason: Option<String>,
    ) -> Result<()> {
        use matrix_sdk::ruma::EventId;

        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;
            let event_id = EventId::parse(event_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid event ID: {e}"),
            })?;
            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;
            let reason = reason
                .map(|r| r.trim().to_owned())
                .filter(|r| !r.is_empty());

            room.report_content(event_id, reason)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to report message: {e}"),
                })?;
            Ok(())
        })
    }

    /// Send a reaction (emoji) on a message. Returns the reaction event ID.
    pub fn send_reaction(&self, room_id: &str, event_id: &str, key: &str) -> Result<String> {
        use matrix_sdk::ruma::events::reaction::ReactionEventContent;
        use matrix_sdk::ruma::events::relation::Annotation;
        use matrix_sdk::ruma::EventId;

        let client = self.client();
        self.runtime.block_on_large_stack(async {
            // Validate both IDs before the room lookup so invalid input is
            // reported as such regardless of whether the room exists.
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let event_id = <&EventId>::try_from(event_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid event ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            let content =
                ReactionEventContent::new(Annotation::new(event_id.to_owned(), key.to_owned()));
            let response = room.send(content).await.map_err(|e| ParlotteError::Room {
                message: format!("failed to send reaction: {e}"),
            })?;

            Ok(response.response.event_id.to_string())
        })
    }

    /// Redact (remove) a reaction event. The caller must pass the event ID
    /// of the m.reaction event, not the target message.
    pub fn redact_reaction(&self, room_id: &str, reaction_event_id: &str) -> Result<()> {
        use matrix_sdk::ruma::EventId;

        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            let event_id =
                <&EventId>::try_from(reaction_event_id).map_err(|e| ParlotteError::Room {
                    message: format!("invalid event ID: {e}"),
                })?;

            room.redact(event_id, None, None)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to redact reaction: {e}"),
                })?;

            Ok(())
        })
    }

    /// Set the display name of a room. Requires appropriate power level.
    pub fn set_room_name(&self, room_id: &str, name: &str) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            room.set_name(name.to_owned())
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to set room name: {e}"),
                })?;

            Ok(())
        })
    }

    /// Set the topic of a room. Pass an empty string to clear it.
    /// Requires appropriate power level.
    pub fn set_room_topic(&self, room_id: &str, topic: &str) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            room.set_room_topic(topic)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to set room topic: {e}"),
                })?;

            Ok(())
        })
    }

    /// Choose what a room notifies about, on all of the user's devices.
    pub fn set_room_notification_mode(
        &self,
        room_id: &str,
        mode: RoomNotificationMode,
    ) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            self.notification_modes.set(&room, mode).await
        })
    }

    /// Keep the search index up to date from now on. Idempotent. Called before
    /// the first sync and the first timeline, so that it misses nothing.
    fn follow_messages(&self) -> Result<()> {
        self.search_index.follow(self.client(), &self.runtime)
    }

    /// Search the messages this device knows, encrypted ones included, newest
    /// first. In all rooms, unless `room_id` is given.
    pub fn search_messages(
        &self,
        query: &str,
        room_id: Option<&str>,
        limit: usize,
    ) -> Result<Vec<SearchResult>> {
        room_id.map(|id| self.room(id)).transpose()?;
        self.runtime.block_on_large_stack(self.search_index.search(
            self.client(),
            query,
            room_id,
            limit,
        ))
    }

    /// How much of a room's history `search_messages` covers.
    pub fn search_coverage(&self, room_id: &str) -> Result<SearchCoverage> {
        let room = self.room(room_id)?;
        self.runtime
            .block_on_large_stack(self.search_index.coverage(&room))
    }

    /// Extend `search_messages` to the next page of a room's history.
    pub fn search_older_messages(&self, room_id: &str) -> Result<SearchCoverage> {
        self.follow_messages()?;
        let room = self.room(room_id)?;
        self.runtime
            .block_on_large_stack(self.search_index.search_older(&room))
    }

    /// Perform a single sync cycle. Useful for tests and initial sync.
    pub fn sync_once(&self) -> Result<()> {
        self.follow_messages()?;
        tracing::debug!("sync_once starting");
        let result = self
            .runtime
            .block_on_large_stack(self.sync_manager.sync_once(self.client()));
        match &result {
            Ok(()) => tracing::debug!("sync_once completed"),
            Err(e) => tracing::warn!("sync_once failed: {e}"),
        }
        result
    }

    /// Start a persistent sync loop in the background.
    /// The listener is called after each successful sync response.
    /// Uses long-polling (30s timeout) instead of periodic polling.
    pub fn start_sync(&self, listener: Arc<dyn SyncListener>) -> Result<()> {
        self.follow_messages()?;
        self.sync_manager.start_persistent_sync(
            self.client().clone(),
            &self.runtime,
            self.search_index.subscribe_to_decrypted(),
            listener,
        )
    }

    /// Stop the persistent sync loop.
    pub fn stop_sync(&self) {
        self.sync_manager.stop();
    }

    /// Check if sync is currently running.
    pub fn is_syncing(&self) -> bool {
        self.sync_manager.is_running()
    }

    // -- Timeline (active room) --

    /// Start (or restart) the matrix-sdk Timeline subscription for `room_id`.
    /// Emits an initial snapshot of the room's messages immediately, then a
    /// fresh full snapshot to `listener` on every subsequent change (new
    /// messages, edits, redactions, reactions, decryption retries, local
    /// echoes). Replaces any previously-active timeline.
    pub fn start_timeline(&self, room_id: &str, listener: Arc<dyn TimelineListener>) -> Result<()> {
        self.follow_messages()?;
        self.timeline_manager
            .start(self.client(), &self.runtime, room_id, listener)
    }

    /// Stop the active timeline subscription, if any. Idempotent.
    pub fn stop_timeline(&self) {
        self.timeline_manager.stop(&self.runtime);
        self.pinned_timeline.stop(&self.runtime);
        self.thread_timeline.stop(&self.runtime);
    }

    /// Whether a timeline is currently active for `room_id`.
    pub fn is_timeline_active(&self, room_id: &str) -> bool {
        self.timeline_manager.is_active(room_id)
    }

    /// Load older history in the active room. New items arrive via the timeline
    /// snapshot. Returns `true` if the start of the room has been reached.
    pub fn paginate_timeline_back(&self, room_id: &str, num_events: u16) -> Result<bool> {
        self.timeline_manager
            .paginate_back(&self.runtime, room_id, None, num_events)
    }

    /// Show the open room around `event_id` instead of its latest messages.
    /// `start_timeline` goes back to those. If the event is in a thread,
    /// nothing changes, and the thread's first message is returned.
    pub fn start_timeline_at(
        &self,
        room_id: &str,
        event_id: &str,
        listener: Arc<dyn TimelineListener>,
    ) -> Result<Option<String>> {
        self.follow_messages()?;
        let thread = self.timeline_manager.start_at(
            self.client(),
            &self.runtime,
            room_id,
            event_id,
            listener,
        )?;
        Ok(thread.map(|root| root.to_string()))
    }

    /// Follow the thread that starts with `root`, next to the open room. Any
    /// message can start one. Ends with `stop_thread` or `stop_timeline`.
    pub fn start_thread(
        &self,
        room_id: &str,
        root: &str,
        listener: Arc<dyn TimelineListener>,
    ) -> Result<()> {
        self.follow_messages()?;
        let root_event_id = parse_event_id(root)?;
        self.thread_timeline.start_focused(
            self.client(),
            &self.runtime,
            room_id,
            TimelineFocus::Thread {
                thread_id: root_event_id,
            },
            listener,
        )
    }

    pub fn stop_thread(&self) {
        self.thread_timeline.stop(&self.runtime);
    }

    /// Load older messages of the open thread. Returns `true` once its first
    /// one is loaded.
    pub fn paginate_thread_back(&self, room_id: &str, root: &str, num_events: u16) -> Result<bool> {
        self.thread_timeline
            .paginate_back(&self.runtime, room_id, Some(root), num_events)
    }

    /// The timeline of the open thread if one is given, else of the room.
    fn timeline(&self, thread: Option<&str>) -> &TimelineManager {
        match thread {
            Some(_) => &self.thread_timeline,
            None => &self.timeline_manager,
        }
    }

    /// The newest message this device knows of in a room, threads included.
    pub fn latest_message_id(&self, room_id: &str) -> Result<Option<String>> {
        let room = self.room(room_id)?;
        self.runtime.block_on_large_stack(async {
            let events = loaded_events(&room).await?;
            let newest = events.iter().rev().find(|event| {
                matches!(
                    event.kind.event_type().as_deref(),
                    Some("m.room.message" | "m.room.encrypted" | "m.sticker")
                )
            });
            Ok(newest
                .and_then(|event| event.event_id())
                .map(|id| id.to_string()))
        })
    }

    /// Load newer messages after `start_timeline_at`. Returns `true` once the
    /// latest message is loaded.
    pub fn paginate_timeline_forward(&self, room_id: &str, num_events: u16) -> Result<bool> {
        self.timeline_manager
            .paginate_forward(&self.runtime, room_id, num_events)
    }

    /// Follow the open room's pinned messages, oldest first. The SDK doesn't
    /// always notice an unpinned one: check against
    /// `RoomInfo::pinned_event_ids`. Ends with `stop_timeline`.
    pub fn start_pinned_timeline(
        &self,
        room_id: &str,
        listener: Arc<dyn TimelineListener>,
    ) -> Result<()> {
        self.follow_messages()?;
        self.pinned_timeline.start_focused(
            self.client(),
            &self.runtime,
            room_id,
            TimelineFocus::PinnedEvents,
            listener,
        )
    }

    /// Pin a message for everyone in the room, or unpin it.
    pub fn set_message_pinned(&self, room_id: &str, event_id: &str, pinned: bool) -> Result<()> {
        let room = self.room(room_id)?;
        let event_id = EventId::parse(event_id).map_err(|e| ParlotteError::Room {
            message: format!("invalid event ID: {e}"),
        })?;
        self.runtime.block_on_large_stack(async {
            // The event holds the whole list. So change it one message at a
            // time, and start from what the server has: the synced list may be
            // out of date, and sending that would undo the last change.
            let _changing = self.changing_pins.lock().await;
            let failed = |e: matrix_sdk::Error| ParlotteError::Room {
                message: format!("failed to change the pinned messages: {e}"),
            };
            let current = room.load_pinned_events().await.map_err(failed)?;
            let mut pins = current.unwrap_or_default();
            if pins.contains(&event_id) == pinned {
                return Ok(());
            }
            if pinned {
                pins.push(event_id);
            } else {
                pins.retain(|pin| *pin != event_id);
            }
            room.send_state_event(RoomPinnedEventsEventContent::new(pins))
                .await
                .map_err(failed)?;
            Ok(())
        })
    }

    /// Whether the user may pin messages in this room.
    pub fn can_pin_messages(&self, room_id: &str) -> Result<bool> {
        let room = self.room(room_id)?;
        self.runtime.block_on_large_stack(async {
            let levels = room.power_levels_or_default().await;
            Ok(levels.user_can_send_state(room.own_user_id(), StateEventType::RoomPinnedEvents))
        })
    }

    fn room(&self, room_id: &str) -> Result<Room> {
        let room_id = RoomId::parse(room_id).map_err(|e| ParlotteError::Room {
            message: format!("invalid room ID: {e}"),
        })?;
        self.client()
            .get_room(&room_id)
            .ok_or_else(|| ParlotteError::Room {
                message: format!("room {room_id} not found"),
            })
    }

    /// The first event at or after a time, or the last one before it. `None`
    /// if the server knows of neither.
    pub fn event_at_time(&self, room_id: &str, timestamp_ms: u64) -> Result<Option<EventAtTime>> {
        let room = self.room(room_id)?;
        let time = |ms: u64| {
            UInt::try_from(ms)
                .map(MilliSecondsSinceUnixEpoch)
                .map_err(|e| ParlotteError::Room {
                    message: format!("invalid time: {e}"),
                })
        };
        time(timestamp_ms)?;
        self.runtime.block_on_large_stack(async {
            for direction in [Direction::Forward, Direction::Backward] {
                let mut from = timestamp_ms;
                let mut thread = None;
                // Replies in threads aren't in the room's timeline.
                for _ in 0..MAX_THREADED_AT_TIME {
                    let request = get_event_by_timestamp::v1::Request::new(
                        room.room_id().to_owned(),
                        time(from)?,
                        direction,
                    );
                    let found = match self.client().send(request).await {
                        Ok(found) => found,
                        Err(e) if e.client_api_error_kind() == Some(&ErrorKind::NotFound) => break,
                        Err(e) => {
                            return Err(ParlotteError::Network {
                                message: format!("failed to look up the date: {e}"),
                            })
                        }
                    };
                    let timestamp_ms = found.origin_server_ts.0.into();
                    let at = |event_id: &EventId| EventAtTime {
                        event_id: event_id.to_string(),
                        timestamp_ms,
                    };
                    match crate::timeline::thread_root(&room, &found.event_id).await {
                        None => return Ok(Some(at(&found.event_id))),
                        Some(root) => thread = Some(at(&root)),
                    }
                    from = match direction {
                        Direction::Forward => timestamp_ms + 1,
                        Direction::Backward => timestamp_ms.saturating_sub(1),
                    };
                }
                // Nothing but a busy thread: where it started, then.
                if thread.is_some() {
                    return Ok(thread);
                }
            }
            Ok(None)
        })
    }

    /// Send a plain-text message to the active room (local echo via timeline),
    /// or to `thread`, which has to be open.
    /// `mentions` are the user IDs to notify, `images` the custom emoji to
    /// put in place of their ":name:".
    pub fn timeline_send_message(
        &self,
        room_id: &str,
        thread: Option<&str>,
        body: &str,
        is_emote: bool,
        mentions: &[String],
        images: &[PackImage],
    ) -> Result<()> {
        self.timeline(thread).send_message(
            &self.runtime,
            room_id,
            thread,
            body,
            is_emote,
            mentions,
            images,
        )
    }

    /// Send a reply to `in_reply_to` in the active room (local echo). Notifies
    /// the author of that message as well as `mentions`.
    #[allow(clippy::too_many_arguments)]
    pub fn timeline_send_reply(
        &self,
        room_id: &str,
        thread: Option<&str>,
        in_reply_to: &str,
        body: &str,
        is_emote: bool,
        mentions: &[String],
        images: &[PackImage],
    ) -> Result<()> {
        self.timeline(thread).send_reply(
            &self.runtime,
            room_id,
            thread,
            in_reply_to,
            body,
            is_emote,
            mentions,
            images,
        )
    }

    /// Send a sticker to the active room or thread (local echo).
    pub fn timeline_send_sticker(
        &self,
        room_id: &str,
        thread: Option<&str>,
        in_reply_to: Option<&str>,
        image: &PackImage,
    ) -> Result<()> {
        self.timeline(thread)
            .send_sticker(&self.runtime, room_id, thread, in_reply_to, image)
    }

    /// The custom emoji and stickers that can be sent in a room.
    pub fn image_packs(&self, room_id: &str) -> Result<Vec<ImagePack>> {
        let room = self.room(room_id)?;
        let client = self.client();
        Ok(self
            .runtime
            .block_on_large_stack(async { crate::image_packs::load(client, &room).await }))
    }

    /// Toggle a reaction on a message in the active room (local echo).
    pub fn timeline_toggle_reaction(
        &self,
        room_id: &str,
        thread: Option<&str>,
        target_event_id: &str,
        key: &str,
    ) -> Result<()> {
        self.timeline(thread)
            .toggle_reaction(&self.runtime, room_id, thread, target_event_id, key)
    }

    /// Access the underlying matrix_sdk::Client (for advanced usage / tests).
    pub fn inner(&self) -> &Client {
        self.client()
    }

    /// Create a room with the given name. Returns the room ID.
    /// If `is_public` is true, the room is listed in the directory and anyone can join.
    pub fn create_room(&self, name: &str, is_public: bool) -> Result<String> {
        use matrix_sdk::ruma::api::client::room::create_room::v3::Request as CreateRoomRequest;
        use matrix_sdk::ruma::api::client::room::Visibility;
        use matrix_sdk::ruma::events::room::encryption::RoomEncryptionEventContent;
        use matrix_sdk::ruma::events::EmptyStateKey;
        use matrix_sdk::ruma::events::InitialStateEvent;

        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let mut request = CreateRoomRequest::new();
            request.name = Some(name.to_owned());

            if is_public {
                request.visibility = Visibility::Public;
                request.preset = Some(
                    matrix_sdk::ruma::api::client::room::create_room::v3::RoomPreset::PublicChat,
                );
            } else {
                // Private rooms are encrypted by default
                let encryption_content = RoomEncryptionEventContent::with_recommended_defaults();
                let encryption_event = InitialStateEvent::new(EmptyStateKey, encryption_content);
                request.initial_state.push(encryption_event.to_raw_any());
            }

            let response = client
                .create_room(request)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to create room: {e}"),
                })?;

            Ok(response.room_id().to_string())
        })
    }

    /// Create a direct-message room with another user. The SDK creates an
    /// encrypted 1:1 room, invites the user, and tags it `m.direct` so it
    /// sorts into the Direct-messages section. Returns the new room ID.
    pub fn create_dm(&self, user_id: &str) -> Result<String> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let user_id =
                matrix_sdk::ruma::UserId::parse(user_id).map_err(|e| ParlotteError::Room {
                    message: format!("invalid user ID: {e}"),
                })?;

            // Reuse an existing DM with this user instead of creating a
            // duplicate — `create_dm` always makes a new room, so without this
            // a second invocation (or a DM the user already has) produces two
            // rooms for the same person.
            if let Some(room) = client.get_dm_room(&user_id) {
                return Ok(room.room_id().to_string());
            }

            let room = client
                .create_dm(&user_id)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to create direct message: {e}"),
                })?;

            Ok(room.room_id().to_string())
        })
    }

    /// Search the homeserver's user directory. Returns users the server is
    /// willing to surface (people you share rooms with, plus public profiles
    /// depending on server config). `limit` caps the number of results.
    pub fn search_users(&self, term: &str, limit: u64) -> Result<Vec<UserSearchResult>> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let response =
                client
                    .search_users(term, limit)
                    .await
                    .map_err(|e| ParlotteError::Network {
                        message: format!("user search failed: {e}"),
                    })?;

            Ok(response
                .results
                .into_iter()
                .map(|u| UserSearchResult {
                    user_id: u.user_id.to_string(),
                    display_name: u.display_name,
                    avatar_url: u.avatar_url.map(|m| m.to_string()),
                })
                .collect())
        })
    }

    /// Look through the server's public room directory, a page at a time:
    /// up to `limit` rooms whose name, topic or address contains `search`
    /// (all of them when it's blank), continuing from `since`, the previous
    /// page's `next_batch`.
    pub fn public_rooms(
        &self,
        search: &str,
        since: Option<&str>,
        limit: u32,
    ) -> Result<PublicRoomsPage> {
        use matrix_sdk::ruma::api::client::directory::get_public_rooms_filtered::v3::Request;

        let search = search.trim();
        let mut request = Request::new();
        request.limit = Some(limit.into());
        request.since = since.map(ToOwned::to_owned);
        request.filter.generic_search_term = (!search.is_empty()).then(|| search.to_owned());

        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let response =
                client
                    .public_rooms_filtered(request)
                    .await
                    .map_err(|e| ParlotteError::Room {
                        message: format!("failed to fetch public rooms: {e}"),
                    })?;

            let rooms = response
                .chunk
                .into_iter()
                .map(|r| PublicRoomInfo {
                    id: r.room_id.to_string(),
                    name: r.name,
                    topic: r.topic,
                    member_count: r.num_joined_members.into(),
                    alias: r.canonical_alias.map(|a| a.to_string()),
                })
                .collect();
            Ok(PublicRoomsPage {
                rooms,
                next_batch: response.next_batch,
            })
        })
    }

    /// Invite a user to a room.
    pub fn invite_user(&self, room_id: &str, user_id: &str) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let user_id =
                matrix_sdk::ruma::UserId::parse(user_id).map_err(|e| ParlotteError::Room {
                    message: format!("invalid user ID: {e}"),
                })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            tracing::debug!(%user_id, %room_id, "inviting user to room");
            room.invite_user_by_id(&user_id)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to invite user: {e}"),
                })?;

            tracing::debug!(%user_id, %room_id, "invite sent successfully");
            Ok(())
        })
    }

    /// Explicitly shut down, dropping the inner client within the tokio runtime.
    /// This prevents panics from deadpool's connection pool cleanup.
    pub fn shutdown(self) {
        // Drop is implemented below to handle this automatically.
        drop(self);
    }

    /// Join a room by its ID or alias. Returns its ID.
    pub fn join_room(&self, room: &str) -> Result<String> {
        let room = RoomOrAliasId::parse(room).map_err(|e| ParlotteError::Room {
            message: format!("invalid room ID: {e}"),
        })?;
        self.runtime.block_on_large_stack(async {
            let invited = self.client().invited_rooms();
            let joined = self
                .client()
                .join_room_by_id_or_alias(&room, &[])
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to join room: {e}"),
                })?;
            if invited.iter().any(|r| r.room_id() == joined.room_id()) {
                if let Err(e) = mark_invite_read(&joined).await {
                    tracing::warn!("failed to mark the invite as read: {e}");
                }
            }
            Ok(joined.room_id().to_string())
        })
    }

    /// Leave a room by its ID.
    pub fn leave_room(&self, room_id: &str) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            room.leave().await.map_err(|e| ParlotteError::Room {
                message: format!("failed to leave room: {e}"),
            })?;

            Ok(())
        })
    }

    /// Set a member's power level. Typical values: 0 (member), 50 (moderator),
    /// 100 (admin). Requires the current user to have a higher power level than
    /// the target's current and target levels.
    pub fn set_user_power_level(&self, room_id: &str, user_id: &str, level: i64) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let user_id =
                matrix_sdk::ruma::UserId::parse(user_id).map_err(|e| ParlotteError::Room {
                    message: format!("invalid user ID: {e}"),
                })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            let level =
                matrix_sdk::ruma::Int::try_from(level).map_err(|e| ParlotteError::Room {
                    message: format!("power level out of range: {e}"),
                })?;

            tracing::debug!(%user_id, %room_id, %level, "setting user power level");
            room.update_power_levels(vec![(user_id.as_ref(), level)])
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to set power level: {e}"),
                })?;

            Ok(())
        })
    }

    /// Kick a user from a room. Reason is optional and shown to the kicked user.
    pub fn kick_user(&self, room_id: &str, user_id: &str, reason: Option<String>) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let user_id =
                matrix_sdk::ruma::UserId::parse(user_id).map_err(|e| ParlotteError::Room {
                    message: format!("invalid user ID: {e}"),
                })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            tracing::debug!(%user_id, %room_id, "kicking user");
            room.kick_user(&user_id, reason.as_deref())
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to kick user: {e}"),
                })?;

            Ok(())
        })
    }

    /// Ban a user from a room. Reason is optional.
    pub fn ban_user(&self, room_id: &str, user_id: &str, reason: Option<String>) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let user_id =
                matrix_sdk::ruma::UserId::parse(user_id).map_err(|e| ParlotteError::Room {
                    message: format!("invalid user ID: {e}"),
                })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            tracing::debug!(%user_id, %room_id, "banning user");
            room.ban_user(&user_id, reason.as_deref())
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to ban user: {e}"),
                })?;

            Ok(())
        })
    }

    /// Unban a previously-banned user.
    pub fn unban_user(&self, room_id: &str, user_id: &str, reason: Option<String>) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let user_id =
                matrix_sdk::ruma::UserId::parse(user_id).map_err(|e| ParlotteError::Room {
                    message: format!("invalid user ID: {e}"),
                })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            tracing::debug!(%user_id, %room_id, "unbanning user");
            room.unban_user(&user_id, reason.as_deref())
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to unban user: {e}"),
                })?;

            Ok(())
        })
    }

    /// Send a read receipt for the given event in a room.
    pub fn send_read_receipt(&self, room_id: &str, event_id: &str) -> Result<()> {
        use matrix_sdk::ruma::OwnedEventId;

        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            let event_id: OwnedEventId =
                event_id
                    .try_into()
                    .map_err(|e: matrix_sdk::ruma::IdParseError| ParlotteError::Room {
                        message: format!("invalid event ID: {e}"),
                    })?;

            room.send_single_receipt(ReceiptType::Read, ReceiptThread::Unthreaded, event_id)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to send read receipt: {e}"),
                })?;

            Ok(())
        })
    }

    async fn presences(&self, user_ids: &[OwnedUserId]) -> HashMap<OwnedUserId, Presence> {
        if !self.sync_manager.has_synced() {
            return HashMap::new();
        }
        known_presences(self.client(), user_ids).await
    }

    /// Tell others whether the user is around, with every sync that follows, and
    /// also right away if `now`. `None` shows them as offline while they are
    /// connected. A new client says `Online`, so to say anything else from the
    /// start, call this before the first sync.
    pub fn set_presence(&self, presence: Option<Presence>, now: bool) -> Result<()> {
        let state = match presence {
            Some(Presence::Online) => PresenceState::Online,
            Some(Presence::Away) => PresenceState::Unavailable,
            None => PresenceState::Offline,
        };
        self.runtime.block_on_large_stack(async {
            self.client()
                .set_presence(state, None, now)
                .await
                .map_err(|e| ParlotteError::Network {
                    message: format!("failed to set presence: {e}"),
                })
        })
    }

    /// Send a typing notice for the given room.
    /// The SDK internally debounces repeated calls with `is_typing: true`.
    pub fn send_typing_notice(&self, room_id: &str, is_typing: bool) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            room.typing_notice(is_typing)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to send typing notice: {e}"),
                })?;

            Ok(())
        })
    }

    /// Upload an attachment and post it as a message to the given room.
    ///
    /// `mime_type` must be a valid media type string (e.g. `"image/png"`). When
    /// the mime's top-level type is `image`, the attachment is sent as
    /// `m.image` with the provided dimensions; otherwise it is sent as
    /// `m.file`.
    ///
    /// `thread`: the first message of the thread to send it to. Returns the
    /// event ID assigned by the server.
    #[allow(clippy::too_many_arguments)]
    pub fn send_attachment(
        &self,
        room_id: &str,
        thread: Option<&str>,
        filename: &str,
        mime_type: &str,
        data: Vec<u8>,
        width: Option<u32>,
        height: Option<u32>,
    ) -> Result<String> {
        use matrix_sdk::attachment::{BaseFileInfo, BaseImageInfo};

        let mime: mime::Mime =
            mime_type
                .parse()
                .map_err(|e: mime::FromStrError| ParlotteError::Room {
                    message: format!("invalid MIME type {mime_type:?}: {e}"),
                })?;

        let size_uint = UInt::new(data.len() as u64);
        let info = if mime.type_() == mime::IMAGE {
            AttachmentInfo::Image(BaseImageInfo {
                width: width.map(UInt::from),
                height: height.map(UInt::from),
                size: size_uint,
                blurhash: None,
                is_animated: None,
            })
        } else {
            AttachmentInfo::File(BaseFileInfo { size: size_uint })
        };
        let reply = thread.map(in_thread).transpose()?;
        self.send_media(room_id, reply, filename, &mime, data, info)
    }

    /// Send a voice message that every Matrix client can play. `recording` is
    /// Opus in a CAF file, `waveform` its levels over time, from 0 to 1.
    pub fn send_voice_message(
        &self,
        room_id: &str,
        thread: Option<&str>,
        in_reply_to: Option<&str>,
        recording: &[u8],
        duration_ms: u64,
        waveform: &[f32],
    ) -> Result<String> {
        use matrix_sdk::attachment::BaseAudioInfo;

        let data = crate::voice::ogg_from_caf(recording)?;
        let info = AttachmentInfo::Voice(BaseAudioInfo {
            duration: Some(std::time::Duration::from_millis(duration_ms)),
            size: UInt::new(data.len() as u64),
            waveform: Some(crate::voice::resample(waveform, 100)),
        });
        let mime = "audio/ogg".parse().expect("a valid type");
        let reply = match in_reply_to {
            Some(event_id) => Some(Reply {
                event_id: parse_event_id(event_id)?,
                enforce_thread: match thread {
                    Some(_) => EnforceThread::Threaded(ReplyWithinThread::Yes),
                    None => EnforceThread::MaybeThreaded,
                },
                add_mentions: AddMentions::Yes,
            }),
            None => thread.map(in_thread).transpose()?,
        };
        self.send_media(room_id, reply, "Voice message", &mime, data, info)
    }

    fn send_media(
        &self,
        room_id: &str,
        reply: Option<Reply>,
        filename: &str,
        mime: &mime::Mime,
        data: Vec<u8>,
        info: AttachmentInfo,
    ) -> Result<String> {
        let room = self.room(room_id)?;
        self.runtime.block_on_large_stack(async {
            let config = AttachmentConfig::new().info(info).reply(reply);
            let response = room
                .send_attachment(filename.to_owned(), mime, data, config)
                .await
                .map_err(|e| ParlotteError::Room {
                    message: format!("failed to send attachment: {e}"),
                })?;

            Ok(response.event_id.to_string())
        })
    }

    /// Download the raw bytes of a media item.
    ///
    /// `media_source` is the serialised `MediaSource` JSON produced by
    /// `extract_media_info`. It may represent either a plain mxc:// URI or an
    /// encrypted file (with decryption keys), so encrypted-room media is
    /// handled transparently.
    ///
    /// For backwards-compatibility a bare `mxc://` URI string is also accepted.
    pub fn download_media(&self, media_source: &str) -> Result<Vec<u8>> {
        let source = parse_media_source(media_source)?;
        self.runtime
            .block_on_large_stack(self.fetch_media(source, MediaFormat::File))
    }

    /// Download a small version of an image, at least `pixels` wide or high
    /// if it's that large; the image itself if there's no such version, as for
    /// encrypted ones. Gives up after a minute.
    pub fn download_thumbnail(&self, media_source: &str, pixels: u32) -> Result<Vec<u8>> {
        let source = parse_media_source(media_source)?;
        let settings = MediaThumbnailSettings::new(pixels.into(), pixels.into());
        self.runtime.block_on_large_stack(async {
            let download = async {
                let format = MediaFormat::Thumbnail(settings);
                match self.fetch_media(source.clone(), format).await {
                    Ok(image) => Ok(image),
                    Err(_) => self.fetch_media(source, MediaFormat::File).await,
                }
            };
            tokio::time::timeout(std::time::Duration::from_secs(60), download)
                .await
                .unwrap_or_else(|_| {
                    Err(ParlotteError::Network {
                        message: "the image took too long".to_owned(),
                    })
                })
        })
    }

    async fn fetch_media(&self, source: MediaSource, format: MediaFormat) -> Result<Vec<u8>> {
        let request = MediaRequestParameters { source, format };
        self.client()
            .media()
            .get_media_content(&request, true)
            .await
            .map_err(|e| ParlotteError::Room {
                message: format!("failed to download media: {e}"),
            })
    }

    /// Ask the homeserver about a link in a room; `None` if there is nothing
    /// to show. Refused in encrypted rooms, whose links stay private.
    pub fn url_preview(
        &self,
        room_id: &str,
        url: &str,
    ) -> Result<Option<crate::url_preview::UrlPreview>> {
        let room = self.room(room_id)?;
        self.runtime
            .block_on_large_stack(crate::url_preview::fetch(self.client(), &room, url))
    }

    /// Get the list of members in a room.
    pub fn room_members(&self, room_id: &str) -> Result<Vec<RoomMemberInfo>> {
        use matrix_sdk::RoomMemberships;

        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            let room = client
                .get_room(room_id)
                .ok_or_else(|| ParlotteError::Room {
                    message: format!("room {room_id} not found"),
                })?;

            let members =
                room.members(RoomMemberships::JOIN)
                    .await
                    .map_err(|e| ParlotteError::Room {
                        message: format!("failed to fetch members: {e}"),
                    })?;

            let user_ids: Vec<_> = members.iter().map(|m| m.user_id().to_owned()).collect();
            let presences = self.presences(&user_ids).await;

            Ok(members
                .into_iter()
                .map(|m| RoomMemberInfo {
                    presence: presences.get(m.user_id()).copied(),
                    user_id: m.user_id().to_string(),
                    display_name: m.display_name().map(|s| s.to_owned()),
                    avatar_url: m.avatar_url().map(|u| u.to_string()),
                    power_level: match m.power_level() {
                        matrix_sdk::ruma::events::room::power_levels::UserPowerLevel::Int(n) => {
                            n.into()
                        }
                        _ => 100,
                    },
                    role: match m.suggested_role_for_power_level() {
                        matrix_sdk::room::RoomMemberRole::Creator
                        | matrix_sdk::room::RoomMemberRole::Administrator => "admin".to_owned(),
                        matrix_sdk::room::RoomMemberRole::Moderator => "moderator".to_owned(),
                        _ => "member".to_owned(),
                    },
                })
                .collect())
        })
    }

    /// Get the current recovery (key backup + secret storage) state.
    pub fn recovery_state(&self) -> RecoveryState {
        self.client().encryption().recovery().state().into()
    }

    /// Check whether the current session is the only device owning the
    /// cross-signing secrets. Used to warn the user before logout that
    /// they'll lose access to encrypted history if they haven't set up
    /// key backup. Returns `None` if the answer can't be determined
    /// (e.g. cross-signing isn't set up yet).
    pub fn is_last_device(&self) -> Result<Option<bool>> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            client
                .encryption()
                .recovery()
                .is_last_device()
                .await
                .map(Some)
                .or(Ok(None))
        })
    }

    /// Enable recovery: bootstraps cross-signing (if not already done),
    /// creates a server-side key backup, and a new secret storage key.
    /// Returns the base58 recovery key the user must save.
    ///
    /// If `passphrase` is provided, recovery can be unlocked with either the
    /// key or the passphrase.
    ///
    /// Bootstrapping cross-signing may require user-interactive auth (UIA).
    /// If the server demands it, this returns a `ParlotteError::Auth` error
    /// with a message describing the UIA challenge — callers should surface
    /// that and (for password logins) retry after re-entering the password.
    pub fn enable_recovery(&self, passphrase: Option<&str>) -> Result<String> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            client
                .encryption()
                .bootstrap_cross_signing(None)
                .await
                .map_err(|e| {
                    if e.as_uiaa_response().is_some() {
                        ParlotteError::Auth {
                            message: format!(
                                "server requires re-authentication to set up encryption: {e}"
                            ),
                        }
                    } else {
                        ParlotteError::Unknown {
                            message: format!("failed to bootstrap cross-signing: {e}"),
                        }
                    }
                })?;

            let recovery = client.encryption().recovery();
            let enable = if let Some(p) = passphrase {
                recovery
                    .enable()
                    .with_passphrase(p)
                    .wait_for_backups_to_upload()
            } else {
                recovery.enable().wait_for_backups_to_upload()
            };
            let key = enable.await.map_err(|e| ParlotteError::Unknown {
                message: format!("failed to enable recovery: {e}"),
            })?;

            // `enable()` can return Ok with state still Incomplete if the
            // cross-signing secrets weren't locally cached (e.g. another
            // device set them up). Treat that as a failure so the UI doesn't
            // silently claim success.
            let state: RecoveryState = recovery.state().into();
            if !matches!(state, RecoveryState::Enabled) {
                return Err(ParlotteError::Unknown {
                    message: format!(
                        "recovery enable finished but state is {state:?}. \
                         This usually means cross-signing secrets are missing \
                         from this session — sign in on a device that has them \
                         and try again, or enter the existing recovery key."
                    ),
                });
            }
            Ok(key)
        })
    }

    /// Disable recovery: tears down the server-side key backup and clears the
    /// default secret storage key.
    pub fn disable_recovery(&self) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            client
                .encryption()
                .recovery()
                .disable()
                .await
                .map_err(|e| ParlotteError::Unknown {
                    message: format!("failed to disable recovery: {e}"),
                })
        })
    }

    /// Use a recovery key (or passphrase) to import secrets into this device.
    /// Call this after logging in on a new device when `recovery_state` is
    /// `Incomplete`.
    pub fn recover(&self, recovery_key: &str) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let recovery = client.encryption().recovery();
            // A failure here almost always means the key didn't open secret
            // storage — i.e. it's the wrong key or has a typo. Surface that
            // plainly so the UI can distinguish "bad key" from "key fine but
            // backup incomplete" (the state check below).
            recovery
                .recover(recovery_key)
                .await
                .map_err(|_| ParlotteError::Auth {
                    message: "That recovery key wasn't accepted. Check for typos \
                              (it's four-letter groups) and try again."
                        .to_string(),
                })?;

            // `recover()` can return Ok after "opening" secret storage even
            // if SSSS doesn't actually contain the cross-signing secrets
            // (e.g. an earlier enable finished before cross-signing was
            // bootstrapped, leaving an empty SSSS on the server). The key
            // works, but nothing useful gets imported.
            let state: RecoveryState = recovery.state().into();
            if !matches!(state, RecoveryState::Enabled) {
                return Err(ParlotteError::Unknown {
                    message: format!(
                        "recovery key accepted but state is {state:?}. \
                         Your server-side backup is missing cross-signing \
                         secrets — this usually means a previous setup \
                         didn't complete. You'll need to reset recovery \
                         (this requires re-authenticating with your password)."
                    ),
                });
            }

            // Backfill keys for history we already hold. The backup download
            // strategy fetches a key when an event *fails* to decrypt — but on
            // a new device those failures happened right after login, before
            // the key was entered and backups were enabled, and the SDK drops
            // such requests ("backups are not enabled") without retrying. So
            // fetch each encrypted room's keys now; the Timeline re-decrypts
            // as they land. Best-effort: recovery itself already succeeded.
            for room in client.joined_rooms() {
                // `latest_*`: on a fresh device the cached state can still be
                // `Unknown`, which would silently skip the room.
                let encrypted = matches!(
                    room.latest_encryption_state().await,
                    Ok(matrix_sdk::EncryptionState::Encrypted)
                );
                if !encrypted {
                    continue;
                }
                match client
                    .encryption()
                    .backups()
                    .download_room_keys_for_room(room.room_id())
                    .await
                {
                    Ok(()) => tracing::debug!(room = %room.room_id(), "downloaded backup keys"),
                    Err(e) => {
                        tracing::warn!(room = %room.room_id(), "backup key download failed: {e}")
                    }
                }
            }
            Ok(())
        })
    }

    /// Download all of a room's megolm keys from the server-side key backup.
    /// matrix-sdk downloads keys on demand in the background when it hits an
    /// undecryptable event, but already-fetched history isn't retroactively
    /// re-decrypted — so after recovery (or when a room shows "unable to
    /// decrypt" events) call this, then re-fetch the room, to retroactively
    /// decrypt history.
    pub fn download_room_keys(&self, room_id: &str) -> Result<()> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let room_id = <&RoomId>::try_from(room_id).map_err(|e| ParlotteError::Room {
                message: format!("invalid room ID: {e}"),
            })?;

            client
                .encryption()
                .backups()
                .download_room_keys_for_room(room_id)
                .await
                .map_err(|e| ParlotteError::Unknown {
                    message: format!("failed to download room keys from backup: {e}"),
                })
        })
    }

    /// Rotate the recovery key. Generates a fresh recovery key, re-keys secret
    /// storage, and re-uploads the secrets under it — keeping the existing
    /// cross-signing identity and key backup. The previous recovery key stops
    /// working. Use this when the old key was lost or is stale (e.g. it
    /// predates the current backup). Returns the new key to show once.
    pub fn reset_recovery_key(&self) -> Result<String> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            client
                .encryption()
                .recovery()
                .reset_key()
                .await
                .map_err(|e| ParlotteError::Unknown {
                    message: format!("failed to reset recovery key: {e}"),
                })
        })
    }

    /// Start a cross-signing identity reset (the "lost recovery key" path).
    ///
    /// Tears down the existing server-side backup + secret storage and begins
    /// the reset. If the server requires user-interactive approval, the handle
    /// is stashed on the client and this returns:
    ///
    /// - `Some(url)` for OAuth/MAS: the user must open this URL in a browser
    ///   and approve the reset, then the caller must invoke
    ///   `finish_reset_identity` to complete the exchange.
    /// - `None` if no approval was required: the reset is already complete
    ///   and a fresh recovery key was generated. The key is returned by a
    ///   follow-up call to `finish_reset_identity` (which is a no-op wait in
    ///   that case and just runs `enable_recovery`).
    ///
    /// Homeservers that only support UIAA (password re-auth) return an
    /// `Auth` error — parlotte's reset flow is MAS-shaped for now.
    pub fn begin_reset_identity(&self) -> Result<Option<String>> {
        let client = self.client();
        let active_reset = self.active_reset.clone();
        self.runtime.block_on_large_stack(async move {
            let handle = client
                .encryption()
                .recovery()
                .reset_identity()
                .await
                .map_err(|e| ParlotteError::Unknown {
                    message: format!("failed to start identity reset: {e}"),
                })?;

            let Some(handle) = handle else {
                // No auth required — the SDK already cleared the old backup
                // and re-enabled key backup. Callers still need to finish
                // to generate a fresh recovery key.
                *active_reset.lock().await = None;
                return Ok(None);
            };

            let url = match handle.auth_type() {
                CrossSigningResetAuthType::OAuth(info) => info.approval_url.to_string(),
                CrossSigningResetAuthType::Uiaa(_) => {
                    handle.cancel().await;
                    return Err(ParlotteError::Auth {
                        message: "this homeserver requires password re-authentication \
                                  to reset encryption; parlotte only supports the \
                                  OAuth (MAS) reset flow right now"
                            .to_owned(),
                    });
                }
            };

            *active_reset.lock().await = Some(handle);
            Ok(Some(url))
        })
    }

    /// Finish a reset started by `begin_reset_identity`.
    ///
    /// For the OAuth path this blocks until the user has approved the reset
    /// in their browser — the SDK polls the upload request until the server
    /// stops returning UIAA errors. After the cross-signing identity is
    /// uploaded, a fresh recovery key is generated and returned.
    ///
    /// Returns an error if no reset was started.
    pub fn finish_reset_identity(&self) -> Result<String> {
        let client = self.client();
        let active_reset = self.active_reset.clone();
        self.runtime.block_on_large_stack(async move {
            // Take the handle out of the mutex in its own scope so the guard is
            // dropped before the (potentially minutes-long) `reset(..)` await.
            // Holding it across the await would block `cancel_reset_identity`
            // from ever acquiring the lock to cancel.
            let handle = { active_reset.lock().await.take() };
            if let Some(handle) = handle {
                let CrossSigningResetAuthType::OAuth(info) = handle.auth_type() else {
                    return Err(ParlotteError::Auth {
                        message: "this reset can't be approved in a browser".to_owned(),
                    });
                };
                let auth = info.as_auth_data();
                handle.reset(auth).await.map_err(|e| ParlotteError::Auth {
                    message: format!("identity reset failed: {e}"),
                })?;
            }

            // Reset succeeded (or wasn't needed). Generate a fresh recovery
            // key so the user walks away with something they can actually
            // use on a new device.
            let recovery = client.encryption().recovery();
            let key = recovery
                .enable()
                .wait_for_backups_to_upload()
                .await
                .map_err(|e| ParlotteError::Unknown {
                    message: format!(
                        "identity reset succeeded but failed to enable fresh \
                         recovery: {e}"
                    ),
                })?;

            let state: RecoveryState = recovery.state().into();
            if !matches!(state, RecoveryState::Enabled) {
                return Err(ParlotteError::Unknown {
                    message: format!(
                        "identity reset finished but recovery state is {state:?} \
                         — the fresh backup didn't come up; try enabling \
                         recovery again."
                    ),
                });
            }
            Ok(key)
        })
    }

    /// Cancel an in-progress reset started by `begin_reset_identity`.
    /// Safe to call when no reset is in progress.
    pub fn cancel_reset_identity(&self) {
        let active_reset = self.active_reset.clone();
        self.runtime.block_on_large_stack(async move {
            if let Some(handle) = active_reset.lock().await.take() {
                handle.cancel().await;
            }
        });
    }

    // ---------- Device verification (cross-signing / SAS) ----------

    /// Register a listener and event handler for incoming verification
    /// requests. Must be called once after login/restore; safe to call again
    /// to replace the listener.
    pub fn set_verification_listener(&self, listener: Arc<dyn VerificationListener>) {
        use matrix_sdk::ruma::events::key::verification::request::ToDeviceKeyVerificationRequestEvent;

        let client = self.client().clone();
        let active = self.active_verification.clone();
        let listener_for_handler = listener.clone();

        let handle = self.runtime.block_on_large_stack(async move {
            client.add_event_handler(
                move |event: ToDeviceKeyVerificationRequestEvent, client: matrix_sdk::Client| {
                    let listener = listener_for_handler.clone();
                    let active = active.clone();
                    async move {
                        let flow_id = event.content.transaction_id.to_string();
                        let sender = event.sender;
                        let request = client
                            .encryption()
                            .get_verification_request(&sender, &flow_id)
                            .await;
                        if let Some(request) = request {
                            let info = verification::request_info(&request);
                            {
                                let mut guard = active.lock().await;
                                guard.request = Some(request);
                                guard.sas = None;
                            }
                            listener.on_verification_request(info);
                        } else {
                            tracing::warn!(
                                "received verification request event but get_verification_request returned None (flow_id={flow_id})"
                            );
                        }
                    }
                },
            )
        });

        // Remove a previously-registered handler so re-registration replaces
        // it rather than stacking duplicate handlers (each would fire its own
        // callback and pin an old listener object alive).
        if let Some(previous) = self.verification_handle.lock().unwrap().replace(handle) {
            self.client().remove_event_handler(previous);
        }
    }

    /// Start a self-verification flow: send a verification request to all our
    /// other devices. Returns the `VerificationRequestInfo`.
    pub fn request_self_verification(&self) -> Result<VerificationRequestInfo> {
        let client = self.client();
        let active = self.active_verification.clone();
        self.runtime.block_on_large_stack(async {
            let user_id = client.user_id().ok_or_else(|| ParlotteError::Auth {
                message: "not logged in".to_string(),
            })?;

            // On a fresh account cross-signing may not be bootstrapped yet.
            // Try to bootstrap without auth data first — this works on servers
            // that don't require UIAA for this endpoint (e.g. test instances,
            // or a fresh session within its grace window).
            client
                .encryption()
                .bootstrap_cross_signing_if_needed(None)
                .await
                .map_err(|e| ParlotteError::Unknown {
                    message: format!(
                        "could not bootstrap cross-signing: {e}. \
                         Enable encrypted backup first to set up cross-signing \
                         with your password."
                    ),
                })?;

            let identity = client
                .encryption()
                .get_user_identity(user_id)
                .await
                .map_err(|e| ParlotteError::Unknown {
                    message: format!("failed to fetch user identity: {e}"),
                })?
                .ok_or_else(|| ParlotteError::Unknown {
                    message: "own user identity unavailable after bootstrap".to_string(),
                })?;
            let request =
                identity
                    .request_verification()
                    .await
                    .map_err(|e| ParlotteError::Unknown {
                        message: format!("failed to request verification: {e}"),
                    })?;
            let info = verification::request_info(&request);
            let mut guard = active.lock().await;
            guard.request = Some(request);
            guard.sas = None;
            Ok(info)
        })
    }

    /// Accept an incoming verification request (receiver side).
    pub fn accept_verification(&self) -> Result<()> {
        let active = self.active_verification.clone();
        self.runtime.block_on_large_stack(async {
            let guard = active.lock().await;
            let request = guard
                .request
                .as_ref()
                .ok_or_else(|| ParlotteError::Unknown {
                    message: "no active verification to accept".to_string(),
                })?;
            request.accept().await.map_err(|e| ParlotteError::Unknown {
                message: format!("failed to accept verification: {e}"),
            })
        })
    }

    /// Transition the active verification into a SAS (emoji) flow.
    pub fn start_sas_verification(&self) -> Result<()> {
        let active = self.active_verification.clone();
        self.runtime.block_on_large_stack(async {
            let sas_opt = {
                let guard = active.lock().await;
                let request = guard
                    .request
                    .as_ref()
                    .ok_or_else(|| ParlotteError::Unknown {
                        message: "no active verification".to_string(),
                    })?;
                request
                    .start_sas()
                    .await
                    .map_err(|e| ParlotteError::Unknown {
                        message: format!("failed to start SAS: {e}"),
                    })?
            };
            let mut guard = active.lock().await;
            guard.sas = sas_opt;
            Ok(())
        })
    }

    /// Confirm the SAS emojis matched. Completes the verification on our side.
    pub fn confirm_sas_verification(&self) -> Result<()> {
        let active = self.active_verification.clone();
        self.runtime.block_on_large_stack(async {
            let guard = active.lock().await;
            let sas = guard.sas.as_ref().ok_or_else(|| ParlotteError::Unknown {
                message: "no SAS verification in progress".to_string(),
            })?;
            sas.confirm().await.map_err(|e| ParlotteError::Unknown {
                message: format!("failed to confirm SAS: {e}"),
            })
        })
    }

    /// Signal that the emojis did not match; cancels the verification.
    pub fn sas_mismatch(&self) -> Result<()> {
        let active = self.active_verification.clone();
        self.runtime.block_on_large_stack(async {
            let guard = active.lock().await;
            let sas = guard.sas.as_ref().ok_or_else(|| ParlotteError::Unknown {
                message: "no SAS verification in progress".to_string(),
            })?;
            sas.mismatch().await.map_err(|e| ParlotteError::Unknown {
                message: format!("failed to signal mismatch: {e}"),
            })
        })
    }

    /// Cancel the active verification request (or SAS if one was started).
    pub fn cancel_verification(&self) -> Result<()> {
        let active = self.active_verification.clone();
        self.runtime.block_on_large_stack(async {
            let guard = active.lock().await;
            if let Some(sas) = guard.sas.as_ref() {
                sas.cancel().await.map_err(|e| ParlotteError::Unknown {
                    message: format!("failed to cancel SAS: {e}"),
                })?;
            } else if let Some(request) = guard.request.as_ref() {
                request.cancel().await.map_err(|e| ParlotteError::Unknown {
                    message: format!("failed to cancel verification: {e}"),
                })?;
            }
            Ok(())
        })
    }

    /// Refresh the active verification's SAS handle from the request's
    /// transitioned state (call after each sync tick to surface emoji state).
    /// If the SAS was started by the other side (receiver flow), auto-accept
    /// it so the key-exchange can proceed.
    fn refresh_sas_from_request(&self) {
        let active = self.active_verification.clone();
        self.runtime.block_on_large_stack(async {
            let sas_to_accept = {
                let mut guard = active.lock().await;
                if guard.sas.is_some() {
                    None
                } else if let Some(request) = guard.request.as_ref() {
                    if let SdkRequestState::Transitioned { verification } = request.state() {
                        if let Some(sas) = verification.sas() {
                            guard.sas = Some(sas.clone());
                            if !sas.we_started() {
                                Some(sas)
                            } else {
                                None
                            }
                        } else {
                            None
                        }
                    } else {
                        None
                    }
                } else {
                    None
                }
            };

            if let Some(sas) = sas_to_accept {
                if let Err(e) = sas.accept().await {
                    tracing::warn!("failed to auto-accept SAS on receiver: {e}");
                }
            }
        });
    }

    /// Get the current state of the active verification, or `None` if there
    /// isn't one.
    pub fn verification_state(&self) -> Option<VerificationState> {
        // Opportunistically pick up a SAS that was created by the other side.
        self.refresh_sas_from_request();
        let active = self.active_verification.clone();
        self.runtime.block_on_large_stack(async {
            let guard = active.lock().await;
            guard.request.as_ref()?;
            verification::derive_state(&guard).ok()
        })
    }

    /// Clear the active verification (after completion / cancellation /
    /// dismissal from the UI).
    pub fn clear_verification(&self) {
        let active = self.active_verification.clone();
        self.runtime.block_on_large_stack(async {
            let mut guard = active.lock().await;
            guard.request = None;
            guard.sas = None;
        });
    }
}

/// Extract the plain-text body and optional HTML formatted body from a message type.
/// A single `m.replace` (edit) event collected while scanning a batch.
struct EditCandidate {
    body: String,
    formatted_body: Option<String>,
    sender: String,
}

/// Apply aggregated edits to their target messages. Per the Matrix spec an
/// edit is only valid when its sender matches the original event's sender —
/// servers do not filter cross-sender replacements out of `/messages`, so
/// skipping this check lets any room member rewrite anyone's message.
/// Candidates are newest-first; the first valid one per target wins, so a
/// spoofed newer "edit" can't shadow a legitimate older one.
fn apply_edits(messages: &mut [MessageInfo], mut edits: HashMap<String, Vec<EditCandidate>>) {
    for msg in messages.iter_mut() {
        let Some(candidates) = edits.remove(&msg.event_id) else {
            continue;
        };
        if let Some(edit) = candidates.into_iter().find(|e| e.sender == msg.sender) {
            msg.body = edit.body;
            msg.formatted_body = edit.formatted_body;
            msg.is_edited = true;
        }
    }
}

pub(crate) fn extract_body_and_formatted(
    msgtype: &matrix_sdk::ruma::events::room::message::MessageType,
) -> (String, Option<String>) {
    use matrix_sdk::ruma::events::room::message::MessageType;

    match msgtype {
        MessageType::Text(text) => {
            let formatted = text
                .formatted
                .as_ref()
                .filter(|f| {
                    f.format == matrix_sdk::ruma::events::room::message::MessageFormat::Html
                })
                .map(|f| f.body.clone());
            (text.body.clone(), formatted)
        }
        MessageType::Notice(notice) => {
            let formatted = notice
                .formatted
                .as_ref()
                .filter(|f| {
                    f.format == matrix_sdk::ruma::events::room::message::MessageFormat::Html
                })
                .map(|f| f.body.clone());
            (notice.body.clone(), formatted)
        }
        MessageType::Emote(emote) => {
            let formatted = emote
                .formatted
                .as_ref()
                .filter(|f| {
                    f.format == matrix_sdk::ruma::events::room::message::MessageFormat::Html
                })
                .map(|f| f.body.clone());
            (emote.body.clone(), formatted)
        }
        MessageType::Image(img) => (img.body.clone(), None),
        MessageType::File(file) => (file.body.clone(), None),
        MessageType::Video(video) => (video.body.clone(), None),
        MessageType::Audio(audio) => (audio.body.clone(), None),
        MessageType::Location(loc) => (loc.body.clone(), None),
        _ => ("[unsupported message]".to_owned(), None),
    }
}

/// Media metadata extracted from a message content.
///
/// Returns (source mxc URI, mime type, width, height, size). All fields are
/// `None` for non-media message types (text, notice, emote, location).
type MediaFields = (
    Option<String>,
    Option<String>,
    Option<u32>,
    Option<u32>,
    Option<u64>,
);

/// Reads what `serialize_source` wrote, or a plain mxc:// URI.
fn parse_media_source(source: &str) -> Result<MediaSource> {
    let source: MediaSource = serde_json::from_str(source)
        .unwrap_or_else(|_| MediaSource::Plain(OwnedMxcUri::from(source)));
    let uri = match &source {
        MediaSource::Plain(uri) => uri.as_str(),
        MediaSource::Encrypted(file) => file.url.as_str(),
    };
    if !uri.starts_with("mxc://") {
        return Err(ParlotteError::Room {
            message: format!("invalid mxc URI: {uri}"),
        });
    }
    Ok(source)
}

/// The full source, including the keys of encrypted files, so that
/// `download_media` can decrypt them.
fn serialize_source(source: &MediaSource) -> String {
    serde_json::to_string(source).unwrap_or_else(|_| match source {
        MediaSource::Plain(uri) => uri.to_string(),
        MediaSource::Encrypted(file) => file.url.to_string(),
    })
}

/// What a sticker shows, without where it's from.
pub(crate) fn sticker_message(content: &StickerEventContent) -> MessageInfo {
    MessageInfo {
        body: content.body.clone(),
        message_type: "sticker".to_owned(),
        media_source: Some(serialize_source(&content.source.clone().into())),
        media_mime_type: content.info.mimetype.clone(),
        media_width: content.info.width.map(|v| u64::from(v) as u32),
        media_height: content.info.height.map(|v| u64::from(v) as u32),
        media_size: content.info.size.map(u64::from),
        ..Default::default()
    }
}

pub(crate) fn extract_media_info(
    msgtype: &matrix_sdk::ruma::events::room::message::MessageType,
) -> MediaFields {
    use matrix_sdk::ruma::events::room::message::MessageType;

    match msgtype {
        MessageType::Image(img) => {
            let source = Some(serialize_source(&img.source));
            let (mime, w, h, size) = img
                .info
                .as_ref()
                .map(|i| {
                    (
                        i.mimetype.clone(),
                        i.width.map(|v| u64::from(v) as u32),
                        i.height.map(|v| u64::from(v) as u32),
                        i.size.map(u64::from),
                    )
                })
                .unwrap_or((None, None, None, None));
            (source, mime, w, h, size)
        }
        MessageType::File(file) => {
            let source = Some(serialize_source(&file.source));
            let (mime, size) = file
                .info
                .as_ref()
                .map(|i| (i.mimetype.clone(), i.size.map(u64::from)))
                .unwrap_or((None, None));
            (source, mime, None, None, size)
        }
        MessageType::Video(video) => {
            let source = Some(serialize_source(&video.source));
            let (mime, w, h, size) = video
                .info
                .as_ref()
                .map(|i| {
                    (
                        i.mimetype.clone(),
                        i.width.map(|v| u64::from(v) as u32),
                        i.height.map(|v| u64::from(v) as u32),
                        i.size.map(u64::from),
                    )
                })
                .unwrap_or((None, None, None, None));
            (source, mime, w, h, size)
        }
        MessageType::Audio(audio) => {
            let source = Some(serialize_source(&audio.source));
            let (mime, size) = audio
                .info
                .as_ref()
                .map(|i| (i.mimetype.clone(), i.size.map(u64::from)))
                .unwrap_or((None, None));
            (source, mime, None, None, size)
        }
        _ => (None, None, None, None, None),
    }
}

/// The levels to draw: enough for a row in the message list.
const WAVEFORM_BARS: usize = 48;

/// Puts what is sent in the thread that starts with `root`.
fn in_thread(root: &str) -> Result<Reply> {
    Ok(Reply {
        event_id: parse_event_id(root)?,
        enforce_thread: EnforceThread::Threaded(ReplyWithinThread::No),
        add_mentions: AddMentions::No,
    })
}

pub(crate) fn extract_audio_info(
    msgtype: &matrix_sdk::ruma::events::room::message::MessageType,
) -> Option<AudioInfo> {
    use matrix_sdk::ruma::events::room::message::{MessageType, UnstableAmplitude};

    let MessageType::Audio(content) = msgtype else {
        return None;
    };
    let details = content.audio.as_ref();
    let duration = content
        .info
        .as_ref()
        .and_then(|info| info.duration)
        .or_else(|| details.map(|details| details.duration));
    let levels: Vec<f32> = details
        .map(|details| details.waveform.as_slice())
        .unwrap_or_default()
        .iter()
        .map(|level| u64::from(level.get()) as f32 / f32::from(UnstableAmplitude::MAX))
        .collect();
    Some(AudioInfo {
        duration_ms: duration.map(|duration| duration.as_millis() as u64),
        waveform: crate::voice::resample(&levels, WAVEFORM_BARS),
    })
}

/// Return a short string label for the message type.
pub(crate) fn message_type_str(
    msgtype: &matrix_sdk::ruma::events::room::message::MessageType,
) -> &'static str {
    use matrix_sdk::ruma::events::room::message::MessageType;

    match msgtype {
        MessageType::Text(_) => "text",
        MessageType::Notice(_) => "notice",
        MessageType::Emote(_) => "emote",
        MessageType::Image(_) => "image",
        MessageType::File(_) => "file",
        MessageType::Video(_) => "video",
        MessageType::Audio(audio) if audio.voice.is_some() => "voice",
        MessageType::Audio(_) => "audio",
        MessageType::Location(_) => "location",
        _ => "unknown",
    }
}

fn build_client_metadata(redirect_uri: url::Url) -> Result<ClientMetadata> {
    let client_uri =
        url::Url::parse("https://nxthdr.github.io/parlotte/").map_err(|e| ParlotteError::Auth {
            message: format!("invalid client URI: {e}"),
        })?;

    let mut metadata = ClientMetadata::new(
        ApplicationType::Native,
        vec![OAuthGrantType::AuthorizationCode {
            redirect_uris: vec![redirect_uri],
        }],
        Localized::new(client_uri, []),
    );
    metadata.client_name = Some(Localized::new("Parlotte".to_owned(), []));
    Ok(metadata)
}

impl Drop for ParlotteClient {
    fn drop(&mut self) {
        // The matrix-sdk SQLite store (a deadpool connection pool) must be
        // dropped with a live tokio reactor, or its cleanup panics and aborts
        // the process. The store stays alive as long as ANY `Client` clone
        // exists, so every clone must be released inside the runtime here —
        // before the `runtime` field is torn down. Clones live in: the primary
        // `inner` handle, the sync generation + its spawned loop, the
        // session-change task, the notification settings, and any active
        // verification objects.
        let notification_modes = std::mem::take(&mut self.notification_modes);
        let inner = self.inner.take();
        let session_task = self.session_change_task.get_mut().unwrap().take();
        let sync_manager = &self.sync_manager;
        let timeline_manager = &self.timeline_manager;
        let pinned_timeline = &self.pinned_timeline;
        let thread_timeline = &self.thread_timeline;
        let active_verification = self.active_verification.clone();
        let search_index = &self.search_index;

        self.runtime.block_on_large_stack(async move {
            // Stop sync and await the aborted loop so its Client clone is freed.
            sync_manager.drain().await;
            // Tear down the active room timeline likewise; the Timeline holds a
            // Client clone (via its Room) that must be released in the runtime.
            timeline_manager.drain().await;
            pinned_timeline.drain().await;
            thread_timeline.drain().await;
            search_index.drain().await;
            // Stop and reap the session-change subscription task likewise.
            if let Some(task) = session_task {
                task.abort();
                let _ = task.await;
            }
            // Drop any in-flight verification objects (they may hold crypto
            // state tied to the client) inside the runtime.
            {
                let mut active = active_verification.lock().await;
                active.request = None;
                active.sas = None;
            }
            drop(notification_modes);
            // With every other clone released, this drops the last reference,
            // so the SQLite pool is torn down here, inside the runtime.
            drop(inner);
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // -- Input validation and error mapping, table-driven --
    //
    // Every public method must reject bad input with the right ParlotteError
    // variant and a useful message, without a network round trip. Each table
    // row is one method; adding a method means adding a row.

    type Op = Box<dyn Fn(&ParlotteClient, &str) -> Result<()>>;

    fn op<T: 'static>(f: impl Fn(&ParlotteClient, &str) -> Result<T> + 'static) -> Op {
        Box::new(move |c, arg| f(c, arg).map(drop))
    }

    fn client() -> ParlotteClient {
        ParlotteClient::new("http://localhost:1234", None).unwrap()
    }

    #[derive(Default)]
    struct SessionRecorder(std::sync::Mutex<Vec<SessionChangeEvent>>);

    impl SessionChangeListener for SessionRecorder {
        fn on_session_change(&self, event: SessionChangeEvent) {
            self.0.lock().unwrap().push(event);
        }
    }

    /// The server revokes a refresh token as soon as it's used, so the new one
    /// must reach the app before anything else happens: a sync that triggers a
    /// refresh may only return once the listener has the new tokens.
    #[test]
    fn tokens_refreshed_during_first_sync_reach_listener_before_it_returns() {
        use matrix_sdk::test_utils::mocks::MatrixMockServer;

        let server_runtime = tokio::runtime::Runtime::new().unwrap();
        let server = server_runtime.block_on(async {
            let server = MatrixMockServer::new().await;
            server.mock_versions().ok().mount().await;
            let oauth = server.oauth();
            oauth.mock_server_metadata().ok().mount().await;
            oauth
                .mock_token()
                .ok_with_tokens("new-access", "new-refresh")
                .mount()
                .await;
            server
                .mock_sync()
                .expect_access_token("old-access")
                .error_unknown_token(true)
                .mount()
                .await;
            server
                .mock_sync()
                .expect_access_token("new-access")
                .ok(|_| {})
                .mount()
                .await;
            server
        });

        let client = ParlotteClient::new(&server.uri(), None).unwrap();
        client
            .oidc_restore_session(OidcSessionData {
                user_id: "@me:localhost".into(),
                device_id: "DEV".into(),
                access_token: "old-access".into(),
                refresh_token: Some("old-refresh".into()),
                client_id: "client".into(),
            })
            .unwrap();
        let recorder = Arc::new(SessionRecorder::default());
        client.set_session_change_listener(recorder.clone());

        client.sync_once().unwrap();

        let events = recorder.0.lock().unwrap();
        let [SessionChangeEvent::TokensRefreshed { session }] = events.as_slice() else {
            panic!("expected exactly one TokensRefreshed, got {events:?}");
        };
        assert_eq!(session.access_token, "new-access");
        assert_eq!(session.refresh_token.as_deref(), Some("new-refresh"));
        assert_eq!(session.user_id, "@me:localhost");
        assert_eq!(session.client_id, "client");
    }

    /// Run every `(name, op)` with `arg`; collect every mismatch so one run
    /// reports all failing methods, not just the first.
    fn check_all(
        cases: Vec<(&str, Op)>,
        arg: &str,
        variant: fn(&ParlotteError) -> bool,
        needle: &str,
    ) {
        let client = client();
        let failures: Vec<String> = cases
            .iter()
            .filter_map(|(name, op)| match op(&client, arg) {
                Ok(()) => Some(format!("{name}: succeeded")),
                Err(e) if !variant(&e) => Some(format!("{name}: wrong variant: {e}")),
                Err(e) if !e.to_string().contains(needle) => {
                    Some(format!("{name}: message lacks {needle:?}: {e}"))
                }
                Err(_) => None,
            })
            .collect();
        assert!(failures.is_empty(), "\n{}", failures.join("\n"));
    }

    fn is_room(e: &ParlotteError) -> bool {
        matches!(e, ParlotteError::Room { .. })
    }

    const EVENT: &str = "$event:example.com";
    const USER: &str = "@alice:example.com";

    /// Room-scoped methods, parameterised on the room ID.
    struct IgnoreTimeline;
    impl TimelineListener for IgnoreTimeline {
        fn on_timeline_update(&self, _: Vec<MessageInfo>) {}
    }

    fn room_ops() -> Vec<(&'static str, Op)> {
        vec![
            ("send_message", op(|c, r| c.send_message(r, "hi"))),
            ("messages", op(|c, r| c.messages(r, 50, None))),
            ("send_reply", op(|c, r| c.send_reply(r, EVENT, "re"))),
            ("leave_room", op(|c, r| c.leave_room(r))),
            ("set_room_name", op(|c, r| c.set_room_name(r, "N"))),
            ("set_room_topic", op(|c, r| c.set_room_topic(r, "T"))),
            (
                "set_room_notification_mode",
                op(|c, r| c.set_room_notification_mode(r, RoomNotificationMode::Muted)),
            ),
            ("room_members", op(|c, r| c.room_members(r))),
            ("url_preview", op(|c, r| c.url_preview(r, "https://x.com"))),
            ("event_at_time", op(|c, r| c.event_at_time(r, 0))),
            ("latest_message_id", op(|c, r| c.latest_message_id(r))),
            (
                "send_voice_message",
                op(|c, r| c.send_voice_message(r, None, None, &crate::voice::silent_caf(), 1, &[])),
            ),
            (
                "start_thread",
                op(|c, r| c.start_thread(r, EVENT, Arc::new(IgnoreTimeline))),
            ),
            (
                "start_pinned_timeline",
                op(|c, r| c.start_pinned_timeline(r, Arc::new(IgnoreTimeline))),
            ),
            (
                "set_message_pinned",
                op(|c, r| c.set_message_pinned(r, EVENT, true)),
            ),
            ("can_pin_messages", op(|c, r| c.can_pin_messages(r))),
            (
                "start_timeline_at",
                op(|c, r| c.start_timeline_at(r, EVENT, Arc::new(IgnoreTimeline))),
            ),
            (
                "send_read_receipt",
                op(|c, r| c.send_read_receipt(r, EVENT)),
            ),
            (
                "send_typing_notice",
                op(|c, r| c.send_typing_notice(r, true)),
            ),
            (
                "send_attachment",
                op(|c, r| c.send_attachment(r, None, "f.png", "image/png", vec![1], None, None)),
            ),
            ("image_packs", op(|c, r| c.image_packs(r))),
            (
                "edit_message",
                op(|c, r| c.edit_message(r, EVENT, "new", &[])),
            ),
            ("redact_message", op(|c, r| c.redact_message(r, EVENT))),
            (
                "report_content",
                op(|c, r| c.report_content(r, EVENT, None)),
            ),
            ("send_reaction", op(|c, r| c.send_reaction(r, EVENT, "👍"))),
            ("redact_reaction", op(|c, r| c.redact_reaction(r, EVENT))),
            ("invite_user", op(|c, r| c.invite_user(r, USER))),
            (
                "set_user_power_level",
                op(|c, r| c.set_user_power_level(r, USER, 50)),
            ),
            ("kick_user", op(|c, r| c.kick_user(r, USER, None))),
            ("ban_user", op(|c, r| c.ban_user(r, USER, None))),
            ("unban_user", op(|c, r| c.unban_user(r, USER, None))),
        ]
    }

    #[test]
    fn room_methods_reject_malformed_room_id() {
        let mut ops = room_ops();
        // join_room is excluded from the "not found" table (joining an
        // unknown room is a server call), but must still validate.
        ops.push((
            "search_messages",
            op(|c, r| c.search_messages("a", Some(r), 1)),
        ));
        ops.push(("search_coverage", op(|c, r| c.search_coverage(r))));
        ops.push((
            "search_older_messages",
            op(|c, r| c.search_older_messages(r)),
        ));
        ops.push(("join_room", op(|c, r| c.join_room(r))));
        check_all(ops, "not-a-room-id", is_room, "invalid room ID");
    }

    #[test]
    fn set_presence_needs_a_session() {
        let client = client();
        assert!(matches!(
            client.set_presence(Some(Presence::Away), true),
            Err(ParlotteError::Network { .. })
        ));
        // Only remembered for the first sync.
        client.set_presence(None, false).unwrap();
    }

    #[test]
    fn room_methods_reject_unknown_room() {
        check_all(room_ops(), "!nonexistent:example.com", is_room, "not found");
    }

    #[test]
    fn user_methods_reject_malformed_user_id() {
        const ROOM: &str = "!room:example.com";
        let room_scoped: Vec<(&str, Op)> = vec![
            ("invite_user", op(|c, u| c.invite_user(ROOM, u))),
            (
                "set_user_power_level",
                op(|c, u| c.set_user_power_level(ROOM, u, 50)),
            ),
            (
                "kick_user",
                op(|c, u| c.kick_user(ROOM, u, Some("spam".into()))),
            ),
            ("ban_user", op(|c, u| c.ban_user(ROOM, u, None))),
            ("unban_user", op(|c, u| c.unban_user(ROOM, u, None))),
            ("create_dm", op(|c, u| c.create_dm(u))),
            (
                "timeline_send_message",
                op(|c, u| c.timeline_send_message(ROOM, None, "hi", false, &[u.into()], &[])),
            ),
            (
                "timeline_send_reply",
                op(|c, u| {
                    c.timeline_send_reply(
                        ROOM,
                        None,
                        "$e:example.com",
                        "hi",
                        false,
                        &[u.into()],
                        &[],
                    )
                }),
            ),
        ];
        check_all(room_scoped, "not-a-user", is_room, "invalid user ID");

        // Account-data methods report as Unknown (no room involved).
        let account: Vec<(&str, Op)> = vec![
            ("ignore_user", op(|c, u| c.ignore_user(u))),
            ("unignore_user", op(|c, u| c.unignore_user(u))),
        ];
        check_all(
            account,
            "not-a-user",
            |e| matches!(e, ParlotteError::Unknown { .. }),
            "invalid user ID",
        );
    }

    #[test]
    fn other_inputs_are_validated() {
        let room: Vec<(&str, Op)> = vec![
            (
                "send_attachment mime",
                op(|c, m| {
                    c.send_attachment("!room:example.com", None, "f", m, vec![1], None, None)
                }),
            ),
            ("set_avatar mime", op(|c, m| c.set_avatar(m, vec![1]))),
        ];
        check_all(room, "not a mime", |_| true, "invalid MIME type");

        // The event ID is validated before the room lookup, so this fails on
        // the event ID even though the room is also unknown.
        let event: Vec<(&str, Op)> = vec![
            (
                "send_reaction event",
                op(|c, e| c.send_reaction("!room:example.com", e, "👍")),
            ),
            (
                "report_content event",
                op(|c, e| c.report_content("!room:example.com", e, None)),
            ),
        ];
        check_all(event, "bad-event", |_| true, "invalid event ID");

        let mxc: Vec<(&str, Op)> = vec![("download_media", op(|c, u| c.download_media(u)))];
        check_all(mxc, "not-a-valid-mxc-uri", is_room, "");
    }

    #[test]
    fn auth_inputs_are_validated() {
        let is_auth: fn(&ParlotteError) -> bool = |e| matches!(e, ParlotteError::Auth { .. });
        let cases: Vec<(&str, Op)> = vec![
            ("login_sso_callback url", op(|c, u| c.login_sso_callback(u))),
            (
                "login_sso_callback token",
                op(|c, _| c.login_sso_callback("http://localhost:9999/callback?notoken=here")),
            ),
            (
                "restore_session user",
                op(|c, u| {
                    c.restore_session(MatrixSessionData {
                        user_id: u.into(),
                        device_id: "SOMEDEVICE".into(),
                        access_token: "some_token".into(),
                    })
                }),
            ),
        ];
        check_all(cases, "not-a-url-or-user", is_auth, "");
    }

    #[test]
    fn client_creation_maps_errors() {
        assert!(ParlotteClient::new("http://localhost:1234", None).is_ok());
        assert!(matches!(
            ParlotteClient::new("not-a-valid-url", None),
            Err(ParlotteError::Network { .. })
        ));
    }

    #[test]
    fn fresh_client_is_empty() {
        let client = client();
        assert!(client.rooms().unwrap().is_empty());
        assert!(client.ignored_users().unwrap().is_empty());
        assert!(client.session().is_none());
        assert!(!client.is_syncing());
    }

    fn make_message(event_id: &str, sender: &str, body: &str) -> MessageInfo {
        MessageInfo {
            item_id: event_id.into(),
            send_state: String::new(),
            event_id: event_id.into(),
            sender: sender.into(),
            body: body.into(),
            formatted_body: None,
            message_type: "text".into(),
            timestamp_ms: 0,
            is_edited: false,
            replied_to_event_id: None,
            ..Default::default()
        }
    }

    fn make_edit(sender: &str, body: &str) -> EditCandidate {
        EditCandidate {
            body: body.into(),
            formatted_body: None,
            sender: sender.into(),
        }
    }

    #[test]
    fn apply_edits_same_sender_applies() {
        let mut messages = vec![make_message("$1", "@alice:x.com", "original")];
        let mut edits = HashMap::new();
        edits.insert("$1".to_string(), vec![make_edit("@alice:x.com", "edited")]);
        apply_edits(&mut messages, edits);
        assert_eq!(messages[0].body, "edited");
        assert!(messages[0].is_edited);
    }

    #[test]
    fn apply_edits_rejects_cross_sender_spoof() {
        let mut messages = vec![make_message("$1", "@alice:x.com", "original")];
        let mut edits = HashMap::new();
        edits.insert(
            "$1".to_string(),
            vec![make_edit("@mallory:evil.com", "spoofed")],
        );
        apply_edits(&mut messages, edits);
        assert_eq!(messages[0].body, "original");
        assert!(!messages[0].is_edited);
    }

    #[test]
    fn apply_edits_newest_edit_wins() {
        let mut messages = vec![make_message("$1", "@alice:x.com", "original")];
        let mut edits = HashMap::new();
        // Candidates are collected newest-first from the batch.
        edits.insert(
            "$1".to_string(),
            vec![
                make_edit("@alice:x.com", "second edit"),
                make_edit("@alice:x.com", "first edit"),
            ],
        );
        apply_edits(&mut messages, edits);
        assert_eq!(messages[0].body, "second edit");
    }

    #[test]
    fn apply_edits_spoofed_newest_does_not_shadow_legit_older() {
        let mut messages = vec![make_message("$1", "@alice:x.com", "original")];
        let mut edits = HashMap::new();
        edits.insert(
            "$1".to_string(),
            vec![
                make_edit("@mallory:evil.com", "spoofed"),
                make_edit("@alice:x.com", "legit edit"),
            ],
        );
        apply_edits(&mut messages, edits);
        assert_eq!(messages[0].body, "legit edit");
        assert!(messages[0].is_edited);
    }

    // Note: SQLite store path testing is covered in integration tests because
    // the deadpool connection pool has tokio runtime lifecycle requirements
    // that conflict with ParlotteClient's embedded runtime in unit test context.
}
