# Alloy3D 開発の引き継ぎ

**まず[第5段階のゴールと達成状況](large-scene-plan-ja.md#第5段階のゴール)を確認する。** 目標は、広い景色から街に近づき、店に入り、別の街区を経て戻ったときに、表示も操作した状態も途切れないこと。今は[1km四方の統合試験](../samples/river_town/district-ja.md)で、画質・入退場・資源の解放・フレーム時間をまとめて判定できる。開発方針は [AGENTS.md](../AGENTS.md) を参照。

**120fpsの判定**　CPU版Hi-Zと頂点共有を併用した[従来の順逆比較](../samples/river_town/gpu-wait-ja.md#全経路の3条件を順逆で比較)では合格したが、[外観とテクスチャの4条件を比べた8走](../samples/river_town/district-variants-ja.md#通常経路の120hz走行)では基準を含めて未達。外観256種類・画像320枚では全体p99が5.149 / 5.295ms、8.33ms以内が99.886 / 99.888%。連続超過と16.67ms超過が残った。計192回の入退場で待ちはなく、超過とLODの遅れを含む1,711視点の画像も一致した。オフスクリーンの結果で、実表示の120fpsは未確認。既定の描画は変えていない。

**読み込みとメモリ**　[初期化の重複を減らし](../samples/river_town/district-variants-ja.md#初期化の重複を減らす)、最多条件で187→108msに短縮した。前段の120Hz走行はこの修正前の結果。[全64街区を通る1走](../samples/river_town/district-variants-ja.md#全域を移動したときの読み込みとメモリ)では外観256種類すべてを読み込み、建物の最大参照量86.55MB、プロセスの最大RSSは550.96MB。別の診断で同じ順に読み込むと、建物の解放後も画像316枚を共有キャッシュが保持し、残り4枚は地形や小物と共用していた。

**容量の選び方**　[画像キャッシュの実測表と再現手順](../samples/river_town/district-cache-ja.md)を参照。今回の画像で16街区程度を繰り返すなら、まずサンプルで `--texture-cache-mib 128` を試す。全64街区を繰り返すなら既定の512MiBを維持する。描画中の最大RSSと、固定順で読み直す時間は `district_cache.py` で分けて測れる。

**再開時**　[HLODとHi-Zの関係](large-scene-plan-ja.md#hlodとhi-zの位置づけ)と[検証の区切り](large-scene-plan-ja.md#検証の区切り)を参照。並行作業中でも、制作側の確定版をコピーし、比較用の入力を[別の出力先に用意](../samples/river_town/district-variants-ja.md#入力を用意する)できる。通常経路は `python3 -B samples/river_town/district.py "$b" "$t" "$out/combined" --pace --occlusion --share-positions --variants "$out/packs/both"` で約13分。街全体の読み込みと解放を見る場合は[全64街区を通過](../samples/river_town/district-variants-ja.md#全64街区を通過する)する。合格するまで同じ走行を繰り返さない。

## 最初の10分

1. 本体で `git status -sb`、`git log -5 --oneline` を確認する。統合試験は `1203c4d` から開発し、街区の選別は `6bd8d5c`、起動時間の短縮は `899c449`、切替の分析は `f014ace`、切替画像の照合は `3942d5f`。ローカルの未pushコミットがあるので、別環境では `git merge-base --is-ancestor 3942d5f HEAD` と、その後の[外観の予測読み込み](../samples/river_town/district-ja.md#次の外観だけを準備する)が `district.h` にあるかを確認する。見つからなくてもリセットしない。
2. `git --no-optional-locks -C ../alloy3d-river-town status -sb` で制作側も確認する。超遠景の静的外観の計測時は `7e17c39`。4種類・6棟の通常部材と追加の `building-distant` を使用する。計測にはローカルの `build/` から照合済みの出力をコピーして使った。**本体の担当は制作側を変更しない。** 別環境で不足している場合は制作担当から提供を受けるか、外部データ不要の試験から進める。
3. 経路は [district.h](../samples/river_town/district.h)、読み込みと描画は [bench.mm](../samples/river_town/bench.mm) の `BuildingBlock` と `ReplayBuilding()`。実際のLODでの画像比較は [town_district.py](../tests/town_district.py)、時間・メモリの判定は [district.py](../samples/river_town/district.py) にある。
4. 下記の手順で変更前の基準を確保する。新しい方式は先読みの同じLODで画像が一致すること、全速での処理時間と実時間での準備待ちを分けて比較できることを確認する。原因を切り分けるときは [街の個別ベンチ](../samples/river_town/README.md) と [谷の固定経路](open-world-ja.md#フレーム番号で同じ経路を再生する) に戻る。

## 雑貨店の部材ストリーミングから街区への拡張

### 現在できること、できないこと

`--building-lod` 単独では元の配置順を保って `spindle` だけを置換する。5部材を先読みし、3段階の提出リストを作り、全段階で同一の設備モデルを共有する。`--part-delay N` で部材ごとの準備待ちを再現できる。実際に読み替える場合は代わりに [`--stream`](../samples/river_town/README.md#雑貨店の非同期読み込みと解放phase-52b-step-2) を指定する。

| 段階 | 使用部材（各 `.glb`） | 三角形 / パーツ | 参照するMetal資源 |
| --- | --- | ---: | ---: |
| 0 | `shell`、`visible`、`interior`、`equipment` | 11,405 / 62 | 8,288,022 B |
| 1 | `shell`、`visible`、`equipment` | 10,169 / 55 | 8,156,318 B |
| 2 | `far`、`equipment` | 3,879 / 17 | 7,511,058 B |

5部材の合計は重複を除き8,546,256 B。`level_bytes` はその段階が参照する資源、`resident_bytes` は取り込み済みで参照が残る部材の資源（先読み版は全5部材）であり、プロセス全体や解放後の実メモリではない。設備と画像が共通なので、三角形数に比例してメモリが減るとは限らない。

### 実装状況と残る作業

1. **CPUの常駐管理は検証済み。** 最初に `far` と `equipment` を確保する。以降は全棟で `request` と `BuildingRequests::include` を行い、街区で1回 `updateCache` を呼んでから各棟で `handoff` する。表示中と要求中の部材の和を保持し、そろったフレームで色と影を一緒に切り替える。実際のキャッシュとテスト用の値で失敗・取り消し・遅着を検証し、描画側では `DelayedParts` で遅延を制御している。
2. **GLBの非同期読み込みは実装済み。** [BuildingStream](../samples/river_town/building_stream.h) は街区で共有する1個の [StreamingCache](../include/alloy3d/streaming_cache.h) を持つ。起動後の取り込みは既定で1フレーム最大1件、`--adaptive` で最大4件。必須の遠景と設備がなければ起動失敗、内装の読み込みが失敗しても表示は維持する。
3. **スレッドと寿命。** ワーカーは保持したデバイスとファイルパスを使う。描画側で部材を組み立て、同一のMetalキューで最後にその部材を提出したフレームの完了後に、差し替えた棟の古い提出リストを手放す。非同期版は他の段階のリストを常駐させない。`--verify` の弱参照で頂点・インデックスバッファが往復後に34個に戻ることを確認した。
4. **読み込み前のLOD判定。** 遅延試験で検証した `sizes.json` の `displays.lod0.bounds_m` を使い、部材ごとの記録から求めた上下端と照合し、読み込み時に各部材の境界を検査する。現在の軽量モデル自身の境界で再判定しない。投影高さの試験値は接近時0.30と1.00、離脱時0.85と0.26。中心から水平9m未満は詳細優先。全建物共通の仕様ではない。
5. **Step 3は専用経路で検証済み。** `--visit` は [building_visit.h](../samples/river_town/building_visit.h) を使い、扉の開閉途中と全開で離脱・再訪し、2回入退店する。 状態の識別子は配置IDと設備ID。GLB名、ポインター、クリップ番号ではない。扉は開度と動作方向、灯火は点灯状態を保持し、初期の全閉・消灯は初回のみ。再読み込み時は操作先を解決し直す。入口で必要な床・壁・設備が間に合わなければ進入を待ち、入室中や出口で必要な部材は外さない。描画省略を通行許可にしない。現在の経路は撮影用で、実行時の衝突判定やディスクへのセーブは未実装。

6. **[複数棟のストリーミング](../samples/river_town/README.md#複数棟のストリーミング)を実装。** `--add-lod shop_house_02 ディレクトリ` で `baker` と `lane` をまとめて置換する。部材はアセット単位で共有し、設備の操作とLODは配置単位で分ける。自動試験は雑貨店を複製した合成3棟でも動く。
7. **[3店舗への入退店と再訪](../samples/river_town/README.md#3店舗への入退店と再訪)を検証。** 制作側の `8b947a8` でパン屋が確定。`--add-lod shop_house_02 ディレクトリ --visit` は `baker` → `spindle` → `lane` を2周する。入店は訪問先の必要部材だけで判断し、失敗した店内を飛ばして次の店舗へ進む。対岸では両アセットの遠景・設備だけに戻るまで待つ。実景の60Hz補間4走行は入口待ちなし。初期化の中央値は先読み5.878ms、非同期2.251ms。GPU時間はほぼ同じで、切替時の送信間隔は延びた。
8. **[全6棟の個別LOD比較](../samples/river_town/README.md#全6棟の個別lod比較)を追加。** 4種類の部材を使い、通常往復では雑貨店を操作し、対岸の `--bank` では全棟を遠景に保つ。非同期走行の実際の表示LODを `--lod-reference` で再生し、60Hz補間3,595枚の画素検査値が一致した。[measure.py](../samples/river_town/measure.py) で詳細固定・自動先読み・自動非同期を比較できる。通常往復で初期化は先読み16.545ms、非同期7.865ms。対岸の個別LODで通常命令の中央値は214回。
9. **[全6棟への入退場と再訪](../samples/river_town/README.md#全6棟への入退場と再訪)を検証。** 4種類の部材を指定して `--visit` を付ける。薬草店のカウンターと倉庫2棟の中央通路を加え、正面から2周で12回入退場する。再訪まで倉庫ごとに異なる扉の開度を保ち、内装の欠落時は該当する建物だけ入場を止める。`measure.py --visit` の60Hz補間・非同期4走行は入口待ちなし。初期化の中央値は先読み15.608→非同期7.456ms、切替時の送信間隔のp99は0.4403→0.4992ms。
10. **[街区HLODの比較](../samples/river_town/README.md#街区hlodの比較)を実施。** 6棟指定に `--hlod` を加える。初期化時に読み込んだ遠景から静的な街区モデルを作り、全棟の表示が遠景の間だけ切り替える。非同期の対岸で通常命令214→183回、CPU命令登録0.0815→0.0652ms、GPU時間0.0907→0.0872ms。訪問経路全体では改善がなく、参照資源が1,413,592 B増え、対岸で最大310画素に差が出たため試験用に限定。
11. **[複数街区の合成負荷](../samples/river_town/README.md#複数街区の合成負荷)を検証。** 既存6棟に `--grid 2|4|8` を指定し、全街区で部材を共有する場合と `--separate-assets` で街区別に読み込む場合を比較。PNGは共通。384棟・街区別・HLOD使用時の先読み→非同期で初期化871.6→280.5ms、最大参照資源518.93→227.11MB、影更新11→50回。非同期に `--hz 120 --pace` を加えた実時間再生では最初のパン屋の詳細化が約0.31秒遅れた。
12. **[接近先の優先](../samples/river_town/README.md#視野と接近先による読み込み順)** を `--stream --prioritize` で比較。視野と予測位置で未準備の部材を並べ、実時間再生で手前のパン屋が詳細に切り替わるまで309.1→34.9ms。LODの判定や描画順は維持。
13. **[複数部材の取り込み](../samples/river_town/README.md#フレーム時間に応じた複数部材の取り込み)** を `--stream --adaptive` で実装。前回のCPU処理と直近のGPU時間から1〜4件に調整。`measure.py --grid 8 --schedule --hlod --pace` で従来・優先・複数・両方を比較。両方で手前の待ち37→1枚、全棟の最長待ちは325.7→16.3ms。待機なしの送信間隔p99は増えた。
14. **[実距離によるLOD制限](../samples/river_town/README.md#実距離によるlod制限)** は `--distance-limit` を追加指定。カメラから建物の外接ボックスまでの最短距離で詳細16m／22m、中景44m／50m。入退場中の対象は詳細を維持。384棟・HLODの追加読み込みは88→40件、最大参照資源は227.61→206.23MB。実景6棟では効果が小さい。
15. **[超遠景の設備](../samples/river_town/README.md#超遠景の設備)** は `measure.py --grid 8 --distant` で従来・完全省略・4種類の設備共有を比較。90m以内で各配置の設備を復帰、110m超で解放。閉扉・消灯の合成街区で共有は画素一致。街区別の初期常駐512→260部材、起動後の取り込み40→82件。影更新が増え、全街区で資産を共用すると最大参照資源も減らない。既定変更なし。
16. **[超遠景専用の静的外観](../samples/river_town/README.md#超遠景専用の静的外観)** は `measure.py --grid 8 --distant --static` で比較。街区別の初期化は従来HLOD 301ms→静的HLOD 77ms。先読み時のGPU中央値は従来0.706ms、静的・個別0.336ms、静的HLOD 0.313ms。個別描画は街区別で47.19MB節約できる。実時間再生で詳細要求の未完了なし。待機なしの急接近では1件未完了で、初回の通常遠景への切り替えに注意。
17. **[通常遠景の予測読み込み](../samples/river_town/README.md#通常遠景の予測読み込み)** は `measure.py --grid 8 --transition` で比較。0.5秒先・最大40mの移動を予測する `--prefetch-far` で実時間再生の通常遠景待ち最大48.74→0ms。追加の取り込み36件、最大参照資源+3.64MB。
18. **[街区HLODと個別モデルの重複を減らす](../samples/river_town/README.md#街区hlodと個別モデルの重複を減らす)** は `measure.py --grid 8 --transition --compact` で4条件を比較。`--compact-hlod` は街区別の静的HLODから個別モデルを解放し、復元時は隣の棟も含めて優先する。予測併用の実時間再生で最大参照資源87.33MB、通常遠景待ち0件。取り込みが増えるため明示指定。

### 完了の判断基準

- 部材の準備待ちに、外観が消えない。元の建物と分割版、`shell` と `far`、同一の扉・光源・影を二重提出しない。カメラの視野外にある投影物も影に必要な場合がある。
- 開きかけ・閉じかけ・全開、店だけ点灯した状態での離脱と再訪を確認する。`baker` と `lane` は同じ資産を使う別配置で、片方の操作が他方へ伝わらないこと。全段階で同じ設備モデルを使う試験と、破棄して作り直す試験を区別する。
- 読み込みが遅れたときは、要求した段階ではなく**実際に表示した段階**の固定版と画素・命令数を比較する。非同期完了時刻の揺れは、制御した遅延を使う回帰試験と実時間の測定に分ける。
- 先読み版と比較して、初回表示までの時間、読み込み待ち、フレームごとの取り込み負荷、常駐・保留・解放数、資源容量の最大値、CPU・GPUの分布を記録する。毎フレーム全ロード完了を待つ方式だけでは移動中の停止を検出できない。

## 再現手順

基準環境はApple M3 Ultra、arm64 macOS、AppleClang 21、CMake / Ninja、Metal。必要なツールは [ビルド手順](build-ja.md) を参照。以下は本体ルートから実行する。既存の `build/` と `build/a3m-release/` には比較用の結果があるので、一括削除しない。

### 外部データなしの標準試験

```sh
cmake -S . -B build -DALLOY3D_BUILD_TESTS=ON -DALLOY3D_BUILD_MODEL_BENCH=ON
cmake --build build -j 8
ctest --test-dir build -R '^(streaming_regression|town_building|town_equipment|town_bench|town_district_report|shadow_regression)$' --output-on-failure
ctest --test-dir build -j 3 --output-on-failure
```

`ALLOY3D_TOWN_BUILD_DIR` と `ALLOY3D_TOWN_CARGO_DIR` の既定は空。CMakeは前回の設定を保持する。既存の設定を変えずに試すには新しいビルド先を使う。

### 制作データがある場合の追加試験

制作側は `../alloy3d-river-town/build` を想定。`assets/town.json` は初回6棟・68配置・15視点のv1。`building-lod/` の `building-lod.json` と `walk.json` はそれとは別の対応表と経路。`cargo-shadow/` は木箱の移動・削除試験用。制作側の `docs/spindle-lod-ja.md`、`docs/building-lod-ja.md`、`layout/README.md` も参照する。検査用の `inspect-lod*.glb` は実行に不要。

```sh
t="$PWD/../alloy3d-river-town/build"
(cd "$t" && shasum -a 256 -c ../layout/harbour-v1.sha256)
(cd "$t/building-lod" && shasum -a 256 -c assets.sha256)
for asset in shop_house_02 shop_house_03 warehouse_01; do
  if test -d "$t/building-lod-$asset"; then
    (cd "$t/building-lod-$asset" && shasum -a 256 -c assets.sha256)
  fi
done
if test -f "$t/building-distant/assets.sha256"; then
  (cd "$t" && shasum -a 256 -c building-distant/assets.sha256)
fi
```

初回街区20件、各部材セット12件、統合試験では超遠景5件も照合する。6棟計測時の `assets.sha256` 自体のSHA-256は次のとおり。

| アセット | SHA-256 |
|---|---|
| `shop_house_01` | `32ef6a7be30f63011af7e39c8d75b6256c721d70171bc332b49e27e069ee9deb` |
| `shop_house_02` | `d243205dfca906d8b7914571caa5b227ffa587629f7c58270afc4a1b3557902d` |
| `shop_house_03` | `0bc42d9eaeb90fa91daad13a1e9e0f5b609f58092ed2dc69522a5adb2a743efa` |
| `warehouse_01` | `4512e81b574f53610b8418af6cdc0f2fe78badcd1613e1f470cee56563390b0e` |

パン屋の対応表があれば `town_building_replay` は実物での入退店試験も実行する。差があれば生成や上書きをせず、版と制作状況を確認する。次の例は標準設定と分けてビルドする。片方しかない場合は該当する指定だけを使う。

```sh
b=build/town-tests
cmake -S . -B "$b" -DCMAKE_BUILD_TYPE=Release -DALLOY3D_BUILD_TESTS=ON -DALLOY3D_BUILD_MODEL_BENCH=ON \
  -DALLOY3D_TOWN_BUILD_DIR="$t" -DALLOY3D_TOWN_CARGO_DIR="$t/cargo-shadow"
cmake --build "$b" -j 8
ctest --test-dir "$b" -R '^town_|^shadow_regression$' --output-on-failure
ctest --test-dir "$b" -j 3 --output-on-failure
```

前者の指定で `town_building_replay`、`town_six_buildings`、`town_district`、後者で `town_cargo_replay` と `town_equipment_replay` が増える。`town_hlod` と `town_district_report` は外部データ不要。4種類の部材が揃わない場合や、統合試験で超遠景がない場合のスキップは成功に数えない。性能の判定は[別の走行](../samples/river_town/district-ja.md#予算の確認)で行う。

両データを指定したM3 UltraのReleaseでMetalを使い、全66件成功、スキップなし。`--district 8` の画像と性能の測定は[実行手順](../samples/river_town/district-ja.md#実行する)から始める。以下は元の街での個別検査用。

### 街の再生と速度比較

```sh
b=build/a3m-release
t=../alloy3d-river-town/build
cmake -S . -B "$b" -DCMAKE_BUILD_TYPE=Release -DALLOY3D_BUILD_TESTS=ON -DALLOY3D_BUILD_MODEL_BENCH=ON
cmake --build "$b" -j 8 --target alloy3d_town_bench
out=$(mktemp -d build/town-run.XXXXXX)
town() {
  MTL_DEBUG_LAYER=0 "$b/alloy3d_town_bench" "$b/shaders/shaders.metallib" "$t/assets/town.json" "$@"
}
walk() { town --building-lod "$t/building-lod" "$@"; }
town --equipment-replay > "$out/equipment.csv"
walk --verify > "$out/walk.csv"
walk --hold-half --verify > "$out/half.csv"
walk --stream --verify > "$out/stream-check.csv"
walk --stream --verify --settle > "$out/settled.csv"
walk --visit --part-delay 20 --verify > "$out/visit-delay.csv"
walk --visit --stream --verify > "$out/visit.csv"
if test -f "$t/building-lod-shop_house_02/building-lod.json"; then
  walk --add-lod shop_house_02 "$t/building-lod-shop_house_02" --visit --stream --verify > "$out/shops.csv"
fi
walk --hz 60 --load-stats > "$out/preload.csv"
walk --hz 60 --stream > "$out/stream.csv"
walk --hz 60 --verify --world-shadows > "$out/reference.csv"
walk --hz 60 --verify --split-shadows > "$out/split-check.csv"
python3 - "$out" <<'PY'
import csv, pathlib, sys
root = pathlib.Path(sys.argv[1])
def hashes(name):
    with (root / name).open() as f:
        return [(int(r['frame']), r['pixel_hash']) for r in csv.DictReader(f)]
ref = hashes('reference.csv')
assert len(ref) == 3595 and all(i == frame and value for i, (frame, value) in enumerate(ref))
assert ref == hashes('split-check.csv')
print(len(ref), '枚一致')
PY
# 速度測定は読み戻しなし。比較順は固定→自動→自動→固定。
walk --hz 60 --level 0 > "$out/fixed1.csv"
walk --hz 60 > "$out/auto1.csv"
walk --hz 60 > "$out/auto2.csv"
walk --hz 60 --level 0 > "$out/fixed2.csv"
```

`--verify` は画素検査値を出力し、影の更新条件を検査する。別走行との画像一致はCSVの `frame` と `pixel_hash` を照合するか、外部CTestで確認する。`--hz 60` は撮影経路を時刻で補間する指定であり、実表示fpsではない。`--hold-half` は通行試験ではない。

### 他の比較を再開するとき

- [モデル読み込み・形状](../samples/model_bench/README.md)：`samples/model_bench/run.py` の `--check-reference`、`--compare-vertices`、`--compare-fetch`。GLB、A3M、キャッシュ初回・再利用を別々に測る。
- [大量配置](../samples/instance_bench/README.md)：`alloy3d_instance_bench` の通常、`--world`、`--indirect`、`--gpu-cull` を比較。`--verify` はGPU選別結果の検査用、`--serial` は並行実行の影響の切り分け用。
- [谷](open-world-ja.md)：`alloy3d_open_world_probe` の `--replay 420`、`--verify`、`--passes`。固定経路は読み込み待ちを分ける。実走行は `ALLOY3D_WORLD_TOUR=1` と `ALLOY3D_FRAME_PROFILE`、集計は `tools/frame_report.py`。
- 過去の測定物はローカルの `build/equipment/`、`build/shop-lod/`、`build/hlod/`、`build/gpu-lod/` など。Gitには含めず、別環境では文書の手順で再測定する。

## 実測から決めたこと

### Phase 1〜4：読み込みと通常の描画経路

- **1〜2：** GLB直読み、A3M v1、任意の自動キャッシュは同じ描画に合流する。重複形状削減で森林の葉のA3M容量が44.4%、地形が41.0%減った。容量の削減をそのまま読み込みやGPUの短縮と解釈しない。[A3M仕様](a3m-ja.md)・[実施計画](model-optimization-plan-ja.md)
- **3：** 目標表示頻度と実表示時刻を分離。草の差分更新に加え、0.5秒ごとの資源集計でMetal資源情報を再利用し、谷のCPU更新p99を8.802→1.839msに短縮した比較がある。長時間走行では表示時刻を取得できない区間があった。接続画面は当時60Hzで、120Hzの実表示維持は未確認。[描画品質と計測](render-quality-ja.md)
- **4：** 静的頂点112→40B（接線付き56B）、パーツごとの16/32bit索引、不透明専用シェーダー、条件付き裏面除外、描画パス内の設定再利用を導入。骨格・モーフ付きなどは従来の頂点形式。自動一括化は明示指定。A3Mの頂点共有・三角形順最適化・頂点配置は別々の任意設定。共有や順序変更で画素差が出たため既定にしない。[モデルの計画](model-roadmap-ja.md)・[配置と共有](model-instances-ja.md)

### Phase 5：大規模描画

以下の数値は特定の入力に対する比較で、ライブラリ全体の速度保証ではない。GPUの開始から終了までの時間には並行実行の影響がある。複数パスの時間を単純加算せず、平均完了間隔、操作の遅延、画面への実表示と区別する。

| 項目 | 結果と扱い |
| --- | --- |
| 5.0 計測 | 固定経路、街の固定視点、合成負荷、任意のMetalパス計測を整備。街の `--timeline` とアプリの [フレーム計測](render-quality-ja.md) でCPU・ドライバ・GPUの時刻を照合できる。転送単独、点光源の各面、コピー・計算パスの個別時間は未対応。 |
| 5.1a 差分更新 | 通常経路で4,096件以上を64件単位で比較。ワールド行列と条件が合うMetalページを再利用。視点に依存しない永続GPU配置バッファは低可視率で容量が増えるため試験限定。 |
| 5.1b〜c 間接描画 | CPUが件数を決める間接描画だけでは明確な改善なし。GPU選別は木箱10万個の10%表示で平均完了間隔1.835→0.747ms、50%では2.973→2.992ms。入力順を守る可視ID生成は有効だが、標準化しない。 |
| 5.2a 樹木 | 谷の既定は145mの距離切替。投影サイズ、ディザ、独立した影LODは任意。GPUの即時2段階LODは合成負荷で広葉樹5万本表示の平均完了間隔5.030→3.721ms、針葉樹5.602→5.708ms。風・影などを含む実景に未導入。 |
| 5.2b 谷 | 個別軽量モデル、250m、125m、62.5mの遠景を比較。細分化は命令登録が増え、125mのGPU差は測定変動内。既存の250mを維持。街に同じ値を流用しない。 |
| 5.2b 街 | 1440×900、2x MSAA、影2048角、最大3枚並行。85地点、60Hz補間で3,595枚。遠景区間で通常命令555→510、CPU命令登録0.1983→0.1829ms。経路全体のGPU中央値0.1094→0.1095ms。1棟だけではGPUの改善を確認できない。 |
| 5.3 影 | `CachedWorldSpace` は任意指定。静止時は完成した方向光の影を再利用する。`--split-shadows` は1モデル分の動的設備を別描画する内部試験。開扉中の影命令545→9、CPU命令登録0.2085→0.0945msだが、GPU中央値は横ばい、p95は0.1530→0.2347ms、深度16→32MiB。全面コピーを伴う方式は既定にしない。[影の仕様](shadows-ja.md) |
| 6.1 遮蔽 | 街区サンプル限定の `--occlusion` は現在の視点と表示中の不透明な壁から深度を2段で作り、隠れた固定物とHLODだけを本描画から外す。影と設備は維持。CPUで判定し、GPUの深度は読み戻さない。[再現手順](../samples/river_town/gpu-wait-ja.md#再現手順) |

`--world-shadows` と再利用版は同じワールド座標方式で比較する。従来の `Standard` とは演算順で画素差があり得る。街の通常・半開固定各85地点では自動LODと同じ段階の固定版、補間3,595枚では毎回更新と影再利用・分離版の画素検査値が一致した。元の単一GLBと各LODが完全一致したという意味ではない。

## コードの案内とその先

| 領域 | 主な入口 |
| --- | --- |
| モデルと読み込み | `functions/src/model.mm`、`functions/src/a3m.mm`、`functions/src/a3m_scene.mm`、`tools/convert.mm` |
| 描画・影・資源寿命 | `functions/src/draw3d.mm`、`functions/internal/alloy3d/metal/draw3d.h`、`shaders/simple3d.metal`、`shaders/shader_def.h` |
| GPU選別 | `functions/src/instance_culling.h`、`shaders/instance_cull.metal`、`samples/instance_bench/main.mm`。現在の可視IDは入力配列の添字で、区画をまたぐ永続IDではない。 |
| 谷の常駐・計測 | `samples/open_world/world.h`、`tools/open_world_replay.h`、`tools/open_world_probe.mm`、`functions/internal/alloy3d/metal/pass_timings.h` |
| 街の設備 | `samples/river_town/equipment_state.h`、`equipment_binding.h`。各扉の姿勢をまとめて適用。0.9秒のクリップ終端はループするため全開検査は0.899秒。灯火は光源と発光材を両方扱う。 |
| 回帰試験 | `tests/CMakeLists.txt`、`tests/render_harness.h`、`tests/town_building.cpp`、`tests/town_equipment.cpp`、`tests/streaming_regression.cpp`、`tests/shadow_regression.mm` |

### 次に何を測るか

1. [街の計測](../samples/river_town/district-ja.md#遅れた場面の探し方)では `--timeline` を使い、全速の `--hz 120` と実時間の `--pace` を分ける。[3条件を順逆で比較](../samples/river_town/gpu-wait-ja.md#頂点共有の比較手順)する場合は `--compare-occlusion --compare-positions` を加える。`timeline.by_area` で飛行と街路・店内を分け、`largest_at_start` と `first_over_120` で超過の先頭を調べる。ドライバ処理、前のGPU実行との重なり、3枚後の再利用待ちを二重に数えない。旧ログの1,271枚の超過には時刻がなく、原因は未確定。入口の待ちが出た場合は対象部材の要求と到着を調べる。計測後、`district_images.py --include-late` で予算を超えた視点も画像比較する。
2. 初期化は `descriptions_ms` と `hlod_positions_ms`、メモリは建物からの参照量と解放後にも生存するテクスチャ、プロセス全体の最大RSSを分けて見る。制作側に新しい出力がある場合は既存街区と分けて照合する。[場面の設計](large-scene-samples-ja.md)・[資産の分担](river-town-assets-ja.md)
3. GPU選別、永続配置、影の分離、GPU版Hi-Zは、対応する区間が予算を超える場合に比較する。GPU版Hi-Zは深度の保存・縮小、判定と間接描画を含めてCPU版と比べる。街区ID、扉、距離のしきい値はサンプル側に残す。一般のGLB読み込みに街固有の設定や外部資産を要求しない。
