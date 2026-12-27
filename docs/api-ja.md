# API概要

この文書は、Alloy3Dを単体ライブラリとして使うための主要APIの入口をまとめます。
公開APIは `include/alloy3d` 配下のC++ヘッダだけです。MetalやCocoaに触れる
Objective-C++ヘッダは内部実装に閉じ込め、インストール対象には含めません。

## C++アプリケーションAPI

通常の利用では `alloy3d/application.h` をインクルードし、`ApplicationLoop` を
継承したクラスを実装します。すべての公開C++ APIは `alloy3d::` 名前空間にあります。

```cpp
#include <alloy3d/application.h>

class MyLoop : public alloy3d::ApplicationLoop
{
public:
  const char *GetApplicationName() const override { return "My Alloy3D App"; }

  void Start(alloy3d::ApplicationContext &ctx) override
  {
    ctx.SetTextFontSize(24.0f);
  }

  void Update(alloy3d::ApplicationContext &ctx) override
  {
    ctx.DrawBox3D({0.0f, 0.0f, 0.0f}, {1.0f, 1.0f, 1.0f}, {1.0f, 1.0f, 1.0f, 1.0f});
  }
};
```

アプリケーションの開始には `LaunchApplication` を使います。

```cpp
int main()
{
  alloy3d::LaunchApplication(std::make_shared<MyLoop>());
}
```

## ApplicationLoop

`ApplicationLoop` はアプリケーション側が実装するライフサイクルです。

- `GetApplicationName()`: ウィンドウタイトルを返します。
- `InitialWindowSize(width, height, border)`: 初期ウィンドウサイズを設定します。
- `WindowClearColor(red, green, blue, alpha)`: クリアカラーを設定します。
- `ResizeWindow(width, height)`: ウィンドウサイズ変更時に呼ばれます。
- `DroppedFiles(paths)`: ファイルドロップ時に呼ばれます。
- `Start(ctx)`: Metalビュー初期化後、最初の更新前に呼ばれます。
- `Update(ctx)`: 毎フレーム呼ばれる描画・更新処理です。
- `WillCloseWindow()`: ウィンドウ終了時に呼ばれます。

## ApplicationContext

`ApplicationContext` は1フレーム内で描画・リソース作成に使うAPIです。

2D描画:

- `Print(msg, x, y)`
- `SetTextColor(red, green, blue, alpha)`
- `SetTextFont(fontName)`
- `SetTextFontSize(fontSize)`
- `DrawLine(from, to, color)`
- `DrawRect(from, to, color)`
- `DrawRoundRect(from, to, radius, color)`
- `FillRect(from, to, color)`
- `FillRoundRect(from, to, radius, color)`
- `DrawPolygon(pos, radius, rotate, sides, color)`
- `FillPolygon(pos, radius, rotate, sides, color)`
- `CreateSprite(fname)`
- `DrawSprite(sprite)`

3D描画:

- `GetCamera()`
- `SetLight3D(direction, ambient, diffuse)`
- `SetDirectionalLight3D(light)`: 色・方向・環境光・拡散光を設定します。
- `SetDirectionalShadow3D(shadow)`: 影の有効化・範囲・解像度・バイアスを設定します。
- `SetFog3D(fog)`: カメラ前方の奥行きによる線形フォグを設定します（既定OFF）。
- `SetModelTextureTransform3D(transform)`: モデルのベースカラーテクスチャのUVを拡縮・移動します（既定は恒等変換）。[詳細](model-texture-ja.md)。
- `SetModelHighlight3D(highlight)`: モデル描画のツヤの強さ・鋭さを設定します（既定OFF）。
  描画予約時に保存します。詳細は[簡易ハイライト](highlights-ja.md)を参照してください。
- `SetHemisphereLight3D(light)`: 空色・地面色による環境光を設定します（既定OFF）。
  詳細は[フォグと環境光](environment-ja.md)を参照してください。
- `DrawLine3D(from, to, color)`
- `DrawTriangle3D(p0, p1, p2, color)`
- `DrawPlane3D(p0, p1, p2, p3, color)`
- `DrawSphere3D(center, radius, color, slices, stacks)`
- `DrawBox3D(center, size, color)`
- `DrawBox3D(center, size, rotationY, color)`
- `DrawBox3D(center, size, rotation, color)`
- `DrawCylinder3D(center, radius, height, color, segments)`
- `DrawCone3D(center, radius, height, color, segments)`
- `DrawText3D(msg, position, lineHeight, color, align)`
- `LoadModel(fname)`
- `CreateModelInstance(source)`: 形状・テクスチャ・定義を共有し、現在の姿勢から独立したモデルを作成します。
- `DrawModel3D(model, position, rotation, scale, color)`
- `DrawModelInstances3D(model, instances)`: 同じ姿勢のモデルを配置配列でまとめて描画します。

