# valkey_image <bin dir>: make PATH look like the factory's Valkey image's
# (C.4 step 3a): the client is valkey-cli (REDIS_CLI, as the chart sets it for
# image.flavor valkey), and there is no redis-cli and no awk. Every other
# program on PATH is linked into a directory of its own; the stubs in
# <bin dir> are kept, redis-cli renamed valkey-cli.
valkey_image() {
  local bin=$1 sys="$BATS_TEST_TMPDIR/valkey-sys" d f n
  [ ! -e "$bin/redis-cli" ] || mv "$bin/redis-cli" "$bin/valkey-cli"
  mkdir -p "$sys"
  local IFS=:
  for d in $PATH; do
    [ -d "$d" ] && [ "$d" != "$bin" ] || continue
    for f in "$d"/*; do
      n=${f##*/}
      case $n in awk | gawk | mawk | nawk | busybox | redis-cli | valkey-cli) continue ;; esac
      [ -x "$f" ] && [ ! -e "$sys/$n" ] && ln -s "$f" "$sys/$n"
    done
  done
  export PATH="$bin:$sys" REDIS_CLI=valkey-cli
}
