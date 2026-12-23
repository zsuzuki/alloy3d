# GCDで人物の姿勢を更新する

`alloy3d::JobSystem` はCPU上の独立した処理を最大4つに分けます。呼び出しは同期式です。
ゲームループに1つ持たせ、姿勢更新が返った後に姿勢補正、当たり判定、描画登録を行います。
既存の `SetAnimationTime` は逐次実行のままです。新しいAPIを使う場合はライブラリとアプリを一緒に再ビルドしてください。

## 人物ごとに別のモデルを使う場合

```cpp
#include <alloy3d/alloy3d.h>
#include <vector>

struct Crowd {
  alloy3d::JobSystem jobs;
  std::vector<alloy3d::ApplicationContext::ModelPtr> actors;
  std::vector<alloy3d::ModelPoseUpdate> poses;

  bool Start(alloy3d::ApplicationContext& ctx) {
    auto source = ctx.LoadModel("walker.glb");
    if (!source || !source->IsLoaded() || !source->SetAnimation("Walk"))
      return false;
    for (int i = 0; i < 32; ++i) {
      auto instance = ctx.CreateModelInstance(source);
      if (!instance) return false;
      actors.push_back(instance);
    }
    poses.resize(actors.size());
    return true;
  }

  void Update(float seconds) {
    for (std::size_t i = 0; i < actors.size(); ++i)
      poses[i] = {actors[i].get(), seconds + .037f * float(i)};
    auto partitions = alloy3d::UpdateModelPoses(jobs, poses);
    // ここで全員の姿勢を参照できる。0 は空の入力、または不正な入力。
    (void)partitions;
  }
};
```

[CreateModelInstance](model-instances-ja.md) で複製したモデルはアセットを共有し、
姿勢とスキニングの作業領域を個別に持ちます。各人物の選択中のクリップを指定時刻に更新します。
入力に同一インスタンスの重複、null、未ロードのモデル、非有限の時刻がある場合は
全体の更新を見送り、0を返します。1〜11体は逐次実行、12体以上は4分割します。
同じ姿勢を使う `DrawModelInstances3D` の配置数は、独立して更新するモデル数には含めません。

`ModelPoseUpdate` はモデルを所有しません。呼び出し中は全モデルと入力配列の寿命を保ち、
別の呼び出しから同じモデルを参照・変更しないでください。独自の `Model` を渡す場合は、
インスタンス間で `SetAnimationTime` を並行実行できる実装に限ります。

## 1つのGLBに複数の人物がいる場合

```cpp
// crowd は読み込み済みの ModelPtr。あらかじめクリップを選択しておく。
auto partitions = crowd->UpdatePose(jobs, seconds);
```

内蔵のMetal実装は、独立したスキン付きのルートが12個以上あるときに分割を試みます。
ロード時に親子関係と各スキンの参照先を確認し、ノード、クリップのチャンネル、描画パーツの
担当を決めます。各グループ内では親から子の順番を保ちます。モデルをファイルに分割する必要はありません。

全員が共通の親の下にいる、スキンが別ツリーの関節を参照する、対象が少ないなどの場合は
通常の逐次処理を使います。クリップの時刻はGLB全体で1つです。未ロードまたは非有限の時刻では
0を返します。既存の `SetAnimationBlend` と `ApplyRigPoseOverrides` の使い方は変わりません。
次のアニメーション更新で前の姿勢補正が解除される点も共通です。

## 並列数と同期

`jobs.ParallelFor(count, fn)` は `fn(index)` を0以上count未満の各インデックスに対して
呼び出します。順序は未指定です。各区間は連続しており、実行にはGCDの
`dispatch_apply_f` を使います。専用の常駐スレッドは作りません。
戻り値は分割数で、実際に同時実行されるスレッド数はOSが決めます。
空の範囲は0、同じジョブシステムを使用中に重ねて呼んだ場合は呼び出し元で逐次実行し1を返します。

コールバックは同時に実行される可能性があります。別区間の処理完了を待つコードや
描画命令の作成は入れないでください。C++例外が発生するとその区間を中止し、
残る区間の終了後に呼び出し元で再送出します。完了済みの更新は取り消しません。

## テスト

`ALLOY3D_BUILD_TESTS=ON` でビルドします。`jobs_regression` は分割、再入、例外、並行した
呼び出しを検査します。`pose_jobs_regression` は実際のアプリケーションAPIとMetalモデルを使い、
個別のインスタンス、13体をまとめたGLB、ツリー間でスキンを共有したGLBについて、
従来の行列・境界と照合します。