使い分けと制約は[インスタンス描画とモデル資源の共有](model-instances-ja.md)を参照してください。
`SetLight3D` の方向はワールド座標で光が進む向きです。
光源と影の入力制約・描画対象・資源管理は[シャドウマップ](shadows-ja.md)を参照してください。
GLBの透明モード・両面・Unlitは自動反映します。[基本マテリアル](materials-ja.md)も参照してください。

描画メモリの管理:

- `SetTextCacheBudget(budget)`: CPU画像・GPUテクスチャの文字キャッシュ予算を設定します。
- `GetRenderMemoryStats()`: 一時頂点バッファと文字キャッシュの保持量・解放予約状態を返します。
- `ReleaseUnusedMemory()`: 文字キャッシュを空にし、安全に再利用できる順に頂点ページを解放します。

既定の文字キャッシュ予算は2D・3D合計でCPU 8 MiB、GPU 16 MiBです。
使用例と統計の範囲は[描画メモリの管理](render-memory-ja.md)を参照してください。

## モデルのカスタムシェーダー

- `CreateModelShader(source, diagnostics)`: Metal関数を同期コンパイルしてハンドルを返します。
- `SetModelShader(shader, parameters = {0,0,0,0})`: 以降のモデルのRGB計算を変更します。nullで標準に戻ります。

ハンドルと数値は描画予約ごとに保存します。透過・スキニング・影の形状は既存処理を使います。
入力と制約は[モデルのカスタムシェーダー](custom-shaders-ja.md)を参照してください。

## CameraData

`CameraData` は投影行列とビュー行列を管理します。`ApplicationContext::GetCamera()`
から参照し、必要に応じて次のメソッドで更新します。

- `buildPerspective(fovy, aspect, znear, zfar)`: 垂直画角はラジアン、奥行きはMetalの `[0, 1]`。
- `buildOrthographic(height, aspect, znear, zfar)`
- `setAspectRatio(aspect)`: 他の投影設定を保持して更新。
- `fitBounds(worldBounds, padding = 1.1f)`: 現在の視線方向から境界全体を収めます。
- `buildModelView(eye, look, up)`
- `getProjectionMatrix()`
- `getModelViewMatrix()`
- `getEyePosition()`
- `getLookAt()`
- `getUpDirection()`
- `getProjectionMode()` / `getFieldOfView()` / `getOrthographicHeight()`
- `getNearPlane()` / `getFarPlane()` / `getAspect()`

入力制約、境界の取得と配置変換は[カメラとモデルの全体表示](camera-ja.md)を参照してください。

## Model

`Model` はGLBモデルの状態とアニメーションを扱うC++インターフェースです。

- `GetBounds(bounds)`: 現在の姿勢を反映したモデル座標の境界を取得します。

- `IsLoaded()` で描画できるモデルが読み込めたかを確認します。
- `TextureLoadFailed()` はモデルが参照したテクスチャの読み込みに失敗するとtrueになります。画像の欠落や破損で `IsLoaded()` までfalseにはなりません。画像を指定しない材質は失敗に含めません。`CreateModelInstance` は元の状態を引き継ぎます。診断を実装しない独自の `Model` ではfalseを返します。
- `AnimationCount()`
- `AnimationName(index)`
- `AnimationDuration(index)`
- `CurrentAnimationIndex()`
- `CurrentAnimationDuration()`
- `SetAnimation(index)`
- `SetAnimation(name)`
- `SetAnimationTime(seconds)`
- `UpdatePose(jobs, seconds)` は、1つのモデル内の独立した骨格を最大4分割で更新します。
- 別々のインスタンスをまとめる場合は `alloy3d::UpdateModelPoses(jobs, poses)` を使います。[姿勢更新とGCDの使い方](pose-jobs-ja.md)
- `SetAnimationBlend(animationA, timeASeconds, animationB, timeBSeconds, weight)`
- `RigCount()`
- `RigName(index)`
- `RigIndex(name)`
- `RigTransform(index, transform)`
- `RigPosition(index, position)`

