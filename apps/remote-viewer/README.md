# Tessera Remote Viewer

A foreground companion for one photographer. It serves a small browser UI and JPEG previews from explicitly configured shoots on a Mac mini. The desktop editor, catalog, sidecars, and originals are not endpoints. Nothing is installed or enabled by running CI.

## Try locally with disposable photos

Requirements: macOS 15+ on Apple Silicon, Node.js 22+, and the matching `tessera-remote-source-macos-arm64` artifact from the GitHub Actions **CI → remote-viewer** job (unzip it and mark the binary executable). Only the CI job needs to compile Swift. Use the JS/CSS from the same commit as the companion.

From the repository root:

```sh
chmod u+x /absolute/path/to/tessera-remote-source
work="$(mktemp -d "$(cd "${TMPDIR:-/tmp}" && pwd -P)/tessera-fixture-XXXXXXXX")"
mkdir "$work/Sample shoot"
cp crates/raw-decode/tests/fixtures/{solid-512,linear-gradient}.jpg "$work/Sample shoot/"
export TESSERA_FIXTURE_ROOT="$work"
(
  umask 077
  node --input-type=module -e '
    import {randomBytes} from "node:crypto";
    const fixtureRoot = process.env.TESSERA_FIXTURE_ROOT;
    console.log(JSON.stringify({
      fixtureRoot, passcode: randomBytes(32).toString("hex"),
      shoots: [{id:"sample", name:"Sample shoot", path:fixtureRoot+"/Sample shoot"}]
    }, null, 2));
  ' > "$work/config.json"
)
node apps/remote-viewer/server.mjs "$work/config.json" /absolute/path/to/tessera-remote-source
```

Open `http://127.0.0.1:4781` on the Mac mini itself. Copy the `passcode` from the private config into the form; don't put it in a URL, terminal history, chat, or screenshots. Stop with Ctrl+C. Fixture mode accepts only a dedicated temporary folder and cannot be used with remote mode.

## Private Tailscale rollout (separate approval required)

Do not run these steps as part of development. The companion stays bound to `127.0.0.1` in both modes; only an explicitly approved Tailscale **Serve** reverse proxy may make it reachable. Do not use Funnel, LAN publishing, port forwarding, the existing port 443 Serve listener, or the existing root route. If 8443 is in use or HTTPS is not already enabled, stop and agree on the rollout before changing anything.

1. On the mini, choose the **exact shoot directories**, not a drive or a parent library. They must be non-symlink folders below `/Volumes/Rut photo` or `/Volumes/Rut video` on their original local disk. Obtain that disk’s **Volume UUID** (not Partition UUID) with `diskutil info "/Volumes/Rut photo"` or `diskutil info "/Volumes/Rut video"`. If the disk has no readable volume UUID, do not serve it. Do not put anything onto the media drives.
2. In a private directory on the mini, create a mode-600 config (use `umask 077`). Generate an independent random passcode as in the fixture command rather than reusing a password. Use the fully qualified Tailscale DNS name and exact `Tailscale-User-Login` for Rut (not a display name), for example:

   ```json
   {
     "passcode": "<replace with the 64-character random hex passcode>",
     "port": 4781,
     "remote": { "origin": "https://mini.example-tailnet.ts.net:8443", "user": "rut@example.net" },
     "shoots": [
       {
         "id": "selected-shoot",
         "name": "Selected shoot",
         "path": "/Volumes/Rut photo/Selected shoot",
         "uuid": "<replace with that volume's UUID>"
       }
     ]
   }
   ```

   Omit `remote` to run locally with this config. Paths and disk IDs never go to the browser. The passcode unlocks all shoots in this config; there are no sharing links, per-shoot accounts, or device enrollment in Tessera.
