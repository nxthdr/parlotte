//! Custom emoji and stickers (MSC2545): finding the packs that others made,
//! and putting their images in messages. Read as plain JSON, because the SDK
//! leaves out ruma's types for them.

use std::collections::{HashSet, VecDeque};

use matrix_sdk::deserialized_responses::RawAnySyncOrStrippedState;
use matrix_sdk::ruma::events::room::ImageInfo;
use matrix_sdk::ruma::events::sticker::StickerEventContent;
use matrix_sdk::ruma::events::{GlobalAccountDataEventType, StateEventType};
use matrix_sdk::ruma::{OwnedMxcUri, OwnedRoomId, RoomId};
use matrix_sdk::{Client, Room, RoomState};
use serde_json::Value;

use crate::error::{ParlotteError, Result};

/// The final names, then those in use until the proposal is accepted.
const ROOM_PACK_TYPES: [&str; 2] = ["m.room.image_pack", "im.ponies.room_emotes"];
const ENABLED_PACKS_TYPES: [&str; 2] = ["m.image_pack.rooms", "im.ponies.emote_rooms"];
const USER_PACK_TYPE: &str = "im.ponies.user_emotes";

/// How many spaces up to look for packs.
const MAX_SPACES: usize = 5;

/// Images that belong together.
#[derive(Debug, Clone, PartialEq)]
pub struct ImagePack {
    pub id: String,
    pub name: String,
    pub images: Vec<PackImage>,
}

#[derive(Debug, Clone, PartialEq)]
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

/// The packs to offer in a room: the user's own, those they turned on
/// everywhere, the room's, then those of the spaces it's in.
pub(crate) async fn load(client: &Client, room: &Room) -> Vec<ImagePack> {
    let mut packs = vec![];
    if let Some(content) = account_data(client, USER_PACK_TYPE).await {
        packs.extend(parse_pack("user".to_owned(), "Your pack", &content));
    }

    let mut seen = HashSet::new();
    for kind in ENABLED_PACKS_TYPES {
        let content = account_data(client, kind).await.unwrap_or_default();
        for (room_id, wanted) in content["rooms"].as_object().into_iter().flatten() {
            let Some(room) = RoomId::parse(room_id)
                .ok()
                .and_then(|id| joined(client, &id))
            else {
                continue;
            };
            for (state_key, pack) in room_packs(&room).await {
                if wanted.get(&state_key).is_some() && seen.insert(pack.id.clone()) {
                    packs.push(pack);
                }
            }
        }
    }

    let mut rooms = VecDeque::from([room.clone()]);
    let mut visited = HashSet::from([room.room_id().to_owned()]);
    while let Some(room) = rooms.pop_front() {
        for (_, pack) in room_packs(&room).await {
            if seen.insert(pack.id.clone()) {
                packs.push(pack);
            }
        }
        for space in main_spaces(&room).await {
            if visited.len() <= MAX_SPACES && visited.insert(space.clone()) {
                rooms.extend(joined(client, &space));
            }
        }
    }
    packs
}

fn joined(client: &Client, room_id: &RoomId) -> Option<Room> {
    client
        .get_room(room_id)
        .filter(|room| room.state() == RoomState::Joined)
}

async fn account_data(client: &Client, kind: &str) -> Option<Value> {
    let content = client
        .account()
        .account_data_raw(GlobalAccountDataEventType::from(kind))
        .await;
    content.ok()??.deserialize_as_unchecked().ok()
}

/// The state key and content of each of a room's state events of a type.
async fn state(room: &Room, kind: StateEventType) -> Vec<(String, Value)> {
    let events = room.get_state_events(kind).await.unwrap_or_default();
    let mut state: Vec<_> = events
        .iter()
        .filter_map(|event| {
            let json = match event {
                RawAnySyncOrStrippedState::Sync(raw) => raw.json(),
                RawAnySyncOrStrippedState::Stripped(raw) => raw.json(),
            };
            let mut event: Value = serde_json::from_str(json.get()).ok()?;
            Some((
                event["state_key"].as_str()?.to_owned(),
                event["content"].take(),
            ))
        })
        .collect();
    state.sort_by(|a, b| a.0.cmp(&b.0));
    state
}

