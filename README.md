# arch-repo-custom

A personal pacman repository built and published entirely on GitHub:
Actions builds packages in an `archlinux:base-devel` container, and a single
rolling GitHub Release named `repo` hosts the `.pkg.tar.zst` files plus the
pacman database.

## Using the repo

Packages and the database are GPG-signed, so the public key must be trusted once
per machine:

```sh
curl -fsSLO https://github.com/<owner>/arch-repo-custom/releases/download/repo/arch-repo-custom.pub
sudo pacman-key --add arch-repo-custom.pub
sudo pacman-key --lsign-key <FINGERPRINT>
```

`--lsign-key` is mandatory: adding a key without locally signing it leaves it
untrusted and `SigLevel = Required` will still refuse the packages.

Then append to `/etc/pacman.conf`:

```ini
[arch-repo-custom]
SigLevel = Required
Server = https://github.com/<owner>/arch-repo-custom/releases/download/repo
```

And install: `sudo pacman -Sy ttf-google-sans-code`.

## Signing setup (one time)

1. Generate a signing key. A passphrase-less subkey keeps CI simple; with a
   passphrase, also set the `GPG_PASSPHRASE` secret.

   ```sh
   gpg --quick-generate-key 'Your Name <you@example.com>' ed25519 sign never
   gpg --list-secret-keys --keyid-format=long   # note the fingerprint
   ```

2. Add repository secrets under Settings → Secrets and variables → Actions:

   ```sh
   gpg --armor --export-secret-keys <FINGERPRINT>   # -> secret GPG_PRIVATE_KEY
   ```

   `GPG_PASSPHRASE` is optional and only needed if the key has one.

3. Publish the public half so consumers can import it. The `repo` release must
   exist first — CI creates it on its first successful run, so either run the
   `build` workflow once before this step, or create the release yourself:

   ```sh
   gh release create repo --title "arch-repo-custom pacman repository" \
     --notes "Rolling release holding built packages and the pacman database." \
     --latest=false            # skip if the build workflow already ran

   gpg --armor --export <FINGERPRINT> > arch-repo-custom.pub
   gh release upload repo arch-repo-custom.pub --clobber
   ```

   `gh release create` requires the repository to exist on GitHub and creates a
   git tag named `repo` on the default branch.

`publish.nu` imports the key into a throwaway `GNUPGHOME` inside its staging
directory, detached-signs every new package, and runs `repo-add --sign` so the
database and its `.files` counterpart are signed too. Before extending the
database it downloads the published `.sig` and verifies it with an explicit
two-argument `gpg --verify <sig> <file>`; a missing or bad signature aborts the
run rather than re-signing hostile content with your key. `repo-add --verify` is
deliberately unused — it invokes one-argument `gpg --verify <sig>`, which fails
to locate the signed file.

`arch-repo-custom.pub` is the only asset CI never touches. If you rotate the
signing key, re-run step 3 to replace it, otherwise consumers keep trusting the
old key and new packages fail verification.

## Layout

```
packages/<pkgname>/PKGBUILD       package recipe
packages/<pkgname>/upstream.json  where to look for new upstream versions
scripts/build.nu                  build PKGBUILDs into out/
scripts/publish.nu                merge out/ into the release database
scripts/check-updates.nu          bump pkgver + checksums when upstream moves
```

`upstream.json` currently supports one source type:

```json
{ "type": "github-release", "repo": "owner/name", "strip_prefix": "v" }
```

## Workflows

- `build.yml` — on push to `packages/**`, on `workflow_dispatch` (optional
  space-separated `packages` input; empty builds everything), and as a reusable
  workflow. Builds, then publishes to the `repo` release. Serialized through the
  `repo-publish` concurrency group so concurrent runs cannot clobber the database.
- `update.yml` — daily at 04:17 UTC. Checks every `upstream.json`, commits any
  `pkgver`/`sha256sums` bumps to `main`, then calls `build.yml` for exactly the
  bumped packages.

Both jobs run in the `archlinux:base-devel` container and install `nushell`,
`github-cli`, `gnupg`, `pacman-contrib`, and `git` before anything else; every
script is nushell, so `nushell`, `gnupg` (signing) and `pacman-contrib`
(`updpkgsums`) are hard requirements. Actions used: `actions/checkout@v7`.

`build.yml` passes `GPG_PRIVATE_KEY` and `GPG_PASSPHRASE` to the publish step
only; the build step never sees the key.

Optional repository variable `REPO_NAME` overrides the database name
(default `arch-repo-custom`); it must match the `[section]` in `pacman.conf`.

## Building locally

```sh
docker run --rm -v "$PWD":/w -w /w archlinux:base-devel \
  bash -c 'pacman -Sy --noconfirm --needed nushell && nu scripts/build.nu ttf-google-sans-code'
```

Artifacts land in `out/`. The script copies each PKGBUILD into a scratch
directory and builds as an unprivileged `builder` user, so the checkout is never
modified.

Verify the result end to end by serving `out/` as an unsigned local repo. This
checks packaging only — signing is exercised by `publish.nu`, which needs a key:

```sh
docker run --rm -v "$PWD"/out:/pkgs:ro archlinux:base-devel bash -c '
  mkdir -p /rel && cp /pkgs/*.zst /rel && cd /rel
  repo-add arch-repo-custom.db.tar.gz ./*.pkg.tar.zst
  for n in db files; do cp arch-repo-custom.$n.tar.gz arch-repo-custom.$n; done
  printf "\n[arch-repo-custom]\nSigLevel = Never\nServer = file:///rel\n" >> /etc/pacman.conf
  pacman -Sy --noconfirm && pacman -S --noconfirm ttf-google-sans-code'
```

## Packages

| Package | Upstream |
| --- | --- |
| `ttf-google-sans-code` | [googlefonts/googlesans-code](https://github.com/googlefonts/googlesans-code) |
| `ttf-0xproto` | [0xType/0xProto](https://github.com/0xType/0xProto) |
| `ttf-tlwg` | [tlwg/fonts-tlwg](https://github.com/tlwg/fonts-tlwg) |
