# containers

Personal container images, published to `ghcr.io/ronaldphilipsen/<app>`.
A copy of each app except `actions-runner`, `forgejo-job`, `vchord` and `vps-edge` is also on `atcr.io/rphilipsen.nl/<app>`; a pull from there needs an AT Protocol login.

The layout and CI approach follow
[home-operations/containers](https://github.com/home-operations/containers),
scaled down for a personal repository.

## Images

| App | Image | Description |
| --- | ----- | ----------- |
| [actions-runner](apps/actions-runner) | `ghcr.io/ronaldphilipsen/actions-runner` | [GitHub's runner image](https://github.com/actions/runner) for Actions Runner Controller plus common tools (`envsubst`, `gh`, `yq`, `jo`, moreutils). Based on the [home-operations image](https://github.com/home-operations/containers/tree/main/apps/actions-runner) |
| [db-bridge](apps/db-bridge) | `ghcr.io/ronaldphilipsen/db-bridge` | spiffe-helper (SPIFFE SVID fetch and rotation) plus a small Go mTLS Postgres bridge, on `scratch` (no shell, and db-bridge is PID 1 and supervises spiffe-helper) |
| [forgejo-job](apps/forgejo-job) | `ghcr.io/ronaldphilipsen/forgejo-job` | Ubuntu 26.04 job image for Forgejo Actions runners: Node.js, Docker CLI with buildx and compose, `gh`, `yq`, `envsubst`, Python and C/C++ build tools (gcc, clang, cmake, mold, lld). Runs as user 1000 |
| [grayjay-desktop](apps/grayjay-desktop) | `ghcr.io/ronaldphilipsen/grayjay-desktop` | [Grayjay Desktop](https://github.com/futo-org/Grayjay.Desktop), the official Linux build with its Debian trixie libraries, pruned onto `scratch` (no shell), as a Wayland client for a kiosk compositor (weston kiosk-shell). The data is in `/config` and the self-update is off. The [kiosk launcher](https://git.rphilipsen.nl/ronald245/kiosk-launcher) is PID 1: it supervises Grayjay, waits for a display, and sets the HDMI audio output. A small program installs the plugins that `GRAYJAY_PLUGINS` lists, through the DevTools port of Grayjay's Chromium, which listens on the loopback address. The tag is `<Grayjay version>.<build>`, for example `29.1`. FUTO Source First License 1.1 (non-commercial use) |
| [jellyfin-desktop](apps/jellyfin-desktop) | `ghcr.io/ronaldphilipsen/jellyfin-desktop` | [Jellyfin Desktop](https://github.com/jellyfin/jellyfin-desktop) built from source on Debian trixie and pruned onto `scratch` (no shell, the [kiosk launcher](https://git.rphilipsen.nl/ronald245/kiosk-launcher) is PID 1, supervises the client, sets the server and the HDMI audio output, and sends OpenTelemetry metrics and traces), as a Wayland client for a kiosk compositor (weston kiosk-shell) |
| [runner-k8s-plugin](apps/runner-k8s-plugin) | `ghcr.io/ronaldphilipsen/runner-k8s-plugin` | [Plugin](https://git.erwanleboucher.dev/eleboucher/runner-k8s-plugin) that runs the jobs of a Forgejo runner as Kubernetes pods, built from a reviewed commit on distroless `static`. The source is modified: [patches](apps/runner-k8s-plugin/patches) keep the environment of a job out of the Kubernetes API request URL. Runs as user 1000. GPL-3.0-or-later |
| [vchord](apps/vchord) | `ghcr.io/ronaldphilipsen/vchord` | [VectorChord](https://github.com/pgsty/vchord) from the pgsty fork as a CloudNativePG image-volume extension (`lib/`, `share/extension/`, `licenses/` on `scratch`). The tag is `<vchord>-<PostgreSQL major>-<Debian release>`, for example `1.5.0-18-trixie`. Use it with `ghcr.io/cloudnative-pg/pgvector` for the same major and release |
| [vps-edge](apps/vps-edge) | `ghcr.io/ronaldphilipsen/vps-edge` | A complete operating system, not an application container: [Fedora bootc](https://docs.fedoraproject.org/en-US/bootc/) with [Towonel](https://git.ow-ops.eu/towonel) and Caddy, for the one public server of the author. The names, the network and the SSH key in it are those of that server, so it is not useful on another one. The tag is `<Fedora release>.<workflow run>`, for example `45.120`. See [vps-edge](#vps-edge) |
| [weston](apps/weston) | `ghcr.io/ronaldphilipsen/weston` | [weston](https://gitlab.freedesktop.org/wayland/weston) and [seatd](https://sr.ht/~kennylevinsen/seatd/) from Debian trixie for a kiosk pod, on `scratch` (no shell): only the two programs, the kiosk shell, the DRM and headless backends, the GL renderer, the Mesa drivers and the libraries that these load. The [kiosk launcher](https://git.rphilipsen.nl/ronald245/kiosk-launcher) is PID 1 and starts weston again when the displays change, because a container gets no hotplug events. The tag is `<weston version>.<build>`, for example `14.0.2.1` |

## Layout

```text
apps/<app>/
  Dockerfile        # the image
  docker-bake.hcl   # APP, VERSION, SOURCE, platforms
  test.sh           # optional smoke test: test.sh <image>
  release.env       # optional release options: AUTO_VERSION=true, CHANNEL=stable
```

## Tags

Each release pushes one tag: the `VERSION` from `apps/<app>/docker-bake.hcl`.
There are no floating tags (`latest`, `rolling`, `1`, `1.1`). The exception is
[vps-edge](#vps-edge): CI makes its version, an existing version is an error,
and it has the tag `stable`.

CI never overwrites a tag. Before it pushes, CI lists the tags in GHCR. If
`VERSION` already exists, CI builds and tests the image but does not push it,
and it writes a warning. CI checks again just before the push. If the tag
appeared during the build, the job fails.

Pin images by digest, for example:

```yaml
image: ghcr.io/ronaldphilipsen/db-bridge:1.1.3@sha256:<digest>
```

## Verify an image

CI signs each released digest with the cosign key in the Forgejo secrets, and
attests its SLSA provenance and SPDX SBOM, which BuildKit makes. The public key
is [`cosign.pub`](cosign.pub). The signature and the attestations are in the
public transparency log (Rekor):

```sh
cosign verify --key cosign.pub ghcr.io/ronaldphilipsen/db-bridge@sha256:<digest>
cosign verify-attestation --key cosign.pub --type slsaprovenance1 \
    ghcr.io/ronaldphilipsen/db-bridge@sha256:<digest>
```

Use `--type spdxjson` for the SBOM. An SBOM of more than 10 MB, such as the
one of `vps-edge`, has no attestation of its own, because the public log refuses
it. The signed image index holds it.

Images released before the move to Forgejo also have a GitHub build
provenance attestation.

## Release an app

1. Change files in `apps/<app>/`.
2. Set `VERSION` in `apps/<app>/docker-bake.hcl` to a version that is not in GHCR yet.
   Where `VERSION` is `UPSTREAM_VERSION.BUILD` (jellyfin-desktop,
   grayjay-desktop), raise `BUILD` for a change without a new upstream
   release. Never lower or reset `BUILD` of jellyfin-desktop: Renovate in
   home-ops orders these tags by it.
3. Merge to `main`. The `Release` workflow builds every changed app, pushes the
   new tag, reads the digest back from the registry, checks that the image can
   be pulled without credentials, and signs and attests the digest with cosign.

To build again by hand, run the `Release` workflow with `workflow_dispatch`
(`app`, `release`, `no-cache`).

## vps-edge

The server follows the tag `stable`. Each night at 04:00 (Europe/Amsterdam) it
installs the image behind that tag and restarts, if the image is new and has a
signature of the key [`cosign.pub`](cosign.pub). If the new system fails its
boot check, the server goes back to the old one and does not try that image
again.

`apps/vps-edge/release.env` turns on two options for this app only. The file is
data, and CI stops at a line that it does not know:

- `AUTO_VERSION=true`: the version is the first part of `VERSION` and the number
  of the workflow run. So each merge to `main` that changes the app is a
  release. CI stops, also in a pull request, if the first part is not the
  Fedora release in the image.
- `CHANNEL=stable`: after the push, CI makes sure that the image has the layers
  of the tested one. It signs the digest again in the format that bootc
  accepts, and opens the image with the signature policy of the image itself.
  Only then does it move `stable`. If a step before the move fails, or if a newer
  version exists, `stable` stays where it is. If the move itself fails, `stable`
  possibly moved, and the error says so.

A repeated run cannot release, because its version exists already. Start a new
run of the `Release` workflow on `main` with `app: vps-edge` and `release`.

To go back to an older release, move the tag by hand. The next release moves it
forward again:

```sh
docker buildx imagetools create --tag ghcr.io/ronaldphilipsen/vps-edge:stable \
    ghcr.io/ronaldphilipsen/vps-edge@sha256:<digest of the older release>
```

If the new system does not start at all, the server goes back too: a failure of
the kernel or of the early boot restarts it, and GRUB uses the old system after
three failed starts.

The commands below work in fish. Run them in the root folder of this repository.
First set the address of the server, for example `set server 192.0.2.10`. SSH
needs the private key of `admin`, so set `IdentityFile` for that address in
`~/.ssh/config`. Also set `IdentitiesOnly yes`: the server closes the connection
after three wrong keys, and an SSH agent can offer more. The disk image needs only
rootless Podman and KVM.

### Install the server

1. Make sure that `stable` exists and is public. After the first release, open the
   package `vps-edge` on GitHub and set its visibility to public. If that release
   stopped at the signature test, start a new run of the `Release` workflow on
   `main` with `app: vps-edge` and `release: true`.
2. In the netcup panel, set the firewall. The policy `public` accepts TCP 443,
   UDP 51820, UDP 51821 over IPv4, ICMP, ICMPv6, and UDP replies from the ports 53
   and 123. netcup drops all other incoming traffic.

   For IPv6 at home, the policy `public` also accepts all incoming UDP with the
   destination `2a03:4000:20:367::/64`. netcup does not keep state for UDP, so the
   answers to devices at home, for example QUIC, need this rule. The firewall of the
   server drops new connections.
3. Make the disk image. This checks the signature:

   ```fish
   apps/vps-edge/vm/run.sh disk ghcr.io/ronaldphilipsen/vps-edge:stable ~/vps-edge.qcow2
   ```

4. In the netcup panel, upload the file and write it to the disk of the server.
   **This erases the disk.** Then start the server. The first start makes new
   keys and a new, empty hub database (`hub.db`).
5. Connect the tunnel, because SSH works only through it. The new system has a new
   key for the tunnel. [Open a root shell](#open-a-root-shell-without-ssh), and read
   the public key with `cat /etc/wireguard/wg-home.pub`. Write it into the
   configuration of the server at home. If you do not want to copy it from the screen,
   first open SSH from outside, as described there.

   Then log in and look at the state. The new system also has a new host key, so
   first remove the old key of the public address. The last command must print
   `active`:

   ```fish
   ssh-keygen -R <public address of the server>
   ssh admin@$server sudo bootc status
   ssh admin@$server systemctl is-active greenboot-healthcheck.service
   ```

6. Make A and AAAA records for the names of the hub and the edge
   (`TOWONEL_HUB_PUBLIC_URL` and `TOWONEL_EDGE_ADVERTISED_ADDRESSES` in the
   [Quadlet](apps/vps-edge/rootfs/usr/share/containers/systemd/towonel.container)).
   Do not use a proxy, for example that of Cloudflare. Then restart Towonel, so
   that Caddy asks for its certificate now:

   ```fish
   ssh admin@$server sudo systemctl restart towonel.service
   curl https://<name of the hub>/v1/health
   ```

7. Save the keys in 1Password. If you did this before step 6, do it again with
   `--force`, because Caddy has its ACME account only after step 6:

   ```fish
   apps/vps-edge/scripts/keys.sh pull $server
   apps/vps-edge/scripts/keys.sh pull $server --force
   ```

8. For logs, metrics and traces, put the token in the field `password` of the item
   `otlp-external-vps` in the vault `Kubernetes`. Then write it to the server.
   With the same keys, `push` keeps the database:

   ```fish
   apps/vps-edge/scripts/keys.sh push $server --force
   ```

9. Make an invite for the agent at home. This prints a secret token:

   ```fish
   ssh admin@$server 'sudo podman exec towonel sh -c "TOWONEL_OPERATOR_KEY=\$(cat /data/operator.key) towonel invite create --hub-url http://127.0.0.1:8443 --name home --hostnames \"*.<domain>\""'
   ```

### Recover the server

1. First try the older system. Open the screen of the server in the netcup panel
   and restart the server. The GRUB menu shows for only one second, so press an
   arrow key again and again during the start. Choose the second entry. This is
   not tested on netcup yet. The choice is for one start only. To keep the older
   system, log in and run `sudo bootc rollback`.
2. If that does not help, install the server again: steps 2 to 4 above. The
   firewall and the DNS records stay as they are, if the address is the same.
3. Connect the tunnel (step 5 above), and restore the keys directly after that. The
   tunnel shows that you talk to your own server, although its host key is new.

   ```fish
   apps/vps-edge/scripts/keys.sh push $server --force
   ```

   This also writes the token for the telemetry.
4. The hub database is new, so the old invite does not work. Make a new one
   (step 9 above) and give it to the agent at home.

### IPv6 for the home network

netcup routes the block `2a03:4000:20:367::/64` to the server. A WireGuard tunnel
carries it to a server at home, which opens the tunnel to UDP port 51821. UDP port
51820 is the tunnel of Towonel. The firewall lets devices at home open connections
to the internet. It drops new connections from the internet to them, and SSH from
them to the server. The tunnel runs only while the firewall runs. Do
not stop `nftables.service` or the tunnel over SSH, because this closes your
connection. A restart of the server starts both again.
While the tunnel is down, the server refuses packets for the block. A problem with the tunnel
is not a reason to go back to an older image.

The server makes its own private key at the first start. The key never leaves the
server, and `keys.sh` does not save it. An update keeps it. But if the server goes
back to an image without the tunnel, the next image with the tunnel makes a new
key. So read the public key only after greenboot accepted the boot. The first
command below must print `active`.

The [configuration](apps/vps-edge/rootfs/etc/wireguard/wg-home.conf) holds the
public key of the server at home. Show the public key of this server, or the state
of the tunnel:

```fish
ssh admin@$server systemctl is-active greenboot-healthcheck.service
ssh admin@$server sudo cat /etc/wireguard/wg-home.pub
ssh admin@$server sudo wg show wg-home
```

To replace the key of this server, make a new one and read its public key. The
tunnel keeps the old key until it starts again:

```fish
ssh admin@$server sudo rm /etc/wireguard/wg-home.key
ssh admin@$server sudo /usr/libexec/vps-home-key
ssh admin@$server sudo cat /etc/wireguard/wg-home.pub
```

Then restart the tunnel. This closes your SSH connection. Write the new public key
into the configuration of the server at home. Until then, neither IPv6 nor SSH works:

```fish
ssh admin@$server sudo systemctl restart --no-block wg-quick@wg-home.service
```

If the key is damaged, the tunnel does not start. Then
[open a root shell](#open-a-root-shell-without-ssh), remove the key and run
`systemctl restart wg-quick@wg-home.service`.

To replace the key of the server at home, change `PublicKey` in the configuration
and in `apps/vps-edge/test.sh` and `apps/vps-edge/vm/test-vm.sh`. Then release a new
image.

### SSH through the tunnel

The two ends of the tunnel also have IPv4 addresses of their own: 10.255.255.1 is
this server, and 10.255.255.2 is the server at home. The firewall accepts SSH from
the tunnel only between these two addresses. A device at home sends only IPv6
through the tunnel, so it cannot reach SSH.

Your workstation goes through the server at home. It needs no route to the tunnel.
Put this in `~/.ssh/config`, and use `set server vps-edge` for the commands on this
page:

```text
Host vps-edge
    HostName 10.255.255.1
    User admin
    IdentityFile ~/.ssh/<private key of admin>
    IdentitiesOnly yes
    HostKeyAlias <public address of the server>
    ProxyJump <user>@<address of the server at home>
```

`HostKeyAlias` uses the host key that your workstation already knows for the public
address. The private key stays on the workstation. The server at home only forwards
the encrypted connection.

The tunnel does not depend on the address of your home, because the server at home
opens it. The [configuration](https://git.rphilipsen.nl/ronald245/home-ops/src/branch/main/opentofu/host/files/ipv6)
of that end is in the repository `home-ops`.

### Open a root shell without SSH

Use this if SSH does not work, for example because the server at home is off. No
user has a password, so the login prompt on the screen does not help. But GRUB, the
boot menu, can start a root shell. You need the netcup panel. The restart stops
the public services for about a minute.

1. Open the screen of the server in the netcup panel and restart the server. The
   GRUB menu shows for only one second, so press an arrow key again and again during
   the start.
2. Select the first entry and press `e`. Go to the line that starts with `linux`,
   press the key End, and add a space and this text:

   ```text
   systemd.debug_shell=1
   ```

3. Press Ctrl+X. The server starts as usual. This change is for one start only.
4. When the login prompt shows, press Ctrl+Alt+F9. This opens a root shell. The
   keyboard has the US layout.
5. If you need SSH from outside, open it until the next restart:

   ```sh
   nft insert rule inet vps_edge input tcp dport 22 accept
   ```

   Then assign a policy in the netcup panel that accepts TCP 22 from your current
   address. Log in with
   `ssh -o IdentitiesOnly=yes -i ~/.ssh/<private key of admin> admin@<public address>`.
6. When you are ready, remove that policy and restart the server. The restart closes
   the root shell and the rule. Until then, everyone with access to the panel has a
   root shell.

This works in the virtual machine of the tests. It is not tested on netcup yet.

If GRUB does not work either, start the
[rescue system](https://www.netcup.com/en/helpcenter/documentation/server/rescue-system)
in the netcup panel. It is another Linux that shows you the disk of the server, and it
gives you a password for `root`. The netcup firewall is off while it runs. The last
way is to [install the server again](#recover-the-server). If the server itself still
works and you can wait until 04:00, you can also release an image that opens SSH.

### Allow an image again

The server does not install an image again that failed on it. Usually, release a
new image. If the image was good and the cause is gone, for example a full disk,
remove the image from both lists. `rpm-ostree` removes the copy of the image that
the server went back from. Then start the update:

```fish
set digest sha256:0123...
ssh admin@$server cat /var/lib/vps-update/rejected /var/lib/vps-update/attempted
ssh admin@$server sudo sed -i /$digest/d /var/lib/vps-update/rejected /var/lib/vps-update/attempted
ssh admin@$server sudo rpm-ostree cleanup --rollback
ssh admin@$server sudo systemctl start bootc-fetch-apply-updates.service
```

A message about a missing file is not a problem: a file exists only after the first
entry. If the update works, the server restarts and the connection closes.

### Change the signing key

The server accepts only images with a signature of a key that its running image
trusts. So change the key in two steps:

1. Release an image that trusts both keys, signed with the **old** key. Add the new
   public key as `apps/vps-edge/rootfs/usr/share/vps-edge/cosign-new.pub`. In
   `apps/vps-edge/rootfs/etc/containers/policy.json`, replace the line `keyPath`
   with this one, and change the same line in `apps/vps-edge/test.sh`:

   ```json
   "keyPaths": ["/usr/share/vps-edge/cosign.pub", "/usr/share/vps-edge/cosign-new.pub"],
   ```

2. Wait until the server runs that image (`sudo bootc status`). Only then change
   the key in the Forgejo secrets, `cosign.pub` and `apps/vps-edge/cosign.pub`.
   The next image can go back to `keyPath` and one key.

If the key changes first, the server refuses all new images. Then install it again.

## Workflows

- `release.yaml`: on push to `main` (paths `apps/**`) or by hand. Finds changed
  apps and calls `app-builder.yaml` with `release: true`.
- `pull-request.yaml`: on pull requests. Builds and tests changed apps without
  pushing, and runs shellcheck and zizmor.
- `app-builder.yaml`: reusable. It reads `docker-bake.hcl`, checks the tag,
  builds the image with `docker buildx bake`, and runs `test.sh`. On a release,
  if the tag is new, it pushes the image with its provenance and SBOM, signs
  and attests its digest, and verifies the signature and the attestations. For
  an app with `release.env`, it also moves the channel tag.

## Renovate

`.renovaterc.json5` pins base images and GitHub Actions by digest, and reads
`# renovate:` comments above `ARG` lines in Dockerfiles and above variables in
`docker-bake.hcl`.

When Renovate bumps a download version, also update its `*_SHA256` ARG and the
app `VERSION` in the same pull request. If the checksum is stale, the build fails
at `sha256sum -c`.

For db-bridge, Renovate raises the patch number of `VERSION` itself, so that each
merged update is a release. When it bumps `SPIFFE_HELPER_VERSION`, also update
`SPIFFE_HELPER_COMMIT` in the same pull request. The build fails until the two
agree.

For runner-k8s-plugin, Renovate changes only `UPSTREAM_VERSION`, and it never
merges that pull request by itself. The build fails until `UPSTREAM_COMMIT` is the
commit of the new tag. Review the source between the two commits first, and then
update `UPSTREAM_COMMIT` in the same pull request. The build also fails if a file in
`apps/runner-k8s-plugin/patches` does not apply to the new source. Update the patch
then, or remove it if upstream has fixed the problem.

For vps-edge, Renovate looks for a new build of the Fedora base image each
Monday, and merges it after the tests pass. Updates of Towonel and the
OpenTelemetry collector wait for a person. Renovate does not propose a new
Fedora release. For that, change the `FROM` line in the Dockerfile, the first
part of `VERSION`, and `allowedVersions` in `.renovaterc.json5` together.

## Local build

```sh
cd apps/db-bridge
docker buildx bake image-local
./test.sh db-bridge:1.1.3
```
