//! Integration tests for parlotte-core against a real Synapse (see
//! docker-compose.yml). Run with: `cargo test -p parlotte-integration`.
//!
//! Scope: core behaviour no app-level scenario reaches (sync-loop lifecycle,
//! store persistence, edit-spoof rejection, pagination, error mapping...).
//! User-facing flows are covered end-to-end through the real app by the
//! scenario suite (`make e2e`, apple/Parlotte/E2E) — don't duplicate them here.
//!
//! Each test registers fresh users, so tests are isolated.

#[cfg(test)]
mod tests {
    use parlotte_core::ParlotteClient;
    use serde::Deserialize;
    use std::sync::atomic::{AtomicU32, Ordering};

    // Compile-time so it stays a const; cargo rebuilds when the variable changes.
    const HOMESERVER_URL: &str = match option_env!("PARLOTTE_HOMESERVER") {
        Some(url) => url,
        None => "http://localhost:8008",
    };

    static USER_COUNTER: AtomicU32 = AtomicU32::new(0);

    /// Generate a unique username for each test to avoid conflicts.
    fn unique_username(prefix: &str) -> String {
        let id = USER_COUNTER.fetch_add(1, Ordering::SeqCst);
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis();
        format!("{prefix}_{id}_{ts}")
    }

    #[derive(Deserialize)]
    struct RegisterResponse {
        user_id: String,
    }

    /// Register a user via Synapse's registration API and return a logged-in ParlotteClient.
    fn register_and_login(prefix: &str) -> (ParlotteClient, String) {
        let username = unique_username(prefix);
        let password = "test-password-123";

        // Register via the Matrix client API (open registration is enabled)
        let rt = tokio::runtime::Runtime::new().unwrap();
        let user_id = rt.block_on(async {
            let client = reqwest::Client::new();
            let resp = client
                .post(format!("{HOMESERVER_URL}/_matrix/client/v3/register"))
                .json(&serde_json::json!({
                    "username": username,
                    "password": password,
                    "auth": {
                        "type": "m.login.dummy"
                    }
                }))
                .send()
                .await
                .expect("failed to send registration request");

            let status = resp.status();
            let body = resp.text().await.unwrap();
            assert!(
                status.is_success(),
                "registration failed ({status}): {body}"
            );

            let reg: RegisterResponse = serde_json::from_str(&body).unwrap();
            reg.user_id
        });
        drop(rt);

        // Now create a ParlotteClient and login
        let client =
            ParlotteClient::new(HOMESERVER_URL, None).expect("failed to create parlotte client");
        let session = client
            .login(&username, password)
            .expect("login failed after registration");

        assert_eq!(session.user_id, user_id);
        assert!(!session.device_id.is_empty());

        (client, user_id)
    }

    /// Check if Synapse is reachable. Panics if not.
    fn require_synapse() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        let reachable = rt.block_on(async {
            reqwest::get(format!("{HOMESERVER_URL}/health"))
                .await
                .map(|r| r.status().is_success())
                .unwrap_or(false)
        });
        drop(rt);

