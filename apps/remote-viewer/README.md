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

## Sample-only Tailscale trial (separate approval required)

For the first remote session, use the built-in **sample** mode rather than granting access to a mounted volume. It verifies and stages only four fixed, bundled CC0 JPEGs in an isolated temporary directory and removes that directory when the companion stops. The same native preview and HTTP authentication code is used. The config cannot add shoots or supply a filesystem path in this mode; the ordinary fixture mode still cannot be proxied.

1. Before doing anything live, obtain approval for a short foreground trial on a dedicated, unused HTTPS port. Use `tailscale serve status` and `tailscale funnel status` to inspect it; do not reuse or change any existing listener or route, including the usual HTTPS port. This example uses 9443, but accepts any explicitly configured unprivileged HTTPS port on the exact Serve `.ts.net` origin. Do not use Funnel, port forwarding, or LAN publishing. If HTTPS is not already enabled or the tailnet policy does not restrict the new port to the intended account/devices, stop and agree on separate setup with the administrator.
2. In a private directory on the host (not a media drive), create a mode-600 config with an independent random passcode as in the fixture command. For remote, use the fully qualified Tailscale DNS name, exact port, and exact `Tailscale-User-Login` (not a display name). Omit `remote` for a local sample-only session.

   ```json
   {
     "passcode": "<replace with the 64-character random hex passcode>",
     "port": 4781,
     "remote": { "origin": "https://host.example-tailnet.ts.net:9443", "user": "owner@example.invalid" },
     "sample": true
   }
   ```

3. The companion always binds `127.0.0.1`. Use only the trusted local Tailscale **Serve** proxy: it strips untrusted identity headers and supplies the real identity. The companion checks that identity on **every request**, rejects any different Host/origin, and independently requires the passcode before serving data. Keep the passcode off URLs, logs, and chat. Processes already running as the local user can forge proxy headers, so the independent passcode and trusted local account matter.
4. For a 15-minute trial, use two attended foreground terminals. If GNU `gtimeout` is available, give both commands a deadline as shown. Otherwise use an attended 15-minute timer and stop both manually. Do not install a service or use `--bg`.

   ```sh
   gtimeout --foreground --signal=INT --kill-after=5s 15m \
     node apps/remote-viewer/server.mjs /absolute/private/trial.json /absolute/path/to/tessera-remote-source
   ```

   ```sh
   gtimeout --foreground --signal=INT --kill-after=5s 15m \
     tailscale serve --https=9443 http://127.0.0.1:4781
   ```

   Open the exact HTTPS origin from the permitted device. Verify the sample shoot loads only with the passcode, the permitted user without a passcode cannot read shoot data, and a different account is denied independently. Verify pre-existing Serve routes are unchanged. No real media is needed to exercise this path.
5. Stop both with Ctrl+C to end early. Verify the companion port is closed and only the new Serve listener disappeared. If it remains, turn off only the new port using `tailscale serve --https=9443 off` after verifying it is the trial route; never use `serve reset`. Stop the companion first if anything goes wrong, which makes the photos unreachable even if the separate proxy route still exists. A process forcibly killed before cleanup might leave its temporary **public sample** files; no originals or passcode are written to that directory.

The sample photos are from CC0 Raw Samples Repository entries #745 (Fujifilm X-E2S, harbour), #750 (Nikon D800, trees), #2663 (Canon EOS M50, still life), and #782 (Sony NEX-6, colour study), as recorded in `fixtures/fetch.sh`. Their bundled JPEG previews are already part of the repository’s design assets.

## Choosing real archive or card shoots (after a separate media grant)

Replace `sample: true` with `shoots` only when the operator has explicitly approved the original media. For each shoot, choose an exact relative folder below a single local `/Volumes` mount. Read that specific mounted disk’s **Volume UUID** (not Partition UUID) using `diskutil info "$selected_mount"`. If it has no readable volume UUID or macOS denies access, do not serve it. Do not write configuration or previews to the media.

