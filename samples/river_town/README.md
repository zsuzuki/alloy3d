# 河岸の街の固定視点ベンチマーク

独立した制作プロジェクト `alloy3d-river-town` のローカル出力を使う。モデルや画像をAlloy3Dに取り込む必要はない。ベンチマーク自体のビルドと `town_bench` 回帰試験には外部データ不要。

```sh
b=build/a3m-release
t=../alloy3d-river-town/build
cmake -S . -B "$b" -DCMAKE_BUILD_TYPE=Release -DALLOY3D_BUILD_MODEL_BENCH=ON
cmake --build "$b" --target alloy3d_town_bench
town() {
  MTL_DEBUG_LAYER=0 "$b/alloy3d_town_bench" "$b/shaders/shaders.metallib" \
    "$t/assets/town.json" "$@"
}
town > build/split.csv
town --no-cull > build/split-all.csv
town --shadows --capture build/town-views > build/shadows.csv
town --merged "$t/river_town.glb" > build/merged.csv
```

- `town.json` v1（m、+Y上、−Z北）の `views` にある視点と注視点を名前順に使う。分割版は `placements` のファイル名、位置、Y回転角（度）、影の有無を使用。LOD 0のみで、同名のGLBは共有し、配置表の順に個別描画する。GLBと外部画像を同じディレクトリに置く。`--merged` は代わりに全景GLBを原点に1回提出する。
- 全視点で扉は閉じた初期姿勢、灯火は消灯。制作側で一部の扉を開けた確認画像とは条件が異なる。`--no-cull` はカメラの視野判定のみ無効化。`--shadows` は街区全体に固定した2048角の方向光の影。全景版は水面だけを影の対象から外せないので `--merged` と同時に指定できない。
- 1440×900、2x MSAA、縦画角0.95ラジアン、各視点で準備10枚＋計測60枚（`--frames 1..10000`）、最大3枚並行。ウィンドウ、HUD、読み込み、入力処理を含まない。`submit_ms` は要求登録、`encode_ms` は命令登録、`gpu_ms` はコマンドバッファ全体のGPU時間。各列は視点内の中央値で、`gpu_samples` は有効件数（0なら時間は空欄）。`draws` と `shadow_draws` は最後のフレームの通常・影命令数。GPUがない場合は終了コード77。
- 最後の1枚だけ読み戻し、全画素の検査値を `pixel_hash` に記録する。`--capture` は新規ディレクトリに各視点の生のBGRA8を保存。`cmp` で同じデータ・設定の新旧画像を比較できる。入力の版を固定し、実行中に制作側を再生成しない。

## 最初の街区

初回の `town.json` のSHA-256は `7c4ee0b68cd2129b264450f62008c92ab0eef87039bd2c6e2d499e17f1ad693a`、全景版は `d7a55d5eb5c03d577ccd8551252f1605955de232e1b3cca135acee316d976760`。分割版は13種類、68配置。全景は138,508三角形、590パーツ。どちらも視野判定なしで590命令。分割版では判定ありで店内89、橋詰め260、対岸578、15視点の中央値239命令。影は別に545命令で、カメラを室内に移しても減らない。

分割版、分割版＋影、全景版それぞれについて、視野判定の有無で15視点の検査値が一致。一方、分割版と全景版の間では、影なしの同じ視点でも1,296,000画素のうち41〜1,256画素に差があった。配置の回転とノード変換の経路が異なるため、方式をまたいだ完全一致を前提にせず、同じ方式で変更前後を比較する。
