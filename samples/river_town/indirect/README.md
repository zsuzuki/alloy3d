# 三日月橋の道具屋で間接光を比較する

**この店で太陽の向きだけを変えるなら、まず9時刻のベイク補間を使う。** 65時刻に増やすと精度が上がる。Neural Engineでも全地点の反射光を毎フレーム生成できた。今回のモデルで確認できた利点は、推論をCPUだけで行う場合に比べてCPUの仕事量を減らせることと、65時刻のベイクに比べて展開時のデータを小さくできることだった。

[小枝5本のLOD分離版](../foliage/split-ja.md)のスナップショットを使う任意の実験。専用アプリ、計測プログラム、比較ページを別の出力先に作る。ライブラリ、既存アプリ、街区の生成データの変更は不要。

## 見比べ方

`CrescentLight.app` は午後の店先で始まる。時刻は最初は固定。まず `1` と `3` を交互に押して青い看板の下や軒下の木材を比べる。次に `V` で看板に寄り、`2` と `3` を切り替える。奥の棚では変化が小さい。店内から入口を向くと、西日が差すときの床の違いを確認できる。

| キー | 操作 |
| --- | --- |
| 1 / 2 / 3 / 4 | 現行 / 9時刻補間 / Core ML（CPU＋ANE）/ 65時刻補間。4は補間の比較条件 |
| C / V | 方式を順に切り替える / 店先・看板・店内の棚・出入口の順に視点を移す |
| Z / X、Space | 太陽の位置を戻す・進める、10 Hzで再生・停止 |
| WASD、Shift、IJKL または矢印 | 移動、走る、見回す。元の街区の衝突判定を使う |
| R / H | 午後の店先に戻る / 操作表示を隠す・戻す |

`report/index.html` はローカルで開ける。4視点×6時刻を掲載。3枚のサムネイルから選ぶと基準画像と比較できる。スライダーは通常の出力を使い、差分表示だけ左右の各色の差の絶対値を12倍する。数値は全64評価時刻の集計。

## 比較条件

- 現行はIBL、マルチスケールSSAO、太陽、4,096角の影、既存の52灯、反射、ブルームを使用。時刻ごとの直射光と影、カメラ、環境マップ、露出は全方式で同一。
- 店の周囲だけに太陽光の1回の拡散反射を追加。原点は (6, −0.5, −10) m、範囲は12 × 6 × 12 m。間隔25 cmで48 × 24 × 48、計55,296地点。街区と影用の樹木を合わせた951,526三角形を使い、各地点から4,096方向、最長24 mのレイを飛ばす。最初の面から太陽への遮蔽も調べる。葉などのアルファマスクを考慮。法線は三角形の両面、反射色はベースカラーと金属度から近似している。
- 入射光RGBと輝度の一次モーメントを記録。薄い反射光の量子化誤差を抑えるため2倍で格納し、描画時の強度を0.5にした。境界で減衰させ、既存の `SetDiffuseProbeGrid3D` に2面分のRGBA8を渡す。1更新あたり432 KiB。法線方向のオフセットは16 cm。
- 太陽を東側から西側へ動かすテスト用の経路を129等間隔のサンプルで評価した。中央は元の昼光設定。偶数番65時刻だけを学習に使い、奇数番64時刻を評価に確保。補間は8区間の9時刻と、学習と同じ64区間の65時刻を使用。各地点の格納済みの値を時刻で線形補間する。
- 道具屋の学習データから直交する32成分を抽出し、各地点のFP16特徴量として保存。学習時にはこの直交性を利用し、時刻ごとの係数の二乗誤差を最小化した。Core MLでは太陽の位相から作る16個の余弦成分で128個の重みを予測し、地点の特徴量に掛けて6成分に戻す。1×1畳み込みを使う14,272パラメータのネットワーク。学習はオフラインで行う。
- 基準は評価時刻ごとにレイで直接計算した同じ形式のグリッド。画素ごとの多重反射は評価していない。店の照明や空からの反射、動く遮蔽物、天候は学習対象外。太陽の時間変化を圧縮する実験なので、別の街や建物の変更には再計算が必要。

## 2026年12月28日の結果

Apple M3 Ultra、macOS 27.3.1、Xcode 27.3、Release。基準データの作成に使ったMetalのGPU時間は合計38.7秒。追加検証の16,384方向は154.4秒。これらは毎フレームの負荷に含めていない。

### 画質と容量

