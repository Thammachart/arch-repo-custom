#!/usr/bin/env nu

# Build packages from packages/<name>/PKGBUILD into out/.
# Must run inside an Arch container as root; drops to `builder` for makepkg.
# The checkout is never modified: each PKGBUILD is copied to a scratch dir.

const repo_root = (path self ..)

def main [...pkgs: string] {
  if ($pkgs | is-empty) {
    print -e "usage: build.nu <pkgname>..."
    exit 2
  }

  let outdir = ($repo_root | path join out)

  ^pacman -Syu --noconfirm --needed base-devel sudo
  if (^id builder | complete).exit_code != 0 {
    ^useradd -m builder
  }
  "builder ALL=(ALL) NOPASSWD: /usr/bin/pacman\n" | save -f /etc/sudoers.d/builder

  let work = (mktemp -d -p /var/tmp build.XXXXXX)
  mkdir $outdir ($work | path join out)
  ^chown -R builder $work

  for pkg in $pkgs {
    let dir = ($repo_root | path join packages $pkg)
    if not ($dir | path join PKGBUILD | path exists) {
      print -e $"no PKGBUILD for ($pkg)"
      rm -rf $work
      exit 1
    }
    print $"::group::build ($pkg)"
    let scratch = ($work | path join $pkg)
    ^install -d -o builder $scratch
    ^install -o builder -m644 ...(ls $dir | where type == file | get name) $scratch
    ^sudo -u builder env $"PKGDEST=($work | path join out)" makepkg --dir $scratch --syncdeps --clean --cleanbuild --noconfirm --needed
    print "::endgroup::"
  }

  let built = (ls ($work | path join out) | where name =~ '\.pkg\.tar\.zst$' | get name)
  if ($built | is-empty) {
    print -e "makepkg produced no packages"
    rm -rf $work
    exit 1
  }
  cp ...$built $outdir
  rm -rf $work

  # Match out/ ownership to the checkout so bind-mounted host runs stay cleanable.
  let owner = (^stat -c '%u:%g' $repo_root | str trim)
  ^chown -R $owner $outdir
  ls -l $outdir | select name size | print
}
