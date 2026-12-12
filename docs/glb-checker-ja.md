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
| 材質の差 | 「金属・粗さ・AO」で詳細マテリアルを切り替えます。既定はオフで、IBL は使いません |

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

## GLB の照明を確認する

右の「照明」で「GLB のみ · HDR」または「併用 · HDR」を選ぶと、ゲーム向けの設定で描画します。
初期状態は従来の標準照明です。モード変更時に環境光は「GLB のみ」で 0、他で 0.32 に戻ります。
暗所での比較には背景を黒にして、同じ HDR モードで点灯と消灯を切り替えてください。

- 光源を一覧から選んで「点灯」で切り替えます。「全点灯」は GLB 本来の強度に戻します。発光マテリアルの表示は独立していて、「発光を連動」を有効にすると GLB に明示されたスイッチの参照先も切り替わります。
- 「位置・範囲」は選択した光源の位置を十字、Point の範囲を円、Spot の外角を円錐、Directional の向きを線で表示します。無限遠の場合は球を描かず、Spot は向きを示す長さ 1 のガイドを描きます。
- 「一人称」をオンにすると選択した Point / Spot の 0.8 m 下から見回せます。対象がなければモデル中央から開始します。ドラッグで方向を変え、WASD で水平移動、Q / E で下降・上昇、Shift で加速します。別の光源の下へ移るには選択後に一人称を入れ直します。「全体表示」で戻ります。壁や扉との衝突判定は行いません。
- 区画ごとの上限と影を付ける Point の数は別々に設定できます。「広域 16 灯」はカメラからの距離で光源と影を絞ります。照明の統計にポインタを重ねると距離で除外された数も確認できます。「全体 64 灯」は区画選択と点光源の影を無効にします。「標準光の影」は既存の主光源用です。

### CLI で照明を比較する

`--lighting standard`（既定）は従来の標準照明、`glb` は GLB の光源のみ、`both` は併用です。
`--game-lights` では既定が `both` になり、HDR が有効になります。`--lighting glb` で標準光を外せます。

```sh
"$checker" --check "$model" --game-lights --lighting glb --link-emitters \
  --eye 1.1,1.55,-0.65 --target 0.1,1.5,-4.6 --size 1920x1080 \
  --frames 120 --png build/door.png > build/door.json
```

`--open-world` はゲーム向け設定に距離カリングを追加します。GUI の「広域 16 灯」に対応します。オブジェクト全体が収まる自動カメラでは、離れた光源が除外される場合があります。ゲーム内と同じ位置を `--eye` と `--target` で指定して比べてください。

`--game-lights` または `--open-world` と併用するオプションは以下の通りです。

| オプション | 既定値 | 意味 |
| --- | --- | --- |
| `--cell-size` | 2 | 区画の一辺（m、0.25 以上） |
| `--lights-per-cell` | 16 | 1 区画に割り当てる上限（1〜32） |
| `--default-range` | 8 | range 未指定の Point / Spot の照射距離（m、0.01 以上） |
| `--point-shadows` | 4 | 影を付ける Point の数（0〜4） |
| `--point-shadow-size` | 512 | 影マップ 1 面の一辺（64〜1024 px） |
| `--no-shadow-cache` | 無効 | 選択中の点光源の全 6 面を毎回更新し、差分更新と比較 |

```sh
# model に照明付きの GLB を指定します。視点は alley.glb の階段前の例です。
for n in 0 1 8 16 26; do
  "$checker" --check "$model" --lighting both --lights "$n" --hdr \
    --eye 1.1,1.55,-0.65 --target 1.1,1.5,-3.7 --size 1920x1080 \
    --frames 240 --png "build/room-$n.png" > "build/room-$n.json"
done
```

