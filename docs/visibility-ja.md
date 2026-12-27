# 可視判定

`SetFrustumCulling3D(true)` はモデルのカラー描画を視錐台で間引きます。初期値はfalseです。
`Frustum3D(camera).intersects(bounds, modelToWorld)` はアプリケーションでも使える判定です。
Metalの深度範囲0〜1、透視／平行投影、負スケール、境界への接触に対応します。

モデルの現在姿勢に対する保守的な境界を再利用します。スキニング後の頂点全走査はしません。
不明な境界は残し、影パスの配置は減らしません。画面外の木が落とす影も保持します。
インスタンスはカラー描画用に可視の配置だけを詰め、元の順番を保ちます。
3フレーム分の既存インスタンスバッファを使用し、`ReleaseUnusedMemory()` で縮小できます。

forestは有効にしています。`visibility_regression` は境界・回転カメラ・各アルファモード・
アニメーション・負スケール・個別／一括描画で、OFFとの画素一致と影の描画回数を確認します。

## CPU版Hi-Zで壁の奥を省く

[OcclusionCulling3D](../include/alloy3d/occlusion.h) は、今のカメラから見て外接ボックス全体が不透明な面の奥にあるときだけ `hidden` を返します。使う場面と遮蔽物はアプリ側で選べます。既存の `LoadModel` や `SetFrustumCulling3D(true)` だけでは有効になりません。

### 最小例

読み込み済みの店を原点に固定し、周囲の小物を個別に描く例です。小物は平行移動のみで、`worldBounds` には移動後の形状をすべて含めます。視錐台に入った小物を `candidates` に渡し、画面外から影を落とす物は別途提出します。店と小物のロード成功を確認してから `draw` を呼びます。

```cpp
#include <alloy3d/application.h>

struct Street
{
  struct Item
  {
    alloy3d::ApplicationContext::ModelPtr model;
    simd_float3 position;
    alloy3d::Bounds3D worldBounds;
  };

  alloy3d::ApplicationContext::ModelPtr shop;
  alloy3d::OcclusionWalls3D walls;
  alloy3d::OcclusionCulling3D depth;

  void load(alloy3d::ApplicationContext &ctx)
  {
    shop = ctx.LoadModelWithOcclusion("shop.glb", walls);
  }

  void draw(alloy3d::ApplicationContext &ctx, const alloy3d::CameraData &camera,
            std::span<const Item> candidates)
  {
    bool ready = false;
    if (depth.begin(camera, candidates.size()))
    {
      depth.add(walls);
      ready = depth.finish();
    }

    ctx.SetModelVisibility3D({});
    ctx.DrawModel3D(shop, {}, {}, {1, 1, 1});
    for (const auto &item : candidates)
    {
      bool hidden = ready && depth.hidden(item.worldBounds);
      ctx.SetModelVisibility3D({.occluded = hidden});
      ctx.DrawModel3D(item.model, item.position, {}, {1, 1, 1});
    }
    ctx.SetModelVisibility3D({});
  }
};
```

`SetModelVisibility3D` は後続の描画要求にも効きます。既存の設定があればそのコピーの `occluded` だけを変え、最後に元の設定を戻します。遮蔽時も描画要求を出すと、光源から見た影や平面反射は従来の条件で描けます。`visible = false` は反射にも影響します。インスタンスの一括描画では要求全体に同じ設定が適用されます。

### 壁面の選択

`LoadModelWithOcclusion` は読み込み時にモデルごとに一度だけ壁面を用意します。`walls.source` で選ばれた経路を確認できます。

| `OcclusionWalls3D::Source` | 条件と処理 |
| --- | --- |
| `Authored` | AlloyModelで制作した `shop.walls` と `inputs.json` がそろい、GLBと壁面それぞれのSHA-256が記録と一致したら、その壁面だけを使います。 |
| `Extracted` | ファイルなし、ハッシュ不一致、範囲外や不正な矩形が1つでもある場合は、モデルの不透明な固定メッシュから面を拾います。単体のA3Mもこの経路です。 |
| `None` | アニメーション付き、抽出できる面なし、ロード失敗など。遮蔽物には使いません。描画の可否は従来どおり `IsLoaded()` で確認します。 |

- 既定では解決後のGLBと同じフォルダを探します。壁面だけ別に置く場合は `ctx.LoadModelWithOcclusion("shop.glb", walls, directory)` の第3引数にそのフォルダのパスを渡します。AlloyModelの出力はGLBの拡張子を除いた名前で照合します。複数のGLBを同じフォルダに置く場合、`inputs.json` にモデルごとの `sha256` と `sidecar_sha256` をまとめます。
- バックグラウンドでは `auto load = ctx.CreateOcclusionModelLoader(directory);` を取得し、ワーカーで `auto model = load(path, walls);` と呼べます。カスタムの描画環境では関数が空の場合があります。出力先は要求ごとに分け、完了したモデルと壁面を一緒に描画スレッドへ渡します。
- 制作データには不透明な壁の内側に収まる矩形だけを使います。扉・窓・開口を塞がないことは制作時に確認してください。ハッシュは組み合わせの確認用で、実行時に壁の穴まで再検査する仕組みはありません。自動抽出は16ビット・32ビットのインデックスに対応します。読み込み後の共有バッファから対角線を共有する連続した2三角形を探します。先頭の三角形が1m²未満の組、マスク、半透明、スキン、モーフ、反転した面などは除外します。
- `walls` はモデル座標のデータです。同じGLBの複数配置で共有し、`depth.add(walls, placement)` には描画と同じ `ModelInstance` を渡します。遮蔽物自身は必ず描きます。フェード中・部分表示・非正スケールの配置は無視します。風やシェーダーで変形・切り抜きする物、開閉する扉、表示していないLODは登録しません。

### 効果の薄い視点で判定を省く

毎フレーム、視点ごとに `begin(camera, count)` を呼びます。`count` は視錐台で絞った後、遮蔽物を除いて実際に `hidden` を試す候補数です。次の条件では `begin` が `false` を返し、前の視点の結果を無効にします。深度マップのクリア、壁の投影、候補ごとの判定を省けます。

- 通常は8件未満。ワールドの+Y方向に仰角60度以上で見上げた場合は48件未満。
- 候補0件、平行投影など透視投影以外、判定に必要な奥行きがない場合。

しきい値は `depth.begin(camera, count, {.minCandidates = 4, .minCandidatesLookingUp = 24})` のように調整できます。`begin(camera)` は候補数と角度による省略を無効にします。アプリ側で判定を休むときは候補数に0を渡せます。カメラの履歴には依存しません。壁が1マスも覆わなければ `finish()` が `false` を返します。省略時、`finish()` 前、境界が不明な場合は `hidden` も `false` です。

深度マップは160×100と40×25の2段で、1視点あたり約67KiBです。GPUの読み戻しはありません。透視投影の通常深度と逆深度に対応します。[ビル街の測定](../samples/river_town/towers-ja.md#見上げで判定を省く)では、同じカメラ経路で候補数と完了間隔を比べています。
