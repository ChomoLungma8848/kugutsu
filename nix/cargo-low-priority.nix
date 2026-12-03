# Linux の devShell 用。toolchain の bin/cargo だけを、cargo を低い CPU 重みの一時 cgroup で動かすラッパーに差し替える。
# CPU が混んでいるときはデスクトップを優先し、空いていれば全コアを使う（重みは work-conserving）。
# PATH 上の cargo を 1 つにするため、ラッパーを toolchain と並べず、toolchain ごと差し替える。
{
  symlinkJoin,
  writeShellApplication,
  toolchain,
}:
let
  wrapper = writeShellApplication {
    name = "cargo";
    text = ''
      real=${toolchain}/bin/cargo
      systemd_run_args=(--user --scope --quiet -p CPUWeight=20)

      # cargo run で起動した開発版 kugutsu（GUI と、その中のシェルやエージェント）まで低い重みにしない
      case "''${1:-}" in
      run | r) exec "$real" "$@" ;;
      esac

      # 本番と同じ引数で、スコープを作れるかを先に確かめる。本番の systemd-run が失敗すると、
      # その終了コードを cargo の失敗と区別できないため。作れなければ（user の systemd が無い CI、
      # コンテナ、lingering の無い SSH など）cargo を直接動かす。確かめた直後に本番だけが失敗する場合
      # （user の systemd の再起動中など）は拾わない。
      # systemd-run はホストのものを使う（ホストの systemd と版をそろえるため）
      if [ "''${KUGUTSU_CARGO_LOW_PRIORITY:-1}" != 0 ] &&
        command -v systemd-run >/dev/null 2>&1 &&
        systemd-run "''${systemd_run_args[@]}" true </dev/null >/dev/null 2>&1; then
        # --scope の systemd-run は自分のプロセスで cargo を exec するので、PID・シグナル・入出力・終了コードは素の cargo と同じ
        exec systemd-run "''${systemd_run_args[@]}" -- "$real" "$@"
      fi
      exec "$real" "$@"
    '';
  };
in
symlinkJoin {
  name = "${toolchain.name}-low-priority";
  paths = [ toolchain ];
  postBuild = ''
    rm $out/bin/cargo
    ln -s ${wrapper}/bin/cargo $out/bin/cargo
  '';
  # テストが devShell から元の toolchain を取り出すのに使う
  passthru.unwrappedToolchain = toolchain;
}