移動・回転・スケールのキーは、glTFのSTEP、LINEAR、CUBICSPLINEに対応します。
LINEARの回転キーは最短経路で球面線形補間し、小さな角度では近似式を使います。
クリップ同士の回転ブレンドは従来どおり正規化線形補間です。
再生時刻は秒単位で、負の値は先頭、クリップの長さを超えるとループします。
ブレンド率は0〜1に制限します。再生時刻またはブレンド率にNaNや無限大を渡すと、
クリップ、時刻、姿勢を維持したまま、その呼び出しを無視します。

### モデルの共有テクスチャキャッシュ

`<alloy3d/model.h>` の関数で、プロセス内の全モデルと非同期ローダーが共有するキャッシュを設定できます。

```cpp
// 初期化時に、最初のモデルを読む前に指定します。
alloy3d::SetModelTextureCacheLimit(128u * 1024 * 1024);
const auto before = alloy3d::GetModelTextureCacheStats();
auto model = ctx.LoadModel("shop.glb");
const auto after = alloy3d::GetModelTextureCacheStats();
const auto created = after.created - before.created;
const bool ready = model && model->IsLoaded() && !model->TextureLoadFailed();
```

- 容量はバイト単位で既定は512 MiB。0を渡すと設定を維持します。キャッシュから画像を外す目安で、表示中のモデルなどが保持する画像はそのまま使えます。GPU全体の使用量はこの値を超えることがあります。
- `ModelTextureCacheStats::limitBytes` は設定値、`created` はプロセス開始から新規作成に成功したテクスチャの累計です。再利用や失敗は数えません。同じ画像でもsRGB用とリニア用は別に作成されます。前後の差には他スレッドの作成分も含まれます。
- テクスチャのない状態でも描きたい場合は `IsLoaded()` だけを確認できます。遠景を保持して詳細モデルの差し替えを待つ場合は、上の例のように両方を確認します。[再訪範囲と容量の実測](../samples/river_town/district-cache-ja.md)も参照してください。

## Sprite

`Sprite` は2Dスプライト描画用のC++インターフェースです。

- `IsLoaded()`
- `SetAlign(align)`
- `SetScale(scale)`
- `SetRotate(rotate)`
- `SetPosition(x, y)`
- `SetFaceColor(red, green, blue, alpha)`

## 入力ヘルパー

`alloy3d/keyboard.h` と `alloy3d/game_pad.h` は現在公開ヘッダに含まれています。

- `alloy3d::keyboard::Fetch(callback)` は接続中のキーボードのキー変化を受け取るコールバックを設定します。
  `Fetch({})` で解除できます。
- `alloy3d::gamepad::InitGamePad(...)` は接続済みのゲームパッドと新しい接続を監視します。
  再度呼び出すとコールバックを置き換えます。
- `alloy3d::gamepad::GetPadState(index, state)` は毎フレームのポーリングに使います。
  該当するパッドがない場合は `false` を返し、ボタン・軸・モーションを初期状態に戻します。
  同じ `state` を使い続けると、直前に押していたボタンの `Release()` が1回だけ成立します。

これらは便利なヘルパーですが、今後ライブラリ本体の公開APIとして固定するか、
サンプル支援APIとして分離するかは検討対象です。

## 内部Objective-C++ API

`Draw2D`、`Draw3D`、`Texture` などのObjective-C++ヘッダは `functions/internal`
配下の内部実装です。外部利用者向けの安定APIではありません。

## 広域シーン向けの追加API

- `CreateModelLoader()`：コールバックの寿命から独立したバックグラウンドロード用関数。
- [`LoadModelWithOcclusion` と `CreateOcclusionModelLoader`](visibility-ja.md#壁面の選択) は制作時の壁面を優先し、使えない場合は自動抽出します。
- [`OcclusionCulling3D`](visibility-ja.md#cpu版hi-zで壁の奥を省く) と `ModelVisibility3D::occluded` を使うと、影・平面反射の設定を保ったまま本描画だけを省けます。
- `GetModelResourceStats(models)`：共有分を重複排除したモデル集合のMetal資源量。
- `SetShadowCulling3D(true)`：ライト視錐台で影の対象を絞る任意の機能。初期値OFF。
- `StreamingCache<T>`：要求数とフレームごとの反映件数を制限する任意の非同期キャッシュ。

寿命・計測対象・サンプルの説明は[5km四方のサンプル](open-world-ja.md)を参照してください。
