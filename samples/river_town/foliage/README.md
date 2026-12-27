# 三日月橋の街区で小枝の共有とLODを試す

**[小枝5本の共有と樹冠内部の間引き](forks-ja.md)を使うGRV2では、[LOD分離版](split-ja.md)が既定。** `build.sh` にGRV2のデータを渡すと、通常の枝と近景のLOD切り替え中の枝を分けて描く `CrescentSplit.app` を作れる。従来版との比較には `--mixed` を指定する。小枝1本を共有するGRV1の描画は従来どおり。

以下は元の植栽版と小枝1本を共有する版の比較と生成手順。Apple M3 Ultraで実行データが54.5%減り、GPU時間のp99も22.1%短くなった。木の下ではGPU時間が20.5%増え、葉の並びや影も変わる。元の植栽版と各比較版は残し、ライブラリの既定動作は変えない。

## 再現手順

Alloy3Dのルートから実行する。macOSのMetal環境、Xcodeのコマンドラインツール、CMake、Ninja、Python 3.10以降とNumPy、Pillow、AlloyModel、libx264付きFFmpegを使う。外部プロジェクトの生成が終わり、植栽版のGLBと散策アプリが揃ってから新しい作業ディレクトリにコピーする。通常のビルドやテストではこの手順は不要。

```sh
src=../alloy3d-river-town
exp=samples/river_town/foliage
mkdir -p build
out=$(mktemp -d "$PWD/build/quarter-foliage.XXXXXXXX")
mkdir "$out/quarter" "$out/natural"
cp "$src"/quarter/{town.mm,views.mm,daylight.h,walk.h,visit.cpp} "$out/quarter/"
cp "$src"/build/quarter-natural/{quarter.glb,daylight.ibl} "$out/natural/"
cmp "$out/natural/quarter.glb" "$src/build/quarter-natural/Crescent.app/Contents/Resources/quarter.glb"
PYTHONPATH="$PWD/../alloymodel" python3 -B "$exp/prepare.py" "$out/natural" "$out/grove"
cmake -S . -B "$out/release" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DALLOY3D_BUILD_TESTS=ON -DALLOY3D_BUILD_MODEL_BENCH=ON \
  -DALLOY3D_BUILD_VIEWER=OFF -DALLOY3D_BUILD_GLB_CHECKER=ON
cmake --build "$out/release" -j 8
bash "$exp/build.sh" "$out/release" "$out/quarter" "$out/native" "$out/grove" "$out/CrescentGrove.app"
"$out/CrescentGrove.app/Contents/MacOS/CrescentGrove" --smoke
python3 -B "$exp/compare.py" "$out" "$out/grove"
python3 -B "$exp/report.py" "$out" "$out/grove" "$out/report"
open "$out/report/index.html"
open -n "$out/CrescentGrove.app"
```

散策はWASD移動、Shiftで走る、IJKLか矢印で視線変更、Oで俯瞰、Mで金属表現の切り替え、Rでリセット、Hでヘルプ。元の散策アプリのソースにビルド先でだけ植栽を追加する。アプリ不要なら `build.sh` の末尾2引数とアプリ起動を省ける。動画生成時に約1.1 GBの一時領域を使う。再測定は別ディレクトリで行う。

## この街区に限定した処理

- 入力は広葉樹28本、葉304,197枚の `quarter-natural`。測定したGLBは122,237,256バイト、SHA-256は `99cfa7db718d3b2c74510242d7b6cfad6f69af7705b679a7aaa9f4954d69ac0e`。制作時にマテリアル別にまとめた小枝と葉の順序、末端の葉の位置から枝ごとの形状を復元する。別の街のGLBを一般的に変換するツールではない。
- `prepare.py` は4メッシュ分の頂点・インデックス約71.90 MBを外す。幹、建物、草花、水面、既存の針葉樹、光源、金属表現を維持する。近景では枝の長さ、広がり、葉の数、傾きで分類した32種類の実物を `DrawModelInstances3D` で計7,560か所に配置する。元の木ごとのX/Z範囲をはみ出す枝だけ縮める。葉の色の違いはインスタンスの色で近似する。
- 枝葉を2方向に投影し、アルファマスクを使う2枚の板を交差させる。中景は1本270組、遠景は135組。さらに遠くでは樹冠を8方向から投影し、視線に近い向きを1枚選ぶ。真上からの視点では交差面までに留める。画面高に対する樹冠直径の目安を木の中心までの距離と画角から求め、0.64、0.28、0.102の前後11%でディザを使って切り替える。
- 影は画面外も含め全28本で中景用の枝を使い、ワールド空間の影を再利用する。近くでは葉と影が厳密に一致せず、切り替えに粒状感がある。遠方の板では見る方向が変わると絵柄が切り替わる。見た目の変化を含む組み合わせの比較であり、各技術単独の寄与は測っていない。
- 試作版は街本体49.38 MB、各段階のGLB、配置、外部PNGと環境光で合計55.91 MB。`quarter.glb` 単体には取り出した枝が入らない。ランタイムは全LODを読み込む。GLB直読みのAPIや標準のビルドに新しい依存は加えていない。

