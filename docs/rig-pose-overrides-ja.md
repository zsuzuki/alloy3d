# アニメーション後のボーン姿勢補正

`Model::ApplyRigPoseOverrides(std::span<const RigPoseOverride>)` は、現在の
アニメーション（ブレンド後も含む）へ、モデル単位で姿勢補正を適用します。
指定する行列は `RigTransform()` と同じモデル座標系です。描画時の配置や
inverse bind matrix は含みません。

```cpp
model->SetAnimationBlend(idle, idleTime, walk, walkTime, walkWeight);
simd_float4x4 pose;
model->RigTransform(sleeveIndex, pose);
// アプリ側の二次動作、IKなどでposeを補正する。
alloy3d::RigPoseOverride correction{size_t(sleeveIndex), pose};
model->ApplyRigPoseOverrides({&correction, 1});
```

- バッチ全体で前回の補正を置き換えます。空バッチは補正前の姿勢に戻します。
- 次のアニメーション時刻・ブレンド評価でも補正は解除されます。呼び出しは
  アニメーション評価後、描画登録前に行います。
- 指定しなかった子ノードは、元のローカル変換を保って親の補正に追従します。
  親と子を両方指定した場合、子の指定値を優先します。配列順序は問いません。
- 範囲外インデックス、重複ノード、NaN/Inf、非アフィン行列はバッチ全体を
  拒否し、現在の姿勢を変更せず `false` を返します。
- スキニング、現在のbounds、影は補正済みの姿勢を使います。補正はインスタンス間で
  共有されず、元アセットやクリップを書き換えません。描画用の資源共有は継続します。
- 配列は呼び出し中だけ参照し、保持しません。ウォームアップ後の処理で
  新たな頂点バッファやC++の作業配列を確保しません。
- 独自Model実装の既定動作は `false` です。公開仮想API追加のため利用側を再ビルドします。

これは物理ソルバーではありません。衝突形状、時間積分、リセット、LOD等は
アプリ側が所有します。