async fn room_packs(room: &Room) -> Vec<(String, ImagePack)> {
    let name = match room.cached_display_name() {
        Some(name) => name.to_string(),
        None => "Room pack".to_owned(),
    };
    let mut packs: Vec<(String, ImagePack)> = vec![];
    for kind in ROOM_PACK_TYPES {
        for (state_key, content) in state(room, kind.into()).await {
            let id = format!("{}/{state_key}", room.room_id());
            // The same one, under the old name.
            if packs.iter().any(|(_, pack)| pack.id == id) {
                continue;
            }
            packs.extend(parse_pack(id, &name, &content).map(|pack| (state_key, pack)));
        }
    }
    packs
}

/// The spaces a room says it mainly belongs to.
async fn main_spaces(room: &Room) -> Vec<OwnedRoomId> {
    state(room, StateEventType::SpaceParent)
        .await
        .into_iter()
        .filter(|(_, content)| content["canonical"] == true && content["via"].is_array())
        .filter_map(|(space, _)| RoomId::parse(space).ok())
        .collect()
}

/// Nothing if there's no usable image in it.
fn parse_pack(id: String, default_name: &str, content: &Value) -> Option<ImagePack> {
    let pack = &content["pack"];
    let images: Vec<_> = content["images"]
        .as_object()?
        .iter()
        .filter_map(|(shortcode, image)| parse_image(shortcode, image, &pack["usage"]))
        .collect();
    let name = pack["display_name"].as_str().map(str::trim);
    (!images.is_empty()).then(|| ImagePack {
        id,
        name: name
            .filter(|name| !name.is_empty())
            .unwrap_or(default_name)
            .to_owned(),
        images,
    })
}

fn parse_image(shortcode: &str, image: &Value, pack_usage: &Value) -> Option<PackImage> {
    let url = image["url"].as_str().filter(|url| is_media(url))?;
    // These couldn't be told from the text around them.
    if shortcode.is_empty() || shortcode.contains(|c: char| c == ':' || c.is_whitespace()) {
        return None;
    }
    let usage = [&image["usage"], pack_usage]
        .into_iter()
        .filter_map(Value::as_array)
        .find(|usage| !usage.is_empty());
    // Without any, it's for everything.
    let is_for = |kind: &str| usage.is_none_or(|usage| usage.iter().any(|u| u == kind));
    Some(PackImage {
        shortcode: shortcode.to_owned(),
        body: image["body"]
            .as_str()
            .filter(|body| !body.trim().is_empty())
            .map(str::to_owned),
        url: url.to_owned(),
        is_emoticon: is_for("emoticon"),
        is_sticker: is_for("sticker"),
        info: image["info"].is_object().then(|| image["info"].to_string()),
    })
}

fn is_media(url: &str) -> bool {
    <&matrix_sdk::ruma::MxcUri>::from(url).is_valid()
}

/// `body` as HTML with the images in place of their ":name:". Nothing if none
/// of them is in it. Names that are part of a longer word don't count, or
/// "10:30:45" would change in a room with an image called "30".
pub(crate) fn html_with_images(body: &str, images: &[PackImage]) -> Option<String> {
    let mut html = String::with_capacity(body.len());
    let mut has_image = false;
    let mut rest = body;
    let mut is_in_word = false;
    let is_word = |c: char| c.is_alphanumeric();
    while let Some(next) = rest.chars().next() {
        let image = rest.strip_prefix(':').and_then(|after| {
            images.iter().find_map(|image| {
                let after = after.strip_prefix(image.shortcode.as_str())?;
                let after = after.strip_prefix(':')?;
                (!is_in_word || !after.starts_with(is_word)).then_some((image, after))
            })
        });
        if let Some((image, after)) = image {
            let name = escape(&image.shortcode);
            let description = image.body.as_deref().map_or(name.clone(), escape);
            html.push_str(&format!(
                r#"<img data-mx-emoticon src="{}" alt="{description}" title="{name}" height="32">"#,
                escape(&image.url),
            ));
            has_image = true;
            is_in_word = false;
            rest = after;
        } else {
            match next {
                '\n' => html.push_str("<br>"),
                next => html.push_str(&escape(next.encode_utf8(&mut [0; 4]))),
            }
            is_in_word = is_word(next);
            rest = &rest[next.len_utf8()..];
        }
    }
    has_image.then_some(html)
}

