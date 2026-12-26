# 1km四方の街で入退場と再訪を検証する

[大規模描画のゴール](../../docs/large-scene-plan-ja.md#第5段階のゴール)の統合試験。`--district 8` で川、地面、橋、小物、樹木を含む実景1街区を8×8に複製する。1街区68配置、全体4,352配置、うち建物384棟。建物だけを密に並べて急接近する従来の [`--grid 8`](README.md#複数街区の合成負荷) もそのまま使える。

## 実行する

本体ルートから実行する。制作側 `7e17c39` の出力にある `assets/town.json`、4種類の `building-lod*` と [`building-distant`](README.md#超遠景専用の静的外観) が必要。これらの相対位置を維持する。[照合と追加試験の手順](../../docs/development-handoff-ja.md#制作データがある場合の追加試験)も参照。

```sh
b=build/district-release
t="$PWD/../alloy3d-river-town/build"
cmake -S . -B "$b" -DCMAKE_BUILD_TYPE=Release -DALLOY3D_BUILD_TESTS=ON \
  -DALLOY3D_BUILD_MODEL_BENCH=ON -DALLOY3D_TOWN_BUILD_DIR="$t"
cmake --build "$b" -j 8 --target alloy3d_town_bench alloy3d_town_building
ctest --test-dir "$b" -R '^(town_building|town_district)$' --output-on-failure
out=$(mktemp -d build/district.XXXXXX)
district() {
  MTL_DEBUG_LAYER=0 "$b/alloy3d_town_bench" "$b/shaders/shaders.metallib" \
    "$t/assets/town.json" --district 8 "$@"
}
district --verify --world-shadows > "$out/reference.csv"
district --verify > "$out/cached.csv"
district --stream --verify > "$out/observed.csv"
awk -F, 'NR==1 {for(i=1;i<=NF;i++) col[$i]=i; next}
          {print $col["sample"], $col["building_levels"]}' "$out/observed.csv" > "$out/levels.txt"
district --verify --world-shadows --lod-reference "$out/levels.txt" > "$out/replay.csv"
district --hz 3 > "$out/preload.csv"
district --stream --hz 3 > "$out/stream.csv"
```

## 同じ経路で確認すること

- `--district 2|4|8` の数字は一辺の街区数。原点の街区0と北125mの街区1を、0 → 1 → 0 → 1の順に訪れる。[撮影経路](district.h)では各街区で[従来の6棟の正面を通る経路](building_visit.h)を使い、街区間は俯瞰を経由する。人の移動速度を使うのは街路と店内。自由歩行の衝突判定や全階の検査は含まない。
- `visit_cell` と `visit_shop` が操作先。`shop_doors` と `shop_lamps` は街区0、1の順に各6棟を `Shops` 順で並べる。`building_levels` は全街区の建物を元の配置順に並べる。扉の開度、動作方向、灯火を配置ごとに保持し、閉扉・消灯の静的外観に戻せるかを[設備の状態](equipment_state.h)で判定する。開き始める前や閉じかけの扉も個別に残す。
- `approach` は操作前の戸口、`entrance` は進入判定、`inside` は店内、`exit` は退出、`bank` は対岸、`overview` は離脱後の俯瞰。1回目はパン屋と川側倉庫を半開に、残りを全開にして点灯。再訪して全て閉め、消灯する。俯瞰での点灯数は順に6、12、6、0。
- 2560×1600、2x MSAA、方向光の影は訪問2街区を囲う固定範囲に2048角。最大3フレーム並行。建物のGLBは街区ごとに別キーで読み、テクスチャ、地面、小物のモデルを共用する。`resident_bytes` は建物が参照するバッファとテクスチャを重複なしで数えた値。共用の風景、シャドウマップ、プロセス全体のメモリは別。
- `--verify` は検査用の読み戻しを伴う。`--hz` は経路を補間する周波数。時刻の異なる扉の操作点と各区間の端を残す。速度の測定には読み戻しを使わない。実表示fpsは測っていない。

## 先読みの基準

Apple M3 Ultra、Release。全段階を先読みし、投影サイズと実距離でLODを選択。6棟がすべて静的外観のときだけ街区単位に集約する。従来の外観とは模様や窓に差があるため、同じモデルを使う経路同士で比較する。

8×8で12棟に24回入退場した。影を再利用する場合と毎回描き直す場合で329地点の画素検査値・通常命令数が一致し、更新時の影命令数も一致。初回と最後の俯瞰は同一画像。建物の参照資源は509,630,336 B。従来の6棟訪問157地点と建物だけの64街区21地点も、変更前の `1203c4d` と画素検査値、命令数、参照資源が一致した。

## 非同期で出入りする

`--district 8 --stream` で、接近先の優先、1フレームに1〜4部材の取り込み、通常遠景の予測、街区集約後の個別モデル解放をまとめて有効にする。距離制限と静的な街区モデルは先読み・非同期で共通。既存の `--grid` や通常のGLB読み込みの既定値は変えない。

1. 出発時は街区の静的外観だけを保持する。操作対象の扉が初めてロードされたときにクリップと長さを検査する。読み込み済みの設備を同じ資産の別配置に使う場合も、姿勢とスイッチは個別に持つ。
2. 戸口で設備がまだなければ、外で描画を続ける。超遠景からいきなり詳細を要求した場合も、LOD 1の必要部材がそろったら扉を操作できる。入場には全開の扉とLOD 0を必要とする。退場まで必要な部材は手放さない。
3. 俯瞰では、開いたままの建物には通常遠景と設備を残す。消灯して閉じた後は個別モデルを解放する。俯瞰の確認地点では読み替えと、最後に提出したフレームの完了後の解放を待つ。毎フレーム安定させる `--settle` は画像検査専用。

外部CTestの `town_district` は、非同期の実表示LODを、全段階を持つ先読み版と影の毎回更新で再生する。ワーカーの速度で変わる待ち枚数を固定しない。8×8の最初の確認走行では表示と要求が異なる144枚を含む370枚が一致。最終俯瞰で保留0件、参照資源47,185,920 B、頂点・インデックスバッファ128個に戻った。

2×2の試験では一時コピーから薬草店1種類のファイルを1つずつ外す。内装欠落時は扉を操作でき、進入だけを禁止する。設備欠落時は扉の操作から止める。どちらも2街区×2周の4回だけが対象で、他の20回は入退場できる。通常遠景の欠落時は、開いている店の従来の外観と設備を残し、他の街区への移動も含め24回すべてを完了する。
