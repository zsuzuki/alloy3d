# 大量インスタンスの合成負荷

区画選別後の候補を想定し、同じ不透明モデルを等間隔で並べる。実際の街の処理時間や表示fpsではない。
外部データなしで実行できる。オプションは `--count 1..100000`（既定10000）、
`--batch 1..100000`（1要求の最大件数、既定100000）、`--visible 0..100`（既定50）、
`--moving 0..100`（既定0）、`--frames 1..10000`（既定30）、`--pan`、`--shadows`、
`--no-cull`、`--capture 新規ファイル.bgra`。

```sh
b=build/a3m-release
cmake -S . -B "$b" -DCMAKE_BUILD_TYPE=Release -DALLOY3D_BUILD_MODEL_BENCH=ON
cmake --build "$b" --target alloy3d_instance_bench
bench() {
  MTL_DEBUG_LAYER=0 "$b/alloy3d_instance_bench" "$b/shaders/shaders.metallib" "$@"
}
bench assets/tests/rendering/opaque_parts.glb --count 10000 --batch 100 --moving 1 --pan
# 制作側の追加データがある場合
t=../alloy3d-river-town/build/cargo-shadow
for m in CargoCrate Linden Poplar; do
  for n in 1000 10000 100000; do
    for v in 0 10 50 100; do
      bench "$t/$m.glb" --count "$n" --visible "$v" > "build/$m-$n-$v.csv"
    done
  done
done
```

- 1024角、MSAAなし、正射影。モデル原点中心の外接球で大きさを正規化。視野内の配置を配列全体に分散し、残りは横へ8移動する。`inside` は配置時に指定した視野内の件数（端数切り捨て）で、GPU計測値ではない。カメラを左右に動かしても視野内外の区分を維持する。`--no-cull` は配置を変えず両パスの選別を切る。影の有無は `--shadows` で切り替える。
- 配列の先頭から指定割合だけY回転を毎フレーム変える。静的な不透明GLBを使い、半透明・骨格変形・風は想定しない。`parts` と `triangles` はモデル1個分。`draws` と `shadow_draws` は最終フレームの命令数。空になるバッチを含め期待値を確認する。
- 6枚準備、最大3枚並行。回転更新、内部キューへの要求登録（配列コピー含む）、CPU命令登録、GPU全体の中央値をmsで出力。命令登録は行列計算・視野判定・バッファ書き込みも含む。CPUとGPUは加算しない。命令登録とGPUはp95も記録。GPU時間が取れない場合は空欄。`instance_bytes` は3ページのMetal確保容量で転送量ではない。画像の読み戻しとハッシュ計算は最終フレームだけで、計測外。同じフレーム数で比較する。

## 最初の測定

M3 Ultra、Release、検証レイヤーなし、静止、影なし、1要求、各30枚。木箱は2パーツ252三角形、Lindenは1パーツ588三角形。単位ms。

| モデル | 候補 | 視野内 | 要求登録 | 命令登録 | GPU |
|---|---:|---:|---:|---:|---:|
| CargoCrate | 1千 | 50% | 0.004 | 0.061 | 0.110 |
| CargoCrate | 1万 | 50% | 0.035 | 0.420 | 0.684 |
| CargoCrate | 10万 | 0% | 0.313 | 2.913 | 0.006 |
| CargoCrate | 10万 | 10% | 0.311 | 3.308 | 0.898 |
| CargoCrate | 10万 | 50% | 0.319 | 4.345 | 3.634 |
| CargoCrate | 10万 | 100% | 0.344 | 4.780 | 7.186 |
| Linden | 10万 | 0% | 0.313 | 1.426 | 0.006 |
| Linden | 10万 | 100% | 0.507 | 4.803 | 20.267 |

木箱は視野内0件でも複数パーツ用に全配置の行列と描画データを作る。50%ではさらに各パーツ向けの配列が必要で、Metal確保容量は計108MiB。樹木の全表示はGPU時間だけで16.67msを超えた。配置の再利用だけでなく、遠景の形状負荷も別に検討する。
