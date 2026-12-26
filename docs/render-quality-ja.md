# 描画品質の設定

## 表示フレームレート

```cpp
alloy3d::RenderOptions GetRenderOptions() const override
{
    alloy3d::RenderOptions options;
    options.sampleCount = 2;
    options.preferredFPS = 120;
    return options;
}
```

同梱のMetalホストは起動時に `MTKView.preferredFramesPerSecond` を設定する。
初期値0では設定せず、従来のビューの既定値（通常60）を維持する。
既存の集成体初期化も使用できる。ライブラリとアプリは一緒に再ビルドする。

比較用の環境変数 `ALLOY3D_PREFERRED_FPS=60`、`120`、`144` などを指定すると
同じアプリで希望値を上書きできる。0はビュー既定、不正な値は無視する。
実際の更新頻度は画面とOSが決める。60Hzの画面で120fpsの表示を保証する設定ではない。
移動やアニメーションにはフレーム数ではなく経過秒数を使う。

### 実際の表示間隔を確認する

`ALLOY3D_FRAME_PROFILE` に保存先を指定して起動すると、終了時にCSVを書き出す。
未指定時は表示通知の登録や画面の更新頻度の取得を行わない。

```sh
ALLOY3D_PREFERRED_FPS=120 ALLOY3D_FRAME_PROFILE="$PWD/build/tour-120.csv" \
ALLOY3D_WORLD_TOUR=1 ALLOY3D_WORLD_FRAMES=600 \
build/alloy3d_open_world.app/Contents/MacOS/alloy3d_open_world
```

| 列 | 意味 |
| --- | --- |
| `preferred_fps` | ビューに設定した希望値。実測値ではない |
| `screen_max_fps` | ウィンドウがある画面の公称上限。未取得は0。移動時は画面ごとに確認する |
| `window_visible` | コールバック開始時にAppKitがウィンドウの一部でも見えていると判断したら1、非表示なら0、取得できない場合は空欄。実表示の判定には使わない |
| `interval_ms` | 描画コールバックの開始間隔。最初は0 |
| `gpu_ms` | コマンドバッファのGPU実行時間。表示待ちとは別 |
| `presented_ms` | Metalの `presentedTime` に基づく表示時刻（ホストの時計、ミリ秒）。0は表示されなかった通知、空欄は通知未取得または画面外描画 |
| `present_interval_ms` | 表示時刻の差。表示されなかったフレームをまたぐ場合はその分も含む。最初や通知欠落の直後は空欄 |

表示通知とGPU完了通知は順序を問わずフレーム番号で結合する。終了時に最後の数件が欠ける場合がある。表示通知を待つために描画を止めることはない。

### CSVを集計する

```sh
python3 tools/frame_report.py build/tour-60.csv build/tour-120.csv
python3 tools/frame_report.py --skip 120 --json build/tour-120.csv
```

標準では先頭60フレームを除外する。`presented` は表示時刻を確認できた件数と描画完了件数、`range` は表示時刻が正の最初と最後のフレーム番号。
`observed_interval_fps`（JSONでは `present_fps`）は有効な表示間隔の平均の逆数で、通知がない場合は推定しない。
区間の前後で表示が途切れても平均に含まれない。例えば1,740件中88件しか表示記録がない場合は、約60と出ても全区間の表示fpsとはいえない。
`skipped` は時刻0の通知数、`unknown` は描画完了後に通知を記録できなかった件数。
`interval_ms` は描画先が取得できなかった回も含め、その他の処理時間は描画とGPU完了を確認できた回だけを集計する。
p95・p99は昇順で件数×割合を切り上げた順位。各列の予算超過回数は1000/120、1000/60ミリ秒との厳密な比較なので、
16.667msのわずかなずれも数える。コマ落ちの回数ではない。表示の大きな遅れを探す目安として、
120Hzでは12.5ms超、60Hzでは25ms超の表示間隔も別に出す。旧CSVでは表示実績がないためコールバック間隔を代用しない。

## MSAA

起動時の `ApplicationLoop::GetRenderOptions()` でサンプル数を指定します。

```cpp
alloy3d::RenderOptions GetRenderOptions() const override { return {4}; }
```

初期値は1（MSAAなし）です。1・2・4・8を受け付け、端末が対応しない場合は
指定値以下で対応する最大値へ下げます。それ以外の指定は例外になります。
起動後の変更は行わず、3D・2Dのパイプラインと描画先を同じサンプル数で作成します。
モデル、基本図形、文字、カスタムモデルシェーダーが対象で、影用マップは単一サンプルのままです。
利用側もライブラリと一緒に再ビルドしてください。

MSAAは幾何の輪郭を滑らかにします。MASK画像内部の切り抜きや、材質の模様・反射のちらつきは
別の問題で、Alpha-to-Coverageやテクスチャフィルタとは区別します。
サンプル数を増やすと描画先メモリとGPU処理が増えるため、端末と解像度ごとに確認してください。

forestは4サンプルを要求します。比較用プローブは従来どおり1サンプルが既定で、
`ALLOY3D_FOREST_SAMPLES=4` を指定すると4サンプルで描画します。
`msaa_regression` は解決後の輪郭の中間色と、通常・カスタム・インスタンス・透明・影の一致を検証します。

## 異方性フィルタ

`ctx.SetModelTextureSampling3D({8})` で斜めから見る地面や水面の細部を保ちます。
`maxAnisotropy` は1〜16の整数です。初期値1で従来相当、範囲外は例外になり直前の設定を保ちます。
通常・カスタム・インスタンス描画とMASKの影へ適用し、各描画の登録時に設定を保存します。
シーン状態として次の指定まで持続します。2D画像や文字には影響しません。
既存のUV変換・repeat・linear/mip-linear補間はそのままです。ライブラリとmetallibを同時に更新してください。

サンプラーは最大16個の有限キャッシュで、使う倍率だけ作成しコンテキスト終了時に解放します。
追加の描画パスや画像は不要ですが、テクスチャの読み取り負荷は増えます。
forestは8倍を使用します。プローブで `ALLOY3D_FOREST_ANISOTROPY=1` を指定すると無効時を比較できます。

## MASKのAlpha-to-Coverage

`SetModelTextureSampling3D({8, true})` は異方性8とMASKのAlpha-to-Coverageを有効にします。
MSAAが2サンプル以上のとき、cutoff付近のアルファを画面微分でなだらかにし、サンプルの被覆率に変換します。
被覆したサンプルの出力アルファは1に戻します。不透明モデルやBLEND、配置アルファによるフェードには影響しません。
1サンプルでは従来のcutoff判定です。初期値はfalseで、forestは4x MSAAとともに有効です。
影マップは従来の二値判定を使います。ミップごとのアルファ被覆率補正は行いません。
`alpha_coverage_regression` は半被覆の数値、単体／一括、カスタム、1/4サンプル、各アルファモードを検証します。

通常のMASKとMSAA被覆はMetal function constantで特殊化した別の関数を使います。
切り抜いた部分が後続の不透明モデルの深度を遮らないことも検証します。

### 不透明モデルの描画

標準シェーダーでは、画素を捨てる必要のない描画に限り、Metalの関数定数で `discard_fragment()` を含まない経路に切り替えます。これにより他の面に隠れた画素の処理をGPUが省けるようにします。追加の深度描画は行いません。

対象はOPAQUEで配置のフェードがなく、ディザの被覆が全域で、両面描画か裏面をハードウェアで除外できる場合です。両面の法線反転は維持します。平面反射用の描画、MASK、半透明、部分被覆、画素ごとの表裏判定が必要な描画、カスタムシェーダーには従来の経路を使います。
