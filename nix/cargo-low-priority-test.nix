# nix/cargo-low-priority.nix（cargo を低い CPU 重みの一時 cgroup で動かすラッパー）のテスト。
# 本物の cargo と systemd-run の代わりにスタブを使い、ラッパーが渡す引数・入出力・終了コード・経路を検査する。
{
  lib,
  stdenv,
  runCommand,
  writeShellScriptBin,
  coreutils,
  cargoLowPriorityFor,
  toolchain,
  devShell,
}:
let
  # 本物の toolchain の cargo を差し替えたもの（Linux の devShell に入るもの）
  realWrapped = cargoLowPriorityFor toolchain;

  # devShell の derivation を check に埋め込まないよう、評価時に outPath だけを比べる
  inShell = pkg: lib.elem pkg.outPath (map (p: p.outPath) devShell.nativeBuildInputs);
  evalChecks =
    if stdenv.hostPlatform.isLinux then
      [
        {
          name = "the Linux devShell has the toolchain with the wrapped cargo";
          ok = inShell realWrapped;
        }
        {
          name = "the Linux devShell does not have the unwrapped toolchain";
          ok = !inShell toolchain;
        }
      ]
    else
      [
        {
          name = "the devShell outside Linux has the unwrapped toolchain";
          ok = inShell toolchain;
        }
        {
          name = "the devShell outside Linux does not have the wrapped cargo";
          ok = !inShell realWrapped;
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
  wrapped = cargoLowPriorityFor stubToolchain;

  # 呼ばれた引数を $T/log に追記する。$STUB_PROBE_FAIL があれば、使えるかの確認（最後の引数が true）で
  # 雑音を出して失敗する。それ以外は `--` の後ろを、無ければ最後の引数を exec する
  stubSystemdRun = writeShellScriptBin "systemd-run" ''
    echo "$*" >> "$T/log"
    last="''${!#}"
    if [ "$last" = true ] && [ -n "''${STUB_PROBE_FAIL:-}" ]; then
      echo "Failed to connect to bus"
      echo "Failed to connect to bus" >&2
      exit 1
    fi
    while [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done
    if [ $# -gt 0 ]; then
      shift
      exec "$@"
    fi
    exec "$last"
  '';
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
  scope="--user --scope --quiet -p CPUWeight=20"

  # run <PATH> <引数...>: 新しい $T でラッパーを動かし、終了コードを $rc、出力を $T/out と $T/err に残す
  run() {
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
    local name=$1
    shift
    expected=$({ echo "$#"; printf '<%s>\n' "$@"; })
    [ "$(cat "$T/args")" = "$expected" ] || fail "$name: cargo got '$(cat "$T/args")', expected '$expected'"
    [ "$(cat "$T/stdin")" = input ] || fail "$name: cargo got stdin '$(cat "$T/stdin")'"
  }
  expect_direct() {
    [ -z "$(log)" ] || fail "$1: systemd-run was called: $(log)"
  }

  # 1. systemd-run が使える: 同じ引数で確かめてから、スコープの中で本物の cargo を動かす
  run "$withSystemd" build "a b" "" -p --
  expect_rc 7 "scope"
  expect_plain_output "scope"
  expect_args "scope" build "a b" "" -p --
  [ "$(log)" = "$scope true
  $scope -- $real build a b  -p --" ] || fail "scope: systemd-run log was '$(log)'"

  STUB_EXIT=0 run "$withSystemd" build
  expect_rc 0 "scope, success"

  run "$withSystemd"
  expect_rc 7 "scope, no arguments"
  expect_args "scope, no arguments"
  [ "$(log)" = "$scope true
  $scope -- $real" ] || fail "scope, no arguments: systemd-run log was '$(log)'"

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
  STUB_PROBE_FAIL=1 run "$withSystemd" build "a b"
  expect_rc 7 "probe fails"
  expect_plain_output "probe fails"
  expect_args "probe fails" build "a b"
  [ "$(log)" = "$scope true" ] || fail "probe fails: systemd-run log was '$(log)'"

  # 4. PATH に systemd-run が無い
  run "$withoutSystemd" build
  expect_rc 7 "no systemd-run"
  expect_plain_output "no systemd-run"
  expect_args "no systemd-run" build

  # 5. KUGUTSU_CARGO_LOW_PRIORITY=0 のときだけ無効
  KUGUTSU_CARGO_LOW_PRIORITY=0 run "$withSystemd" build
  expect_rc 7 "disabled"
  expect_direct "disabled"
  expect_args "disabled" build
  for value in "" 1 false; do
    KUGUTSU_CARGO_LOW_PRIORITY=$value run "$withSystemd" build
    [ -n "$(log)" ] || fail "KUGUTSU_CARGO_LOW_PRIORITY='$value' did not use systemd-run"
  done

  # 6. 第 1 引数が run / r のときは直接動かす。それ以外の位置の run はスコープに入る
  for sub in run r; do
    run "$withSystemd" "$sub" --release
    expect_rc 7 "$sub"
    expect_direct "$sub"
    expect_args "$sub" "$sub" --release
  done
  run "$withSystemd" test run
  [ -n "$(log)" ] || fail "'test run' did not use systemd-run"

  # 7. 本物の toolchain: bin/cargo だけがラッパーで、ほかは元の toolchain のまま。
  #    サンドボックスに systemd-run は無いので直接動き、サブコマンドと rustc も見つかる
  [ "$(readlink -f ${realWrapped}/bin/cargo)" != "$(readlink -f ${toolchain}/bin/cargo)" ] \
    || fail "the wrapped toolchain still has the original cargo"
  [ "$(readlink -f ${realWrapped}/bin/rustc)" = "$(readlink -f ${toolchain}/bin/rustc)" ] \
    || fail "the wrapped toolchain has a different rustc"
  export HOME=$(mktemp -d)
  PATH=${realWrapped}/bin:${coreutils}/bin cargo --version > /dev/null || fail "cargo --version failed"
  PATH=${realWrapped}/bin:${coreutils}/bin cargo clippy --version > /dev/null || fail "cargo clippy --version failed"

  touch $out
''
