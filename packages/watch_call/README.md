# watch_call

Voice and video calls for the people in a Watch Together room, inside Plezy.
Built for two people, on Macs or an iPhone; the room allows four.

- The call goes straight between the two apps (WebRTC), encrypted. When their
  networks don't allow that, it goes through Cloudflare's TURN relay, still
  encrypted end to end.
- A small Cloudflare Worker (`server/`) introduces the apps to each other. It
  gets names and call state, never sound, video or the room code.
- Everybody in the call needs a Plezy built with the same two settings (below).
  Without them, calls are hidden and Plezy behaves as it always did.

## Set up the server (once)

You need a free Cloudflare account and Node.js.

1. In the Cloudflare dashboard open **Realtime → TURN Server** and create a TURN
   key. Keep its Key ID and API token. Cloudflare may ask for a payment card;
   the first 1,000 GB each month are free.
2. Deploy, then set the three secrets. Each command asks for its value:

   ```sh
   cd packages/watch_call/server
   npm install
   npx wrangler login
   npx wrangler deploy
   openssl rand -hex 24                     # an access key: keep it for the build
   npx wrangler secret put ACCESS_KEY       # that key
   npx wrangler secret put TURN_KEY_ID
   npx wrangler secret put TURN_API_TOKEN
   ```

`wrangler deploy` prints the server's address, and `<address>/health` answers
`ok`. Without the two TURN secrets calls still work, but only between networks
that allow a direct connection.

Never commit these values. The access key also ends up inside the app you build,
so share that build only with people who may use your server.

## Build Plezy for the Mac

Put the server's address and the access key in `packages/watch_call/call_server.json`
(git ignores it):

```json
{
  "WATCH_CALL_SERVER": "https://watch-call.<you>.workers.dev",
  "WATCH_CALL_KEY": "<the access key>"
}
```

Then, in Plezy's main directory:

```sh
flutter build macos --release --dart-define-from-file=packages/watch_call/call_server.json
```

The first build downloads WebRTC. macOS asks for the microphone on the first call
and for the camera when it is first turned on.

## Build Plezy for the iPhone

```sh
flutter build ios --release --dart-define-from-file=packages/watch_call/call_server.json
```

Signing needs your own team and bundle ID in Xcode. With a free Apple account
the app stops opening after 7 days and has to be installed again.

## Use it

Join a Watch Together room, then press the phone button in the room or at the
top of the player. The other person gets a notice with *Join*. The panel drags to
any corner; point at it, or tap it on a phone, for mute, camera, settings, size and
hang up. A phone starts with its front camera and has a button to flip it.

## Sound

The film and the call play from the same app to the same output device.
macOS's own call mode is what usually spoils this: it turns down
everything that isn't the call. So:

| Listening on | Echo cancellation | Microphone |
| --- | --- | --- |
| Wired headphones | WebRTC's own. macOS's call mode is off, so the film isn't touched | The system's |
| Speakers | macOS's, which hears everything the Mac plays, film included. It lowers the film a little; the lowest setting is used | The system's |
| AirPods, anything Bluetooth | macOS's | The system's, normally the AirPods' own |

Plezy notices when the output changes and switches over during the call. The
microphone can be set by hand in the call's settings, and without Bluetooth the
mode too.

AirPods go into their call mode, as in any call app, and the film plays in that
quality. WebRTC's own echo cancellation can't be used with them: they change
their sound format as the call starts, WebRTC restarts its engine for that, and
the microphone then often records nothing.

While AirPods change to call mode, as a call starts, all sound stops for a few
seconds and then comes back. That is expected.

WebRTC's audio engine needs help with this, which `WatchCallPlugin.swift` gives:

- Each change sets the engine up from nothing. WebRTC changes a running one, and
  if macOS refuses halfway it goes on without sound or an error.
- With macOS's call mode off, the engine records and plays through one device. A
  microphone other than the system's is therefore joined with the output in a
  private device that only Plezy sees. No system setting changes.
- The engine sometimes goes back to the system's microphone by itself, so Plezy
  checks which one is in use. If the chosen one won't open, the call uses the
  system's and says so.

### On the iPhone

iOS's own call mode cancels the echo. An app has one audio session there, and
Plezy's player sets it to playback only when a film opens, which ends the call's
microphone. The iPhone's `WatchCallPlugin.swift` looks once a second during a
call, and the call then sets the session up again and restarts its audio.

Tried between a MacBook on its speakers and an iPhone: sound both ways, also
when the call starts before the film. Not tried yet: headphones on the iPhone,
and calls through the TURN relay.

### Check on a real Mac

`tool/sound_check.sh` builds a small app that calls itself, plays notes in place
of a film and measures what the microphone sends in each mode. Run it once with
AirPods and once on the speakers. Where macOS cancels the echo, "film playing"
should be close to "quiet room", and "talking over film" far above both. It needs no server, and no second person. A line with
`FAILED` means the audio didn't run, and the levels after it mean nothing.

`tool/engine_steps.dart` switches modes and microphones without playing
anything. On a MacBook's own speakers and microphone, switching both ways and
hanging up in between works. For AirPods, open the built app with
`--env CHECK_AUTOSTART=silent` several times: it makes the whole call without a
sound, and catches a microphone that only sometimes stays silent.

Measured with AirPods Pro on a MacBook Pro, in what the microphone sends: quiet
room -84 dBFS, film playing -81, talking over the film -13. The other side hears
the voice and not the film.

On the MacBook's speakers at normal volume the microphone picks the film up at
about -31 dBFS, and macOS brings that down to between -43 and -51, the level of
the room itself. Talking over the film hasn't been measured there.

Then with Plezy itself. These depend on Apple's audio system and have not been tested yet. Start Plezy
from a terminal to see the `watch_call:` lines, which say what the audio is doing.

1. AirPods, film playing, start a call: the film stops for a few seconds and
   comes back in call quality, but clear, and the log must say `systemVoiceProcessing=true`.
2. The log must name the AirPods as `input`.
3. Talk while the film plays: the other side must hear you and not the film.
4. Take the AirPods out: the log names the Mac's microphone, and the other side
   must hear neither the film nor themselves.
5. Put them back in: the log names the AirPods again, and the call goes on.

## How it plugs into Plezy

This package knows nothing about Plezy. `lib/watch_call/watch_call_bridge.dart`
is the only place that knows both. Outside it, the hooks are:

- `lib/navigation/profile_session_screen.dart`: the provider and the overlay
- `lib/widgets/video_controls/widgets/video_controls_header.dart`: a button
- `lib/watch_together/screens/watch_together_screen.dart`: a button
- `pubspec.yaml`, and microphone and camera in `macos/Runner/Info.plist`, its
  two `.entitlements` files and `ios/Runner/Info.plist`

`pubspec.lock` and the generated plugin files conflict most easily when merging
a new Plezy release. Take Plezy's version, then run `flutter pub get`.

## Tests

```sh
flutter test                  # in this directory
cd server && npm test         # runs the real Worker locally
```
