#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

# https://wiki.ubuntuusers.de/Apt-Pinning/#Einzelne-Pakete-aus-einem-Sammel-PPA-installieren
function gen_pin_entries {
  local src=$1
  local enable=$2

  # disable all packages from $src
  gen_pin_entry "$src" "*" -1

  # but allow updating of selected packages
  for pkg in $enable; do
    gen_pin_entry "$src" "$pkg" 500
  done
}

function gen_pin_entry {
  local src=$1
  local pkg=$2
  local priority
  priority="${3:-1}"

  cat <<- EOF

Package: $pkg
Pin: $src
Pin-Priority: $priority
EOF
}

function restrict_src_to_packages {
  gen_pin_entries "$@" | ici_asroot tee /etc/apt/preferences > /dev/null
}

function url_from_deb_source {
  # parse url from "deb [[option=value ...]] uri suite [component ...]"
  local re; re="deb\s+(\[[^]]*\]\s+)?(https?://[^ ]+)\s([^ ]+)"
  if [[ $1 =~ $re ]]; then
    local uri;
    # shellcheck disable=SC2001
    uri=$(echo "${BASH_REMATCH[2]}" | sed 's#/\+$##g') # remove trailing slashes
    local suite=${BASH_REMATCH[3]}
    if [ "$suite" = "./" ]; then
      echo "$uri"
    else
      echo "$uri/dists/$suite"
    fi
  else
    return 1 # invalid source spec
  fi
}

function validate_deb_sources {
  local -n var=$1
  local filtered=""
  while IFS= read -r line; do
    local url;
    test -z "$line" && continue
    if ! url=$(url_from_deb_source "$line"); then
      gha_error "Invalid deb source spec: '$line'\nExpected scheme: deb [option=value ...] uri suite [component ...]\nhttps://manpages.ubuntu.com/manpages/jammy/man5/sources.list.5.html#the%20deb%20and%20deb-src%20types:%20general%20format"
    else
      local http_result; http_result=$(curl -o /dev/null --silent -Iw '%{http_code}' "$url/Release")
      if [ "$http_result" = 200 ]; then
        ici_append filtered "$line"
      else
        gha_warning "deb repository $url is missing Release file"
      fi
    fi
  done <<< "$var"
  var="$filtered"
}

REPOS_LIST_FILE="/etc/apt/sources.list.d/ros-builder-repos.list"
DEBS_LIST_FILE="/etc/apt/sources.list.d/ros-builder-debs.list"
# apt config to query package versions of the target architecture on a foreign host
TARGET_APT_CONFIG=""
if [ "$ARCH" != "$HOST_ARCH" ]; then
  TARGET_APT_CONFIG="/etc/apt/ros-builder-$ARCH.conf"
fi

# run given command with apt operating on the target architecture
function with_target_apt {
  if [ -n "$TARGET_APT_CONFIG" ]; then
    APT_CONFIG="$TARGET_APT_CONFIG" "$@"
  else
    "$@"
  fi
}

function configure_target_apt {
  [ -z "$TARGET_APT_CONFIG" ] && return
  # Use the host's sources, but separate package lists for the target architecture.
  # Adding $ARCH as foreign architecture to the host's apt instead doesn't work:
  # Architecture: all packages cannot be queried as pkg:$ARCH and
  # unqualified names would resolve to the host's architecture.
  local lists="/var/lib/apt/lists-$ARCH"
  local cache="/var/cache/apt-$ARCH"
  ici_asroot mkdir -p "$lists/partial" "$cache/archives/partial"
  cat <<- EOF | ici_asroot tee "$TARGET_APT_CONFIG"
APT::Architecture "$ARCH";
APT::Architectures { "$ARCH"; };
Dir::State::Lists "$lists";
Dir::Cache "$cache";
EOF
  with_target_apt ici_asroot apt-get update
}

function enable_foreign_arch_execution {
  [ "$ARCH" == "$HOST_ARCH" ] && return
  # Native support for foreign archs (e.g. armhf on arm64) depends on the runner's CPU
  lscpu | grep -E '^(Architecture|Vendor ID|Model name|BIOS Model name):' || true
  if arch-test "$ARCH"; then
    ici_log "$(ici_colorize GREEN "Host can execute $ARCH natively")"
    return
  fi
  DEBIAN_FRONTEND=noninteractive ici_cmd "${APT_QUIET[@]}" ici_apt_install qemu-user-static binfmt-support
  ici_asroot update-binfmts --enable
  # qemu-user-static doesn't register binfmt handlers for architectures of the host's own
  # family (e.g. arm on arm64), assuming the CPU runs them natively. Not all arm64 CPUs do.
  if ! arch-test "$ARCH" && [ "$ARCH" == armhf ] && [ ! -e /proc/sys/fs/binfmt_misc/qemu-arm ]; then
    printf '%s\n' ':qemu-arm:M::\x7f\x45\x4c\x46\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x28\x00:\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/usr/bin/qemu-arm-static:F' |
      ici_asroot tee /proc/sys/fs/binfmt_misc/register > /dev/null
  fi
  arch-test "$ARCH" || ici_exit 1 gha_error "Cannot execute $ARCH binaries, even with qemu"
  ici_log "$(ici_colorize YELLOW "Executing $ARCH binaries via qemu emulation")"
}

function configure_extra_host_sources {
  ici_asroot rm -f "$REPOS_LIST_FILE"
  while IFS= read -r line; do
    eval echo "$line" | ici_asroot tee -a "$REPOS_LIST_FILE"
  done <<< "$EXTRA_HOST_SOURCES"
}

