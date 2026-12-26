# モデル読み込み・描画の比較サンプル

GLB、キャッシュ初回、キャッシュ再利用、配布用A3Mを別プロセスで読み込み、同じ姿勢を1024×1024で描画する。ウィンドウや操作は不要。`tools/a3m_probe.mm` のCPU形状準備だけの比較と異なり、画像デコード、初期姿勢、Metal資源の作成まで含めた読み込みの違いを見る。

## 実行方法

macOS、Apple Silicon、Metal、Python 3の標準ライブラリを使用。リポジトリのルートから実行する。

```sh
cmake -S . -B build/a3m-release -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DALLOY3D_BUILD_VIEWER=OFF -DALLOY3D_BUILD_CONVERTER=ON \
  -DALLOY3D_BUILD_MODEL_BENCH=ON -DALLOY3D_BUILD_TESTS=ON
cmake --build build/a3m-release -j 8 --target alloy3d_model_bench alloy3d-convert
python3 samples/model_bench/run.py build/a3m-release --repeat 3 > build/model-bench.csv
```

モデルを指定する場合はビルド先の後ろに自己完結したGLBのパスを並べる。例：

```sh
python3 samples/model_bench/run.py build/a3m-release assets/samples/forest/ground.glb
```

- 標準セットは200関節のモデル、森林の葉、テクスチャ付きの地形と、自動生成する格子2種。格子は256×256頂点（65,536頂点）と257×257頂点。法線はGLBに含めず読み込み時に生成する。A3Mの保存用インデックス幅の境界も確認できる。
- `run.py` が一時領域で変換し、モデルと試行ごとにキャッシュを分ける。初回と再利用の間だけ同じキャッシュを使う。小規模モデルも強制的に対象とし、実際のヒット状態を検証する。ユーザーのキャッシュは変更しない。OSのファイルキャッシュは消去しない。
- `main.mm` は既存のオフスクリーン描画用 `Harness` を使用。モデルに合わせてカメラを設定し、アニメーションがあれば0.37秒で固定。各回の6枚目を生のBGRAで比較し、不一致、空の画面、予期しないキャッシュ状態はエラー。常に何も見えないモデルには適さない。
- `load_ms` は描画環境の初期化後、モデル読み込みを呼び出して戻るまで。初回キャッシュの変換と保存は含み、配布用A3Mの事前変換、描画、画像比較は含まない。`peak_rss_bytes` は読み込み直後までのプロセス全体の最大常駐量で、モデル単独のメモリ量ではない。
- `buffer_bytes` と `texture_bytes` はモデルのMetal資源を重複排除した割当量。`file_bytes` と `cache_bytes` はディスク上のデータ長。`draws` はモデルの描画命令数。`gpu_median_ms` と `gpu_p95_ms` は最初の5枚を除外した30枚のGPU時間。毎回完了を待って画素を読み戻すため、実ウィンドウのfpsを表すものではない。

## 重なりの多い連続描画

```sh
python3 samples/model_bench/run.py build/a3m-release assets/samples/forest/rock.glb \
  assets/tests/normals/flat.glb assets/tests/rendering/opaque_parts.glb \
  --layers 64 --repeat 3 --save-reference build/layers-ref > build/layers.csv
```

`--layers 1〜256` は描画負荷の比較用。視線方向にモデルを重ね、最も遠い配置から順に一括描画する。前後の間隔の合計は視点からモデル中心までの距離の20%。最大3枚を並行処理し、画素の読み戻しは最後の1枚だけにする。計測対象は準備5枚を除く30枚の各コマンドバッファのGPU時間で、表示fpsやCPU待ちを含む経過時間ではない。基準画像名に層数が付く。指定なしでは従来どおり単体を同期描画する。

`triangles` は1モデルの三角形数、`submitted_triangles` は配置数を掛けた値で、画面に残る数ではない。大規模モデルではまず少ない層数から試す。半透明パーツは通常の描画と同じく個別に並べ替える。

## 配布用A3Mの頂点処理を比較する

```sh
python3 samples/model_bench/run.py build/a3m-release --compare-vertices --layers 6 --repeat 6 > build/vertex-order.csv
python3 samples/model_bench/run.py build/a3m-release assets/samples/forest/ground.glb \
  assets/samples/forest/leaves.glb assets/samples/forest/crown.glb \
  --compare-vertices --layers 6 --repeat 6 > build/forest-order.csv
```

