# Rain Street

「霧雨」の静的な街区と「澪 STRIDE」を同じカメラで比較する macOS 用の Metal サンプルです。GLB は利用者が指定し、ビルド時にアプリへコピーします。通常のビルドではサンプルを無効にしています。

## ビルドと比較

Alloy3D のルートで、隣にある mdlcreate のデータを使う例です。
`Street.glb` は光源を調整した14灯の街区、`Mio.glb` は6クリップを含むオリジナルのモデルを使います。

```sh
cmake -S . -B build/rain-street -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DALLOY3D_BUILD_VIEWER=OFF -DALLOY3D_BUILD_RAIN_STREET=ON \
  -DALLOY3D_STREET_GLB="$PWD/../mdlcreate/alloy3d_study_20261214/data/Street.glb" \
  -DALLOY3D_MIO_GLB="$PWD/../mdlcreate/mio_stride/Mio.glb"
cmake --build build/rain-street --target alloy3d_rain_street
app=build/rain-street/samples/rain_street/alloy3d_rain_street.app
open "$app"
"$app/Contents/MacOS/alloy3d_rain_street" --capture build/rain-street/captures
```

通常表示と PNG 出力は同じ ApplicationLoop と Renderer を使います。PNG 出力では時刻とカメラを固定し、HUD を隠して 1280 × 720 で描画します。同名の PNG は上書きされます。

| キー | 操作 |
| --- | --- |
| 1 / 2 / 3 | 追走 / 街区のみ / 走行の横姿 |
| 4 / 5 / 6 | ウィンク / 歩行 / 人物のみ |
| Space / ← → / R | 一時停止・再開 / 1/60 秒ずつ移動 / 視点と時刻をリセット |
| A・D / W・S | 回り込み / 進行軸に沿った移動 |
| E / M / O | 路面の反射 / 澪の材質別の塗り / 輪郭線 |
| T / F / B / Tab | カスタムシェーダー / フォグ / ブルーム / HUD |

追走と歩行は静的な街区内の短いループです。人物を街に配置したときの色、形、動きの比較に使えます。背景の通行人は静止しています。

## 建物・看板・窓のちらつき対策

- カメラは [Reversed-Z](camera-ja.md#reversed-z) を使います。街の near は 10 cm、far は 180 m です。注視点が 1 m より近いときは距離の 10% まで near を縮め、下限を 1 cm にします。ウィンクの接写では約 7.7 cm です。この調整は Rain Street のカメラだけに適用します。
- 通常表示と PNG 出力のどちらも MSAA は既定でオフです。細い窓枠や電線の輪郭を滑らかにする場合は、起動時に `--msaa` を付けて4倍を指定できます。GPU が対応していなければ2倍、1倍の順に選択します。反射にも同じサンプル数を使うため、MSAA を有効にすると GPU 時間とメモリ使用量が増えます。

```sh
open "$app" --args --msaa
"$app/Contents/MacOS/alloy3d_rain_street" --msaa --capture build/rain-street/captures-msaa
```

## 水平面への映り込み

`RenderOptions.hdr` を有効にします。1シーンに1枚の水平面を設定できます。

```cpp
alloy3d::PlanarReflection3D plane;
plane.strength = .9f;
plane.height = 0;
plane.resolutionScale = .5f;
plane.roughness = .5f;
plane.time = seconds;
plane.maxDistance = 90.f;
ctx.SetPlanarReflection3D(plane);
ctx.SetFrustumCulling3D(true);
alloy3d::ModelVisibility3D ground;
ground.planarReceiver = true;
ground.reflectInPlane = false; // 道路だけのモデル向け
ctx.SetModelVisibility3D(ground);
ctx.DrawModel3D(road, {}, {}, {1,1,1});
ctx.SetModelVisibility3D({});
```

- 路面と建物が同一モデルなら `reflectInPlane` を既定の true にします。受け面は指定した高さから上下1 cm以内にある上向きの面で、照明を受ける OPAQUE と MASK が対象です。
- 影の計算後に鏡像カメラで OPAQUE と MASK を描き、路面シェーダーから参照します。映り込むのはアプリから送信された前景のモデルです。背景専用モデル、BLEND、フェード中のモデル、UI、線や三角形の直接描画は含みません。アプリ側で画角外のモデルを送信しない場合、そのモデルの反射も省かれます。
- 粗さで歪みとぼかしを調整します。0 で波が止まります。距離は反射用カメラだけに適用し、奥の約18%でフェードします。0 はメインカメラの遠クリップ面を引き継ぎます。解像度は各辺の倍率です。描画回数を減らすにはフラスタムカリングと反射距離を併用します。
- 強度の既定値は0です。無効化後は各フレームのバッファが再利用可能になった時点で反射用のテクスチャを解放します。`GetRenderMemoryStats().planarReflectionBytes` で色、深度、MSAA の合計が分かります。

## glTF のモーフターゲット

`SetAnimationTime` と `SetAnimationBlend` が weights チャンネルも再生します。ウェイトの初期値はノード、メッシュ、ゼロの順に決まり、LINEAR、STEP、CUBICSPLINE に対応します。負の値も保持します。CPU で POSITION、NORMAL、TANGENT の差分を加え、その頂点を Metal のスキニングに渡します。影と平面反射にも同じ変形を使います。

元の頂点と差分はインスタンス間で共有し、実際に変形したパーツだけフレームごとの頂点バッファを持ちます。`GetBounds` は問い合わせ時に変形を再計算するため、毎フレームのカリングには描画側の保守的な境界を使います。衣装の動きは GLB に記録された変形です。布の物理シミュレーションは行いません。

## 材質名によるシェーダーの選択

`CreateModelShaderSet` で glTF のマテリアル名にシェーダー、パラメータ、輪郭線を割り当てます。名前は完全一致で、同名のマテリアルには同じ指定が適用されます。指定のない部分には第2引数のシェーダーと `SetModelShader` のパラメータを使います。シェーダーが空の場合は標準描画です。空の名前・キー重複・異なるレンダラーのハンドル・セットの入れ子は無効です。

`ModelSurface.worldPosition` と `worldNormal` はワールド空間の座標と法線です。輪郭線はリニア RGB と高さ720 pxを基準にした線幅（0〜16）を指定します。選択した不透明パーツの背面をスキニング後に拡張して描くため、1パーツにつき描画が1回増えます。透明パーツ、背景、反射、影には線を追加しません。開いた面や分離したメッシュの継ぎ目では線が出ない、または途切れることがあります。

[サンプルの材質設定](../samples/rain_street/main.mm) と [Metal シェーダー](../samples/rain_street/materials.h) を参照してください。

## 回帰テスト

`ALLOY3D_BUILD_TESTS=ON` で `alloy3d_rain_regression` をビルドし、`ctest --test-dir build/rain-street -R rain_regression --output-on-failure` を実行します。小さな glTF だけで、モーフ補間、インスタンス間の独立性、境界、反射、材質指定、輪郭線の描画回数を検査します。Metal デバイスが必要です。
