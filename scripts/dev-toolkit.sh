#!/bin/sh
# dev-toolkit.sh OUT.txz: package tmux and the image's scripts for a cluster
# that has no multigr8 agent image yet.
#
# The session Pod then runs a stock image (fedora-toolbox, which has git,
# python3 and curl), and its init container unpacks this onto the session's
# volume. tmux comes from this machine, with the libraries it links and run
# through the image's own loader, so the image's glibc must be at least as new
# as this machine's. It is small enough for a ConfigMap (1 MiB).
set -eu
out=${1:?usage: dev-toolkit.sh OUT.txz}
root=$(cd "$(dirname "$0")/.." && pwd)
tmux=$(readlink -f "${TMUX_BINARY:-$(command -v tmux)}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/bin" "$work/libexec/lib"
cp "$tmux" "$work/libexec/tmux"
ldd "$tmux" | awk '$3 ~ /^\// && $3 !~ /^\/lib/ && $3 !~ /^\/usr\/lib/ {print $3}' |
  while read -r lib; do cp -L "$lib" "$work/libexec/lib/"; done
strip "$work/libexec/tmux" "$work/libexec/lib/"* 2>/dev/null || true

cat > "$work/bin/tmux" <<'EOF'
#!/bin/sh
# tmux from the development toolkit, through the image's loader.
here=$(dirname "$(readlink -f "$0")")/../libexec
export TERMINFO_DIRS=${TERMINFO_DIRS:-/usr/share/terminfo}
exec /lib64/ld-linux-x86-64.so.2 --library-path "$here/lib" "$here/tmux" "$@"
EOF
cp "$root"/image/bin/* "$work/bin/"
chmod 755 "$work/bin/"*

tar -C "$work" -cJf "$out" --owner=0 --group=0 .
ls -l "$out"
