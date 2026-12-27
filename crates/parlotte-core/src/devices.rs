//! The account's sessions ("devices"): list, rename, sign out.

use std::collections::HashSet;

use matrix_sdk::authentication::AuthApi;
use matrix_sdk::config::RequestConfig;
use matrix_sdk::ruma::api::client::device::{delete_devices, get_devices, update_device};
use matrix_sdk::ruma::api::client::discovery::get_authorization_server_metadata::v1::{
    AccountManagementAction, AccountManagementActionData, DeviceDeleteData,
};
use matrix_sdk::ruma::api::client::uiaa::{
    AuthData, AuthType, FallbackAcknowledgement, MatrixUserIdentifier, Password, UiaaInfo,
};
use matrix_sdk::ruma::api::error::ErrorKind;
use matrix_sdk::ruma::OwnedDeviceId;
use matrix_sdk::{Client, HttpError};

use crate::client::ParlotteClient;
use crate::error::{ParlotteError, Result};
use crate::stack::BlockOnLargeStack;

/// One session of the logged-in account.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceInfo {
    pub device_id: String,
    pub display_name: Option<String>,
    /// When the server last saw it (ms since the Unix epoch).
    pub last_seen_ts: Option<u64>,
    /// Whether this is the session we are running in.
    pub is_current: bool,
    /// Whether it is signed by an identity *this* session trusts. An
    /// unverified session trusts none, so to it every session is unverified:
    /// the server could have made up the identity it hands out.
    pub is_verified: bool,
}

/// How the user proved it's them. Holds a password, so no `Debug`.
pub enum SignOutAuth {
    Password {
        password: String,
        session: Option<String>,
    },
    /// The page of [`SignOutOutcome::BrowserRequired`] has been completed.
    Browser { session: String },
}

/// Where a sign-out request stands.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SignOutOutcome {
    /// The sessions are gone.
    Done,
    /// Nothing happened yet: call again with [`SignOutAuth::Password`].
    PasswordRequired { session: Option<String> },
    /// Nothing happened yet (legacy SSO account): have the user complete `url`
    /// in a browser, then call again with [`SignOutAuth::Browser`].
    BrowserRequired { url: String, session: String },
    /// Sessions are managed on the account provider's website, at `url`
    /// (OIDC); the homeserver doesn't take this call.
    AccountPage { url: String },
}

impl ParlotteClient {
    /// List the account's sessions: this one first, then the most recently
    /// seen.
    pub fn devices(&self) -> Result<Vec<DeviceInfo>> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let (Some(user_id), Some(own_id)) = (client.user_id(), client.device_id()) else {
                return Err(not_logged_in());
            };
            let response = client
                .send(get_devices::v3::Request::new())
                .with_request_config(RequestConfig::short_retry())
                .await
                .map_err(|e| request_error("Couldn't load your sessions", &e))?;

            // Fetch the current keys and signatures, or a session verified
            // elsewhere moments ago could still show as unverified.
            // Best-effort: what the store knows is at worst out of date.
            let encryption = client.encryption();
            if let Err(e) = encryption.request_user_identity(user_id).await {
                tracing::warn!("couldn't refresh own device keys: {e}");
            }
            // Not `is_verified()`, which is always true for our own device.
            let verified: HashSet<OwnedDeviceId> = match encryption.get_user_devices(user_id).await
            {
                Ok(devices) => devices
                    .devices()
                    .filter(|d| d.is_verified_with_cross_signing())
                    .map(|d| d.device_id().to_owned())
                    .collect(),
                Err(e) => {
                    tracing::warn!("couldn't read own device keys: {e}");
                    HashSet::new()
                }
            };