このモードでは通常の4経路比較に代えて、[変換時の任意設定](../../docs/a3m-ja.md)を比較する。入力を省略すると通常の5モデルに加え、格子256の三角形を固定の乱数種17で並べ替えた負荷試験も行う。試行ごとに実行順を反転する。

- `standard` は通常変換、`shared` は `--share-vertices`、`ordered` はさらに `--optimize-vertex-cache`、`fetched` はその両方に `--optimize-vertex-fetch` を追加する。指定しても条件を満たさないパーツの順序は変わらない。
- `convert_ms` は変換ツールの起動からファイル出力と終了まで。読み込みの `load_ms` と描画の `gpu_median_ms` には含めない。
- `changed_pixels` と `max_delta` は通常変換に対する差のある画素数とBGRA各成分の最大絶対差（0〜255）。`step_changed_pixels` と `step_max_delta` は直前の方式との比較で、`ordered` の行では三角形の順序、`fetched` の行では頂点配列の変更だけの影響を示す。
- 方式間の画素差を測るモードなので、差自体では失敗しない。同一方式の試行間で画像が変わった場合は失敗する。`--save-reference`、`--check-reference` との併用は不可。通常の4経路比較では引き続き完全一致が必要。

### 頂点配列の変更だけを比較する

```sh
python3 samples/model_bench/run.py build/a3m-release --compare-fetch --layers 6 --repeat 8 > build/fetch.csv
```

`--compare-fetch` は `standard` と `fetched` だけを比較し、頂点共有や三角形の並べ替えは指定しない。自分のGLBも指定できる。比較モードは同時に指定できない。入力を省略した場合は次の4モデルを生成する。

- `grid256.glb` と `grid257.glb`：規則的な格子。16bitと32bitの両方で測る。
- `scattered.glb`：格子256の頂点配列だけを乱数種31で並べ替え、三角形の順序と形状を保持する。
- `interleaved.glb`：2枚の格子256が1つの頂点配列の偶数番と奇数番を別々に参照する。各パーツから未使用頂点が取り除かれると、`vertex_bytes` がほぼ半分になり、`index_bytes` も16bit化で半分になる。

[測定例と適用範囲](../../docs/model-optimization-plan-ja.md#頂点配列の並べ替え)を参照。容量の削減とGPU時間の改善は別に評価する。

## GPUデータ変更前後の比較

```sh
python3 samples/model_bench/run.py build/a3m-release --save-reference build/baseline > build/before.csv
# 変更後、シェーダーを含めて同じ設定で再ビルド
python3 samples/model_bench/run.py build/a3m-release --check-reference build/baseline > build/after.csv
```

基準は入力ファイル名ごとに1枚。既存の画像は上書きしない。入力名の重複を避け、同じ機種・画面設定で比較する。
`vertex_bytes` と `index_bytes` は各パーツの基本頂点と索引バッファの論理長の合計。モーフ用ページや関節行列、割当時の丸めは含まず、Metalの実際の割当量は `buffer_bytes` で確認する。

## 実測例

Apple M3 Ultra、AppleClang 21、Release、MSAAなし。5モデル×4経路×3回、全60回でモデルごとの比較画像が一致。読み込み時間は3回の中央値（ms）。サイズは元のGLBではなく**重複除去前後のA3M同士**の比較。

| モデル | 旧A3M（バイト） | 新A3M（バイト） | 削減 | GLB直読み | 初回生成込み | 再利用 | 新A3M |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| rig_200 | 300,160 | 262,068 | 12.7% | 0.724 | 1.528 | 0.797 | 0.774 |
| leaves | 38,137,236 | 21,187,716 | 44.4% | 13.262 | 23.497 | 10.316 | 7.888 |
| ground | 50,377,972 | 29,734,004 | 41.0% | 50.578 | 63.878 | 48.038 | 43.272 |
| grid256 | 6,797,892 | 4,450,800 | 34.5% | 3.034 | 6.599 | 2.380 | 1.884 |
| grid257 | 7,637,604 | 5,272,092 | 31.0% | 3.058 | 8.094 | 2.554 | 2.104 |

葉は形状の変換省略が効く一方、地形は形状以外の読み込みコストも大きい。小さい骨格モデルは直読みが最速だった。新しいA3Mも、元のGLBより必ず小さくなる形式ではない。1回しか使わない資源では初回生成の費用を回収できないため、自動キャッシュは任意設定とする。
