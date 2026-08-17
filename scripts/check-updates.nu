#!/usr/bin/env nu

# For each packages/<name>/upstream.json, compare the upstream version with
# pkgver. When newer: bump pkgver, reset pkgrel, refresh sha256sums.
# Prints one updated package name per line and appends to $GITHUB_OUTPUT if set.

const repo_root = (path self ..)

# Resolve the current upstream version for one upstream.json.
def latest-version [cfg: path] {
  let spec = (open $cfg)
  match $spec.type {
    "github-release" => {
      let tag = (^gh api $"repos/($spec.repo)/releases/latest" --jq .tag_name | str trim)
      let prefix = ($spec.strip_prefix? | default "")
      if ($prefix | is-empty) { $tag } else { $tag | str replace -r $"^($prefix)" "" }
    }
    _ => {
      print -e $"unknown upstream type: ($spec.type)"
      exit 1
    }
  }
}

# updpkgsums refuses to run as root; do it as an unprivileged user in scratch.
def refresh-sums [dir: path] {
  let pkgbuild = ($dir | path join PKGBUILD)
  if (^id -u | into int) != 0 {
    cd $dir
    ^updpkgsums
    return
  }
  if (^id sums | complete).exit_code != 0 {
    ^useradd -m sums
  }
  let work = (mktemp -d -p /var/tmp sums.XXXXXX)
  ^install -o sums -m644 $pkgbuild ($work | path join PKGBUILD)
  ^chown sums $work
  ^sudo -u sums nu -c $"cd ($work); updpkgsums"
  ^install -m644 ($work | path join PKGBUILD) $pkgbuild
  rm -rf $work
}

def main [] {
  mut updated = []

  for cfg in (glob ($repo_root | path join packages "*" upstream.json)) {
    let dir = ($cfg | path dirname)
    let pkg = ($dir | path basename)
    let pkgbuild = ($dir | path join PKGBUILD)
    let cur = (open $pkgbuild | lines | parse -r '^pkgver=(?<v>\S+)' | get v.0)
    let new = (latest-version $cfg)

    if ($new | is-empty) {
      print -e $"($pkg): could not determine upstream version"
      exit 1
    }
    if $cur == $new {
      print $"($pkg): up to date \(($cur))"
      continue
    }
    if (^vercmp $new $cur | into int) <= 0 {
      print $"($pkg): upstream ($new) not newer than ($cur); skipping"
      continue
    }

    print $"($pkg): ($cur) -> ($new)"
    open $pkgbuild
      | str replace -r '(?m)^pkgver=.*$' $"pkgver=($new)"
      | str replace -r '(?m)^pkgrel=.*$' "pkgrel=1"
      | save -f $pkgbuild
    refresh-sums $dir
    $updated = ($updated | append $pkg)
  }

  for pkg in $updated { print $pkg }
  if ($env.GITHUB_OUTPUT? | is-not-empty) {
    $"packages=($updated | str join ' ')\n" | save -a $env.GITHUB_OUTPUT
  }
}