3. Before enabling Serve, use `tailscale serve status` and `tailscale funnel status` to confirm 8443 is free and is not public. Have the tailnet admin verify access to mini TCP 8443 is limited to Rut’s intended devices or account; check for broad grants that would still match. The companion independently requires Rut’s exact Serve login **on every request** as well as the app passcode for data. Missing identity (for example tagged devices), another tailnet account, or an incorrect host/HTTP origin is rejected. Tailscale Serve strips incoming identity headers; only place the app behind that trusted local proxy. Software already running on the mini can forge local proxy headers, so protecting the account/config and the independent passcode matters.
4. Start the companion in an attended terminal using the production config. After approval, in a separate terminal use the dedicated foreground HTTPS port (no `--bg`):

   ```sh
   tailscale serve --https=8443 http://127.0.0.1:4781
   ```

   Open the configured HTTPS origin from Rut's signed-in browser with Tailscale connected. Before adding personal shoots, verify an approved device reaches the unlock UI, a different tailnet user cannot reach it or receives 403, the correct user without a passcode cannot read shoot data, and the original port 443 Serve route is unchanged. Use a temporary **synthetic** shoot on one approved volume only if Rut separately approves its placement; otherwise validate identity and auth using an unavailable placeholder shoot. No personal media has been activated as part of this work.
5. Stop both foreground commands with Ctrl+C and verify the dedicated route is gone while existing routes remain. To revoke access immediately, stop the companion; rotate by changing the passcode and restarting. Enter the passcode only on your own browsers. There is no cookie, server session, local storage, or browser disk cache policy permitting storage; the passcode is kept in the unlocked tab's memory until lock/close/reload. A viewer can still save a received JPEG or take a screenshot.

## Behavior and limits

- The root allowlist is deliberate. Only direct JPEG, HEIF, PNG, TIFF, and supported RAW filenames in each chosen folder are listed; there is no recursion, filesystem path parameter, original download, upload, catalog query, or drive discovery. If a card is imported/attached, it is not added automatically. No separate card volumes are supported; select a specific copied shoot on an approved drive later.
- The native worker shares Tessera’s mounted-source descriptor and ImageIO preview path. It opens read-only without following symlinks, rejects nested device crossings and hard-linked remote photos, checks the mounted volume’s identity, and pins the shoot’s directory identity. A replacement directory isn't silently trusted. Disconnects stop new previews; reconnect the original drive and restart the companion if its mount identity changed. There is no offline library.
- The grid lists a sorted in-memory snapshot, 96 names per page. It fetches only visible/nearby thumbnails with four browser requests in flight. The companion admits up to 20,000 photos or 80,000 total directory entries per shoot; refresh scans the folder again and invalidates older open snapshots for that shoot. Filename order is natural; no EXIF scan or time-based sort occurs.
- ImageIO produces a 384 px thumbnail and a 2,048 px loupe JPEG (long-edge caps), without copying source EXIF. For RAW, it prefers camera previews when available and can generate a scaled thumbnail when needed. That native fallback can be slower and is not a Tessera Develop render. Format compatibility, orientation, color and embedded resolution vary by camera and shooting mode; unsupported files show **No preview**. Fit/100% is inspection of the JPEG, not original resolution. The 100% view pans by regular touch/trackpad scrolling.
- The Mac keeps a bounded, process-local JPEG cache (64 MiB cost limit / 600 entries). It reopens and checks the source before returning a hit; no disk cache or sidecars are written. The browser holds the active page's loaded thumbs and at most two prefetched neighboring loupe previews in memory. It checks mounted status while visible roughly every 12 seconds and when returning online. An image already received can remain visible until the next check or navigation; no claim of remote deletion is made. Sleep, disconnection, macOS removable-volume permissions and a stopped companion can interrupt viewing.
- The initial implementation uses one native worker, bounded priority admission and a 30-second timeout for a stuck read. For opted-in Macs later, keep source admission and authorization on the mini, queue versioned derivative jobs by `(source identity, revision, render recipe, size)`, coalesce duplicates, cancel stale work, and expose only read-only derivatives through this API. When a worker already has securely provisioned local access to an explicitly assigned shoot, let it claim jobs from an authenticated, bounded backend queue; don't ferry unapproved media or block the UI waiting for a remote worker. Keep local first-preview/interactive jobs ahead of opportunistic background work. No distributed access is implemented here.

## Validation

CI compiles only the needed Swift bridge files, runs `node --test apps/remote-viewer/server.test.mjs` against disposable photos and the Intel macOS binary, and cross-builds the matching Apple Silicon executable. The existing desktop checks remain in place. To rerun these integration tests without compiling on your machine, set `TESSERA_REMOTE_NATIVE` to the downloaded executable.
