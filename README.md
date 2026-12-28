# containers

Personal container images, published to `ghcr.io/ronaldphilipsen/<app>`.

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

To install the server, make a disk image with
`apps/vps-edge/vm/run.sh disk ghcr.io/ronaldphilipsen/vps-edge:stable <file.qcow2>`
and write it to the disk of the server. This needs only rootless Podman and
KVM. `apps/vps-edge/scripts/keys.sh` saves and restores the keys of Towonel.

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

When Renovate bumps a download version (for example `SPIFFE_HELPER_VERSION`),
also update its `*_SHA256` ARG and the app `VERSION` in the same pull request.
If the checksum is stale, the build fails at `sha256sum -c`.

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
