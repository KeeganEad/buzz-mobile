# No embedded profile pictures

The mobile app shows a profile picture only when it is a link to an image. An [embedded picture](../../CONTEXT.md#embedded-picture), one carried inline in the profile as a `data:` URL, shows the same fallback as a missing picture: the person's initial, or an agent's placeholder. That holds on every surface: avatars in the app, native bars and sheets, the reactions sheet, and notifications on iOS and Android, which never cache, decode or send an embedded picture.

The one exception is the [legacy emoji avatar](../../CONTEXT.md#legacy-emoji-avatar), the SVG older clients saved when someone picked an emoji. The app reads only its emoji and background colour and draws them, once per picture, to the same PNG it uploads when someone picks an emoji avatar today. Every surface in the app shows that PNG. Notifications show no picture for it. Nothing in the app renders SVG from a profile.

We chose this because embedded pictures cost more than they're worth. No current client writes one: buzz-app and this app upload the image and save its link. On one large community, 638 of about 40,000 profiles seen over 132 days carried an embedded PNG, none JPEG or WebP, the newest 43 days old, and they were mostly agents an older desktop app created. They ran from 3 to 217 KB, with a median of 26 KB, inside the profile event itself, so every profile fetch, cache and notification payload carried them. Each surface that showed one needed its own decoding, size limits and cache keys. Legacy emoji avatars are different: 907 profiles there still have one, 76 of them updated in the last week, and they are a few hundred bytes of fixed template, so supporting them costs one small parser.

## Considered options

- **Keep rendering embedded pictures.** Rejected for the cost above: every avatar surface, the Android notification cache and the iOS notification extension each carried decoding and limits for a picture no client writes.
- **Have the app re-upload an embedded or legacy picture and save the link in the profile.** Rejected: the app doesn't rewrite stored user data on someone's behalf. A profile is the person's own record, and changing it is their choice, not a side effect of opening the app.
- **Keep rendering legacy emoji avatars as SVG.** Rejected: it kept an SVG renderer in the app and the notification extension for one fixed template, and drew the emoji three different ways. Reading the two values and drawing them once is smaller and looks the same everywhere.

## Consequences

Don't add `data:` URL handling to avatar or notification code to show an embedded picture, and don't add an SVG renderer for profile pictures. Someone with an embedded picture sees their initial on mobile until they pick a new picture, which the app uploads.

This is about profile pictures. Images the app itself holds are not profile data and aren't affected, such as a community's icon, which the app downloads or reads from relay metadata and keeps as a PNG.
