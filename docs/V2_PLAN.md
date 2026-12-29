# AutoCAD MCP v2.0 實作計畫

[P0-A 工程契約](ARCHITECTURE.md#v20-工程契約) 定義公開 MCP、原生 wire、資料與安全行為。本文件定義基線、十二個工作單元、驗收證據與依賴。命令與實機操作留在對應階段執行。

## P0-A 取證

- 基線為 2026-11-30 的正式工作樹 `/Users/user/Documents/AutoCAD_MCP`，`main`、HEAD `37108dc9cf4573f6e59bdf558ae161403cbc70c3`（`docs: clarify experimental release status`）。開工前 tracked 工作樹乾淨，與本機 `origin/main` 為 0 ahead／0 behind。origin 為 `https://github.com/alan228922-crypto/AutoCAD-MCP.git`。比對基準為本機 remote-tracking ref。
- 核對 Intel `x86_64`、Xcode 16.3（16E140）、Python 3.13.14 與已安裝的 `mcp 2.3.0`、`ezdxf 1.4.2`、`jsonschema 4.26.0`。`WriteMVPBridge.xcconfig` 包含本機 SDK 的 `prj_arx.xcconfig`、`prj_release.xcconfig`，設定 Objective-C++／C++17、Foundation 與 macOS deployment target 14.0。Xcode 專案的唯一 target 編譯 `wire.mm`、`bridge.mm`。 [Autodesk 2027 SDK 相容性](https://help.autodesk.com/cloudhelp/2027/ENU/AutoCAD-Customization/files/GUID-C21B8F00-C7DE-4E44-8006-D5DC99199F31.htm)
- SDK 根目錄 `/Library/Developer/Autodesk/ObjectARX 2027` 的 `docs/readme.txt` 確認 Mac 2027。檢查 `inc/acdocman.h` 的 application context、`isQuiescent`、lock/unlock 與文件 reactor，`dbmain.h` 的 non-creating Handle 查找、DB reactor 與 `transformBy`，`dbid.h` 的 erased 檢查，`dbsymtb.h` 的 Model iterator、`seek`、append、layer flags，`dbtrans.h` 的 start/end/abort 與登記新物件，`dbpl.h` 的頂點 overload、bulge／寬度與建立 API，`dbents.h` 的 LINE／CIRCLE／ARC／BlockReference，`dbdynblk.h` 的動態引用查詢、`dbObject.h` 的 extension dictionary 與 reactor 檢查、`gemat3d.h` 的 `setToTranslation`，及 `aced.h` 的儲存 reactor。已確認宣告，timer context、seek 耗時、回呼順序、DXF 匯出差異需依矩陣實測。
- 本機 Bundle 可執行檔為 x86_64，SHA-256 `0f952776a1d44a4fb7f01f83f0621fed007af03655eb8cfc33ddda043039d00f`。目前私人診斷檔有 save reactor 已註冊的 `bridge_loaded` 記錄。新路徑原生唯讀已實機通過，依本次專案交接狀態記錄。P0-A 僅做離線核對。現有新路徑寫入、QSAVE、重開仍待重驗。歷史 Bundle 的寫入與持久保存證據見 [驗收](ACCEPTANCE.md)。
- 本機固定快照 SHA 與 `server.py` 一致。離線解析為 AC1032、`INSUNITS=4`、Model 0 項、`ISO A1 布局` 9 項（6 LINE、1 INSERT、2 VIEWPORT）。現有 DWG 模板與 runtime 副本 SHA-256 均為 `0293599a757f2c9e24f58cc0f7a0263e5f246ccb6da7d4ad439aa62e17c5b93e`。現有固定樣本支援空頁與 v1 回歸。P1 的非空 Model Space 和 P2 的同 Handle 異圖紙驗收需要操作者提供的已核准獨立測試副本。

## 模組變更地圖

| 檔案 | 現況與最小變更 |
|---|---|
| `src/mcp/server.py` | 現有工具 schema、快照入口及單一核准。P1 增 live 游標與來源條件驗證。P2 增 metadata、Handle、圖層、選圖。P3–P4 擴 preview/apply schema，保留固定 LINE 與快照簽名 |
| `src/mcp/socket_transport.py` | 現在只接受原生 `get_drawing_info`，限制回應 4096 bytes。P1 增送件限制、peer、協定能力與 response validation；P2–P4 驗證各方法結果及錯誤 |
| `src/mcp/socket_client.py` | 正式 `--live/--enable-write` 入口，現在 native dispatch 只有 metadata 與固定 LINE。P1 接通列舉，P2 路由新唯讀方法，P3–P4 加預覽及一次性派送／結果不明判斷 |
| `src/objectarx/wire.h`、`wire.mm` | 現在只有兩方法、固定目標與固定座標驗證。P1 擴 method/schema/error 與依實際 bytes 裝頁，P2 增 ID 減少路徑輸入，P3–P4 增 preview/apply 驗證。保留獨立於 SDK 的 wire 測試接縫 |
| `src/objectarx/bridge.mm` | P1 擴 `readDrawing`、安全 context、BTR 迭代與 revision；P2 加 Handle 詳情、圖層、文件生命週期及核准副本；P3–P4 以現有 `drawLine`、`DocumentLock`、`TransactionScope` 與診斷為基礎實作共享寫入生命週期；P5 強化 `SaveObserver` 按圖紙與寫入序號關聯證據 |
| `config/prepare_runtime.py`、`config/codex-mcp.toml` | P2 增私人目錄準備與預設唯讀工具，維持固定模板不覆寫。P3–P4 僅在隔離設定顯式開啟 apply，P5 以唯讀預設發版 |
| `src/mcp/readonly_dxf/`、`src/mcp/verify_line.py` | 快照與 v1 嚴格 CLI 保留。P3 起重用 DXF 解碼與標籤正規化來比較指定 before/after 與預期變更，P5 擴完整性與可報告差異。現有 parser 只詳解 LINE/CIRCLE，native geometry 從 ObjectARX 取得 |
| `src/objectarx/WriteMVPBridge.xcconfig`、`WriteMVPBridge.xcodeproj/project.pbxproj`、`config/requirements.txt` | 沿用現有 SDK、target、架構與相依版本。只有確有新的 native compilation unit 才更新 Xcode source 清單 |
| `docs/OPERATIONS.md`、`docs/ACCEPTANCE.md`、`README.md`、`docs/KNOWN_LIMITATIONS.md` | 實作階段記錄新增操作、實機證據、已驗證狀態和限制。Runtime、Bundle、DXF、DWG 與核准檔沿用私人／ignored 路徑 |

## 依賴、十二個 Prompt 與完成條件

順序為 `P0-A → P0-B → P1-A → P1-B → P2-A → P2-B → P3-A → P3-B → P4-A → P4-B → P5-A → P5-B`。P1 所需非空測試副本可在 P0-B 先準備來源及證據清單。Phase A 通常交付程式與離線驗證，Phase B 負責實機與收尾。任何實機寫入、載入及保存操作均以該輪明確核准與操作者流程為前提。

| Prompt | 工作與驗收 |
|---|---|
| **P0-A 基線與規格** | 核對正式 Git、程式、配置、SDK 及歷史／現行證據。交付 API、安全不變量、模組映射、風險、可執行的 P0-B。以 Markdown 差異與連結檢查驗收 |
| **P0-B 離線基線與測試接縫** | 凍結版本和本機資產摘要。用標準函式庫建立 MCP/Socket 回歸測試接縫，鎖定目前協定和固定快照行為。列出非空 fixture 的覆蓋和來源。通過既有行為測試、記錄新能力缺口、用 SDK headers 確認 P1 context 與 seek API。階段出口為 P1 的 fixture 需求與現有結果可重跑 |
| **P1-A 原生 live Model 列舉** | 接通 capability、metadata 與 list summaries、`v2.list_entities`、Model iterator、byte 預算與 cursor/revision。測 4095／4096／4097 bytes、UTF-8／跳脫、錯誤 ID、缺 LF、超長項、分段到達與 partial send、空頁、篩選及變更失效。用既有 Xcode target 編譯 x86_64，保留 v1 read/write 和快照協定分支 |
| **P1-B Codex 至 AutoCAD 真實唯讀** | 操作者打開空白及已核准非空測試副本，透過 VS Code Codex Extension 走全鏈。核對 native origin、頁間無漏無重、Model/Paper 分離、未保存的人工變更使舊游標失效、重開／切圖／命令或 modal 拒絕、UI 預算與清理。非空要跨至少兩頁，含中文層名及不支援類型。須用獨立清點或配對 DXF，比對存活 Handle 集合與類型。全程 MCP 唯讀 |
| **P2-A Handle、五種詳情與圖層** | 實作 `get_entity`、`list_layers`、詳細 metadata。測無效／擦除／其他 owner、Handle 正規化、非標準法向／高程、ARC 跨零、INSERT 變換、長折線頂點分頁與 off/frozen/locked/dependent 層。live 與離線 DXF 按座標契約比較 |
| **P2-B 副本登錄與安全選圖** | 加 `list_approved_drawings`、`select_drawing`；操作員手動開圖。實機驗證兩份副本同 Handle 不互通、切回及關閉重開後 token 更新。拒絕未登錄、symlink、hard link、檔案替換、Save As、active/current 不符、非本機、權限或檔頭不符。階段出口是單靠 ID 可安全讀取多份核准副本，v1 固定目標仍可讀 |
| **P3-A 預覽、一次核准與受控 LINE** | 接通原生 preview/apply、雙消耗、寫鎖、交易、已存在圖層與失敗回復。先在新路徑私人固定副本重驗 v1 固定 LINE 寫入、手動 QSAVE、重開，分別記錄。用另一個非空副本驗證 v2 LINE。測未啟用寫入、相同 ticket 重放、替換票、過期、前態變更、隔圖、鎖衝突、append 註冊／commit／unlock 或 reply 失敗。成功須讀出同 Handle 且資源歸零；故障無意外更新或清楚標記結果不明 |
| **P3-B LWPOLYLINE 與 CIRCLE** | 沿用同一 preview/apply 及交易。測折線開／閉、最大頂點、短段／重複封口／非法平面，與圓零半徑、超界、錯層。實機在非空合格副本逐筆操作，每筆用同一 Handle 讀回、手動 QSAVE、關閉重開及嚴格比對。階段出口是三種新增各有可重跑的成功與拒絕證據 |
| **P4-A 依 Handle 純平移** | 加 `move_entity`。驗證四種可寫平面類型、Owner/前態、WCS 位移與幾何不變量。測跨圖同 Handle、擦除、Paper Space、Xref/INSERT、不合法向、關聯物件、非零 z、超界、重送。成功是同 Handle 只發生指定平移，重新開啟後仍成立 |
| **P4-B 依 Handle 換層** | 加 `set_entity_layer`，以 layer record ID 改一個圖元。核對不存在、off/frozen/locked/dependent、相同層、來源層受限、預覽後變更等拒絕。成功是同 Handle 僅圖層變更、幾何與圖層表未變。階段出口是 move 和 set layer 都有交易失敗、保存及 DXF 證據 |
| **P5-A 端對端完整性與故障矩陣** | 用新的核准非空副本逐筆覆蓋三種新增與兩種編輯，人工 QSAVE、重開、原生讀回、DWG SHA 與獨立 DXF 比較。重跑一輪乾淨的端對端序列。驗證中途變更、斷線、重放、儲存失敗、VIEWPORT 差異和 v1 回歸；逐筆留證據 |
| **P5-B v2.0 Release** | 在 P5-A 通過後確認乾淨 Release 來源、Bundle 簽章／架構／SHA、安裝到正式路徑、預設唯讀、設定與 fallback。整理 acceptance、限制、操作與回復指引，依當輪授權發布 tag／Release。若 gate 未通過維持 Experimental 並記錄具體缺口 |

## P5 完整性門檻

1. 每次測試保留未開原始 DWG 與其 SHA、已登錄測試副本的開啟前 SHA、預期操作及 before 資料。基準與結果皆由同版本 AutoCAD 以同出口設定匯出 AC1032 ASCII DXF，採同一 CTAB、視圖和 viewport 條件。記錄原生 Request ID、approval ID、文件世代、Handle、前後幾何、層、交易及解鎖狀態。
2. 同一操作需取得 `beginSave → saveComplete`、無 `abortSave`，關閉重開後由 live `get_entity` 按同一 Handle 探查，核對存盤後 DWG SHA 與未改動原始來源。失敗就保留檔案和證據，停止在該副本進行下一筆。
3. 對 Model 以 Handle、Owner、type 做一對一差異：新增恰一個、平移與換層皆零新增／刪除，只有預期 Handle 的指定欄位改變。比較未受影響圖元及其關聯標籤、Paper Space、圖層、普通區塊定義與屬性、布局識別及必要的 plot/layout 設定。保留 XDATA／extension 參照並檢查意外差異。比較器保留 v1 九位小數正規化供嚴格標籤比較，指定座標用絕對容差 `1e-8` 核對。儲存造成的必要 header／序號變化逐欄列明，例如 `$HANDSEED`，不得用全域忽略規則。報告列出實際覆蓋範圍。
4. VIEWPORT 的 12/22 是 DCS view center，45 是 Model view height；10/20/30 是 viewport 實體中心，40/41 是紙空間尺寸。實體尺寸／中心變化有可能影響出圖，不能一律當作視圖狀態。先以固定視圖條件重新匯出並保存嚴格 diff。若仍差異，逐一記錄 layout、Handle、Owner、Viewport ID、群組碼與兩側 SHA，並核對 viewport 真實出圖影響。歷史 `2E`／ID 1 的例外只覆蓋其三個固定 SHA。新的差異須經獨立審核才可對特定檔案結案，v2.0 Release 須有至少一輪全序列嚴格 PASS。 [Autodesk VIEWPORT DXF 參考](https://help.autodesk.com/cloudhelp/2024/ENU/AutoCAD-DXF/files/GUID-2602B0FB-02E4-4B9A-B03C-B1D904753D34.htm)

## 三項最高風險

| 風險 | 處理與 gate |
|---|---|
| 主 run loop 上的 SDK context、鎖及交易清理，包括歷史 QSAVE 問題 | P1-B 量測初始化與忙碌時的 context、短頁處理與 UI；P3–P4 驗證 abort/unlock 與不明結果；P5 用 SaveObserver、人工保存、重開及 DXF 閉環。一旦保存或清理未確認，停止在該副本寫入 |
| 4 KiB 的 UTF-8 byte 預算與圖紙變動中的分頁 | P1-A 對完整 envelope 試裝，預算受限仍可前進；P1-B 以真圖紙驗證 seek 延遲與無漏重。Handle 游標綁定 revision，長折線另走頂點分頁。SDK 步驟耗時若拖住 UI，先量測掃描／seek 瓶頸再調整分頁，維持 wire 上限 |
| 磁碟檔、active DB、Handle 與核准在切圖／存檔／逾時後失去一致性 | P2-B 驗證獨立檔案身份與文件世代；P3–P4 接上 SHA、revision、前態、雙消耗與不重送。相同 Handle 的雙副本、另存、替換、過期及丟失成功回應皆為負向必測 |

## Phase 1 啟動判定

P1-A 已接通能力探測、原生 Model BTR 列舉與 Python 路由、雙向 4096-byte 上限、實際 UTF-8 封包裝頁及文件 revision。v1 缺口測試已更新為新版 Python 對舊 Bundle 的相容拒絕。離線與 Release Build 證據見 [P1-A 驗收](ACCEPTANCE.md#p1-a-離線與-release-build)。

- SDK 2027 已核對 `dbsymtb.h` 的 Model BTR iterator、`getEntityId()` 和 `seek(AcDbObjectId)`，以及 `dbmain.h` 的 `getAcDbObjectId(id,false,handle,0)`。現有 `bridge.mm::readDrawing()` 已取得 Model BTR，並比較 `mdiActiveDocument()` 與 `curDocument()`。P1 可沿用同一主執行緒接縫，在每個 callback 重開 iterator 並按 Handle 續頁。
- `acdocman.h` 提供 `isApplicationContext()`、`executeInApplicationContext()`、`isQuiescent()` 和文件建立、切換、銷毀事件。`dbmain.h` 提供 DB reactor 的安裝／移除、append、modify、erase、unappend、reappend、`goodbye`。可與既有 `SaveObserver` 一起維護文件世代及 revision。P1-B 須實測 timer context、busy/modal 行為、seek 成本及 edit、undo/redo、換圖、關閉重開的游標失效。
- **P1-B fixture 已就緒**。操作者已轉存獨立 AC1032 DWG 並匯出參考 DXF。150 個 Model Handle、類型、圖層與 Owner 已獨立確認，包括中文圖層及 TEXT。驗收使用同 UID、0600、單一硬連結的受控副本，資料留在本機私人且 ignored 的位置。 [P1-B 實機驗收](ACCEPTANCE.md#p1-b-實機驗收)
- **`P1_B_LIVE_ACCEPTANCE_PASS`**。正式 Codex Extension 完成空白及非空白原生唯讀驗收。非空白圖共 12 頁、150 個唯一 Handle，與獨立參考資料零差異。Cursor／Revision 驗收及 runtime 還原均已完成。 [完整證據與 UI 限制](ACCEPTANCE.md#p1-b-實機驗收)
- **`P2_A_IMPLEMENTATION_PASS`**。原生 Handle 詳情和圖層分頁已通過離線與 Release 驗收。圖層快取每個文件世代／revision 最多掃描 4096 層，同一輪共用已讀線型名稱。首輪掃描在主執行緒完成，P2-B 須量測大圖層表的冷啟延遲並驗證實際幾何、依賴圖層與文件隔離。 [P2-A 驗收](ACCEPTANCE.md#p2-a-離線與-release-build)

## P3 寫入進度

三種新增共用 Preview、雙端核准與一次性 Apply。P3-A Case B 作為 LINE 成功證據。Case A 的 VIEWPORT 2E 嚴格比較維持 FAIL，列入 P5 最終驗收，不沿用歷史例外。實機寫入及持久性狀態以驗收紀錄為準。 [P3-A 驗收](ACCEPTANCE.md#p3-a-line-寫入驗收) · [P3-B 驗收](ACCEPTANCE.md#p3-b-折線與圓)

## P0-B Prompt 草案

> 以 `/Users/user/Documents/AutoCAD_MCP` 正式工作樹為唯一基準，執行 **AutoCAD MCP v2 P0-B**。先讀 `docs/ARCHITECTURE.md`、本計畫、`docs/OPERATIONS.md` 與 `docs/ACCEPTANCE.md`。確認目前 branch、HEAD、tracked diff、origin、本機 SDK 2027 headers、Xcode、Python／依賴版本及既有 Bundle／DXF／DWG SHA。基線 HEAD 以 P0-A 記錄為參照，若 HEAD 有正常文件更新則記錄實際差異。
>
> 只建立一個最小離線回歸測試檔 `tests/test_v1_baseline.py`，用 Python 標準 `unittest`、`socketpair` 或 mock 對既有函式取證。覆蓋固定快照與 live 來源區分、現有 live metadata 回應欄位和 ID、live list 的 `NATIVE_METHOD_UNAVAILABLE`、固定寫入 schema／唯讀 gate、無效或過長回應。可在臨時目錄測核准檔與排他標記，禁止接觸正式 runtime 或實際 Socket。用 `.venv/bin/python -B -m unittest discover -s tests -p test_v1_baseline.py` 執行，記錄測試數、每項結果和可重跑命令。Python 送件 4096-byte 上限與 native list 在基線上列為 P1 缺口。
>
> 在既有驗收文件補最短基線記錄，整理 P1 非空 fixture 的條件：核准的 AC1032 私人獨立副本，含五種支援類型、陌生類型、中文層名與足夠圖元跨頁，有可核對的 Handle 清單及只讀來源 SHA。P1 暫時沿用固定路徑，列出由操作者在驗收窗口使用該副本的步驟。來源未取得則標明 P1-B 待辦。檢查 SDK 2027 的 iterator `seek`、`getAcDbObjectId`、application context 與 reactor 宣告，留下 P1 實機待驗的 context、latency 和游標失效問題。
>
> 保持 C++／Python 產品程式及正式設定原樣。不得建置或載入 Bundle、啟動 AutoCAD、進行 DWG 寫入、啟用寫入、重建 Audit、另開工作樹或封存大量檔案。回報基線、測試與缺口，停在 P0-B。

- **`P2_B_LIVE_ACCEPTANCE_PASS`**。已驗證雙端核准、原生幾何與圖層、跨副本身份失效，以及 legacy 讀取相容。Xref-dependent=true 仍為離線覆蓋。 [P2-B 實機驗收](ACCEPTANCE.md#p2-b-核准副本與原生實機驗收)

## P4 編輯進度

`P4_PASS`。依 Handle 平移與換層已通過兩份獨立 DWG 的交易、人工保存、重開及嚴格 DXF 核對。見 [P4 圖元編輯](ACCEPTANCE.md#p4-圖元編輯)。P3-A Case A 的 VIEWPORT 2E 仍留待 P5。

## P5 發布準備

交接基線 `fff06f6f5331`。P5-A 與 P5-B 共用 [整合證據](ACCEPTANCE.md#p5-整合驗收)。P0 至 P4 的部署位置、數量與待辦是各期紀錄，以本節及現行操作指南為準。

**P5 判定為 v2.0 Experimental**。非空圖五筆連續修改均通過嚴格比較，已達一輪全序列門檻。P5-A 同時涵蓋 v1 回歸。固定圖 2E 的中心與紙面尺寸差異未經獨立出圖審核，該項仍為 FAIL。保守保留預發布狀態，不將非空圖結果延伸至固定圖。正式版待此項對帳完成後再判定。

本機 main 與 origin/main 追蹤點為 `37108dc9cf45`。候選來源為 `feat/v2-safe-2d` 的 P5 結案提交，建議預發布 Tag 為 `v2.0.0-experimental.1`。正式 Tag `v2.0.0` 暫緩。尚未合併或發布。

### Release Notes 草案

Intel Mac 版 AutoCAD 2027 新增原生 Model Space 分頁、五類 Handle 詳情、圖層與核准副本選擇。受控新增 LINE、LWPOLYLINE、CIRCLE，支援四類 2D 圖元平移及換層。預設唯讀，寫入需獨立預覽、短效核准、人工保存與重開核對。已知限制包括 v1 紙空間 2E 比較失敗及間歇性唯讀通訊異常。使用者須自備合法 SDK、AutoCAD 及私人資料。

### 公開發布清單

1. 取得一次明列目標分支、最終 Commit、Tag、Push 及 GitHub Release 類型的操作者核准。之前不改 main、不打 Tag、不推送。
2. 發布前核對遠端 main、分支差異及歷史物件，確認授權與上游聲明。排除 DWG、DXF、Bundle、SDK、私人設定、票據、憑證、日誌與 runtime。僅發原始碼，保留本機建置說明。
3. 若 main 仍為祖先，以 fast-forward 合併核准的 Commit，建立註解 Tag 並驗證指向。若遠端已分歧，先重新審查差異。僅推送核准分支與該 Tag，核對 GitHub 來源封裝後依上述說明發布。
