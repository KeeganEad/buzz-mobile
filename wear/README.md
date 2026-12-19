# Buzz for Wear OS (proof of concept)

A small standalone Wear OS app: talk to an agent in one of your channels from
your watch, by voice, keyboard or emoji. It connects to the relay on its own,
so it works with the phone out of reach.

It is a separate Gradle build from the Flutter app, in Kotlin and Compose for
Wear OS:

- `core/` is plain JVM Kotlin: Nostr event signing, the relay connection and
  signed media downloads. Its tests run without a device.
- `app/` is the watch app.

## How it signs in

The watch signs in as you. In a debug build of the phone app, Settings has
**Pair watch**. It lists your communities, with only the one you are using
ticked. After you confirm, the phone sends the watch, for each ticked
community, its name, its relay address and your key there, over the Wear Data
Layer. The system delivers that message only to the same app, signed with the
same certificate, on a watch paired with the phone. The watch stores the keys
encrypted under a key held in the Android Keystore.

Pairing again replaces what the watch holds, so that is also how you add or
drop a community. With more than one on the watch, the bottom of Home shows the current community; tap it to switch. The watch keeps one relay
connection at a time and remembers the last channel used in each community.

A lost watch therefore holds your identity in every community you put on it.
Pair only a watch with a screen lock. There is no unpair action yet;
uninstalling the watch app removes the keys.

## Build and install

Tested with JDK 21, Android SDK 36 and Gradle 8.14.5.

```sh
cd wear
gradle :core:test :app:assembleDebug
adb -s <watch> install -r app/build/outputs/apk/debug/app-debug.apk
```

The phone and watch apps must have the same application id. A phone debug
build from a git worktree carries an id suffix; pass the same one to the
watch build with `-PidSuffix=.<suffix>`.

## Local watch preview

Build with `gradle :app:assembleDebug -PidSuffix=.wearpreview` for a separate
debug installation with sample conversations. Messages stay in memory.
Open Messages → Solo Chats → Trip ideas for a single agent, or Group ideas
to change agents. Reply opens the system input screen for dictation, emoji
or keyboard input. Long-press a bubble to react or reply to a message.
Scroll to the top and tap the chat name to view people.

Add Recent DMs from the watch tile picker after launching Buzz. The tile
shows up to six one-to-one DMs, ordered by the latest message in either
direction. Tap a portrait to open the DM or Messages for the full list.
The tile caches names, conversation IDs and thumbnails in private app
storage. It refreshes when Buzz connects and clears when pairing changes
or you switch communities.

The creation forms are previews in all builds. Mark as read affects only
the current feed. Unread and workspace groups use sample data in preview.
Pairing copies each community's dark chat accent and the active community's
default agent when available. Pair again to refresh these preferences.

## Not done yet

- Reconnecting on its own after the network drops (it reconnects when the app
  is reopened).
- Unpairing, and refusing to pair a watch that has no screen lock.
- Dedicated thread views, reaction counts, sending media and video playback.

## Icons

The watch draws the same Tabler icons as the phone app. `app/src/main/res/font/tabler_icons.ttf`
holds only the glyphs listed in `Icons.kt`, cut from the phone's `assets/fonts/TablerIcons.ttf`
(MIT, see `app/TABLER_ICONS_LICENSE.txt`). To add an icon, add its code point to `Icons.kt` and
to this command, then run it from `wear/`:

```sh
python3 -m venv /tmp/buzz-font-tools
/tmp/buzz-font-tools/bin/pip install fonttools==4.60.1
/tmp/buzz-font-tools/bin/pyftsubset ../assets/fonts/TablerIcons.ttf \
  --unicodes=ea60,eb55,ea5e,eaf0,eaf7,f7b9,ebd6,f00b,eb16,ea5f,eac4,eaed,eaef,eae2,eabc,eb1c,eb0b \
  --no-hinting --name-IDs='*' \
  --output-file=app/src/main/res/font/tabler_icons.ttf
```

### Local notification demo

For a debug emulator with the sample app installed, allow notifications and
run the following from the watch face. Select the emulator with ANDROID_SERIAL.

```sh
adb shell pm grant xyz.block.buzz.mobile.wearpreview android.permission.POST_NOTIFICATIONS
adb shell am broadcast -n xyz.block.buzz.mobile.wearpreview/xyz.block.buzz.wear.PreviewNotice --ez group true
```

Wear OS controls the incoming glance and the expanded reply controls.
Use `--ez quiet true` to post just to the tray or `--ez clear true` to dismiss
the demo. Replies stay in the local notification. Open app launches Buzz.
The two posters come from the mobile agent avatar catalog (Fuzzies 3 and Pollies 10).
