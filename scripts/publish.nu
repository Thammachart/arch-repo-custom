#!/usr/bin/env nu

# Sign freshly built packages in out/, merge them into the repo database
# published on the `repo` GitHub release, then upload everything back.
#
# Env:
#   REPO_NAME       pacman repository name (db files are <REPO_NAME>.db.tar.gz)
#   RELEASE_TAG     GitHub release tag holding the repo (default: repo)
#   GH_TOKEN        token for gh
#   GPG_PRIVATE_KEY ASCII-armored private signing key (required)
#   GPG_PASSPHRASE  passphrase for that key (omit for a passphrase-less key)

const repo_root = (path self ..)

# Import the signing key into a throwaway keyring and return its fingerprint.
# gpg.conf gets loopback pinentry so repo-add's internal gpg call is unattended.
def gpg-setup [home: path] {
  let armored = ($env.GPG_PRIVATE_KEY? | default "")
  if ($armored | is-empty) {
    print -e "GPG_PRIVATE_KEY is required; the repo is served signed"
    exit 1
  }

  mkdir $home
  ^chmod 700 $home

  mut conf = ["batch" "no-tty" "pinentry-mode loopback"]
  let passphrase = ($env.GPG_PASSPHRASE? | default "")
  if ($passphrase | is-not-empty) {
    let pfile = ($home | path join passphrase)
    $passphrase | save -f $pfile
    ^chmod 600 $pfile
    $conf = ($conf | append $"passphrase-file ($pfile)")
  }
  ($conf | str join "\n") + "\n" | save -f ($home | path join gpg.conf)

  $armored | ^gpg --homedir $home --import

  let fpr = (^gpg --homedir $home --list-secret-keys --with-colons
    | lines
    | where {|l| $l starts-with "fpr:" }
    | first
    | split row ":"
    | get 9)

  # Trust our own key ultimately so gpg --verify and repo-add stop asking.
  $"($fpr):6:\n" | ^gpg --homedir $home --import-ownertrust
  $fpr
}

def main [] {
  let repo_name = ($env.REPO_NAME? | default "" | str trim)
  if ($repo_name | is-empty) {
    print -e "REPO_NAME is required"
    exit 1
  }
  print $"repository: ($repo_name)"
  let tag = ($env.RELEASE_TAG? | default "repo")
  let outdir = ($repo_root | path join out)

  let new = (glob ($outdir | path join "*.pkg.tar.zst"))
  if ($new | is-empty) {
    print -e $"nothing built; ($outdir) has no packages"
    exit 1
  }

  let staging = (mktemp -d -p /var/tmp publish.XXXXXX)
  let gpghome = ($staging | path join gnupg)
  let fpr = (gpg-setup $gpghome)
  print $"signing with ($fpr)"

  # Ensure the release exists.
  if (^gh release view $tag | complete).exit_code != 0 {
    ^gh release create $tag --title $"($repo_name) pacman repository" --notes "Rolling release holding built packages and the pacman database. Managed by CI." --latest=false
  }

  # Pull the existing database and its signature so repo-add keeps entries for
  # untouched packages.
  for db in [
    $"($repo_name).db.tar.gz" $"($repo_name).db.tar.gz.sig"
    $"($repo_name).files.tar.gz" $"($repo_name).files.tar.gz.sig"
  ] {
    ^gh release download $tag --pattern $db --dir $staging | complete | ignore
  }

  # Verify what we downloaded before trusting it. repo-add --verify is not used:
  # it calls one-arg `gpg --verify <sig>`, which cannot locate the signed file
  # here, so verification is done explicitly with both paths.
  for n in ["db" "files"] {
    let db = ($staging | path join $"($repo_name).($n).tar.gz")
    if not ($db | path exists) { continue }
    if not ($"($db).sig" | path exists) {
      print -e $"($db | path basename) has no signature; refusing to extend an unsigned database"
      rm -rf $staging
      exit 1
    }
    let check = (^gpg --homedir $gpghome --verify $"($db).sig" $db | complete)
    if $check.exit_code != 0 {
      print -e $"signature check failed for ($db | path basename):\n($check.stderr)"
      rm -rf $staging
      exit 1
    }
    print $"verified ($db | path basename)"
  }
  # repo-add follows the <repo>.db -> <repo>.db.tar.gz symlink convention.
  for f in (glob ($staging | path join "*.tar.gz")) {
    let base = ($f | path basename)
    ^ln -sf $base ($staging | path join ($base | str replace ".tar.gz" ""))
  }

  # Detached-sign each new package; pacman requires <pkg>.sig beside <pkg>.
  cp ...$new $staging
  let pkgs = ($new | each {|f| $staging | path join ($f | path basename) })
  for p in $pkgs {
    ^gpg --homedir $gpghome --local-user $fpr --detach-sign --no-armor $p
  }

  # --sign signs the database and its .files counterpart.
  #
  # `--new` is deliberately NOT used: it skips any package whose pkgname-pkgver
  # is already in the database, leaving the old CSIZE/SHA256SUM in place. makepkg
  # output is not byte-reproducible, so rebuilding the same pkgrel yields a
  # different-sized archive; a stale CSIZE makes pacman abort the download with
  # "Maximum file size exceeded". Refreshing the entry keeps db and asset in sync.
  (^env $"GNUPGHOME=($gpghome)" $"GPGKEY=($fpr)"
    repo-add --remove --prevent-downgrade --sign
    ($staging | path join $"($repo_name).db.tar.gz") ...$pkgs)

  # pacman also fetches the extensionless <repo>.db / <repo>.files (and .sig).
  let aliases = (["db" "files"] | each {|n|
    ["" ".sig"] | each {|ext|
      let src = ($staging | path join $"($repo_name).($n).tar.gz($ext)")
      let dst = ($staging | path join $"($repo_name).($n)($ext)")
      rm -f $dst
      cp $src $dst
      $dst
    }
  } | flatten)

  let upload = ([
    ($staging | path join $"($repo_name).db.tar.gz")
    ($staging | path join $"($repo_name).db.tar.gz.sig")
    ($staging | path join $"($repo_name).files.tar.gz")
    ($staging | path join $"($repo_name).files.tar.gz.sig")
  ] | append ($pkgs | each {|p| [$p $"($p).sig"] } | flatten)
    | append $aliases)

  ^gh release upload $tag ...$upload --clobber

  # Record provenance without touching the `repo` tag itself: the tag exists
  # only so gh has something to attach assets to, and retargeting it on every
  # publish would fabricate a single-commit history for a release that can mix
  # assets built from different commits (e.g. one package rebuilt, another
  # untouched). Keep a short rolling log rather than unbounded appends —
  # release bodies are capped by GitHub, and this only needs recent history.
  let sha = ($env.GITHUB_SHA? | default "unknown")
  let stamp = (date now | format date "%Y-%m-%dT%H:%M:%SZ")
  let pkg_names = ($pkgs | each {|p| $p | path basename })
  let entry = $"- ($stamp) ($sha) -> (($pkg_names | str join ', '))"
  let current = (^gh release view $tag --json body --jq .body | complete)
  let history = if $current.exit_code == 0 {
    $current.stdout | str trim | lines | where {|l| $l | str starts-with "- " }
  } else {
    []
  }
  let notes = (($history | append $entry) | last 20 | str join "\n")
  ^gh release edit $tag --notes $notes
  ^gpgconf --homedir $gpghome --kill all | complete | ignore
  rm -rf $staging
  print $"published: ($upload | each {|f| $f | path basename } | str join ' ')"
}
