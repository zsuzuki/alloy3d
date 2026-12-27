# 西のモールを現行のAlloy3Dで再生する

cyberassets の YanagiWalk 9304 に含まれる西のモールを使う外部試験。アプリやGLBは変更しない。信頼できるローカルの Resources を指定する。そこにある `west.js` と `interactiveMall.js` を JavaScriptCore で実行し、`roof.json` と `sales.json` を渡す。外部データは通常ビルド・CTestには不要。

## 実行

```sh
b=build/mall-release
r=../cyberassets/yanagi93/YanagiWalk.app/Contents/Resources
cmake -S . -B "$b" -DCMAKE_BUILD_TYPE=Release -DALLOY3D_BUILD_MODEL_BENCH=ON
cmake --build "$b" -j 8 --target alloy3d_west_mall_bench
out=$(mktemp -d "$b/runs.XXXXXXXX")
python3 -B samples/west_mall/compare.py "$b" "$r" "$out/check" --verify
python3 -B samples/west_mall/compare.py "$b" "$r" "$out/times"
```

- `reference` は現行ライブラリで館内プレイヤーの設定を再現。背景33モデル、歩行者8人、店員など42人、編成と乗合便の計85モデル。扉・昇降機・配膳の姿勢、照明、Reversed-Z、複数半径のSSAO、IBL、ブルーム、3072角の方向光の影を含む。旧バイナリとの速度比較ではない。
- `cull` はカラーと影の両方でそれぞれの視錐台カリングを有効にする。アプリケーションからは `SetFrustumCulling3D(true)` と `SetShadowCulling3D(true)` で設定できる。
- `hiz` はさらに [CPU版Hi-Z](../../docs/visibility-ja.md) を使う。ホール・光庭・通路・線路の固定4モデルから壁面を取得し、他の固定物をGLB単位で判定する。壁面を持つモデル、動くモデル、影、光源は残す。分割した部分ごとのHi-Z判定は行わない。
- `--verify` は昼夕夜それぞれ30視点。画素検査値、時刻、使用したライト数を比較する。計測は先頭の準備60枚を除き、305秒のツアーに等間隔で視点を置く。既定は昼、2560×1600、2x MSAA、最大3枚並行。各条件を順逆に実行し、読み戻しを行わない。`--frames` で計測枚数、`--modes cull hiz` などで比較対象を変えられる。
- `submit_ms` はJS、姿勢更新、照明、選別、描画要求登録、`encode_ms` は影から合成までの命令登録とcommit、`gpu_ms` はコマンドバッファのGPU時間、`interval_ms` は隣り合う完了時刻の差。実画面のリフレッシュ、入力、ウィンドウ合成は含まない。`load_ms` は描画環境を作った後のシーン初期化。ピークRSSはプロセス全体。
- 個別の撮影は `"$b/alloy3d_west_mall_bench" "$b/shaders/shaders.metallib" "$r" --mode cull --width 1280 --msaa 4 --shots "$out/check/shots.json" --warmup 0 --capture "$out/tour.bgra"`。出力は幅の5/8の高さ、BGRA8 sRGB。各行の指定は `[秒, 0, 時間帯]`、時間帯は0から順に昼・夕・夜。撮影・検証時の時間は性能評価に使わない。

## 既存機能でどこまで減るか

Apple M3 Ultra、Release、Metal検証レイヤーなし。cyberassets の入力は `8aa9177` のローカル9304版。305秒から360視点、各条件2走。値は1走目 / 2走目。完了間隔のp99と8.33ms超過は一部の重い視点の影響を受ける。

| 条件 | 平均の本描画 / 影の命令数 | GPU中央値 ms | 平均完了間隔 ms | 完了間隔p95 ms | p99 ms | 8.33ms超 / 16.67ms超の枚数 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| reference | 11,826 / 2,036 | 10.640 / 10.494 | 9.407 / 8.983 | 10.461 / 9.696 | 11.007 / 10.224 | 338・313 / 1・2 |
| cull | 1,481 / 310 | 3.912 / 3.767 | 3.792 / 3.852 | 7.143 / 7.227 | 12.727 / 12.538 | 13・12 / 2・0 |
| hiz | 1,477 / 310 | 3.899 / 3.920 | 3.727 / 3.677 | 6.942 / 7.128 | 12.165 / 10.257 | 12・9 / 1・0 |

現行のカラーと影のカリングだけで平均完了間隔は約59%短縮した。このGLB単位のHi-Zでは10,041面を用意しても、平均で追加約4命令しか省けず、GPU時間の改善も再現しない。以後の比較基準は `cull` とする。画素検査は上記3条件の90視点で全BGRAが一致。別に旧93版の `--frames92` と現行の `reference` を1280×800・4x MSAAで比較すると、昼夕夜計51枚の52,224,000画素中61画素に差があり最大チャンネル差は5/255。現行だけの再走でも3画素に1/255の差が出た。旧版との完全一致は未確認。