## 測定結果

2026-12-27、Apple M3 Ultra、Release、Metal検証レイヤー無効、2,560 × 1,600、2× MSAA、最大3フレーム並行。両方とも金属表現、環境光、52灯、水面反射、影4,096角、SSAO、ブルームを有効化。待ちなしと120 Hz相当を別々に実行し、それぞれ植栽版をA、試作版をBとしてABBA、BAABの順で測定した。各走行で60フレームのウォームアップ後に8区間を各240フレーム記録。集計は各版・各条件7,680フレーム。区間間のカメラ切り替えを含めた。読み戻しと撮影は別走行。

| 計測対象 | 植栽版 | 枝共有＋LOD |
|---|---:|---:|
| 実行データ合計、環境光込み | 122.82 MB | 55.91 MB |
| 共有分を一度だけ数えたモデル資源 | 180.11 MB | 115.56 MB |
| プロセスの最大RSS、8回平均 | 729.7 MB | 352.9 MB |
| 衝突判定の準備、8回平均 | 26.4 ms | 18.9 ms |
| モデル読み込み、8回平均 | 188.3 ms | 156.8 ms |
| 待ちなしのCPU時間、平均 | 0.367 ms | 0.487 ms |
| 待ちなしのGPU時間、平均 | 3.774 ms | 3.695 ms |
| 同 p50 / p95 / p99 | 3.458 / 5.845 / 6.696 ms | 3.574 / 4.983 / 5.217 ms |
| 待ちなしのGPU完了間隔、平均 | 1.685 ms | 1.516 ms |
| 同 p50 / p95 / p99 | 1.606 / 2.713 / 3.005 ms | 1.463 / 2.027 / 2.192 ms |
| 120 Hz開始予定からGPU完了まで、p99 | 7.079 ms | 6.970 ms |
| 同 8.33 ms超 / 最長連続 / 16.67 ms超 | 19 / 3 / 0 回 | 10 / 4 / 2 回 |

MBは100万バイト。実行ファイルと共通シェーダーを除く。モデル資源はバッファとテクスチャの合計。RSSは読み込み中の一時領域を含む。衝突判定で先にGLBを開くためモデル読み込みにはファイルキャッシュが効く。CPU時間はフレーム準備からMetalへの送信まで。カメラは固定経路を再生し、入力や歩行判定の時間は含まない。

遠方と俯瞰の平均GPU時間はそれぞれ17.8%と11.6%減った。木に寄る区間は15.3%、真下は20.5%増えた。1フレームあたりのモデル描画回数は平均438から481に増えた。次の比較では近景の枝を束ねる単位と、切り替え中に両段階を描く範囲を分けて調べたい。

120 Hz相当の試行はオフスクリーンで、実表示fpsは未測定。試作版の16.67 ms超は同一走行の遠方区間で2フレーム連続し、最大28.24 ms。そのフレームのGPU実行は3.38 msで、遅延の原因は特定できていない。両版とも120 Hzの予算を常に満たすとは言えない。

## 正しさと見た目

- 14視点を1,600 × 1,000で比較。俯瞰で樹冠の密度、近景で空の隙間や葉の向きが変わる。宿の屋内は両版で画素一致。各版とも木の下への再訪で画素一致。動画は確認用の別経路で対岸から接近する。右側中央の木は約1.2〜2.1秒で中景から近景へ切り替わる。
- 両版とも街区の10経路を同じ歩数で往復し、試作アプリでGPUフレーム完了を確認した。変換した枝と中景・遠景の板の頂点を建物8棟の平面範囲と照合し、範囲内の頂点は0。遠方のカメラ向きの板や三角形同士の交差はこの検査の対象外。
- 分離後の街本体はGLB Checkerの不透明面の重複・近接候補0件。マスク付き7部品が対象外のため厳格検査は終了コード4。分離した枝葉を含む描画は別途Metalで確認した。既存のCTestは64件すべて成功し、外部街区の比較はこの件数に含めていない。