        if !reachable {
            panic!(
                "Synapse not reachable at {HOMESERVER_URL}. \
                 Start it with: docker compose -f tests/integration/docker-compose.yml up -d"
            );
        }
    }

    // -- Test: Login with valid credentials --

    // -- Test: Login with invalid credentials --

    #[test]
    fn login_with_invalid_credentials() {
        require_synapse();

        let client = ParlotteClient::new(HOMESERVER_URL, None).unwrap();
        let result = client.login("nonexistent_user_xyz", "wrong_password");

        assert!(result.is_err());
        match result.unwrap_err() {
            parlotte_core::ParlotteError::Auth { message } => {
                assert!(!message.is_empty());
            }
            other => panic!("expected Auth error, got: {other}"),
        }
    }

    // -- Test: Create room and list rooms --

    // -- Test: Two users send and receive messages --

    // -- Test: Multi-message conversation between two users --

    // -- Test: Room display name resolution --

    // -- Test: Leave room --

    // -- Test: Room members --

    // -- Test: Multiple syncs are idempotent --

    #[test]
    fn multiple_syncs_idempotent() {
        require_synapse();
        let (client, _) = register_and_login("multi_sync");

        client.create_room("Stable Room", false).unwrap();

        // Sync multiple times — room count should stay at 1
        client.sync_once().unwrap();
        client.sync_once().unwrap();
        client.sync_once().unwrap();

        let rooms = client.rooms().unwrap();
        assert_eq!(rooms.len(), 1);
    }

    // -- Test: Invite with persistent store --

    #[test]
    fn invite_visible_with_persistent_store() {
        require_synapse();

        let alice_user = unique_username("store_alice");
        let bob_user = unique_username("store_bob");
        let password = "test-password-123";

        // Register both users
        let rt = tokio::runtime::Runtime::new().unwrap();
        let (_alice_id, bob_id) = rt.block_on(async {
            let http = reqwest::Client::new();
            let a = http.post(format!("{HOMESERVER_URL}/_matrix/client/v3/register"))
                .json(&serde_json::json!({"username": alice_user, "password": password, "auth": {"type": "m.login.dummy"}}))
                .send().await.unwrap().json::<RegisterResponse>().await.unwrap();
            let b = http.post(format!("{HOMESERVER_URL}/_matrix/client/v3/register"))
                .json(&serde_json::json!({"username": bob_user, "password": password, "auth": {"type": "m.login.dummy"}}))
                .send().await.unwrap().json::<RegisterResponse>().await.unwrap();
            (a.user_id, b.user_id)
        });
        drop(rt);

        // Create clients with persistent stores (like the app does)
        let alice_store = format!("{}/alice_store", std::env::temp_dir().display());
        let bob_store = format!("{}/bob_store", std::env::temp_dir().display());
        let _ = std::fs::remove_dir_all(&alice_store);
        let _ = std::fs::remove_dir_all(&bob_store);

        let alice = ParlotteClient::new(HOMESERVER_URL, Some(&alice_store)).unwrap();
        alice.login(&alice_user, password).unwrap();
        alice.sync_once().unwrap();

        let bob = ParlotteClient::new(HOMESERVER_URL, Some(&bob_store)).unwrap();
        bob.login(&bob_user, password).unwrap();
        bob.sync_once().unwrap();

        // Bob has no rooms yet
        let bob_rooms = bob.rooms().unwrap();
        assert_eq!(bob_rooms.len(), 0, "Bob should start with no rooms");

        // Alice creates a private room and invites Bob
        let room_id = alice.create_room("StoreTest", false).unwrap();
        alice.sync_once().unwrap();
        alice.invite_user(&room_id, &bob_id).unwrap();

        // Bob syncs — should see the invite
        bob.sync_once().unwrap();
        let bob_rooms = bob.rooms().unwrap();
        let invited = bob_rooms
            .iter()
            .filter(|r| r.is_invited)
            .collect::<Vec<_>>();
        assert_eq!(
            invited.len(),
            1,
            "Bob should see 1 invited room, got {}",
            invited.len()
        );
        assert_eq!(invited[0].id, room_id);

        // Cleanup
        let _ = std::fs::remove_dir_all(&alice_store);
        let _ = std::fs::remove_dir_all(&bob_store);
    }

    // -- Test: Message editing --

    // -- Test: A cross-sender edit must not rewrite another user's message --

    #[test]
    fn edit_from_other_user_is_ignored() {
        require_synapse();
        let (alice, _alice_id) = register_and_login("spoof_alice");
        let (bob, bob_id) = register_and_login("spoof_bob");

        let room_id = alice.create_room("Spoof Test", true).unwrap();
        alice.sync_once().unwrap();
        alice.invite_user(&room_id, &bob_id).unwrap();
        alice.sync_once().unwrap();
        bob.sync_once().unwrap();
        bob.join_room(&room_id).unwrap();
        bob.sync_once().unwrap();

        alice.send_message(&room_id, "Alice's message").unwrap();
        alice.sync_once().unwrap();
        bob.sync_once().unwrap();

        // Bob locates Alice's event. Our own edit_message refuses to edit
        // another user's event, so simulate a malicious client by sending a
        // raw m.replace authored by Bob that targets Alice's event over the
        // Matrix client API directly.
        let msgs = bob.messages(&room_id, 50, None).unwrap().messages;
        let target = msgs
            .iter()
            .find(|m| m.body == "Alice's message")
            .expect("bob should see alice's message");
        let bob_token = bob.session().expect("bob session").access_token;

        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let http = reqwest::Client::new();
            let url = format!(
                "{HOMESERVER_URL}/_matrix/client/v3/rooms/{room_id}/send/m.room.message/spoof_txn_1"
            );
            let resp = http
                .put(&url)
                .bearer_auth(&bob_token)
                .json(&serde_json::json!({
                    "msgtype": "m.text",
                    "body": "* Bob's spoofed edit",
                    "m.new_content": {
                        "msgtype": "m.text",
                        "body": "Bob's spoofed edit"
                    },
                    "m.relates_to": {
                        "rel_type": "m.replace",
                        "event_id": target.event_id
                    }
                }))
                .send()
                .await
                .expect("send raw replace");
            assert!(
                resp.status().is_success(),
                "raw m.replace send failed: {}",
                resp.text().await.unwrap_or_default()
            );
        });
        drop(rt);

        alice.sync_once().unwrap();

        // Alice's client must still show the original text, unedited — the
        // cross-sender replacement must be rejected at aggregation time.
        let msgs = alice.messages(&room_id, 50, None).unwrap().messages;
        let original = msgs
            .iter()
            .find(|m| m.event_id == target.event_id)
            .expect("alice's event should still be present");
        assert_eq!(
            original.body, "Alice's message",
            "cross-sender edit must not rewrite the message"
        );
        assert!(
            !original.is_edited,
            "cross-sender edit must not flag the message as edited"
        );
    }

    // -- Test: Message deletion (redaction) --

    // -- Test: Unread count and read receipts --

    // -- Test: Public room discovery and join --

    #[test]
    fn message_pagination() {
        require_synapse();
        let (alice, _) = register_and_login("page_alice");

        let room_id = alice.create_room("Pagination Test", false).unwrap();
        alice.sync_once().unwrap();

        // Send 8 messages
        for i in 1..=8 {
            alice.send_message(&room_id, &format!("msg-{i}")).unwrap();
        }
        alice.sync_once().unwrap();

        // Fetch first batch (limit 3) — should get the 3 most recent (6, 7, 8)
        let batch1 = alice.messages(&room_id, 3, None).unwrap();
        assert_eq!(batch1.messages.len(), 3);
        // Messages should be oldest-first within the batch
        assert_eq!(batch1.messages[0].body, "msg-6");
        assert_eq!(batch1.messages[1].body, "msg-7");
        assert_eq!(batch1.messages[2].body, "msg-8");
        assert!(
            batch1.end_token.is_some(),
            "Should have a pagination token for more messages"
        );

        // Verify chronological order (timestamps non-decreasing)
        for w in batch1.messages.windows(2) {
            assert!(
                w[0].timestamp_ms <= w[1].timestamp_ms,
                "Messages should be in chronological order"
            );
        }

        // Fetch second batch using the pagination token
        let batch2 = alice
            .messages(&room_id, 3, batch1.end_token.as_deref())
            .unwrap();
        assert_eq!(batch2.messages.len(), 3);
        assert_eq!(batch2.messages[0].body, "msg-3");
        assert_eq!(batch2.messages[1].body, "msg-4");
        assert_eq!(batch2.messages[2].body, "msg-5");

        // Second batch should be older than first batch
        assert!(
            batch2.messages.last().unwrap().timestamp_ms
                <= batch1.messages.first().unwrap().timestamp_ms,
            "Second batch should be older than first batch"
        );

        // Fetch third batch
        let batch3 = alice
            .messages(&room_id, 3, batch2.end_token.as_deref())
            .unwrap();
        // Should get remaining messages (msg-1, msg-2, and possibly room creation event)
        assert!(
            batch3.messages.iter().any(|m| m.body == "msg-1"),
            "Third batch should contain msg-1"
        );
        assert!(
            batch3.messages.iter().any(|m| m.body == "msg-2"),
            "Third batch should contain msg-2"
        );
    }

    // -- Test: Reply to a message --

    // -- Test: Typing indicators between two users --

    // -- Test: Persistent sync loop start -> callback -> stop --

    #[test]
    fn persistent_sync_loop_lifecycle() {
        use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};

        require_synapse();
        let (alice, _alice_id) = register_and_login("syncloop_alice");
        let (bob, bob_id) = register_and_login("syncloop_bob");

        let room_id = alice.create_room("Sync Loop", false).unwrap();
        alice.sync_once().unwrap();
        alice.invite_user(&room_id, &bob_id).unwrap();
        bob.sync_once().unwrap();
        bob.join_room(&room_id).unwrap();
        bob.sync_once().unwrap();

        struct CountingListener {
            updates: Arc<AtomicU32>,
            stopped: Arc<AtomicBool>,
            stopped_error: Arc<std::sync::Mutex<Option<String>>>,
        }
        impl parlotte_core::SyncListener for CountingListener {
            fn on_sync_update(&self) {
                self.updates.fetch_add(1, Ordering::SeqCst);
            }
            fn on_sync_stopped(&self, error: Option<String>) {
                *self.stopped_error.lock().unwrap() = error;
                self.stopped.store(true, Ordering::SeqCst);
            }
        }
        use std::sync::Arc;

        let updates = Arc::new(AtomicU32::new(0));
        let stopped = Arc::new(AtomicBool::new(false));
        let stopped_error = Arc::new(std::sync::Mutex::new(None));
        let listener = Arc::new(CountingListener {
            updates: updates.clone(),
            stopped: stopped.clone(),
            stopped_error: stopped_error.clone(),
        });

        bob.start_sync(listener).unwrap();
        assert!(bob.is_syncing(), "is_syncing should be true after start");

        // Drive at least one sync response: Alice sends a message.
        alice.send_message(&room_id, "wake up bob").unwrap();

        let start = std::time::Instant::now();
        while start.elapsed() < std::time::Duration::from_secs(10) {
            if updates.load(Ordering::SeqCst) > 0 {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(200));
        }
        assert!(
            updates.load(Ordering::SeqCst) > 0,
            "on_sync_update should have fired at least once"
        );

        bob.stop_sync();

        // After a clean stop the loop must report stopped with no error and
        // is_syncing must be false; no further updates should accumulate.
        let start = std::time::Instant::now();
        while start.elapsed() < std::time::Duration::from_secs(5) {
            if stopped.load(Ordering::SeqCst) {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
        assert!(!bob.is_syncing(), "is_syncing should be false after stop");
        assert!(
            stopped.load(Ordering::SeqCst),
            "on_sync_stopped should fire on a clean stop"
        );
        assert!(
            stopped_error.lock().unwrap().is_none(),
            "a clean stop must report no error"
        );

        let after_stop = updates.load(Ordering::SeqCst);
        alice.send_message(&room_id, "are you there").unwrap();
        std::thread::sleep(std::time::Duration::from_secs(2));
        assert_eq!(
            updates.load(Ordering::SeqCst),
            after_stop,
            "no sync updates should fire after stop"
        );
    }

    // -- Test: Create a direct message (m.direct, encrypted, is_direct) --

    // -- Test: Creating a DM twice reuses the same room (no duplicate) --

    #[test]
    fn create_dm_twice_reuses_room() {
        require_synapse();
        let (alice, _alice_id) = register_and_login("dmdup_alice");
        let (_bob, bob_id) = register_and_login("dmdup_bob");

        let first = alice.create_dm(&bob_id).unwrap();
        alice.sync_once().unwrap();
        // A second create for the same user must return the existing DM, not a
        // new room.
        let second = alice.create_dm(&bob_id).unwrap();
        assert_eq!(
            first, second,
            "second create_dm should reuse the existing DM"
        );
    }

    // -- Test: Accepting an invite marks it as read --

    /// Synapse's unread count would otherwise include the invite, but only once
    /// a job that runs every 30 seconds has; so check the receipt instead.
    #[test]
    fn accepting_an_invite_marks_it_read() {
        require_synapse();
        let (alice, _alice_id) = register_and_login("inviteread_alice");
        let (bob, bob_id) = register_and_login("inviteread_bob");
        let room_id = alice.create_room("Invite", false).unwrap();
        alice.sync_once().unwrap();
        alice.invite_user(&room_id, &bob_id).unwrap();
        bob.sync_once().unwrap();
        bob.join_room(&room_id).unwrap();

        let token = bob.session().unwrap().access_token;
        let sync: serde_json::Value = tokio::runtime::Runtime::new().unwrap().block_on(async {
            reqwest::Client::new()
                .get(format!("{HOMESERVER_URL}/_matrix/client/v3/sync?timeout=0"))
                .bearer_auth(token)
                .send()
                .await
                .unwrap()
                .json()
                .await
                .unwrap()
        });
        let room = &sync["rooms"]["join"][&room_id];
        let events = room["timeline"]["events"].as_array().unwrap();
        let join = events
            .iter()
            .rfind(|e| e["type"] == "m.room.member" && e["state_key"] == *bob_id)
            .expect("bob's join");
        let receipts = room["ephemeral"]["events"].as_array().unwrap();
        assert!(
            receipts.iter().any(|e| {
                let read = &e["content"][join["event_id"].as_str().unwrap()]["m.read.private"];
                e["type"] == "m.receipt" && read[&bob_id].is_object()
            }),
            "no receipt for the join in {receipts:?}"
        );
    }

    // -- Test: User directory search finds a registered user --

    #[test]
    fn search_users_finds_registered_user() {
        require_synapse();
        // Search for the whole localpart: a server that saw many runs has more
        // "searchtarget" users than one page of results.
        let (target, target_id) = register_and_login("searchtarget");
        let localpart = target_id[1..target_id.find(':').unwrap()].to_owned();
        target.sync_once().unwrap();

        let (searcher, _id) = register_and_login("searcher");

        // The user directory is populated by a background process, so retry a
        // few times to absorb indexing lag.
        let mut found = false;
        for _ in 0..10 {
            let results = searcher.search_users(&localpart, 10).unwrap();
            if results.iter().any(|u| u.user_id == target_id) {
                found = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(500));
        }
        assert!(found, "search should find the registered target user");
    }

    // -- Test: Dropping the client with sync active must not abort --

    #[test]
    fn dropping_client_with_active_sync_does_not_panic() {
        use std::sync::Arc;
        require_synapse();
        let (client, _id) = register_and_login("drop_active_sync");

        struct NoopListener;
        impl parlotte_core::SyncListener for NoopListener {
            fn on_sync_update(&self) {}
        }

        client.sync_once().unwrap();
        client.start_sync(Arc::new(NoopListener)).unwrap();
        // Let the loop get in-flight (so its Client clone is live).
        std::thread::sleep(std::time::Duration::from_millis(500));

        // Drop WITHOUT calling stop_sync() — this is the teardown path that
        // aborted the process: the SQLite store was dropped after the runtime,
        // outside a reactor. If Drop panics/aborts, the test process dies and
        // the test fails; reaching the assert means teardown was clean.
        drop(client);
    }

    // -- Test: Restarting sync does not leave a second loop running --

    #[test]
    fn restart_sync_does_not_duplicate_loop() {
        use std::sync::atomic::{AtomicU32, Ordering};
        use std::sync::Arc;

        require_synapse();
        let (alice, _alice_id) = register_and_login("syncrestart_alice");
        let (bob, bob_id) = register_and_login("syncrestart_bob");

        let room_id = alice.create_room("Restart", false).unwrap();
        alice.sync_once().unwrap();
        alice.invite_user(&room_id, &bob_id).unwrap();
        bob.sync_once().unwrap();
        bob.join_room(&room_id).unwrap();
        bob.sync_once().unwrap();

        struct CountingListener {
            updates: Arc<AtomicU32>,
        }
        impl parlotte_core::SyncListener for CountingListener {
            fn on_sync_update(&self) {
                self.updates.fetch_add(1, Ordering::SeqCst);
            }
        }

        // First generation, then immediately restart (the logout/login shape
        // that previously spawned a second concurrent loop).
        let first = Arc::new(AtomicU32::new(0));
        bob.start_sync(Arc::new(CountingListener {
            updates: first.clone(),
        }))
        .unwrap();

        let second = Arc::new(AtomicU32::new(0));
        bob.start_sync(Arc::new(CountingListener {
            updates: second.clone(),
        }))
        .unwrap();

        // Let the surviving loop settle, then drive a single message.
        std::thread::sleep(std::time::Duration::from_secs(1));
        let first_baseline = first.load(Ordering::SeqCst);
        alice.send_message(&room_id, "single delivery").unwrap();
        std::thread::sleep(std::time::Duration::from_secs(3));

        // The first generation must be dead: its counter must not advance
        // after the restart. If the old race were present it would keep
        // ticking alongside the new loop.
        assert_eq!(
            first.load(Ordering::SeqCst),
            first_baseline,
            "the replaced sync loop must stop ticking after restart"
        );
        assert!(
            second.load(Ordering::SeqCst) > 0,
            "the current sync loop should be delivering updates"
        );

        bob.stop_sync();
        assert!(!bob.is_syncing());
    }

    // -- Test: Attachment upload + download round-trip --

    /// Build the smallest valid PNG (1x1 transparent pixel).
    /// Used to verify the attachment round-trip without needing real image data.
    fn tiny_png() -> Vec<u8> {
        vec![
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // PNG signature
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, // IHDR chunk
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, // 1x1
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0D, 0x49,
            0x44, 0x41, 0x54, // IDAT chunk
            0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4,
            0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, // IEND chunk
            0xAE, 0x42, 0x60, 0x82,
        ]
    }

    #[test]
    fn attachment_upload_and_download() {
        require_synapse();
        let (alice, _alice_id) = register_and_login("attach_alice");
        let (bob, bob_id) = register_and_login("attach_bob");

        // Alice creates a room and invites Bob (public, unencrypted to keep it simple).
        let room_id = alice.create_room("Media Room", true).unwrap();
        alice.sync_once().unwrap();
        alice.invite_user(&room_id, &bob_id).unwrap();

        bob.sync_once().unwrap();
        bob.join_room(&room_id).unwrap();

        alice.sync_once().unwrap();
        bob.sync_once().unwrap();

        // Alice sends a PNG attachment.
        let payload = tiny_png();
        alice
            .send_attachment(
                &room_id,
                None,
                "pixel.png",
                "image/png",
                payload.clone(),
                Some(1),
                Some(1),
            )
            .expect("alice failed to send attachment");

        alice.sync_once().unwrap();
        bob.sync_once().unwrap();

        // Bob should see the image event with a media_source mxc URI.
        let bob_msgs = bob.messages(&room_id, 50, None).unwrap().messages;
        let image_msg = bob_msgs
            .iter()
            .find(|m| m.message_type == "image")
            .expect("Bob should see the image message");

        assert_eq!(image_msg.body, "pixel.png");
        assert_eq!(image_msg.media_mime_type.as_deref(), Some("image/png"));
        let media_source = image_msg
            .media_source
            .as_deref()
            .expect("image message should carry media_source");
        // media_source is JSON-serialised MediaSource; it should contain an mxc URI
        assert!(
            media_source.contains("mxc://"),
            "expected mxc:// inside media_source, got {media_source}"
        );

        // Bob downloads the media and verifies bytes match Alice's payload.
        let downloaded = bob
            .download_media(media_source)
            .expect("download_media failed");
        assert_eq!(
            downloaded, payload,
            "downloaded bytes should match what Alice uploaded"
        );
    }

    // -- Test: Send and receive reactions --

    // -- Test: User profile (display name + avatar) --

    #[test]
    fn user_profile_display_name_and_avatar() {
        require_synapse();
        let (alice, _alice_id) = register_and_login("profile_alice");

        alice.sync_once().unwrap();

        // Initially, profile should have no display name or avatar
        let profile = alice.get_profile().unwrap();
        // Display name may or may not be set after registration; avatar should be None
        assert!(profile.avatar_url.is_none());

        // Set display name
        alice.set_display_name("Alice Wonderland").unwrap();
        let profile = alice.get_profile().unwrap();
        assert_eq!(profile.display_name.as_deref(), Some("Alice Wonderland"));

        // Update display name
        alice.set_display_name("Alice W.").unwrap();
        let profile = alice.get_profile().unwrap();
        assert_eq!(profile.display_name.as_deref(), Some("Alice W."));

        // Upload avatar
        let avatar_data = tiny_png();
        let mxc_url = alice.set_avatar("image/png", avatar_data).unwrap();
        assert!(
            mxc_url.starts_with("mxc://"),
            "avatar upload should return mxc URL, got: {mxc_url}"
        );

        let profile = alice.get_profile().unwrap();
        assert!(profile.avatar_url.is_some());
        assert!(profile.avatar_url.as_deref().unwrap().starts_with("mxc://"));

        // Remove avatar
        alice.remove_avatar().unwrap();
        let profile = alice.get_profile().unwrap();
        assert!(profile.avatar_url.is_none(), "avatar should be removed");
    }

    #[test]
    fn redact_reaction() {
        require_synapse();
        let (alice, _alice_id) = register_and_login("redact_react_alice");
        let (bob, bob_id) = register_and_login("redact_react_bob");

        let room_id = alice.create_room("Redact Reaction Room", true).unwrap();
        alice.sync_once().unwrap();
        alice.invite_user(&room_id, &bob_id).unwrap();

        bob.sync_once().unwrap();
        bob.join_room(&room_id).unwrap();
        alice.sync_once().unwrap();
        bob.sync_once().unwrap();

        // Alice sends a message
        alice.send_message(&room_id, "React and unreact").unwrap();
        alice.sync_once().unwrap();
        bob.sync_once().unwrap();

        // Bob reacts
        let bob_msgs = bob.messages(&room_id, 50, None).unwrap().messages;
        let target = bob_msgs
            .iter()
            .find(|m| m.body == "React and unreact")
            .unwrap();
        let reaction_event_id = bob
            .send_reaction(&room_id, &target.event_id, "\u{2764}\u{fe0f}")
            .unwrap();

        bob.sync_once().unwrap();
        alice.sync_once().unwrap();

        // Verify the reaction exists
        let alice_msgs = alice.messages(&room_id, 50, None).unwrap().messages;
        let reacted = alice_msgs
            .iter()
            .find(|m| m.body == "React and unreact")
            .unwrap();
        assert!(
            reacted
                .reactions
                .iter()
                .any(|r| r.key == "\u{2764}\u{fe0f}"),
            "reaction should exist before redaction"
        );

        // Bob redacts the reaction
        bob.redact_reaction(&room_id, &reaction_event_id).unwrap();
        bob.sync_once().unwrap();
        alice.sync_once().unwrap();

        // Alice should no longer see the reaction
        let alice_msgs = alice.messages(&room_id, 50, None).unwrap().messages;
        let after = alice_msgs
            .iter()
            .find(|m| m.body == "React and unreact")
            .unwrap();
        assert!(
            !after.reactions.iter().any(|r| r.key == "\u{2764}\u{fe0f}"),
            "reaction should be gone after redaction, got: {:?}",
            after.reactions
        );
    }

    // -- Test: Recovery enable returns a key and flips state --

    #[test]
    fn recovery_enable_and_disable_roundtrip() {
        use parlotte_core::RecoveryState;
        require_synapse();
        let (client, _user) = register_and_login("recovery_roundtrip");

        // Sync at least once so the recovery state machine is initialised.
        client.sync_once().unwrap();

        // Fresh account: no secret storage yet.
        assert!(matches!(
            client.recovery_state(),
            RecoveryState::Disabled | RecoveryState::Unknown
        ));

        let recovery_key = client
            .enable_recovery(None)
            .expect("enable_recovery should succeed on a fresh account");
        assert!(
            !recovery_key.trim().is_empty(),
            "recovery key must not be empty"
        );

        client.sync_once().unwrap();
        assert_eq!(client.recovery_state(), RecoveryState::Enabled);

        client.disable_recovery().expect("disable_recovery failed");
        client.sync_once().unwrap();
        assert_eq!(client.recovery_state(), RecoveryState::Disabled);
    }

    // -- Test: Ignore and unignore a user --

    #[test]
    fn ignore_and_unignore_user_roundtrip() {
        require_synapse();
        let (alice, _alice_id) = register_and_login("ignore_alice");
        let (_bob, bob_id) = register_and_login("ignore_bob");

        // Fresh account: nobody ignored.
        assert!(alice.ignored_users().unwrap().is_empty());

        alice.ignore_user(&bob_id).expect("ignore_user failed");
        alice.sync_once().unwrap();
        let ignored = alice.ignored_users().unwrap();
        assert_eq!(ignored, vec![bob_id.clone()]);

        alice.unignore_user(&bob_id).expect("unignore_user failed");
        alice.sync_once().unwrap();
        assert!(
            alice.ignored_users().unwrap().is_empty(),
            "ignore list should be empty after unignore"
        );
    }

    // -- Timeline API: back-pagination --

    use parlotte_core::{MessageInfo, TimelineListener};
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};

    /// Stores the most recent timeline snapshot delivered by the core.
    struct SnapshotCollector {
        latest: Mutex<Vec<MessageInfo>>,
    }

    impl SnapshotCollector {
        fn new() -> Arc<Self> {
            Arc::new(Self {
                latest: Mutex::new(Vec::new()),
            })
        }
        fn snapshot(&self) -> Vec<MessageInfo> {
            self.latest.lock().unwrap().clone()
        }
    }

    impl TimelineListener for SnapshotCollector {
        fn on_timeline_update(&self, messages: Vec<MessageInfo>) {
            *self.latest.lock().unwrap() = messages;
        }
    }

    /// Poll the collector until `predicate` holds or `timeout` elapses; returns
    /// the last observed snapshot either way.
    fn wait_for(
        collector: &SnapshotCollector,
        timeout: Duration,
        predicate: impl Fn(&[MessageInfo]) -> bool,
    ) -> Vec<MessageInfo> {
        let start = Instant::now();
        loop {
            let snap = collector.snapshot();
            if predicate(&snap) || start.elapsed() > timeout {
                return snap;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    }

    #[test]
    fn timeline_paginates_backwards() {
        require_synapse();
        let (alice, _) = register_and_login("tl_page_alice");
        let room_id = alice.create_room("Pagination Test", false).unwrap();
        alice.sync_once().unwrap();

        for i in 0..6 {
            alice.send_message(&room_id, &format!("msg {i}")).unwrap();
        }
        alice.sync_once().unwrap();

        let collector = SnapshotCollector::new();
        alice.start_timeline(&room_id, collector.clone()).unwrap();
        wait_for(&collector, Duration::from_secs(15), |m| {
            m.iter().any(|x| x.body.starts_with("msg "))
        });

        // Live back-pagination is lazy: the first call is served from the
        // cache and reports "not at start" even on a tiny room; a later call
        // actually paginates and reports hitting the start. This mirrors the
        // app's scroll-to-load (hasMoreMessages stays true until a paginate
        // confirms the start). Loop, bounded, until it reports the start.
        let mut reached_start = false;
        for _ in 0..6 {
            reached_start = alice.paginate_timeline_back(&room_id, 50).unwrap();
            if reached_start {
                break;
            }
        }
        assert!(
            reached_start,
            "repeated back-pagination should reach the start of a small room"
        );

        let snap = collector.snapshot();
        assert!(
            snap.iter().filter(|m| m.body.starts_with("msg ")).count() >= 1,
            "timeline should retain the sent messages after pagination"
        );

        alice.stop_timeline();
    }

    // -- Public room directory: search and paging --

    #[test]
    fn public_rooms_are_searched_and_paged() {
        require_synapse();
        let (client, _) = register_and_login("directory");
        let tag = unique_username("plaza");
        let mut created: Vec<_> = (0..3)
            .map(|i| client.create_room(&format!("{tag} {i}"), true).unwrap())
            .collect();

        let first = client.public_rooms(&tag, None, 2).unwrap();
        assert_eq!(first.rooms.len(), 2);
        let next = first.next_batch.expect("a second page");
        let last = client.public_rooms(&tag, Some(&next), 2).unwrap();
        assert!(last.next_batch.is_none());

        let mut found: Vec<_> = first
            .rooms
            .into_iter()
            .chain(last.rooms)
            .map(|r| r.id)
            .collect();
        found.sort();
        created.sort();
        assert_eq!(found, created);
        for id in created {
            client.leave_room(&id).unwrap();
        }
    }

    // -- Test: a message the SDK hadn't stored when the app died comes back --

    #[test]
    fn message_lost_by_a_crash_returns_after_relaunch() {
        struct Ignore;
        impl parlotte_core::SyncListener for Ignore {
            fn on_sync_update(&self) {}
        }

        require_synapse();
        let (sender, _) = register_and_login("crash_sender");
        let (_, victim_id) = register_and_login("crash_victim");
        let username = victim_id[1..].split(':').next().unwrap();
        let store = std::env::temp_dir().join(username);
        let open = || ParlotteClient::new(HOMESERVER_URL, store.to_str()).unwrap();
        let room_id = sender.create_room("Crash Test", true).unwrap();

        let victim = open();
        victim.login(username, "test-password-123").unwrap();
        victim.join_room(&room_id).unwrap();
        victim.sync_once().unwrap();
        victim.start_sync(Arc::new(Ignore)).unwrap();
        let collector = SnapshotCollector::new();
        victim.start_timeline(&room_id, collector.clone()).unwrap();
        let send = |body: &str| {
            sender.send_message(&room_id, body).unwrap();
            let seen = wait_for(&collector, Duration::from_secs(15), |m| {
                m.iter().any(|m| m.body == body)
            });
            assert!(seen.iter().any(|m| m.body == body), "{body} didn't arrive");
        };
        send("early");
        // Long enough for "early" to count as stored (5 s) and be noted as the
        // position to go back to (checked every 5 s).
        std::thread::sleep(Duration::from_secs(11));
        send("later");
        send("lost");
        let session = victim.session().unwrap();
        victim.shutdown();

        // What dying at the wrong moment leaves behind: a sync position past
        // the message, and no message.
        let db = rusqlite::Connection::open(store.join("matrix-sdk-event-cache.sqlite3")).unwrap();
        let removed = db
            .execute(
                "DELETE FROM event_chunks WHERE (chunk_id, position) = \
                 (SELECT chunk_id, position FROM event_chunks \
                  ORDER BY chunk_id DESC, position DESC LIMIT 1)",
                [],
            )
            .unwrap();
        assert_eq!(removed, 1);
        drop(db);

        let victim = open();
        victim.restore_session(session).unwrap();
        let collector = SnapshotCollector::new();
        victim.start_timeline(&room_id, collector.clone()).unwrap();
        assert!(
            !collector.snapshot().iter().any(|m| m.body == "lost"),
            "the test should have removed the message"
        );
        victim.sync_once().unwrap();
        let bodies: Vec<_> = wait_for(&collector, Duration::from_secs(10), |m| {
            m.iter().any(|m| m.body == "lost")
        })
        .into_iter()
        .map(|m| m.body)
        .collect();
        assert_eq!(bodies, ["early", "later", "lost"], "in order, none twice");

        victim.stop_timeline();
        victim.shutdown();
        let _ = std::fs::remove_dir_all(&store);
    }
}