            let mut devices: Vec<DeviceInfo> = response
                .devices
                .into_iter()
                .map(|d| DeviceInfo {
                    is_current: d.device_id == own_id,
                    is_verified: verified.contains(&d.device_id),
                    device_id: d.device_id.to_string(),
                    display_name: d.display_name.filter(|name| !name.trim().is_empty()),
                    last_seen_ts: d.last_seen_ts.map(|ts| ts.0.into()),
                })
                .collect();
            sort_devices(&mut devices);
            Ok(devices)
        })
    }

    /// Change the name shown for one of the account's sessions.
    pub fn rename_device(&self, device_id: &str, name: &str) -> Result<()> {
        let name = name.trim();
        if device_id.is_empty() || name.is_empty() {
            return Err(ParlotteError::Unknown {
                message: "A session needs a name.".into(),
            });
        }
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let mut request = update_device::v3::Request::new(device_id.into());
            request.display_name = Some(name.to_owned());
            client
                .send(request)
                .with_request_config(RequestConfig::short_retry())
                .await
                .map_err(|e| request_error("Couldn't rename the session", &e))?;
            Ok(())
        })
    }

    /// Sign out other sessions of the account.
    ///
    /// Servers want proof that it's really the user: call with `auth: None`,
    /// then again with what the [`SignOutOutcome`] asks for, for the same
    /// `device_ids`. A server may skip that if the user authenticated moments
    /// ago, so get the user's confirmation before the *first* call.
    ///
    /// Refuses to sign out the current session: that's [`Self::logout`].
    pub fn sign_out_devices(
        &self,
        device_ids: &[String],
        auth: Option<SignOutAuth>,
    ) -> Result<SignOutOutcome> {
        let client = self.client();
        self.runtime.block_on_large_stack(async {
            let (Some(user_id), Some(own_id)) = (client.user_id(), client.device_id()) else {
                return Err(not_logged_in());
            };
            if device_ids.is_empty() || device_ids.iter().any(String::is_empty) {
                return Err(ParlotteError::Unknown {
                    message: "No session to sign out.".into(),
                });
            }
            if device_ids.iter().any(|id| id == own_id.as_str()) {
                return Err(ParlotteError::Unknown {
                    message: "This is the session you're using. Log out instead.".into(),
                });
            }

            if matches!(client.auth_api(), Some(AuthApi::OAuth(_))) {
                return account_page(client, device_ids).await;
            }

            let mut request = delete_devices::v3::Request::new(
                device_ids.iter().map(|id| id.as_str().into()).collect(),
            );
            let authenticated = auth.is_some();
            request.auth = auth.map(|auth| match auth {
                SignOutAuth::Password { password, session } => {
                    let user = MatrixUserIdentifier::new(user_id.to_string());
                    let mut data = Password::new(user.into(), password);
                    data.session = session;
                    AuthData::Password(data)
                }
                SignOutAuth::Browser { session } => {
                    AuthData::FallbackAcknowledgement(FallbackAcknowledgement::new(session))
                }
            });

            // No retries: a password is not something to send on a loop.
            let result = client
                .send(request)
                .with_request_config(RequestConfig::new().disable_retry())
                .await;
            let error = match result {
                Ok(_) => return Ok(SignOutOutcome::Done),
                Err(error) => error,
            };
            if let Some(info) = error.as_uiaa_response() {
                return next_step(client, info, authenticated);
            }
            // A server that delegates auth refuses the call even to sessions
            // that logged in with a password through its compatibility layer.
            if error.is_endpoint_not_implemented() {
                return account_page(client, device_ids).await;
            }
            Err(request_error("Couldn't sign out", &error))
        })
    }
}

/// Current session first, then most recently seen, then by ID so the order is
/// stable.
fn sort_devices(devices: &mut [DeviceInfo]) {
    devices.sort_by(|a, b| {
        b.is_current
            .cmp(&a.is_current)
            .then(b.last_seen_ts.cmp(&a.last_seen_ts))
            .then(a.device_id.cmp(&b.device_id))
    });
}