1,600 × 1,000、2× MSAA、4視点×64時刻、各方式4億960万画素。最終画像のsRGB値（0〜255）のRMSE。値が小さいほど基準に近い。変化部は現行と基準のいずれかの色の差が2以上となる画素で、全体の13.7%。右の検証では候補の画像をすべて固定したまま、基準のみレイの向きを変え、本数を4倍にした。

| 方式 | 画面全体 | 変化部 | 16,384方向の基準で再評価 | 展開時 MiB | 圧縮時 MiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| 現行 | 1.028 | 2.675 | 1.027 | 0 | 0 |
| 9時刻補間 | 0.266 | 0.571 | 0.268 | 3.80 | 0.23 |
| Core ML（CPU＋ANE） | 0.247 | 0.529 | 0.249 | 3.41 | 2.49 |
| 65時刻補間 | 0.156 | 0.311 | 0.166 | 27.42 | 1.86 |

店先だけのRMSEは9時刻補間が0.355、CPU＋ANEが0.354。鍵の看板は0.318と0.286。差は小さく、すべての視点・時刻で同じ順序になるわけではない。範囲外の視点と、効果を解除して戻った元の視点は既存ベンチマークと全画素一致。最終ビルドでもANE経路の259枚を照合した。

容量は追加データだけ。Core MLはコンパイル済みモデルと特徴量を合算。圧縮時はファイルを連結してzlibレベル6で圧縮した参考値。実行中に持つバッファやCore MLの内部メモリは含めない。65時刻の補間は展開後の容量を許容できる場合に選びたい。9時刻との画質差を許容できるなら、読み込みやすさと容量の点で9時刻でも十分だった。

### 描画しながら更新

2,560 × 1,600、2× MSAA、最大3フレーム並行。既存の歩行経路から道具屋に近づき、入店、振り向き、退店までの10秒を使用。120 Hzの開始予定で再生。各走行で最初の60フレームを除外し、1,200フレームを記録。6条件を順方向と逆方向に1回ずつ、各条件2,400フレーム。Metal検証と画像の読み戻し、Instrumentsは別走行。

次の太陽の位置を1更新分先読みし、ワーカーで処理する。更新時間はキューへの投入からテクスチャ用バイト列の完成まで。描画GPU時間はMetalの実行時間。完了時間は開始予定からGPU完了までで、起床や命令登録の遅れを含む。3つは並行するため加算しない。表はミリ秒で p50 / p95 / p99 を示す。

| 10 Hzで更新 | 更新時間 | 描画GPU時間 | 完了時間 | 8.33 ms超 / 16.67 ms超 |
| --- | --- | --- | --- | ---: |
| 現行 | — | 2.309 / 3.107 / 3.683 | 4.478 / 6.419 / 7.464 | 11 / 2 |
| 9時刻補間 | 1.346 / 1.397 / 1.439 | 2.406 / 3.171 / 3.773 | 4.444 / 7.122 / 8.040 | 20 / 1 |
| Core ML（CPU＋ANE） | 3.831 / 4.378 / 4.576 | 2.400 / 3.157 / 3.696 | 4.382 / 6.936 / 7.966 | 12 / 1 |
| 65時刻補間 | 1.340 / 1.410 / 1.451 | 2.410 / 3.180 / 3.738 | 4.165 / 6.799 / 8.148 | 19 / 2 |
| Core ML（CPUのみ） | 4.535 / 6.322 / 6.562 | 2.290 / 3.096 / 3.682 | 3.950 / 6.467 / 8.611 | 36 / 1 |
| Core ML（CPU＋GPU） | 1.678 / 4.834 / 5.103 | 2.399 / 3.184 / 3.706 | 3.780 / 5.802 / 7.772 | 11 / 1 |

10 Hzでは12フレームに1回だけ太陽と反射光を更新し、残りは影を再利用。CPU＋ANEの推論中央値は3.378 ms。描画側での転送処理は別に中央値0.62 ms。200更新中、結果待ちは0回。モデルのロードは各走行で約68〜71 msだったので、アプリは事前にロードする。

負荷試験では120 Hzで毎回太陽と影も更新。CPU＋ANEでの更新時間は2.027 / 3.444 / 3.738 ms、描画GPU時間は3.135 / 3.813 / 3.973 ms、完了時間は4.886 / 7.293 / 7.808 ms。2,400回の更新で結果待ちは0回。8.33 msを超えたのは5フレーム、16.67 ms超は0フレーム。計測中は全条件で太陽と反射光が同じ時刻になるよう、遅れた場合だけ待つ設計。散策アプリでは最後に完成した組を使い続け、古くなった結果を破棄する。

