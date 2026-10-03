# 地面用の日照マスク（限定試作）

`SunlightMask3D` と `ApplicationContext::SetSunlightMask3D()` は、固定太陽でベイクした単一のワールドX/Z日照タイルを、明示したモデルへ適用する任意機能です。既定OFF。描画パスは増やしません。独立したR8Unormテクスチャと座標を使い、glTFのUVやalbedoは変更しません。

- `rect`: minX, minZ, sizeX, sizeZ（m）。画像の左上はminX/minZ。各値は線形の可視率（0遮光、255日照）。タイルは最大4096×4096。mipmapはありません。
- `bakedDirection`: ベイク時の光が進む方向。設定時にdoubleで正規化して保持します。描画時に正規化した現在方向との内積が0.99999未満なら、タイルを無効にします。明るさ・光色だけを変えても適用できます。昼夜変化は未実装。
- `dynamicCenter`, `dynamicInner/Outer`: プレイヤーを中心とするX/Zの最大軸距離。内側では動的影だけを使い、外側へsmoothstepで静的影を導入します。
- `edgeFade`: タイル端からの距離によるsmoothstep（m）。タイル外は影を加えません。
- `SetModelSunlightReceiver3D(true)`: 地面・低い草等の受影を描画要求へ保存。人物・屋根・樹冠等にはfalseを指定してください。単一・インスタンス・カスタムモデルシェーダーで利用できます。基本図形には適用しません。

混合は `min(dynamicVisibility, mix(1, staticVisibility, farWeight * edgeWeight))` です。同じ直射光の遮蔽を二重に掛けず、近景の人物の影も維持します。AOは従来どおり環境光にのみ作用します。

最初の呼び出しでwidth×height個のuint8_tを渡してアップロード。以後は空spanで座標・有効状態だけを更新します。新規アップロードは別テクスチャを作り、GPUに渡した既存テクスチャを書き換えません。無効時もタイルを保持し、再切替時に再ロードしません。テクスチャはレンダラー破棄時に解放されます。タイル容量は現行shadowMapBytesに含めず別途width×height bytesで数えます。

`shadow_regression` / `shader_shadow` で非受影モデル、太陽方向不一致、範囲外、近景への受渡し、動的影の二重掛け、インスタンス一致、不正設定の状態保持を確認します。これは全域ストリーミング、時間帯別マスク、地形高さを持つvolume shadow、カスケードの実装ではありません。
