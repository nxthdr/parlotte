use parlotte_core::{
    DeviceInfo as CoreDeviceInfo, SignOutAuth as CoreSignOutAuth,
    SignOutOutcome as CoreSignOutOutcome,
};

use crate::{ParlotteClientFFI, ParlotteError};

/// One session of the logged-in account.
#[derive(uniffi::Record)]
pub struct DeviceInfo {
    pub device_id: String,
    pub display_name: Option<String>,
    /// When the server last saw it (ms since the Unix epoch).
    pub last_seen_ts: Option<u64>,
    /// Whether this is the session we are running in.
    pub is_current: bool,
    /// Whether it is signed by an identity this session trusts. To an
    /// unverified session, every session is unverified.
    pub is_verified: bool,
}

impl From<CoreDeviceInfo> for DeviceInfo {
    fn from(d: CoreDeviceInfo) -> Self {
        Self {
            device_id: d.device_id,
            display_name: d.display_name,
            last_seen_ts: d.last_seen_ts,
            is_current: d.is_current,
            is_verified: d.is_verified,
        }
    }
}

/// How the user proved it's them. Holds a password: never log it.
#[derive(uniffi::Enum)]
pub enum SignOutAuth {
    Password {
        password: String,
        session: Option<String>,
    },
    /// The page of `SignOutOutcome::BrowserRequired` has been completed.
    Browser { session: String },
}

impl From<SignOutAuth> for CoreSignOutAuth {
    fn from(auth: SignOutAuth) -> Self {
        match auth {
            SignOutAuth::Password { password, session } => Self::Password { password, session },
            SignOutAuth::Browser { session } => Self::Browser { session },
        }
    }
}

/// Where a sign-out request stands.
#[derive(uniffi::Enum)]
pub enum SignOutOutcome {
    /// The sessions are gone.
    Done,
    /// Call again with `SignOutAuth::Password`.
    PasswordRequired { session: Option<String> },
    /// Have the user complete `url` in a browser, then call again with
    /// `SignOutAuth::Browser`.
    BrowserRequired { url: String, session: String },
    /// Sessions are managed on the account provider's website, at `url`.
    AccountPage { url: String },
}

impl From<CoreSignOutOutcome> for SignOutOutcome {
    fn from(outcome: CoreSignOutOutcome) -> Self {
        match outcome {
            CoreSignOutOutcome::Done => Self::Done,
            CoreSignOutOutcome::PasswordRequired { session } => Self::PasswordRequired { session },
            CoreSignOutOutcome::BrowserRequired { url, session } => {
                Self::BrowserRequired { url, session }
            }
            CoreSignOutOutcome::AccountPage { url } => Self::AccountPage { url },
        }
    }
}

#[uniffi::export]
impl ParlotteClientFFI {
    pub fn devices(&self) -> Result<Vec<DeviceInfo>, ParlotteError> {
        Ok(self.inner.devices()?.into_iter().map(Into::into).collect())
    }

    pub fn rename_device(&self, device_id: String, name: String) -> Result<(), ParlotteError> {
        Ok(self.inner.rename_device(&device_id, &name)?)
    }

    pub fn sign_out_devices(
        &self,
        device_ids: Vec<String>,
        auth: Option<SignOutAuth>,
    ) -> Result<SignOutOutcome, ParlotteError> {
        Ok(self
            .inner
            .sign_out_devices(&device_ids, auth.map(Into::into))?
            .into())
    }
}
