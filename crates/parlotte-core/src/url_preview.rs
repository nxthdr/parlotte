//! What the homeserver knows about a linked web page.

use matrix_sdk::config::RequestConfig;
use matrix_sdk::ruma::api::client::authenticated_media::get_media_preview;
use matrix_sdk::{Client, Room};
use serde_json::Value;

use crate::error::{ParlotteError, Result};

/// A web page's own summary of itself.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UrlPreview {
    pub title: String,
    pub description: Option<String>,
    /// mxc:// URI of a picture, copied to the homeserver.
    pub image: Option<String>,
}

/// Pictures larger than this aren't worth downloading for a thumbnail.
const MAX_IMAGE_BYTES: u64 = 5 * 1024 * 1024;

/// Ask the homeserver, which loads the page itself, about a link in `room`.
/// `None` if there is nothing to show.
///
/// That tells the server which link was sent, so it's refused in encrypted
/// rooms.
pub(crate) async fn fetch(client: &Client, room: &Room, url: &str) -> Result<Option<UrlPreview>> {
    let refused = |message: String| ParlotteError::Room { message };
    if !matches!(url::Url::parse(url), Ok(url) if matches!(url.scheme(), "http" | "https")) {
        return Err(refused("not a web link".into()));
    }
    // Asks the server if this device doesn't know. If that fails, no preview.
    let encryption = room.latest_encryption_state().await;
    let encryption =
        encryption.map_err(|e| refused(format!("failed to check for encryption: {e}")))?;
    if encryption.is_encrypted() {
        return Err(refused(
            "links in encrypted rooms aren't sent to the server".into(),
        ));
    }
    let request = get_media_preview::v1::Request::new(url.to_owned());
    // No retries: the user may turn previews off or leave meanwhile, and the
    // SDK would also go on for a page the server can't load.
    let answer = client
        .send(request)
        .with_request_config(RequestConfig::new().disable_retry())
        .await;
    match answer {
        Ok(response) => Ok(response
            .data
            .and_then(|data| serde_json::from_str(data.get()).ok())
            .and_then(|data| parse(&data))),
        // The server answered: it can't load the page, or doesn't do previews.
        Err(e)
            if e.as_client_api_error()
                .is_some_and(|e| e.status_code != 429) =>
        {
            Ok(None)
        }
        Err(e) => Err(ParlotteError::Network {
            message: format!("failed to fetch a link preview: {e}"),
        }),
    }
}

fn parse(data: &Value) -> Option<UrlPreview> {
    let text = |key: &str| {
        let text = data.get(key)?.as_str()?;
        let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
        (!text.is_empty()).then_some(text)
    };
    let image_bytes = data.get("matrix:image:size").and_then(Value::as_u64);
    Some(UrlPreview {
        title: text("og:title")?,
        description: text("og:description"),
        image: text("og:image").filter(|image| {
            image.starts_with("mxc://") && image_bytes.is_some_and(|bytes| bytes <= MAX_IMAGE_BYTES)
        }),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn reads_what_pages_say_about_themselves() {
        let full = json!({
            "og:title": "A  title\n", "og:description": "Text",
            "og:image": "mxc://x.com/a", "matrix:image:size": 100, "og:image:width": "800",
        });
        assert_eq!(
            parse(&full),
            Some(UrlPreview {
                title: "A title".into(),
                description: Some("Text".into()),
                image: Some("mxc://x.com/a".into()),
            })
        );
        // Never loaded from anywhere but the homeserver, nor if it's huge.
        for (image, size) in [("https://x.com/a.png", 1), ("mxc://x.com/a", 1 << 30)] {
            let data = json!({ "og:title": "T", "og:image": image, "matrix:image:size": size });
            assert_eq!(parse(&data).unwrap().image, None);
        }
        for nothing in [
            json!({}),
            json!({ "og:title": " " }),
            json!({ "og:title": null }),
        ] {
            assert_eq!(parse(&nothing), None);
        }
    }
}
