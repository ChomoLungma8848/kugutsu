# nix/cargo-low-priority.nix（cargo を低い CPU 重みの一時 cgroup で動かすラッパー）のテスト。
# 本物の cargo と systemd-run の代わりにスタブを使い、ラッパーが渡す引数・入出力・終了コード・経路を検査する。
{
  lib,
  stdenv,
  callPackage,
  runCommand,
  writeShellScriptBin,
  coreutils,
  devShell,
}:
let
  inherit (stdenv.hostPlatform) isLinux;

  # devShell に入っている、cargo を差し替えた toolchain（Linux のみ）。元の toolchain を passthru に持つ
  wrappedInShell = lib.filter (p: p ? unwrappedToolchain) devShell.nativeBuildInputs;
  # devShell の derivation を check に埋め込まないよう、評価時に outPath だけを比べる
  inShell = pkg: lib.elem pkg.outPath (map (p: p.outPath) devShell.nativeBuildInputs);
  evalChecks =
    if isLinux then
      [
        {
          name = "the Linux devShell has one toolchain with the wrapped cargo";
          ok = lib.length wrappedInShell == 1;
        }
        {
          name = "the Linux devShell does not have the unwrapped toolchain";
          ok = lib.all (p: !inShell p.unwrappedToolchain) wrappedInShell;
        }
      ]
    else
      [
        {
          name = "the devShell outside Linux does not have the wrapped cargo";
          ok = wrappedInShell == [ ];
        }
      ];
  failedEvalChecks = map (c: c.name) (lib.filter (c: !c.ok) evalChecks);

  # 受け取った引数・stdin・PID を $T に書き、決まった出力を出して $STUB_EXIT（既定 7）で終わる
  stubCargo = writeShellScriptBin "cargo" ''
    { echo "$#"; printf '<%s>\n' "$@"; } > "$T/args"
    cat > "$T/stdin"
    echo "$$" > "$T/pid"
    echo OUT
    echo ERR >&2
    exit "''${STUB_EXIT:-7}"
  '';
  stubToolchain = runCommand "stub-toolchain" { } ''
    mkdir -p $out/bin
    ln -s ${stubCargo}/bin/cargo $out/bin/cargo
  '';
  wrapped = callPackage ./cargo-low-priority.nix { toolchain = stubToolchain; };

  # 呼ばれた引数を $T/log に 1 行で追記する。使えるかの確認（最後の引数が true）では stdin を $T/probe-stdin に読み、
  # $STUB_PROBE_FAIL があれば雑音を出して失敗する。それ以外は `--` の後ろを、無ければ最後の引数を exec する
  stubSystemdRun = writeShellScriptBin "systemd-run" ''
    printf '<%s>' "$@" >> "$T/log"
    echo >> "$T/log"
    last="''${!#}"
    if [ "$last" = true ]; then
      cat > "$T/probe-stdin"
      if [ -n "''${STUB_PROBE_FAIL:-}" ]; then
        echo "Failed to connect to bus"
        echo "Failed to connect to bus" >&2
        exit 1
      fi
    fi
    while [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done
    if [ $# -gt 0 ]; then
      shift
      exec "$@"
    fi
    exec "$last"
  '';

  # 7. 本物の toolchain で作った、devShell に入っているもの（Linux のみ）
  realToolchainChecks = lib.optionalString isLinux (
    let
      realWrapped = lib.head wrappedInShell;
      toolchain = realWrapped.unwrappedToolchain;
    in
    ''
      # bin/cargo は、確かめてから systemd-run を通して元の toolchain の cargo を動かす
      cargo=${realWrapped}/bin/cargo
      invoke "$withSystemd" --version
      expect_log "real toolchain" "$probe" \
        "$(args_of "''${systemd_run_args[@]}" -- ${toolchain}/bin/cargo --version)"
      # ほかは元の toolchain のまま
      [ "$(readlink -f ${realWrapped}/bin/rustc)" = "$(readlink -f ${toolchain}/bin/rustc)" ] \
        || fail "the wrapped toolchain has a different rustc"
      # サンドボックスに systemd-run は無いので直接動き、サブコマンドと rustc も見つかる
      HOME=$(mktemp -d)
      export HOME
      PATH=${realWrapped}/bin:${coreutils}/bin cargo --version > /dev/null || fail "cargo --version failed"
      PATH=${realWrapped}/bin:${coreutils}/bin cargo clippy --version > /dev/null \
        || fail "cargo clippy --version failed"
    ''
  );
in
assert lib.assertMsg (failedEvalChecks == [ ]) (
  "cargo-low-priority checks failed: " + lib.concatStringsSep ", " failedEvalChecks
);
runCommand "kugutsu-cargo-low-priority-test" { } ''
  set -euo pipefail
  fail() { echo "FAIL: $*" >&2; exit 1; }

  cargo=${wrapped}/bin/cargo
  real=${stubToolchain}/bin/cargo
  withSystemd=${stubSystemdRun}/bin:${coreutils}/bin
  withoutSystemd=${coreutils}/bin
  systemd_run_args=(--user --scope --quiet -p CPUWeight=20)

  # args_of <引数...>: スタブの systemd-run がログに書くのと同じ形にする
  args_of() { printf '<%s>' "$@"; }
  probe=$(args_of "''${systemd_run_args[@]}" true)

  # invoke <PATH> <引数...>: 新しい $T でラッパーを動かし、終了コードを $rc、出力を $T/out と $T/err に残す
  invoke() {
    local path=$1
    shift
    T=$(mktemp -d)
    export T
    rc=0
    PATH=$path "$cargo" "$@" <<< "input" > "$T/out" 2> "$T/err" || rc=$?
  }
  log() { if [ -f "$T/log" ]; then cat "$T/log"; fi; }
  expect_rc() { [ "$rc" = "$1" ] || fail "$2: exit code $rc, expected $1"; }
  expect_plain_output() {
    [ "$(cat "$T/out")" = OUT ] || fail "$1: stdout was '$(cat "$T/out")'"
    [ "$(cat "$T/err")" = ERR ] || fail "$1: stderr was '$(cat "$T/err")'"
  }
  expect_args() {
    local name=$1 expected
    shift
    expected=$({ echo "$#"; printf '<%s>\n' "$@"; })
    [ "$(cat "$T/args")" = "$expected" ] || fail "$name: cargo got '$(cat "$T/args")', expected '$expected'"
    [ "$(cat "$T/stdin")" = input ] || fail "$name: cargo got stdin '$(cat "$T/stdin")'"
  }
  # expect_log <名前> <行...>: systemd-run がちょうどこの順で呼ばれた
  expect_log() {
    local name=$1 expected
    shift
    expected=$(printf '%s\n' "$@")
    [ "$(log)" = "$expected" ] || fail "$name: systemd-run log was '$(log)', expected '$expected'"
  }
  # expect_scoped <名前> <cargo の引数...>: 確かめてから、スコープの中で本物の cargo を同じ引数で動かした
  expect_scoped() {
    local name=$1
    shift
    expect_rc 7 "$name"
    expect_plain_output "$name"
    expect_log "$name" "$probe" "$(args_of "''${systemd_run_args[@]}" -- "$real" "$@")"
    [ -z "$(cat "$T/probe-stdin")" ] || fail "$name: the probe read stdin"
    expect_args "$name" "$@"
  }
  # expect_direct <名前> <cargo の引数...>: systemd-run を通さず、本物の cargo を同じ引数で動かした
  expect_direct() {
    local name=$1
    shift
    expect_rc 7 "$name"
    expect_plain_output "$name"
    [ -z "$(log)" ] || fail "$name: systemd-run was called: $(log)"
    expect_args "$name" "$@"
  }

  # 1. systemd-run が使える: 同じ引数で確かめてから、スコープの中で本物の cargo を動かす
  invoke "$withSystemd" build "a b" "" -p --
  expect_scoped "scope" build "a b" "" -p --

  invoke "$withSystemd"
  expect_scoped "scope, no arguments"

  STUB_EXIT=0 invoke "$withSystemd" build
  expect_rc 0 "scope, success"

  # 2. ラッパーも systemd-run も exec するので、cargo は起動したプロセスと同じ PID で動く
  for path in "$withSystemd" "$withoutSystemd"; do
    T=$(mktemp -d)
    export T
    PATH=$path "$cargo" build < /dev/null > "$T/out" 2> "$T/err" &
    pid=$!
    rc=0
    wait "$pid" || rc=$?
    expect_rc 7 "pid ($path)"
    [ "$(cat "$T/pid")" = "$pid" ] || fail "pid ($path): cargo ran as $(cat "$T/pid"), started $pid"
  done

  # 3. systemd-run が使えない: 確かめるだけで、本物の cargo を直接動かす。確かめたときの出力は漏らさない
  STUB_PROBE_FAIL=1 invoke "$withSystemd" build "a b"
  expect_rc 7 "probe fails"
  expect_plain_output "probe fails"
  expect_log "probe fails" "$probe"
  expect_args "probe fails" build "a b"

  # 4. PATH に systemd-run が無い
  invoke "$withoutSystemd" build
  expect_direct "no systemd-run" build

  # 5. KUGUTSU_CARGO_LOW_PRIORITY=0 のときだけ無効
  KUGUTSU_CARGO_LOW_PRIORITY=0 invoke "$withSystemd" build
  expect_direct "disabled" build
  for value in "" 1 false; do
    KUGUTSU_CARGO_LOW_PRIORITY=$value invoke "$withSystemd" build
    expect_scoped "KUGUTSU_CARGO_LOW_PRIORITY='$value'" build
  done

  # 6. 第 1 引数が run / r のときだけ直接動かす。前にオプションがある run や、2 番目以降の run はスコープに入る
  for sub in run r; do
    invoke "$withSystemd" "$sub" --release
    expect_direct "$sub" "$sub" --release
  done
  invoke "$withSystemd" -q run
  expect_scoped "-q run" -q run
  invoke "$withSystemd" test run
  expect_scoped "test run" test run

  ${realToolchainChecks}
  touch $out
''
