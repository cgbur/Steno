# One meeting, one Steno

One Mac transcribes. A tagged reader opens the same text while the meeting is live or finds it later. Nobody else has to contribute audio. Steno works alongside the call.

**Build status.** The local build is a standalone preview. These shared features are in the development source and run against the [local rehearsal](../infra/relay/DOCUMENTS.md). A configured build and a compatible relay are both required for a two-Mac test. Updating the repository or publishing the local DMG does not upgrade a hosted workspace.

## Recording

Get permission before transcribing. Press ⌘N, optionally type a title and press Return. Escape cancels. Mic only is the default. Choose a playing app to capture its output as well. This can include other windows and tabs. Only finalized phrases enter storage. Audio stays in memory. Input names appear only in capture controls. New phrases carry no speaker or input labels. Older encrypted input tags are ignored.

Pause drains both inputs. Resume returns to the same transcript and requests the previously selected app. If that app disappeared, check its status and select a new source explicitly. Stop drains the last phrases. Test with headphones first. Meeting playback feeds local microphone echo cancellation before transcription. The text fallback checks recent phrases in memory.

## Giving access

One deployment hosts one workspace. Open **Workspace** and sign in. To share from the start, type @ followed by a name or alias. Tab completes a verified reader. For a new reader, choose **Compare codes** from the results. Compare the code with the other person over a trusted channel before accepting. This adds a chip without sending anything. Review the chips and choose **Start & share**. To share an active private transcript, type @ in the title. If you’re signed out, choose **Sign in to share**. Use **Live transcript** or Escape to return to the same recording and draft. Check the names and confirm **Share full transcript**. This includes earlier speech. Legacy notes, removed phrases and unrelated transcripts stay private.

An audience is fixed per shared document. **Stop sharing** ends publication to that document while local capture continues. Sharing again creates another document with its own audience and the complete eligible history. It does not revoke the first copy. Editions with the same title are independent. To share a finished recording, open it, choose **Share**, then use the same @ search and confirm the audience.

In **My transcripts**, **All** combines personal recordings and incoming shares. **Mine** shows local recordings. **Shared** shows incoming and outgoing documents. A reader can open any live row without starting audio. The recorder leaving or disconnecting ends live presence. Earlier received content remains available to the original audience under the workspace policy.

### Removing a member

On a relay that supports member removal checks, the workspace owner can use the person-minus button in **Workspace**. Review the name and confirm **Remove member**. This ends any live shares that include that person. Local recording continues. It also closes that person's workspace session and prevents future access under that membership. Copies they already saved can survive. A new invitation starts a new membership without old shared transcripts on the relay. Invitations cannot replace a previously verified key. If that member returns on another Mac, **Device changed** explains why this Pilot blocks sharing with the replacement.

Use **Stop sharing** on the recording itself to end only that publication. Disconnecting a reader's own app leaves their membership intact.

## When the connection drops

The Mac saves pending deliveries in its encrypted workspace store before sending. An unpublished phrase references the original recording and its text digest. The Mac skips it if it changed or was removed. A correction stores the proposed replacement and its base revision.

For a brief outage Steno attempts to reconnect up to three times in 90 seconds while the sign-in is valid. An open reader stays on that transcript. Shared previews, search, copy and agent access resume after checking offline changes. Private recordings on this Mac remain available. If sign-in expires, reconnect manually on the same Mac. Reconciliation reads committed changes before retrying eligible deliveries. It cannot reopen the microphone or restart publication. The local recorder can keep working. Anything captured after the app detects a disconnection stays private. If the relay never accepted the initial share, the audience changed, or the document expired, check the local recording and choose whether to share a fresh copy.

## Reading a share

Look in **My transcripts → All** or **Shared**. Opening an incoming Steno never activates your microphone. An unverified device appears on a locked transcript even if the meeting ended before you opened the app. Choose **Compare codes**. Check the code with the other person over a trusted channel. If it differs, cancel. After verification Steno loads the latest available revisions. Only the recorder has Stop.

When an editor leaves the workspace, the Mac can check their earlier changes with a device key you verified previously. If the key was never verified, the affected transcript stays locked to prevent older text from surfacing. A later verifiable redaction can resolve the missing change. If a local save fails, check free space on the Mac and choose **Try again** in that transcript. Search, copy and agent access to that document remain unavailable until it is current.

Scroll up in a live transcript to read an earlier section. The down arrow returns to the latest words. Reopening a transcript or returning to its window checks for missed changes. Rapid app switches trigger one follow-up check of the last visible transcript. A check already in progress can finish first. When you return to Steno, the updated relay can also signal an entire recording that started and ended while notifications were missing. A correction from another unverified device pauses access to that transcript until the device is verified and the updated text has arrived.

## Corrections and redactions

Use the timestamp menu for a phrase. Any original reader with the required verified keys can submit a correction or redaction to the shared document. The server conditionally replaces the latest encrypted revision for each recipient. Edits preserve phrase order and expiry. A conflict triggers a refresh. Check the new text before retrying. A committed redaction is final. It replaces the content with an authenticated empty marker. Clients reject missing envelopes, mismatched audiences and replays. Each device must synchronize to receive the change.

The recorder keeps a private mapping between local phrase IDs and document IDs. A confirmed change can update the recorder’s personal phrase and its search index. The local edit sheet identifies shared edits when there is one current matching document. For multiple copies, select the intended document under **Shared**. Local-only edits and bulk cleanup never send deletion requests. No service can recall an export or force a disconnected recipient to erase text. A device offline beyond server expiry can miss revisions, including redactions.

## Retention and search

**Manage Stenos** controls completed personal transcripts on this Mac. The default keeps them until deleted. The optional 30, 90 and 365 day policies preview the current deletion count before activation. Shared caches have a separate lifetime. Workspace documents default to 30 days from creation. The operator can change the default for new documents. Legacy mailbox messages still expire after seven days or acknowledgment. Refer to the [wire format](../infra/relay/DOCUMENTS.md) for delivery and TTL behavior.

The client pages authorized content at sign-in and receives updates over the active socket. ⌘K looks through cached shared titles, phrase text, people and groups. ⌘F searches personal passages with the local index. Search terms stay on the Mac. [Agent access](agent.md) grants a temporary snapshot of one selected thread. A synchronized change invalidates that thread’s shared grant. Approve another snapshot to include subsequent speech.

## Before a hosted trial

Run `./test-ui.sh` with the disposable Swift and Rust clients. Run `cargo test --locked --all-targets` under `infra/relay`. Check host and reader on separate Macs only after explicitly releasing the upgraded relay. Test real macOS permissions, output routing, sleep, reconnect after a failed upload, membership changes, expiration, and transport limits. This small-workspace protocol has no independent security review or forward secrecy. Use synthetic content for testing.
