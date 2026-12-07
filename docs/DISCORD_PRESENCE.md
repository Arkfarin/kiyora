# Discord Rich Presence (Linux)

Discord Rich Presence is optional and disabled by default. It is provided by
the Rust playback backend using the running desktop client's local Unix IPC
socket. It does not require a Discord token, OAuth login, HTTP request, or
external artwork service.

## Configuration

Create an application in the Discord Developer Portal and copy its numeric
Application ID. Configure it in Kiyora's Discord settings, or set
`KIYORA_DISCORD_APPLICATION_ID` before starting Kiyora as an explicit opt-in
when no persisted configuration exists. Saved settings override the environment.
No production Application ID or Discord asset key is assumed by the backend.

Device-local settings are stored in `discord-presence.json` at the Kiyora data
root. Example (replace the illustrative ID and asset key with your own):

```json
{
  "enabled": true,
  "application_id": "123456789",
  "show_album": true,
  "show_paused": true,
  "show_progress": true,
  "show_artwork": true,
  "artwork_asset_key": "kiyora_logo"
}
```

The optional asset key must name an image already registered with your Discord
application. Set it to `null` to omit the image. Private album artwork, local
paths, Telegram URLs and credentials are never sent to Discord. The activity
contains the track title, artist, optional album, optional elapsed time and a
public GitHub button. Paused playback removes timestamps; disabling the pause
option clears the activity instead. Stop, buffering, profile closure and
disabling presence clear the activity.

## Linux clients

Start the Discord desktop application before or during playback. Socket
discovery checks `discord-ipc-0` through `discord-ipc-9` in
`XDG_RUNTIME_DIR`, temporary directories and common Flatpak application
subdirectories. Only a local IPC peer running as the same user is accepted.
The browser version of Discord does not provide the desktop IPC socket.

The backend retries unavailable or disconnected clients with bounded exponential
backoff. A Discord failure does not stop audio playback. Discord's own activity
privacy preferences determine whether other users can see the published activity.

## Validation

Run `cargo test -p vault-core backend::discord::tests --lib` from `rust/`.
The test server exercises local IPC framing, handshake, ping/pong, activity
acknowledgment, reconnect, pause, refiltering and clearing. Rendering in the
official Discord client requires an actual registered Application ID and client.