更新頻度や走行によって時間が変動する。例えばCPU＋GPUの10 Hz走行では、完了時間のp99が4.92 msと8.19 msに分かれた。細かな順位や、更新を増やせば高速になるという結論は出せない。いずれもオフスクリーンであり、ディスプレイでの120 fps維持は未検証。

### Neural Engineを使った証拠とCPU負荷

[CPU＋ANEの設定](https://developer.apple.com/documentation/coreml/mlcomputeunits/cpuandneuralengine)はGPUを除外し、CPUの利用を許可する。[MLComputePlan](https://developer.apple.com/documentation/coreml/mlcomputeplan-85vdw)では定数以外の6演算すべてでANEが優先された。別走行で[Instruments](https://developer.apple.com/videos/play/wwdc2022/10027/)のTime Profilerを使い、毎フレーム更新中のコールスタックに `EvaluateANERequest`、`ANE_ProgramSendRequest` などの要求を含む標本を197件、`syncFrameDone` による完了待ちを含む標本を5件確認した。10 HzのCPU限定走行にANE要求の標本は0件。専用のハードウェア区間に出たのはモデルのロードだけで、標本数から推論回数、ANE稼働率、内部の処理時間は求められない。

単独実行は毎回40回のウォームアップ後に500回、順方向と逆方向を合算。下表の経過時間は中央値、CPU時間は `getrusage` で取得した全スレッドのユーザー・システムCPU時間を更新数で割った平均。並列実行するとCPU時間の合計が経過時間より大きくなる。いずれもミリ秒。

| 方式 | 推論 | 変換込み | プロセスCPU時間 |
| --- | ---: | ---: | ---: |
| 9時刻補間 | — | 0.186 | 0.187 |
| 65時刻補間 | — | 0.186 | 0.187 |
| CPUのみ | 0.746 | 0.862 | 2.010 |
| CPU＋GPU | 0.588 | 0.701 | 0.385 |
| CPU＋ANE | 1.400 | 1.517 | 0.312 |
| 自動 | 1.414 | 1.531 | 0.304 |

CPU＋ANEは同じモデルをCPUだけで処理する場合よりプロセスのCPU時間が84.5%少なかった。アプリ全体の削減率や消費電力は測っていない。CPU時間を記録する前の別走行では推論の中央値がCPUのみ0.726 ms、CPU＋GPU 0.472 ms、CPU＋ANE 1.032 ms。2走行とも単独の推論ではCPU＋GPUが速く、単純な補間の方がさらに軽かった。

## 再現手順

Alloy3Dのルートで実行する。標準ビルドとCTestにはこの実験の依存関係を追加していない。Metalレイトレーシング対応のMac、Xcode、CMake、Ninjaを使用。Core MLモデルのターゲットはmacOS 15以降。実行時にPythonは不要。今回のデータ処理・変換環境はPython 3.12、NumPy 2.3.5、Pillow 13、coremltools 9。学習のみPython 3.11、NumPy 2.2.2、PyTorch 2.10を使った。下のPython変数は手元の環境に合わせて指定する。

### 入力とビルド

[5本版の生成手順](../foliage/forks-ja.md#再現する)の `base/quarter` と `trial/forks` を使用。前者に街区の `views.mm`、`daylight.h`、`walk.h`、`visit.cpp`、後者にGRV2のバイナリ、モデル、テクスチャが必要。作業中の素材を参照し続けないよう、生成済みの一式を新しい作業先にコピーする。基準の `quarter.glb` のSHA-256は `1be9ff42da97329c6b2106e82d46ad8cbda1fc7c753e116a03c95e00895f8211`。外部の生成元への書き込みは不要。

```sh
exp="$PWD/samples/river_town/indirect"
data_py=python3.12
train_py=python3.11
mkdir -p build
out=$(mktemp -d "$PWD/build/outfitter-gi.XXXXXXXX")
mkdir "$out/quarter" "$out/pack"
cp -R "$base/quarter/." "$out/quarter/"
cp -R "$trial/forks/." "$out/pack/"
diff -qr "$base/quarter/" "$out/quarter/"
diff -qr "$trial/forks/" "$out/pack/"

cmake -S . -B "$out/release" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DALLOY3D_BUILD_TESTS=ON -DALLOY3D_BUILD_MODEL_BENCH=ON \
  -DALLOY3D_BUILD_VIEWER=OFF -DALLOY3D_BUILD_GLB_CHECKER=ON -DALLOY3D_BUILD_CONVERTER=ON
cmake --build "$out/release" -j 8
bash samples/river_town/foliage/build.sh "$out/release" "$out/quarter" "$out/native"
lib="$out/release/shaders/shaders.metallib"
"$out/native/bench" "$lib" "$out/pack" split check "$out/baseline"
bash "$exp/build.sh" "$out"
```

### ベイク、学習と起動

`scene.py` はこの街区のフラットなGLB専用。各ファイルのハッシュを `scene.json` に残す。ベイクは `reference.f32`、補間用の表は `keys.bin` と `dense.bin`、学習済みの特徴量とコンパイル済みモデルは `net/` に出力する。既存の出力を上書きせず、新しい作業先で実行する。

```sh
"$data_py" -B "$exp/scene.py" "$out/pack" "$out/scene.bin"
"$out/bin/bake" "$out/bin/bake.metallib" "$out/scene.bin" "$out/reference.f32" 4096
"$out/bin/measure" "$out" tables
"$train_py" -B "$exp/train.py" "$out/reference.f32" "$out/net"
"$data_py" -B "$exp/export.py" "$out/net"
xcrun coremlcompiler compile "$out/net/Outfitter.mlpackage" "$out/net"
bash "$exp/app.sh" "$out"
MTL_DEBUG_LAYER=1 "$out/CrescentLight.app/Contents/MacOS/CrescentLight" --smoke
```

`--smoke` は4視点と方式の切り替え、元の照明への復帰を自動で試し、GPUの完了を確認して終了する。通常起動は `open -n "$out/CrescentLight.app"`。速度測定はアプリを閉じてから実行する。

### 画質と時間の測定

`check` だけで約7.7 GiBのBGRA画像を作る。確認用の画像はUUID付きで保存する。追加検証は約1.5 GiBの画像を作る。Metal非対応で終了コード77の場合は未検証。推論先は機種とOSに依存するので、CPU＋ANEの設定だけでANEの動作を判定しない。

```sh
"$data_py" -B "$exp/devices.py" "$out" plan "$out/plan"
"$data_py" -B "$exp/devices.py" "$out" accuracy "$out/accuracy"
bash "$exp/run.sh" "$out" check
"$data_py" -B "$exp/compare.py" "$out" screen

# 必要に応じて基準のレイを増やして再評価する
bash "$exp/confirm.sh" "$out"
"$data_py" -B "$exp/compare.py" "$out/confirm" screen

# 速度測定中はほかの負荷試験を重ねない
"$data_py" -B "$exp/devices.py" "$out" times "$out/solo"
bash "$exp/run.sh" "$out" walk
bash "$exp/run.sh" "$out" stress
```

`devices.py accuracy` は補間のキーフレームとの全バイト一致、非有限値、CPUと各実行先の差、学習に使わない時刻の誤差を確認する。`compare.py` は方式間でのカメラ・時刻・描画数・影の再利用・光源数、制御用の画像、更新回数を照合する。

### 実行先の確認と比較ページ

Instrumentsを使う場合は次の記録を別走行で行う。不要ならこのブロックを省略できる。ここではTime Profilerのスタックを取得し、Core MLからANEへの要求を確認する。記録ファイルやスタックはローカルにとどめ、ページには件数だけを載せる。

```sh
record_shop_trace() {
  label=$1
  shift
  MTL_DEBUG_LAYER=0 xcrun xctrace record --template 'Core ML' --no-prompt \
    --output "$out/$label.trace" --launch -- "$@"
  xcrun xctrace export --input "$out/$label.trace" \
    --xpath "/trace-toc/run[@number='1']/data/table[@schema='time-profile']" \
    --output "$out/$label.xml"
  "$data_py" -B "$exp/devices.py" "$out" stacks "$out/$label.xml"
}
record_shop_trace ane-prof "$out/bin/measure" "$out" ane trace "$out/trace-ane"
record_shop_trace walk-ane "$out/bin/light" "$out" ane walk "$out/walk-ane"
record_shop_trace walk-cpu "$out/bin/light" "$out" cpu walk "$out/walk-cpu"
record_shop_trace stress-ane "$out/bin/light" "$out" ane stress "$out/stress-ane"
```

最後に集計してページを作る。今回の実行では標準CTestは64件成功、スキップなし。この外部街区の検証は標準の件数に含めていない。

```sh
"$data_py" -B "$exp/compare.py" "$out" timing
"$data_py" -B "$exp/report.py" "$out" "$out/report"
ctest --test-dir "$out/release" -j 3 --output-on-failure
open "$out/report/index.html"
```
