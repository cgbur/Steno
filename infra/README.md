# Steno workspace pilot

One WebSocket API serves one invite-only workspace of up to eight Macs. The pilot is experimental. Test with disposable identities and synthetic phrases before any sensitive conversation.

## What goes where

* Local Steno works without signing in. A configured pilot adds **Workspace**. Google sign-in uses the system browser, a random loopback port, state and PKCE. The relay verifies the Google ID token on connection. It binds the first approved device key to the account. There is no global search or lookup by email.
* A single DynamoDB item holds the roster, device public keys, display names, socket leases and current rooms. An optimistic revision protects membership changes. Content writes check this revision and atomically insert one sealed envelope for each other reader. Personal transcripts and microphone samples stay off this path.
* Every selected reader is entitled to the thread including offline delivery. Joining affects presence and whether the app shows live activity. Sharing speech needs a separate confirmation. The last departure ends the room. Ending a room does not retract earlier mail.
* Each pair compares a code over a separate trusted channel before sharing. The Mac derives directional per-phrase keys with X25519 and HKDF-SHA256 and seals text with ChaChaPoly. This design has no forward secrecy against later device-key compromise and has not been independently reviewed. The service sees identities, membership, traffic sizes and times. A compromised endpoint can see plaintext.
* API Gateway pushes to connected readers. On sync the client requests bounded pages, verifies and commits each phrase to an encrypted local pilot file and acknowledges it. Duplicate IDs are ignored on disk. The relay deletes each envelope on acknowledgment. Each envelope carries a numeric DynamoDB TTL attribute `expires` set by the server to the creation time plus seven days in Unix seconds. Pickup discards and deletes expired mail even before [DynamoDB cleanup](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/TTL.html) runs. The workspace record persists. TTL limits the retrieval window, with no hard storage quota. A disconnected client must sign in again. Never assume a missing confirmation means a message was delivered.

## Prepare

Use a dedicated non-root deployment identity with permissions scoped to these stacks and this function. The generated Lambda runtime role can only use the mailbox table and post to pilot WebSocket connections. Keep the AWS profile, downloaded desktop OAuth configuration, bootstrap code and local stores out of Git.