/// What the server still wants before it signs the sessions out.
fn next_step(client: &Client, info: &UiaaInfo, authenticated: bool) -> Result<SignOutOutcome> {
    // Answering an auth attempt with the same question means it was refused.
    if authenticated {
        let wrong_password = info
            .auth_error
            .as_ref()
            .is_some_and(|e| matches!(e.kind, ErrorKind::Forbidden));
        return Err(ParlotteError::Auth {
            message: if wrong_password {
                "Wrong password."
            } else {
                "The server didn't accept that. Try again."
            }
            .into(),
        });
    }

    let single_stage = |stage: AuthType| {
        info.flows
            .iter()
            .any(|flow| flow.stages.as_slice() == [stage.clone()])
    };
    if single_stage(AuthType::Password) {
        return Ok(SignOutOutcome::PasswordRequired {
            session: info.session.clone(),
        });
    }
    if let (true, Some(session)) = (single_stage(AuthType::Sso), &info.session) {
        return Ok(SignOutOutcome::BrowserRequired {
            url: sso_fallback_url(client.homeserver(), session)?,
            session: session.clone(),
        });
    }
    Err(ParlotteError::Auth {
        message: "Your server asks for a kind of confirmation Parlotte doesn't support. \
                  Sign out this session from another Matrix app."
            .into(),
    })
}

/// The homeserver's own page for confirming with SSO.
/// <https://spec.matrix.org/v1.18/client-server-api/#fallback>
fn sso_fallback_url(mut homeserver: url::Url, session: &str) -> Result<String> {
    homeserver
        .path_segments_mut()
        .map_err(|()| ParlotteError::Unknown {
            message: "invalid homeserver URL".into(),
        })?
        .pop_if_empty()
        .extend(["_matrix", "client", "v3", "auth", "m.login.sso"])
        .extend(["fallback", "web"]);
    homeserver
        .query_pairs_mut()
        .clear()
        .append_pair("session", session);
    Ok(homeserver.into())
}

/// The account provider's page for signing out `device_ids`.
async fn account_page(client: &Client, device_ids: &[String]) -> Result<SignOutOutcome> {
    let unsupported = || ParlotteError::Auth {
        message: "Your server doesn't let Parlotte sign out other sessions. \
                  Do it from your account's website."
            .into(),
    };
    let metadata = client.oauth().server_metadata().await.map_err(|e| {
        tracing::warn!("no auth server metadata: {e}");
        unsupported()
    })?;

    let action = match device_ids {
        [id] if metadata
            .is_account_management_action_supported(&AccountManagementAction::DeviceDelete) =>
        {
            AccountManagementActionData::DeviceDelete(DeviceDeleteData::new(id.as_str().into()))
        }
        // There is no action for several at once.
        _ => AccountManagementActionData::DevicesList,
    };
    let url = metadata
        .account_management_url_with_action(action)
        .ok_or_else(unsupported)?;
    Ok(SignOutOutcome::AccountPage { url: url.into() })
}

fn not_logged_in() -> ParlotteError {
    ParlotteError::Auth {
        message: "not logged in".into(),
    }
}

