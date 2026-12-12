# GLB Checker

Blender から書き出した GLB を、Alloy3D の Metal ローダーと描画処理で確認する macOS アプリです。
GUI と CLI は同じ `MetalModel`、`Draw3D`、カメラ設定を使います。Blender のインストールは不要です。

## 起動

リポジトリのルートで実行します。計測には Release ビルドを使います。

```sh
cmake -S . -B build/checker-release -DCMAKE_BUILD_TYPE=Release \
  -DALLOY3D_BUILD_VIEWER=OFF -DALLOY3D_BUILD_GLB_CHECKER=ON
cmake --build build/checker-release --target alloy3d_glb_checker
open build/checker-release/alloy3d_glb_checker.app
```

通常のサンプルビルドにも含まれます。`ALLOY3D_BUILD_GLB_CHECKER` の初期値は
`ALLOY3D_BUILD_VIEWER` と同じです。ライブラリのインストール対象には含めていません。

## 再書き出しの前後を比べる

1. GLB を左の表示領域にドロップするか、⌘O で開きます。最初のクリップが自動再生されます。
2. ドラッグで回転、右ドラッグまたは Shift＋ドラッグで移動、スクロールやピンチでズームします。床や背景まで含むモデルは本体に寄って確認してください。
3. クリップを選択し、スライダーで気になる姿勢に合わせます。シーク時は一時停止します。
4. Blender で同じファイルに再書き出しして、⌘R で再読み込みします。カメラの基準点、倍率、描画設定、クリップ番号、秒数を維持します。クリップ順を変えた場合は名前も確認してください。読み込み失敗時は前のモデルを残します。
5. サイズや原点を大きく変更した場合は「全体表示」で現在の姿勢に合わせ直します。XYZ と「表示範囲」は読み込み時、クリップ変更時、全体表示時の軸平行バウンディングボックスです。毎フレームの全頂点走査は行いません。

| 見たい箇所 | 確認方法 |
| --- | --- |
| 形状、三角形の密度 | 平行投影と正面・右・背面・上の各視点、ワイヤーフレームで確認。通常の面カリングと透過判定が適用されます |
| 色、透明部分 | ベースカラーに切り替え、明暗の背景で輪郭を比較。MASK と BLEND は読み込まれたパーツ数です |
| 陰影、継ぎ目 | ビュー空間の法線表示で法線マップを切り替え、標準表示で光の向きと影を変更。影を受ける床は GLB 内の形状を使います |
| テクスチャの伸び | UV チェッカーで TEXCOORD_0 の歪みを確認。UV なしは元の GLB でこの属性を持たない三角形プリミティブの数です |
| 材質の差 | 「金属・粗さ・AO」で詳細マテリアルを切り替えます。既定はオフで、IBL と HDR は使いません |

法線の欠落、三角形以外のプリミティブ、モーフ、追加のウェイト、UV 変換などの注意点はオレンジ色で表示します。
長い警告はポインタを重ねて全文を確認できます。警告は GLB 内の全メッシュとマテリアルが対象です。
glTF 仕様全体の検証、各テクスチャの読み込み成功、アニメーションの破綻の自動判定までは行いません。

## PNG と JSON を保存する

```sh
checker=build/checker-release/alloy3d_glb_checker.app/Contents/MacOS/alloy3d_glb_checker
model=assets/samples/models/cube_jump.glb
"$checker" --check "$model" --clip 1 --time 0.4 --view front --ortho \
  --frames 60 --png build/pose.png > build/pose.json
"$checker" --check "$model" --clip 1 --time 0.4 --view front --ortho \
  --mode normal --png build/normals.png > build/normals.json
```

- パスだけを渡すと GUI で開きます。`--check` はウィンドウを出さず、JSON を標準出力に、エラーを標準エラー出力に書きます。PNG は任意で、既存ファイルは上書きしません。
- `--clip` は 0 始まりです。JSON の `clips` に名前と長さが入ります。`--time` は秒単位で、長さを超えるとループします。各実行で指定した姿勢にカメラを合わせるので、移動量の確認には GUI の連続再生を使ってください。
- `--view angle|front|side|back|top`、`--ortho`、`--zoom 0.1〜100` で構図を指定します。既定は斜めからの透視投影、倍率 1 です。
- `--mode lit|base|normal|uv|wire`、`--shadows`、`--detail`、`--no-normal-map` で描画条件を指定します。既定は標準表示、影と詳細マテリアルはオフ、法線マップはオンです。
- 終了コードは成功 0、読み込み・描画・保存失敗 1、引数エラー 2、Metal デバイスなし 77 です。警告だけなら成功扱いです。

## 計測値の読み方

- GUI の FPS とフレーム間隔は画面更新の影響を受けます。CPU はアニメーション更新と Metal コマンドのエンコードの平均、GPU は直近の完了フレームの実行時間です。Draw はモデルのカラー描画と影描画を別々に数えます。
- CLI は 1024×1024、MSAA なし、指定したポーズで 3 フレームのウォームアップ後に `--frames` 回（既定 30）計測します。各フレームで GPU の完了を待ち、CPU エンコード時間と GPU 実行時間の p50・p95 をミリ秒で返します。CPU 計測にはポーズ更新、GPU 待ち、PNG 保存は含みません。GPU タイムスタンプが取れない場合の `gpu_ms` は空です。
- `load_ms` は MetalModel のロード時間です。事前の GLB 構造チェックやシェーダー準備は含みません。再読み込みではテクスチャキャッシュが効く場合があります。
- `buffer_bytes` と `texture_bytes` はロード直後にモデルが参照する Metal リソースの重複を除いた割り当て量です。CPU メモリ、レンダーターゲット、影マップなどは対象外です。