```json
{
  "passcode": "<replace with the independent random hex passcode>",
  "shoots": [
    {
      "id": "archive-shoot",
      "name": "Approved archive shoot",
      "kind": "archive",
      "volume": "/Volumes/Photo Archive",
      "uuid": "<replace with the archive volume UUID>",
      "folder": "Assignments/Selected shoot"
    },
    {
      "id": "card-shoot",
      "name": "Approved card shoot",
      "kind": "card",
      "volume": "/Volumes/Camera Card",
      "uuid": "<replace with the card volume UUID>",
      "folder": "DCIM/100CAM"
    }
  ]
}
```

An SD card can be viewed directly when macOS mounts it as a local, removable or ejectable disk with a readable UUID, the host grants read access, and the operator pins **one** `DCIM/<child>` in this config. A card’s root or its whole `DCIM` is not a shoot. Insertion alone grants nothing, and a replacement card with the same label does not match the UUID. The worker also pins each shoot directory once opened; replugging the approved card may require a restart. If a card reader does not present a suitable mounted volume, this mode is not available for that reader.

Paths and disk IDs never go to the browser. The passcode unlocks all configured shoots for the one permitted identity. There are no sharing links, per-shoot accounts, server cookies, or browser local storage. The unlocked tab keeps the passcode in memory until lock/close/reload. A viewer can still save a received JPEG or take a screenshot. To revoke access, stop the companion and remove the grant or rotate the passcode before restarting.

## Behavior and limits

- The per-installation allowlist is deliberate. Only direct JPEG, HEIF, PNG, TIFF, and supported RAW filenames in a chosen folder are listed; there is no recursion, filesystem path parameter, original download, upload, catalog query, or drive discovery.
- The native worker shares Tessera’s mounted-source descriptor and ImageIO preview path. It opens read-only without following symlinks, rejects nested device crossings and hard-linked remote photos, checks the mounted volume’s identity, and pins the shoot’s directory identity. A replacement directory isn't silently trusted. Disconnects stop new previews; reconnect the original drive and restart the companion if its mount identity changed. There is no offline library.
- The grid lists a sorted in-memory snapshot, 96 names per page. It fetches only visible/nearby thumbnails with four browser requests in flight. The companion admits up to 20,000 photos or 80,000 total directory entries per shoot; refresh scans the folder again and invalidates older open snapshots for that shoot. Filename order is natural; no EXIF scan or time-based sort occurs.
- ImageIO produces a 384 px thumbnail and a 2,048 px loupe JPEG (long-edge caps), without copying source EXIF. For RAW, it prefers camera previews when available and can generate a scaled thumbnail when needed. That native fallback can be slower and is not a Tessera Develop render. Format compatibility, orientation, color and embedded resolution vary by camera and shooting mode; unsupported files show **No preview**. Fit/100% is inspection of the JPEG, not original resolution. The 100% view pans by regular touch/trackpad scrolling.
- The Mac keeps a bounded, process-local JPEG cache (64 MiB cost limit / 600 entries). It reopens and checks the source before returning a hit; no disk cache or sidecars are written. The browser holds the active page's loaded thumbs and at most two prefetched neighboring loupe previews in memory. It checks mounted status while visible roughly every 12 seconds and when returning online. An image already received can remain visible until the next check or navigation; no claim of remote deletion is made. Sleep, disconnection, macOS removable-volume permissions and a stopped companion can interrupt viewing.
- The initial implementation uses one native worker, bounded priority admission and a 30-second timeout for a stuck read. For opted-in Macs later, keep source admission and authorization on the mini, queue versioned derivative jobs by `(source identity, revision, render recipe, size)`, coalesce duplicates, cancel stale work, and expose only read-only derivatives through this API. When a worker already has securely provisioned local access to an explicitly assigned shoot, let it claim jobs from an authenticated, bounded backend queue; don't ferry unapproved media or block the UI waiting for a remote worker. Keep local first-preview/interactive jobs ahead of opportunistic background work. No distributed access is implemented here.

## Validation

CI compiles only the needed Swift bridge files, runs `node --test apps/remote-viewer/server.test.mjs` on Intel macOS, and cross-builds the matching Apple Silicon executable. The suite uses disposable photos and two disposable read-only disk images to exercise the removable-volume and replacement gates. Existing desktop checks remain in place. To rerun the integration tests without compiling on your machine, set `TESSERA_REMOTE_NATIVE` to the downloaded executable.
