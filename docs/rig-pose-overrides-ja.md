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

## 前腕の回転に連動する肘の補助ボーン

上腕ノードの `extras.alloy3dElbowV1` に下記の対応を持つ glTF / GLB では、
`ApplyRigPoseOverrides` で前腕を指定すると、スキニングの前に肘の補助ボーン3本を
自動で更新します。左右の上腕それぞれに設定します。ファイル名や左右の命名規則には依存しません。

```json
{
  "name": "RightArm",
  "extras": {
    "alloy3dElbowV1": {
      "foreArm": "RightForeArm",
      "elbow": "RightElbow",
      "armFold": "RightArmFold",
      "foreFold": "RightForeFold",
      "offset": 0.0048,
      "deepFlex": 1.0
    }
  }
}
```

4本はすべてこの上腕の直下にある別々の TRS ノードで、各名前を兄弟の中で一意に解決できる必要があります。
補助ボーン3本には子を持たせません。参照の欠落や重複がある場合はその腕の設定を無視します。
`offset` は上腕のローカル座標での基本の変位量です（単位が m の場合、0.0048 は 4.8 mm）。
補助ボーンにはあらかじめスキンウェイトを割り当てておきます。

省略可能な `deepFlex` は、深く曲げた肘の内側で折り目を浅くする補正の強さです。
0〜1 の数値を指定します。省略時・範囲外・不正な型は 0 と同じで、従来の形を維持します。
100° までは補正せず、100〜120° で滑らかに強めます。1 のとき 120° で折り目の
2 本をそれぞれ +Z 方向へ `offset` の 6.25 倍だけ追加で移動し、長さと厚みを抑えつつ横幅を少し増やします。
前腕や肘の支点は変更しません。

V1 は前腕のローカル Y を長軸、折り目のボーンの +Z を押し出す向きとするリグ向けです。
バインド姿勢からの回転を曲げとひねりに分け、`elbow` には曲げの半分とひねりの一部を、
`armFold` と `foreFold` には曲げに応じた移動とスケールを適用します。
`foreFold` は曲げにも追従します。曲げ角 0〜120° を想定しています。

```cpp
// 初期化時にインデックスを取得し、毎フレームのアニメーション評価後に実行する例
model->SetAnimationTime(seconds);
simd_float4x4 fore;
if (foreIndex >= 0 && model->RigTransform(foreIndex, fore))
{
  // 現在の前腕姿勢にローカル X 回りの角度（ラジアン）を加える。
  auto delta = simd_matrix4x4(simd_quaternion(extraRadians, simd_make_float3(1, 0, 0)));
  alloy3d::RigPoseOverride change{size_t(foreIndex), simd_mul(fore, delta)};
  model->ApplyRigPoseOverrides({&change, 1});
}
```

- 前腕を指定していない場合、通常再生やブレンドで得た補助ボーンの姿勢を維持します。
  前腕を指定した場合はバインド姿勢から計算し直すので、ベイク済みの補正は重複しません。
- 上腕、前腕、ほかの IK 結果は同じバッチで渡します。計算には補正後の上腕を使います。
  補助ボーンも明示的に指定した場合、そのボーンには指定行列が優先されます。
- 上腕が逆行列を持たない場合や前腕のローカル変換が特異・反転・強いせん断を含む場合、
  曲げとひねりを分離できない 180° 付近では、自動補正をスキップします。
- この設定は Alloy3D 独自のメタデータです。Blender のドライバーや任意の式は実行しません。