1. In a dedicated Google project configure the consent screen, select an external testing audience and create a **Desktop app** OAuth client. Only OpenID and profile are needed. Google documents the [basic sign-in exception](https://support.google.com/cloud/answer/15549945?hl=en) to the test user list. Steno checks workspace invitations separately. No Google service account or billing integration is needed by this code.
2. In the intended AWS account and us-west-2, deploy the foundation once. This allocates the on-demand table, route-free API and runtime role. It does not start a service or set up external logging.
3. Compile the isolated handler, run its tests, then install with the public desktop client ID. The installation uploads a zip directly to Lambda. It never writes to a bucket.

~~~sh
aws cloudformation deploy --region us-west-2 --stack-name steno-pilot \
  --template-file infra/pilot.yaml --capabilities CAPABILITY_IAM
cd infra/relay
cargo test --locked
cargo clippy --locked --all-targets -- -D warnings
nix shell nixpkgs#cargo-lambda nixpkgs#zig -c cargo lambda build \
  --release --target aarch64-unknown-linux-musl --locked --output-format zip
cd ../..
STENO_GOOGLE_CLIENT='<desktop-client-id>' ./infra/install.sh
~~~

The installer creates the function once. If route deployment fails after creation, review the stack events and deploy only the routes with the foundation's ApiId parameter. For subsequent code-only updates use Lambda update-function-code after testing. Changing the Google audience or runtime role requires a separate reviewed configuration update.

## Local rehearsal

Run ./test-ui.sh on an Apple silicon Mac before connecting a workspace. Two Swift clients send their normal commands over pipes to the Rust workspace model. The test exercises invitation checks, verification, consent, encrypted live delivery and three pages of pending mail after a restart. Only the test target can inject a transport. An in-memory mailbox stands in for DynamoDB. The rehearsal does not exercise Google authentication, WebSocket networking or AWS permissions.

## Package a workspace pilot

From the repository root, run `./tools/package-mac.sh --pilot` on an Apple silicon Mac. The build reads `~/Library/Application Support/Steno Pilot/Pilot.json`, rejects unexpected fields and verifies the mounted image can load the bundled configuration. The separate `--pilot --distribute` path requires Developer ID and notarization credentials.

Send only `target/dist/Steno-Pilot-arm64.dmg` to the intended tester over a trusted channel. Compare its SHA-256 checksum separately. This build is ad hoc signed and requires macOS 15 or later on Apple silicon. It includes one workspace endpoint and both Google Desktop OAuth fields. Treat those fields as [recoverable by anyone with the image](https://developers.google.com/identity/protocols/oauth2/native-app). Use a dedicated installed-app client. Only an invitation or an existing approved device gives access to the workspace.

The recipient drags Steno into Applications, launches it, enters a fresh invitation and signs in. [Apple documents the first-launch prompt](https://support.apple.com/en-us/102445). Use a notarized build if local policy requires one.

## Two-device check

Launch the pilot from a trusted local path with STENO_PILOT_FILE set to a private JSON file containing the API identifier under api and the desktop OAuth client fields client_id and client_secret under installed. For Desktop launches, use a private file at `~/Library/Application Support/Steno Pilot/Pilot.json` with owner-only access. A bundled Pilot.json takes priority, followed by STENO_PILOT_FILE and then the local file. Do not send a personal token, refresh token or owner code with a build. The default disk image contains no workspace configuration.

1. On the owner Mac, quit Steno and run `open --stdin "$PWD/target/pilot-owner.code" target/Steno.app --args --setup-workspace`. Confirm **Owner invitation ready**, then sign in. Keep this file private. Future sign-ins on that Mac use the same Google account and device key without a code. Any member can select **Copy invite** and share the single-use link privately. It expires after 24 hours. The recipient opens the link in a configured pilot app or pastes it directly on the join screen, then chooses **Join with Google**. A legacy raw code also works in the selected workspace. Each new link replaces only that member’s previous link. Removing the issuer invalidates their unused link. The first successful redemption binds the account and device. No per-user deploy is needed.
2. Compare matching device codes before accepting. Select a person or group to see your transcripts together. Choose **Record** or use the pencil to choose a different set of readers. The app reuses an existing live transcript for the exact same group. Readers stay fixed. On the second Mac check that only presence appears on the live card. **View** announces your presence with the microphone off. Choose **Record** when ready. Alternatively, use the mic on the live card to join and go straight to the reader confirmation. If a reader is unverified, compare the device codes first and then choose **Record**. Choose **Keep viewing** to stay muted. Confirm **Turn on microphone** only after checking the audience, including offline readers. Use a short synthetic test sentence.
3. Disconnect a reader, send another phrase, leave, then reconnect that reader. Check that the saved thread contains both phrases exactly once. Confirm a third uninvited account fails. Check that personal transcripts are untouched. Copy a thread link for the finished shared transcript and verify that disconnecting ends its MCP grant.

## Workspace list and identity

A pilot DMG includes one trusted relay profile. A single-profile pilot hides the workspace switcher. Developer builds can import a trusted configuration file in the same two-field JSON format. Use one distinct Google desktop client per deployment. Each workspace has an independent encrypted vault and device key. Only one connection can be active. Switching requires a fresh sign-in. An invite carries a relay ID and a one-time code. It cannot change the trusted endpoint or OAuth configuration. Never log invite URLs.

Google supplies a display name. The workspace scopes a stable member ID to the relay and the verified Google subject. Email addresses and self-claimed aliases play no role. The client can search an optional directory-supplied handle. This pilot distributes its small member roster to signed-in members and performs searches locally.

For a larger deployment, replace full roster broadcasts with authorized, rate-limited directory lookups scoped to the authenticated workspace. Return stable IDs, display names and directory-managed handles in bounded pages. Bind opaque cursors to the caller and query. Keep recent collaborators and groups available locally, cancel stale searches and recheck membership before admitting readers. Keep device verification separate from display names and handles. This larger service is future work.

## Limits and teardown

The ownership record, single active socket per user, bounded fan-out, 25 read/write unit limits and route throttles are intended for a small trial. These are not a spending cap. No optional CloudTrail trail, log group, dashboard or paid tracing is provisioned. Connections, requests and stored bytes can incur usage charges. Verify account and region before removal.

Delete the steno-pilot-routes stack and wait for deletion. Delete the steno-pilot Lambda function. Finally delete the steno-pilot foundation and wait for deletion. This permanently deletes pending mail, invitations and roster data. Local device copies survive. Revoke the Google OAuth client separately if retiring the workspace.

Before broader use, address token renewal, automatic reconnect and resend, stale presence cleanup, verified device replacement, owner revocation UI, large-library performance, shared edits and redactions, and audited key management. The local MCP helper can read an approved, temporary single-thread snapshot. It cannot browse pilot storage.