fn request_error(what: &str, error: &HttpError) -> ParlotteError {
    let message = match error.client_api_error_kind() {
        Some(ErrorKind::LimitExceeded(_)) => {
            format!("{what}: too many attempts. Wait a moment and try again.")
        }
        Some(ErrorKind::NotFound) => format!("{what}: it no longer exists."),
        _ => format!("{what}: {error}"),
    };
    ParlotteError::Network { message }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::message::{MatrixSessionData, OidcSessionData};
    use matrix_sdk::test_utils::mocks::MatrixMockServer;
    use serde_json::{json, Value};
    use wiremock::matchers::{body_partial_json, method, path};
    use wiremock::{Mock, ResponseTemplate};

    const DELETE: &str = "/_matrix/client/v3/delete_devices";

    /// A mock homeserver and the runtime it lives on.
    struct Server {
        mock: MatrixMockServer,
        runtime: tokio::runtime::Runtime,
    }

    impl Server {
        fn new() -> Self {
            let runtime = tokio::runtime::Runtime::new().unwrap();
            let mock = runtime.block_on(async {
                let mock = MatrixMockServer::new().await;
                mock.mock_versions().ok().mount().await;
                mock
            });
            Self { mock, runtime }
        }

        /// Answer sign-outs whose body contains `body`.
        fn on_delete(&self, body: Value, status: u16, response: Value) {
            self.runtime.block_on(
                Mock::given(method("POST"))
                    .and(path(DELETE))
                    .and(body_partial_json(body))
                    .respond_with(ResponseTemplate::new(status).set_body_json(response))
                    .mount(self.mock.server()),
            );
        }

        fn with_oauth_metadata(&self) {
            self.runtime.block_on(async {
                self.mock.oauth().mock_server_metadata().ok().mount().await;
            });
        }

        fn deletes_received(&self) -> Vec<Value> {
            self.runtime
                .block_on(self.mock.server().received_requests())
                .unwrap()
                .iter()
                .filter(|r| r.url.path() == DELETE)
                .map(|r| r.body_json().unwrap())
                .collect()
        }

        fn client(&self) -> ParlotteClient {
            let client = ParlotteClient::new(&self.mock.uri(), None).unwrap();
            client
                .restore_session(MatrixSessionData {
                    user_id: "@me:localhost".into(),
                    device_id: "MINE".into(),
                    access_token: "token".into(),
                })
                .unwrap();
            client
        }

        fn oidc_client(&self) -> ParlotteClient {
            let client = ParlotteClient::new(&self.mock.uri(), None).unwrap();
            client
                .oidc_restore_session(OidcSessionData {
                    user_id: "@me:localhost".into(),
                    device_id: "MINE".into(),
                    access_token: "token".into(),
                    refresh_token: None,
                    client_id: "client".into(),
                })
                .unwrap();
            client
        }
    }

    fn uiaa(stages: &[&[&str]]) -> Value {
        let flows: Vec<_> = stages.iter().map(|s| json!({ "stages": s })).collect();
        json!({ "flows": flows, "params": {}, "session": "s&1" })
    }

    fn ids(ids: &[&str]) -> Vec<String> {
        ids.iter().map(|id| id.to_string()).collect()
    }

    fn password(password: &str) -> Option<SignOutAuth> {
        Some(SignOutAuth::Password {
            password: password.into(),
            session: Some("s&1".into()),
        })
    }

    #[test]
    fn password_is_asked_for_then_checked_once() {
        let server = Server::new();
        let mut refused = uiaa(&[&["m.login.password"]]);
        refused["errcode"] = "M_FORBIDDEN".into();
        refused["error"] = "Invalid password".into();
        server.on_delete(
            json!({"auth": {"type": "m.login.password", "password": "wrong"}}),
            401,
            refused,
        );
        server.on_delete(
            json!({"auth": {
                "type": "m.login.password", "password": "right", "session": "s&1",
                "identifier": {"type": "m.id.user", "user": "@me:localhost"},
            }}),
            200,
            json!({}),
        );
        // A server with both prefers the one we can do in the app.
        server.on_delete(
            json!({"devices": ["OTHER"]}),
            401,
            uiaa(&[&["m.login.sso"], &["m.login.password"]]),
        );
        let client = server.client();
        let other = ids(&["OTHER"]);

        assert_eq!(
            client.sign_out_devices(&other, None).unwrap(),
            SignOutOutcome::PasswordRequired {
                session: Some("s&1".into())
            }
        );
        let error = client
            .sign_out_devices(&other, password("wrong"))
            .unwrap_err();
        assert!(matches!(&error, ParlotteError::Auth { message } if message == "Wrong password."));
        assert_eq!(server.deletes_received().len(), 2, "no retries");
        assert_eq!(
            client.sign_out_devices(&other, password("right")).unwrap(),
            SignOutOutcome::Done
        );
    }

    #[test]
    fn sso_account_confirms_in_the_browser() {
        let server = Server::new();
        server.on_delete(json!({"auth": {"session": "s&1"}}), 200, json!({}));
        server.on_delete(json!({}), 401, uiaa(&[&["m.login.sso"]]));
        let client = server.client();
        let other = ids(&["OTHER"]);

        assert_eq!(
            client.sign_out_devices(&other, None).unwrap(),
            SignOutOutcome::BrowserRequired {
                url: format!(
                    "{}/_matrix/client/v3/auth/m.login.sso/fallback/web?session=s%261",
                    server.mock.uri()
                ),
                session: "s&1".into(),
            }
        );
        let auth = SignOutAuth::Browser {
            session: "s&1".into(),
        };
        assert_eq!(
            client.sign_out_devices(&other, Some(auth)).unwrap(),
            SignOutOutcome::Done
        );
    }

    #[test]
    fn unfinished_browser_confirmation_is_an_error() {
        let server = Server::new();
        server.on_delete(json!({}), 401, uiaa(&[&["m.login.sso"]]));
        let auth = SignOutAuth::Browser {
            session: "s&1".into(),
        };
        let error = server
            .client()
            .sign_out_devices(&ids(&["OTHER"]), Some(auth))
            .unwrap_err();
        assert!(error.to_string().contains("didn't accept"), "{error}");
    }

    #[test]
    fn unsupported_confirmation_is_explained() {
        let server = Server::new();
        server.on_delete(
            json!({}),
            401,
            uiaa(&[&["m.login.password", "m.login.email.identity"]]),
        );
        let error = server
            .client()
            .sign_out_devices(&ids(&["OTHER"]), None)
            .unwrap_err();
        assert!(error.to_string().contains("doesn't support"), "{error}");
    }

    #[test]
    fn oidc_account_is_sent_to_its_provider_without_asking_the_homeserver() {
        let server = Server::new();
        server.with_oauth_metadata();
        let client = server.oidc_client();

        let page = |devices: &[&str]| match client.sign_out_devices(&ids(devices), None).unwrap() {
            SignOutOutcome::AccountPage { url } => url,
            other => panic!("expected the account page, got {other:?}"),
        };
        let one = page(&["OTHER"]);
        assert!(
            one.ends_with("/account?action=org.matrix.session_end&device_id=OTHER"),
            "{one}"
        );
        let several = page(&["OTHER", "THIRD"]);
        assert!(
            several.ends_with("/account?action=org.matrix.sessions_list"),
            "{several}"
        );
        assert!(server.deletes_received().is_empty());
    }

    #[test]
    fn password_login_on_a_delegated_server_falls_back_to_the_account_page() {
        let unrecognized = json!({"errcode": "M_UNRECOGNIZED", "error": "Unrecognized request"});

        let server = Server::new();
        server.on_delete(json!({}), 404, unrecognized.clone());
        server.with_oauth_metadata();
        assert!(matches!(
            server.client().sign_out_devices(&ids(&["OTHER"]), None),
            Ok(SignOutOutcome::AccountPage { .. })
        ));

        // ...and says so when there is no such page.
        let server = Server::new();
        server.on_delete(json!({}), 404, unrecognized);
        let error = server
            .client()
            .sign_out_devices(&ids(&["OTHER"]), None)
            .unwrap_err();
        assert!(error.to_string().contains("doesn't let"), "{error}");
    }

    #[test]
    fn never_signs_out_the_current_session() {
        let server = Server::new();
        let client = server.client();
        for bad in [ids(&["OTHER", "MINE"]), ids(&[]), ids(&[""])] {
            assert!(client.sign_out_devices(&bad, None).is_err(), "{bad:?}");
        }
        assert!(server.deletes_received().is_empty());
    }

    #[test]
    fn invalid_calls_fail_without_a_request() {
        let client = ParlotteClient::new("http://localhost:1234", None).unwrap();
        assert!(matches!(client.devices(), Err(ParlotteError::Auth { .. })));
        assert!(matches!(
            client.sign_out_devices(&ids(&["OTHER"]), None),
            Err(ParlotteError::Auth { .. })
        ));
        assert!(client.rename_device("OTHER", "  ").is_err());
        assert!(client.rename_device("", "Laptop").is_err());
    }

    #[test]
    fn current_session_sorts_first_then_most_recent() {
        let device = |id: &str, last_seen_ts, is_current| DeviceInfo {
            device_id: id.into(),
            display_name: None,
            last_seen_ts,
            is_current,
            is_verified: false,
        };
        let mut devices = vec![
            device("never", None, false),
            device("old", Some(1), false),
            device("b", Some(5), false),
            device("a", Some(5), false),
            device("mine", Some(2), true),
        ];
        sort_devices(&mut devices);
        let order: Vec<_> = devices.iter().map(|d| d.device_id.as_str()).collect();
        assert_eq!(order, ["mine", "a", "b", "old", "never"]);
    }
}