- `--lights all|none|N` は全灯、消灯、シーン走査順の先頭 N 灯を指定します。強度 0 はそのままです。`--link-emitters` を併用すると、消灯対象の光源に紐付いた発光も消します。
- `--ambient 0..1` は環境光の強さ。既定は glb で 0、他は 0.32 です。`--shadows` は標準の主光源専用で、glb との併用はできません。影を付けない光源は壁越しに照らします。
- `--hdr` は本体と同じ RGBA16Float と ACES を使用します。`--exposure 0..16` は HDR を有効にし、露出倍率（既定 1）を指定します。比較時は露出と HDR の有無を揃えます。
- `--eye` と `--target` は元の GLB 座標でカンマ区切りの XYZ を指定します。上方向は +Y。透視投影で自動フレーミングを使いません。`--size 幅x高さ` は各辺 64〜4096 ピクセルです。
- JSON の `lighting` に定義数、配置数、点灯数（モード適用前）、GPU 転送数、照明対象のカラー描画に渡した灯数、上限超過、無効値、未対応項目、スイッチの参照名と解決結果を出力します。`used_lights` は実際にピクセルを明るくした灯数までは測定しません。

- `used_lights` はグリッド全体で選択された光源の重複を除いた数です。個々のピクセルでは所属区画のリストだけを評価します。`max_lights_in_cell` は区画内の最大灯数、`saturated_cells` は選択から漏れた光源がある区画の数です。
- `initial_updated_cells` と `initial_shadow_faces` は最初のフレーム、`measured_updated_cells` と `measured_shadow_faces` はウォームアップ後の合計です。`point_shadow_draws` は最終フレームの点光源の影だけを数えます。静止画ではキャッシュが効くと 0 になります。

### ゲームから使う場合

`Model::Lights()` でノードに紐付いた光源を参照します。`LightIndex(name)` は名前が空、重複、見つからない場合に -1 を返します。
`SetLightMultiplier(index, value)` でインスタンスごとの強度倍率を設定します。0 で消灯、1 で元の強度です。
`LightSwitches()` はノードの extras にある toggle の light と emitter を返します。`SetLightSwitch(index, enabled)` はこの一覧のインデックスで点灯と発光を同時に変更します。
`interaction` が `toggle` で、`light` が一意の光源名、`emitter` が使用中の一意のマテリアル名に一致すると `resolved` が true になります。参照が曖昧な場合は変更せず false を返します。
`CreateModelInstance` で作成した建物ごとに状態を保持します。`DrawModelInstances3D` の同一バッチは発光状態も共有するので、別々の発光状態には別のモデルインスタンスを使います。

毎フレーム、ポーズ更新後に配置ごとに一度だけ `SubmitModelLights3D(model, position, rotation, scale)` を呼びます。
描画とは独立に登録でき、別の前景モデルにも光が当たります。登録がなければ従来の描画です。
設定を省略すると先着 64 灯を使い、Point / Spot は range の省略時に無限遠まで届きます。ゲーム向けの例を示します。

```cpp
// ctx は ApplicationContext&。設定は保持されるので、最初の光源登録より前に指定します。
ctx.SetModelLighting3D(alloy3d::ModelLighting3D::Game());

// 各フレームで同じ配置情報を使います。
ctx.SubmitModelLights3D(building, position, rotation, scale);
ctx.DrawModel3D(building, position, rotation, scale);
```

- HDR の有効化はゲームのレンダーターゲット設定に従います。`Game()` は照明の選択と影だけを設定します。
- `Game()` は先着 4,096 件を保持し、消灯中もインデックスを維持するため枠を使います。
- 区画はワールド座標を基準にします。GLB の Directional に枠を優先配分し、Point / Spot は輝度と区画への最短距離、中心までの距離、照射範囲で順位を決めます。Spot の角度はシェーダーで適用します。広域や過密な配置でメモリと計算量を抑えるため、区画の一辺を必要に応じて倍にします。区画数は最大 131,072 です。
- 影を付ける Point はカメラに近い順に選び、境界付近では前フレームの選択を優先します。既定の深度テクスチャは 4 灯 × 6 面 × 512² × 4 バイトで 24 MiB です。光源の移動時は対象の 6 面、モデルの移動・変形時は変更前後の範囲にかかる面を更新します。即時描画の三角形がある場合は全更新します。Spot と GLB の Directional の影は未対応です。
- `GetLightStats3D()` で直前に描画したフレームの灯数、区画の実寸と更新数、影の更新面数を取得できます。予算が厳しい場合はまず `pointShadowCount` を下げ、必要に応じて `lightsPerCell` を調整します。