fn escape(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

pub(crate) fn sticker(image: &PackImage) -> Result<StickerEventContent> {
    if !is_media(&image.url) {
        return Err(ParlotteError::Room {
            message: format!("invalid mxc URI: {}", image.url),
        });
    }
    let info = image
        .info
        .as_deref()
        .and_then(|info| serde_json::from_str::<ImageInfo>(info).ok())
        .unwrap_or_default();
    let body = image.body.as_ref().unwrap_or(&image.shortcode);
    let url = OwnedMxcUri::from(image.url.as_str());
    Ok(StickerEventContent::new(body.clone(), info, url))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn image(shortcode: &str) -> PackImage {
        PackImage {
            shortcode: shortcode.to_owned(),
            body: None,
            url: "mxc://x.org/a".to_owned(),
            is_emoticon: true,
            is_sticker: true,
            info: None,
        }
    }

    #[test]
    fn packs_are_read_with_their_defaults() {
        let content = json!({
            "images": {
                "cat": { "url": "mxc://x.org/a", "body": "a cat", "info": { "w": 128, "h": 64 } },
                "only_sticker": { "url": "mxc://x.org/a", "usage": ["sticker"] },
                "web": { "url": "https://x.org/a.png" },
                "a:b": { "url": "mxc://x.org/a" },
                "broken": 1,
            },
            "pack": { "display_name": " ", "usage": ["emoticon"] },
        });
        let pack = parse_pack("id".to_owned(), "Room", &content).unwrap();
        assert_eq!(pack.name, "Room");
        let found: Vec<_> = pack
            .images
            .iter()
            .map(|i| (i.shortcode.as_str(), i.is_emoticon, i.is_sticker))
            .collect();
        assert_eq!(found, [("cat", true, false), ("only_sticker", false, true)]);

        let sticker = sticker(&pack.images[0]).unwrap();
        assert_eq!(sticker.body, "a cat");
        assert_eq!(sticker.info.width, Some(128u32.into()));

        // Deleted, or not a pack at all.
        for content in [json!({}), json!({ "images": {} }), json!({ "images": [1] })] {
            assert_eq!(parse_pack(String::new(), "", &content), None);
        }
    }

    #[test]
    fn names_become_images_and_the_rest_stays_text() {
        let cat = r#"<img data-mx-emoticon src="mxc://x.org/a" alt="cat" title="cat" height="32">"#;
        let images = [image("cat"), image("ca")];
        for (body, html) in [
            (":cat:", cat.to_owned()),
            ("a:cat::cat:\nb", format!("a{cat}{cat}<br>b")),
            ("<b> & :cat:", format!("&lt;b&gt; &amp; {cat}")),
            (":dog:cat:", format!(":dog{cat}")),
        ] {
            assert_eq!(html_with_images(body, &images), Some(html), "{body}");
        }
        for body in ["cat", ":cat", ":Cat:", ": cat:", "", "a:cat:b", "é:cat:1"] {
            assert_eq!(html_with_images(body, &images), None, "{body}");
        }

        let mut named = image("cat");
        named.body = Some(r#"a "cat" <3"#.to_owned());
        let html = html_with_images(":cat:", &[named]).unwrap();
        assert!(html.contains(r#"alt="a &quot;cat&quot; &lt;3""#), "{html}");
    }

    #[test]
    fn a_sticker_needs_an_uploaded_image() {
        let mut image = image("cat");
        assert_eq!(sticker(&image).unwrap().body, "cat");
        image.info = Some("nonsense".to_owned());
        assert!(sticker(&image).is_ok());
        image.url = "https://x.org/a.png".to_owned();
        assert!(sticker(&image).is_err());
    }
}
