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
district --hz 3 > "$out/preload.csv"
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