Point と Spot は距離の二乗に応じて減衰します。
既存の描画との明るさの換算は、面に垂直に当たる 1,000 lx を標準の拡散光強度 1 とする設定です。

### 広いフィールドでの照明

```cpp
auto lighting = alloy3d::ModelLighting3D::OpenWorld();
ctx.SetModelLighting3D(lighting);  // そのフレームの最初の光源登録より前に呼ぶ
```

既定の `Game()` では距離制限は無効です。`OpenWorld()` でも区画ごとに最大 16 灯、影付きの Point は最大 4 灯です。次の値はワールド座標で指定します。

| 設定 | 広域の既定値 | 距離の基準と動作 |
| --- | ---: | --- |
| `lightCullDistance` | 32 m | カメラから Point / Spot の照射範囲を囲む球までの距離。設定値以上で除外。Directional は対象外 |
| `lightFadeWidth` | 6 m | 除外の手前で光量を滑らかに下げる幅。0 で無効。カリング距離以下に設定 |
| `shadowCasterDistance` | 18 m | カメラからモデルの現在の姿勢を囲むワールド座標の AABB までの距離。設定値を超えると標準光と点光源の影を落とさない |

例えば半径 8 m の Point は光源中心から 34 m まで元の強度を保ち、40 m で消えます。フェードは描画時だけ適用し、スイッチの状態や発光マテリアルは変更しません。光源と影の距離制限はそれぞれ 0 で無効になります。光源の制限を無効にするときはフェード幅も 0 にします。影の対象は配置単位で切り替わるため、遠い建物の影が手前に長く伸びる場面では `shadowCasterDistance` を増やします。モデルの表示と影を受ける処理は継続します。

- 広域設定で 4,096 件を超えて登録した場合、距離で除外した後に有効な光源を登録順に最大 4,096 灯まで残します。候補の座標変換と距離判定には登録数に応じた CPU 時間がかかるので、遠方の未ロード区画まで一括登録する必要はありません。
- カメラ移動でフェード量だけが変わっても再選択は発生しません。区画範囲が移動した場合、同じサイズで座標が一致する部分のリストを引き継ぎ、新しい区画と変更前後の光源の影響範囲を更新します。区画サイズや上限の変更時は全体を再構築します。建物の入れ替えでは空いた登録位置を再利用して、ほかの光源の登録順を維持すると有効です。
- `GetLightStats3D()` の `distanceCulledLights`、`fadingLights`、`distanceCulledCasters` に対応する CLI の JSON 項目は `lighting.distance_culled_lights`、`fading_lights`、`distance_culled_casters` です。影の除外数は影パスがある場合のモデル配置数です。

## 計測値の読み方

- GUI の FPS とフレーム間隔は画面更新の影響を受けます。CPU はアニメーション更新と Metal コマンドのエンコードの平均、GPU は直近の完了フレームの実行時間です。Draw はモデルのカラー描画と影描画を別々に数えます。
- CLI は既定で 1024×1024、MSAA なし、指定したポーズで 3 フレームのウォームアップ後に `--frames` 回（既定 30）計測します。各フレームで GPU の完了を待ち、CPU エンコード時間と GPU 実行時間の p50・p95 をミリ秒で返します。CPU 計測にはポーズ更新、GPU 待ち、PNG 保存は含みません。GPU タイムスタンプが取れない場合の `gpu_ms` は空です。
- `load_ms` は MetalModel のロード時間です。事前の GLB 構造チェックやシェーダー準備は含みません。再読み込みではテクスチャキャッシュが効く場合があります。
- `buffer_bytes` と `texture_bytes` はロード直後にモデルが参照する Metal リソースの重複を除いた割り当て量です。CPU メモリ、レンダーターゲット、影マップなどは対象外です。
