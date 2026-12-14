# Forward a message

A person can forward a message from its long-press menu into another conversation, as on desktop. The wire format is desktop's, byte for byte, so each client reads the other's forwards. This ADR records what that fixes and the seams the mobile side keeps.

A forward is one kind 9 event in the destination: the `h` tag, one `["buzz:forward","1",<JSON snapshot>]` tag, the original's `imeta` and `emoji` tags, and as content the forwarder's note, a blank line, then a quoted copy (`Forwarded message from {author} · {time}` and the original text with each line prefixed by `> `). Because the quote is plain text, a client that doesn't know forwards shows an ordinary message. A client that does accepts the snapshot only when the content is exactly the quote or ends with a blank line and the quote, so the snapshot can't say something the visible text doesn't. A forward of a forward flattens to the original, so it names the original author. The format lives in `lib/shared/forward/forward_snapshot.dart`, and its tests are the vectors from desktop's tests.

Mentions in the note follow the destination's members: people in it get `p` tags and anyone else a `mention` tag. The note composer is the real composer, with attachments off and `@` offering only the destination's members (or the picked people), through a draft key of its own, so a forward never stops to ask whether to invite someone.

The Send to sheet reads a `ForwardPickerData` and sends through a `ForwardSender` (`lib/features/channels/forward/forward_models.dart`). The app's sender resolves the destination (an existing conversation, the DM of picked people opened when sending, or a new Solo chat created with the forward as its first message), and signs the event once so that a second try after a failure republishes the same event rather than a second copy. A later share extension runs a separate Flutter engine on saved data, and supplies its own picker data and sender without the app's providers.

## Considered options

- **Forward as a link to the original.** Rejected: it fails for private sources, and the destination's readers can't open it.
- **A forward-only event kind.** Rejected: desktop already ships the tag on kind 9, and a new kind would hide forwards from every client that doesn't know it.

## Consequences

Received forwards still render as the quoted text on mobile; showing them as a card is separate work. Mobile adds `p` tags for every recipient of a DM, as for any DM message, where desktop addresses only agent partners. The tag order differs from desktop's, with the same set of tags.