function create_chroot {
  if [ -d /var/cache/sbuild-chroot ] && [ -f /etc/schroot/chroot.d/sbuild ]; then
    echo "chroot already exists"
    return
  fi


  local tmp; tmp=$(mktemp "/tmp/ros-builder-XXXXXX.sh")
  # shellcheck disable=SC2001
  cat <<- EOF > "$tmp"
  set -x  # bash debug mode
  mkdir -p /etc/apt/keyrings
  $(echo "$INSTALL_GPG_KEYS" | sed 's/sudo //')
  echo "Acquire::http::Proxy \"http://127.0.0.1:3142\";" > tee /etc/apt/apt.conf.d/01acng
EOF

  ici_color_output BOLD "Add extra debian package sources"
  while IFS= read -r line; do
    eval echo "$line"
    echo "echo \"$line\" >> \"$REPOS_LIST_FILE\"" >> "$tmp"
  done <<< "$EXTRA_DEB_SOURCES"

  local chroot_folder="/var/cache/sbuild-chroot"
  # shellcheck disable=SC2016
  ici_cmd ici_asroot mmdebstrap \
    --variant=buildd --include=apt,apt-utils,ccache,ca-certificates,curl,build-essential,debhelper,fakeroot,cmake,git \
    --keyring=/usr/share/keyrings/ \
    --customize-hook="upload $tmp $tmp" \
    --customize-hook="chroot \$1 chmod 755 $tmp" \
    --customize-hook="chroot \$1 sh -c $tmp" \
    --arch="$ARCH" \
    "$DEB_DISTRO" "$chroot_folder" \
    "deb $DISTRIBUTION_REPO $DEB_DISTRO main universe"

  # On armhf, uname -m must not report aarch64. arm64 kernels reject the linux32 personality
  # if the CPU lacks AArch32 support, but then qemu emulates armhf and reports armv7l anyway.
  local personality=""
  if [ "$ARCH" == armhf ] && setarch linux32 true 2> /dev/null; then
    personality="personality=linux32"
  fi

  ici_log
  ici_color_output BOLD "Write schroot config"
  cat <<- EOF | ici_asroot tee /etc/schroot/chroot.d/sbuild
[sbuild]
groups=root,sbuild
root-groups=root,sbuild
profile=sbuild
type=directory
directory=$chroot_folder
union-type=overlay
$personality
EOF
  # sbuild-rw: writable sbuild
  sed -e 's#\(union-type\)=overlay#\1=none#' -e 's#\[sbuild\]#[sbuild-rw]#'\
    /etc/schroot/chroot.d/sbuild | ici_asroot tee /etc/schroot/chroot.d/sbuild-rw

  mkdir /tmp/cache
  ici_log
  ici_color_output BOLD "Add mount points to sbuild's fstab"
  cat <<- EOF | ici_asroot tee -a /etc/schroot/sbuild/fstab
$CCACHE_DIR  /build/ccache   none    rw,bind         0       0
$DEBS_PATH   /build/repo     none    rw,bind         0       0
/tmp/cache   /build/cache    none    rw,bind         0       0
EOF

  ici_log
  ici_color_output BOLD "apt-get update -q in chroot"
  echo "apt-get update -q" | ici_pipe_into_schroot sbuild-rw
}

function configure_sbuildrc {
  # https://wiki.ubuntu.com/SimpleSbuild
  cat << EOF | tee ~/.sbuildrc
\$build_environment = {
  'CCACHE_DIR' => '/build/ccache',
  'ROS_HOME' => '/build/cache/ros',
  'PIP_CACHE_DIR' => '/build/cache/pip',
  'PIP_TOOLS_CACHE_DIR' => '/build/cache/pip'
};
my \$dsc_dir;
\$path = '/usr/lib/ccache:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games';
\$dsc_dir = "package";
\$build_path = "/build/package/";
\$build_dir = "$DEBS_PATH";
\$dpkg_source_opts = ["-Zgzip", "-z1", "--format=1.0", "-sn"];
\$extra_repositories = ["deb [trusted=yes] file:///build/repo ./"];
$EXTRA_SBUILD_CONFIG
EOF
}

function declare_rosdep_sources {
  local REMOTE_ROSDEP_SOURCES=()
  # copy package definitions from $EXTRA_ROSDEP_SOURCES into rosdep.yaml
  for source in $EXTRA_ROSDEP_SOURCES; do
    if [ -f "$GITHUB_WORKSPACE/$source" ]; then
      # rosdep definitions from repo files will be deployed via rosdep.yaml
      ici_color_output BOLD CYAN "From $source:"
      # shellcheck disable=SC2002
      cat "$GITHUB_WORKSPACE/$source" | tee -a "$DEBS_PATH/rosdep.yaml"
      ici_log
    else
      # remote definitions will be just included for resolution
      REMOTE_ROSDEP_SOURCES+=("$source")
    fi
  done

  for source in "${REMOTE_ROSDEP_SOURCES[@]}"; do
    echo "yaml $source $ROS_DISTRO"
  done | ici_asroot tee -a /etc/ros/rosdep/sources.list.d/02-remote.list
}

function update_repo {
  local old_path=$PWD
  cd "$DEBS_PATH" || return 1
  apt-ftparchive packages . > Packages
  apt-ftparchive release  . > Release
  cd "$old_path" || return 1

  with_target_apt ici_asroot apt-get update -qq -o Dir::Etc::sourcelist="$DEBS_LIST_FILE" \
        -o Dir::Etc::sourceparts="-" -o APT::Get::List-Cleanup="0"
}
