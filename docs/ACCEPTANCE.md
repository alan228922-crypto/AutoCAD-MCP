# 驗收

**[P5 整合驗收](#p5-整合驗收)**　非空圖五輪全數通過，固定圖 2E 仍為 FAIL。發版判定見 [V2_PLAN](V2_PLAN.md#p5-發布準備)。

歷史 v1 實機驗收日期為 2026-11-29。

**歷史 v1 功能驗收 `PASS_WITH_DOCUMENTED_VIEW_STATE_EXCEPTION`**

## 固定驗收對象

| 項目 | SHA-256 |
|---|---|
| 已保存 Experimental DWG（`Prompt3_QSAVE_Experimental_20261129.dwg`） | `be17f60b87b238d0b13e37d0ae167287afc85d6d7d5a04d1485807bd3612ab3e` |
| Experimental DXF（`Prompt3_QSAVE_Experimental_20261129.dxf`） | `1d944c2df672d7b9b4391b9e40f8c77a4ffb90ada7b6d3f19791f8a83a7ac26d` |
| 基準 DXF（`CAD_MCP_P1_Test_Original.export-20261103.dxf`） | `d0ff990ded28f44cf0ebfdb27e3e7eb3f89deb5ff20c85cc9f2725a77439acd9` |

## 原生操作

- 即時讀取 PASS。保存前 Request ID `4a7bcc1be1fd4a788e2f308639417947` 回傳正確路徑及唯一 LINE。
- 原生寫入 PASS。VS Code Codex Extension → Python MCP → Unix Socket → ObjectARX 的 Request ID 為 `9309f0ee8ec640c89cef7e68be6b7eee`。實際新增 Handle `E3E`，Model Space、Layer `0`，WCS `(0,0,0)` → `(100,0,0)`，長度 100 mm。寫入證據（`experimental-write-evidence.json`） · 即時讀取證據（`pre-save-mcp-read.json`）
- 交易數及開啟物件數從寫入前到提交後、解鎖後均為 `0 → 0 → 0`。文件鎖定模式 `2 → 4 → 2`。取得文件鎖、`endTransaction()`、`unlockDocument()` 均回傳 `0`（`Acad::eOk`）。
- QSAVE PASS。事件順序為 `beginSave` → `saveComplete`。重開 PASS，Request ID `e4928b919ba949d3a669dcd1a4abe7fc` 確認磁碟上的 DWG 有唯一 LINE `E3E`，座標與圖層吻合。原實機結論（`experimental-closeout.json`） · 重開證據（`reopened-native.json`）
- 原始資料、Control 成果、Phase 6 凍結成果、唯讀橋接及正式設定的指定雜湊均吻合。隔離設定已還原，實機收尾記錄顯示 AutoCAD、Python MCP 與 Socket 已停止。

## 一次性驗收例外

原 DXF 嚴格比較維持 **FAIL**（`Paper Space content differs: ISO A1 布局`）。對照固定雜湊後，僅 `ISO A1 布局` 的 VIEWPORT `2E`（Viewport ID `1`）有以下差異，數值以原驗證報告的九位小數精度逐項核對。原 DXF 比較報告（`experimental-dxf-comparison.json`）

| DXF 群組碼 | 基準值 | Experimental 值 |
|---|---:|---:|
| `10` | `437.017597476` | `825.428713022` |
| `12` | `437.017597476` | `825.428713022` |
| `20` | `208.852262604` | `338.701079543` |
| `22` | `208.852262604` | `338.701079543` |
| `40` | `2164.500042501` | `508.272854733` |
| `41` | `1878.775254823` | `439.912371157` |
| `45` | `1878.775254823` | `439.912371157` |

既有九個 Paper Space 頂層圖元的 Handle、Owner 和類型均一致。其餘八個圖元的匯出標籤逐項吻合，含標題欄的 11 個屬性。圖層與一般區塊定義的匯出標籤吻合。Model Space 僅新增指定 LINE。例外僅對本紀錄列出的三個固定雜湊有效。

## 版本與部署狀態

| Bundle | x86_64 執行檔 SHA-256 | 驗證 |
|---|---|---|
| 歷史實機 Bundle | `f4c0870c179a3bc006afcf1f69c6a0731d47f5bffa2609a0ff7d677b397c8e73` | 原生讀取、寫入、QSAVE 及重開實機通過 |
| `build/WriteMVPBridge.bundle` | `0f952776a1d44a4fb7f01f83f0621fed007af03655eb8cfc33ddda043039d00f` | Xcode 16.3／SDK 2027 Release 編譯、簽章、架構與路徑已核對。AutoCAD 載入及 Codex Extension 實機連線待核對 |

上一次 QSAVE 失敗的根因仍未確認。成功證據涵蓋一次端對端寫入，長期穩定性尚未驗證。歷史 MVP 結案紀錄（`mvp-final-closeout-20261129.md`） · 歷史 Bundle 紀錄（`bundle.json`）

正式部署狀態為 `CLEAN_WITH_DEPLOYMENT_CHECK_PENDING`。工作樹整理保留原始檔案，部署核對限於離線。

2026-11-30 補記。上列部署狀態是 2026-11-29 的原驗收結論。依正式專案交接，新路徑原生唯讀部署隨後完成實機驗證。新路徑寫入、QSAVE 與重開仍待重驗。

## P0-B 離線回歸基線

2026-11-30，`P0_BASELINE_PASS`。Intel x86_64、Xcode 16.3（16E140）、ObjectARX for Mac 2027、Python 3.13.14，依賴版本符合 `config/requirements.txt`。本機 Bundle 架構、ad-hoc 簽章與上列 SHA-256 均吻合。DXF、DWG 模板與目前固定副本的 SHA-256 符合 [P0-A 取證](V2_PLAN.md#p0-a-取證)。

`.venv/bin/python -B -m unittest discover -s tests -p test_v1_baseline.py -v`，17 PASS、0 FAIL、0 SKIP。live metadata 為 **MOCK／OFFLINE PASS**。現行 live list 回 `NATIVE_METHOD_UNAVAILABLE`，快照需顯式選取。Socket 回應限 4096 bytes，含 LF；另以匿名 socketpair 證實 Python 仍會送出 4097 bytes 的請求，送件上限留待 P1-A。P0-B 未進行新的 AutoCAD 實機驗收。

## P1-A 離線與 Release Build

2026-11-30，`P1_A_IMPLEMENTATION_PASS`。`.venv/bin/python -B -m unittest discover -s tests -v` 通過 33 項（v1 17、v2 16）。測試透過匿名 Socket 及不載入 AutoCAD 的 Objective-C++ wire 測試程式驗證 4095／4096／4097-byte 邊界、分段回應、簽章游標、UTF-8 分頁與 v1 相容。ObjectARX 圖元來源、事件及上下文仍屬實機待驗。

Xcode 16.3、ObjectARX for Mac 2027、x86_64 Release Build 通過。輸出位於 `build/p1-a/products/Release/WriteMVPBridge.bundle`，ad-hoc 簽章通過 `codesign --verify --strict`，執行檔 SHA-256 `397f37412598b3422ced24812998769e9596945d46c1b46ef0a60a261aa98313`。正式路徑原 Bundle 的 SHA-256 與 P0-B 一致。

P1-B 仍須核對 AutoCAD APPLOAD、Codex 全鏈、空白及非空白 DWG、實際變更事件、跨頁無漏無重、busy/modal 與主執行緒耗時。非空白 DWG 狀態為 `P1_B_FIXTURE_PENDING`。

## P1-B 實機驗收

2026-11-30 啟動前檢查。P1-A Commit `d60a2785711509cc68345d74ea5d43b4e29a5bee`。離線 `unittest` 33 項通過。候選 Bundle 的 x86_64 架構、ad-hoc 簽章與執行檔 SHA-256 均符合 P1-A。已安裝的 AutoCAD 2027 版本為 `26.0.60.171`，VS Code Codex Extension 為 `26.1120.50957`。

合成來源 `runtime/p1b_fixture/P1B_Enumeration_Source.dxf` 的 SHA-256 為 `3511fae8fd424f110b2e97c8ec172842ad1b79ebbf667816da49e37e3c1cdaea`。獨立重讀 DXF 已確認 AC1032、毫米、零外部 Xref、Model Space 150 個頂層圖元（LINE 120、LWPOLYLINE 10、CIRCLE 8、ARC 6、INSERT 4、TEXT 2），另有 2 個 Paper Space 對照圖元。轉檔前 Handle、類型與圖層清單保留在私人 runtime，只用於核對合成來源。

操作者以 AutoCAD 2027 轉存的 `P1B_Enumeration_Test.dwg` 為 AC1032，SHA-256 `8b1bfece54a61fef94d125599d0b037f5d59bbf5418e4472305378277d829a9f`。保存後獨立匯出的 AC1032 ASCII `P1B_Enumeration_Reference.dxf` SHA-256 為 `11195f1fc6598e966cf41538bbcc815c1be27caa2630a32cb73f9ae5c19268b3`。Handle、類型、圖層及 Owner 與轉檔前獨立清單逐筆一致，Model Owner 為 `17`。

- 經 APPLOAD 從 P1-A 候選路徑載入成功，同 UID 的私人 Socket 建立。原始空白副本由正式 VS Code Codex Extension 的 `list_entities` 取回 `entities=[]`、`next_cursor=null`，Request ID `f773f57176774cd3b5f8a0019152ec7b`，原生回應 332 bytes。
- 同一 Extension 驗收非空白受控副本。12 頁累計 150 個唯一 Handle，與保存後 DXF 的 Handle、類型、圖層及 Owner 比對零差異。中文圖層及 2 個 TEXT 均正確，2 個 Paper Space 對照圖元皆未進入 Model 清單。首末 Request ID 為 `af1c27ff60434ed3a2d7662f3082e09f`、`7a10449c07fe4a05b21a9551a30c038d`，末頁游標為 null。單頁 99.170–137.960 ms、最大 4061 bytes，list wire 累計 1251.172 ms，含 capability 累計 2077.873 ms。時間為 Socket 往返量測。
- 獨立唯讀 Socket 測試。人工 LINE、Undo、Redo、非核准文件切換、同 Session 關閉重開及受控保存皆使對應舊游標回 `CURSOR_STALE`。人工編輯前及 Undo／Redo 前的 revision 分別為 0、7、28，Redo 後為 53。新請求在暫用圖回 `ACTIVE_DRAWING_MISMATCH`。
- LINE 命令等待輸入時回 `DRAWING_BUSY`。開檔模態對話框期間逾時 5 秒，回 `NATIVE_UNAVAILABLE`，沒有頁面。以 AX 點選圖紙／版面頁籤曾令 AutoCAD 停在 `LITabControl selectTab:` 的巢狀事件迴圈，Socket 逾時。實際指標操作與 Escape 後恢復，重開可以重新查詢。此現象未證實由 Bridge 引起。
- 空白副本首次退出與合成副本一度關閉時觀測到未計畫的 AutoCAD 保存。空白的原始版本可由 SHA 相同的模板與 `.bak` 核對，合成來源與獨立參考檔維持原 SHA。另在已重新開啟的受控副本上以 AutoCAD 正常保存命令單獨驗證保存事件，未啟用 MCP 寫入。

2026-12-01 收尾，`P1_B_LIVE_ACCEPTANCE_PASS`。重啟後補建同 UID 的 0700 私有 Socket 目錄，沿原路徑重新載入同一候選 Bundle。以唯讀方式開啟由原始 fixture 重建的受控副本；新 Native Session 的首／續頁 Request ID 為 `9452ac3b8fd743368f48eb55d16dc56f`、`5bc04ca975ff41e5bc897c87aa6c1e46`。游標的 Session 識別不同，前一 Session 游標由 `f5d93f7e9b78456198401e9d43615c41` 回 `CURSOR_STALE`。AutoCAD 正常退出，Socket 消失，隔離 Code 視窗關閉且臨時 MCP 設定停用。空白 runtime 副本已原子還原並核對 SHA-256 `0293599a757f2c9e24f58cc0f7a0263e5f246ccb6da7d4ad439aa62e17c5b93e`，正式模板、DXF 與兩份 Bundle 的 SHA-256 一致。

## P2-A 離線與 Release Build

2026-12-01，`P2_A_IMPLEMENTATION_PASS`。`.venv/bin/python -B -m unittest discover -s tests -v` 通過 43 項，含既有 33 項及新增 10 項。P2-A 測試涵蓋 MCP 輸入與 native 回應驗證、Objective-C++ wire、4096／4097 bytes 雙向邊界、中文分頁和簽章游標，並以合成 DXF 對照傾斜 OCS、ARC 跨零及 INSERT 變換。擦除、其他 Owner 與跨圖紙案例的離線測試使用模擬資料，SDK 實機行為留待 P2-B。

Xcode 16.3／ObjectARX for Mac 2027／C++17 x86_64 Release 編譯通過。候選位於 `build/p2-a/products/Release/WriteMVPBridge.bundle`，ad-hoc 簽章通過 `codesign --verify --strict`，執行檔 SHA-256 `746244af126403e4afe183d3d835870101e246569efd0a32fd20fba8e060ff15`。編譯保留七項 Autodesk SDK header 大小寫警告與兩項既有 C++ 字元轉換棄用警告。v1 與 P1 候選 Bundle 的 SHA-256 維持原值。

P2-B 待實機比對五種幾何、長折線、Paper／巢狀／擦除 Handle、依賴圖層及中英名稱、同 Handle 跨圖紙、模態拒絕與圖層快取冷啟耗時。

## P2-B 核准副本與原生實機驗收

2026-12-01，`P2_B_LIVE_ACCEPTANCE_PASS`。Xcode 16.3 與 ObjectARX for Mac 2027 的獨立 x86_64 Release 建置、ad-hoc 簽章驗證與 51 項離線測試全數通過。Bundle 位於 `build/p2-b/products/Release/WriteMVPBridge.bundle`，執行檔 SHA-256 為 `ee8a7e9fea750f510349498251c3efc9fc53b385349eaeee16e44339dd96c536`。

- 官方 VS Code Codex Extension 透過 Python MCP 與 Unix Socket 讀取 AutoCAD 2027。核准清單兩頁各取一筆。A、B 為獨立 0600 副本，SHA-256 同為 `8b1bfece54a61fef94d125599d0b037f5d59bbf5418e4472305378277d829a9f`，inode 不同。兩者的 LINE Handle 均為 `37`、Model Owner 為 `17`，文件 token 不同。跨副本的舊游標與 token 分別得到 `CURSOR_STALE` 與 `DOCUMENT_STALE`，錯誤 active 文件得到 `ACTIVE_DRAWING_MISMATCH`。鍵盤切回、關閉重開與新 Native Session 均已驗證失效及恢復讀取。
- 與保存後的 P1-B DXF 逐項核對 A 的 LINE `37`、LWPOLYLINE `AF`、CIRCLE `B9`、ARC `C1`、INSERT `C7`。比對涵蓋 Handle、Owner、圖層、座標、法向、長度、半徑、角度、頂點及 4×4 變換。TEXT `CF` 回摘要與 `UNSUPPORTED_ENTITY_TYPE`。五層分三頁，中文圖層、Handle、旗標、ACI、線型均符合 DXF，回應為 893、907、903 bytes。
- 以唯讀原生輔助探針比對獨立派生 DXF 的 350°→10° ARC、傾斜法向、折線高程與非零 bulge，以及帶旋轉、縮放與非零基點的 INSERT 變換。518 層分 29 頁，核對中文、鎖定、凍結、關閉及 RGB，無漏無重。五層與 518 層首次原生 request/reply 分別約 100 ms、101 ms，包含 Socket 和主執行緒排程。Xref-dependent=true 僅有離線覆蓋。
- 原生負向檢查涵蓋未登錄 ID、額外路徑欄位、未見核准後開啟事件、符號連結、hard link、不安全權限、錯誤檔頭、SHA 變更、同 SHA 原子替換、另存後路徑變更、Paper Space／巢狀 Owner、缺失 Handle、無效或過期游標、4097-byte 請求。舊 Bundle 能力缺失由離線契約測試核對。等待 LINE 首點回 `DRAWING_BUSY`；Save As 模態等待約 5 秒後逾時。一次 AX 點選圖紙頁籤後連線逾時；正常恢復焦點後可再讀取，改用原生文件切換快捷鍵完成切回測試。SDK 讀取沿用主執行緒、Application Context 和唯讀物件生命週期。
- 以官方 Extension 確認 `legacy` 原始固定副本仍回原生空白 Model Space。AutoCAD 正常退出，驗收 VS Code 視窗已關閉、唯讀隔離設定已停用、Socket 已移除。P1-B 來源、參考 DXF、A/B 和固定 runtime 的 SHA 均維持基準。派生登錄已撤銷，兩份主要核准副本留在私人 runtime。

## P3-A LINE 寫入驗收

`P3_A_PARTIAL`。81 項離線測試通過，Xcode 16.3／ObjectARX for Mac 2027 的 x86_64 Release 候選建置與簽章通過。執行檔 SHA-256 為 `2e1a778f4fcd5c879bcf8a662bb8996e693a0c8c4cf46e23bfa24d09ae778a06`，路徑為 `build/p3-a/products/Release/WriteMVPBridge.bundle`。

- Case A 保持 ISO A1 布局。單次請求 `e3786d6b0c054447adb8c00dd5ffbe7f` 提交、解鎖成功，交易及開啟物件數歸零。人工 QSAVE 出現 beginSave、saveComplete，無 abortSave。保存後 SHA-256 為 `803ff38716fe2f165b07d2dbcbf67dfdbafb312a1744c3ab76646e8540690cf8`。重開後原生 get_drawing_info 讀回唯一 LINE `E3E`，Owner `1F`、Layer 0、WCS (0,0,0) → (100,0,0)。重開後獨立 get_entity 逾時。
- **Case A 嚴格 DXF FAIL**。以 AC1032 比對 Baseline、Case_A_Control、Case_A_Reopened。原模板與未寫入控制 DWG 的 SHA-256 相同。按 Handle 核對 192 筆既有圖層、區塊內圖元及 Layout 記錄，另比對區塊定義。三份原始 DXF 的 11 筆 ATTRIB 及 11 筆 ATTDEF 逐欄一致。除新增 E3E，僅 ISO A1 布局的 VIEWPORT `2E`（ID 1）不同。相對 Baseline，兩份匯出的 10/20、12/22、40/41、45 均變動。控制與重開之間 20、22 相同，其餘五欄不同。各版中心與視圖中心重合，高度等於視圖高度。其他紙空間圖元及 Layout 出圖設定未見差異。控制組證實無寫入亦會變動，但匯出時視窗及視圖條件未證實一致，無法排除保存造成的差異或證明出圖等價。逐欄值見私人驗收目錄 `case-a-viewport-2e.json`。
- Case A 補做一次配對對照。同一 AutoCAD 工作階段與視窗先後只讀開啟 legacy-pristine、Approved_Line，保持 ISO A1 布局，未切換頁籤或縮放，以「另存為 AutoCAD 2018 DXF」輸出 Case_A_Pair_Control 和 Case_A_Pair_Reopened。嚴格比較仍失敗，僅 2E 的 10/12（602.710490354 → 730.055993358）、40（602.919308794 → 583.043085789）、41/45（470.417274652 → 454.909198331）有差異。兩份 DWG 雜湊均未變。各自與前次 DXFOUT 比較時數值亦不同，匯出條件不能完全解釋組間差異。
- **Case B PASS**。獨立副本 `p3-line-a` 與來源 SHA-256 同為 `8b1bfece54a61fef94d125599d0b037f5d59bbf5418e4472305378277d829a9f`。唯讀預檢短暫逾時後恢復前景，重驗文件、登錄世代、Revision 0 及已核准幾何。單次 Apply `1b6251a702714bb2aadf0b2a46fb0430`，鎖定、提交、解鎖均為 0，交易及開啟物件歸零。Model 150 → 151，Owner 17、Layer READBACK_EN 新增 LINE `11E`，WCS (12,185,0) → (42,197,0)，長 32.310989 mm。
- 人工 QSAVE 的 beginSave、saveComplete 均符合目標，無 abortSave。保存後 SHA-256 為 `86f26f8fa7e89c52b50a35e0590e73a305484addf2d68c7af199e3c86e153b1a`。關閉並以新 SHA 唯讀登錄，重開核對原 150 筆摘要及 get_entity 11E。獨立另存 Case_B_Reopened.dxf（SHA-256 `5863d8f2a099a789f8ef9b705fa34c6542fb0b632d099a88c61e02a0bdcca641`）對 P1B_Enumeration_Reference.dxf 嚴格核對原 Handle、Owner、圖元指紋、新線、圖層、區塊定義與紙空間通過。另存 DXF 產生的 target_matches=false 事件與 DWG 保存分開。兩案票據及遮斷標記保留，登錄恢復唯讀，AutoCAD 退出，Socket 關閉。完整回歸 81/81 通過。

## P3-B 折線與圓

2026-12-28，`P3_B_PASS`。離線回歸 85/85，含開閉折線、24 點上限、短段、重複封口、平面、圓半徑及外框界限、票據綁定與防重放。x86_64 Release `build/p3-b/products/Release/WriteMVPBridge.bundle` 通過簽章核對，執行檔 SHA-256 為 `d3fe719a529457e8cd089a72c806dd2db542cd243daf6573fa06be011143c8a4`。

兩份獨立 0600 副本均來自 P1-B 的 P1B_Enumeration_Test.dwg，與 P3-A Case B 寫入前基準相同。由 Python MCP 經私人 Socket 與 AutoCAD 2027 ObjectARX 執行。各自取得核准後，在同一文件世代、Revision、登錄與幾何下重驗 Preview，獨立票據各派送一次 Apply。Model Owner 17，圖層 READBACK_EN，單位 mm。

| Drawing ID | WCS XY（Z=0） | Request ID | Handle |
|---|---|---|---|
| p3-poly | 閉合折線 (10,180) → (50,180) → (50,200) → (10,200)，寬度、bulge、高程為 0 | `963a0d81762b4a1e9a456a705a23d9bb` | 11E |
| p3-circle | 圓心 (80,190)，半徑 10 | `a539a299e7a94e4c9ed93d4f19bce4af` | 11E |

- 兩案鎖定、提交與解鎖成功，交易與開啟物件歸零。人工 QSAVE 後，折線記錄一組、圓記錄三組符合目標的 beginSave → saveComplete，無 abortSave。圓最後一組發生在關閉時，前兩次保存的雜湊分別與當時的後續備份相符。以最後保存的 SHA 重新登錄為唯讀。圓的重開檢查中斷後改用新工作階段完成，無重送。
- 兩案均由 150 增至 151，重開後原生 get_entity 與保存前讀回一致。Handle 僅在各自圖紙內識別。另存 AutoCAD 2018 DXF 與 P1B_Enumeration_Reference.dxf 嚴格比較，各保留 159 筆既有圖層及圖元記錄，Handle、Owner、指紋、區塊定義、紙空間一致，僅新增指定圖元。未豁免 VIEWPORT。
- 私人證據在 `runtime/p3b_acceptance/{poly,circle}/`。保留一次性及週期標記，登錄恢復唯讀，Socket 關閉。P3-A Case A 的 2E 差異仍為 FAIL，交 P5。

## P4 圖元編輯

2026-12-28，`P4_PASS`。95/95 離線測試通過。ObjectARX 2027 x86_64 Release 位於 `build/p4/products/Release/WriteMVPBridge.bundle`，簽章驗證通過，執行檔 SHA-256 為 `e60ab00cf70ce49b749e72da15f6371c2a47e0fa7e03a5954c6ceb68002582f1`。沿用 P1-B 來源及獨立參考 DXF。兩份 0600 私人副本分別取得核准，核對同一文件、Revision、圖層與幾何後各執行一次 Apply。

| Drawing ID | Model Space 操作 | Request ID | 嚴格 DXF |
|---|---|---|---|
| p4-move | LWPOLYLINE AF，READBACK_EN，WCS 位移 (20,100,0) mm | `70ed5b63ac8848b8a975267eabbc6b29` | 僅 AF 的三組 10/20 由 (0,70)、(3,75)、(6,70) 改為 (20,170)、(23,175)、(26,170) |
| p4-layer | ARC C1，READBACK_EN → 中文-輪廓 | `2105ba4c04f344c089bb04c9261c3007` | 僅 C1 的 8 改為目標層，圓心 (0,105,0)、半徑 3、15° 至 145° 不變 |

- 兩案均保留原 Handle、Owner 17 及 150 筆 Model 圖元，鎖定、編輯、提交、解鎖成功，交易及開啟物件歸零。人工 QSAVE 後，各觀測兩組符合目標的 beginSave → saveComplete，無 abortSave。各只有一筆 edit_attempt 與 edit_apply。按最後保存 SHA 唯讀登錄並重開，get_entity 與提交後讀回一致。
- 唯讀另存整圖 AutoCAD 2018 DXF。依既有九位小數指紋，僅對基準目標圖元的指定群組碼計算預期值，不以 ezdxf 的 translate 重建預期圖元，避免引入基準沒有的 38 與 210/220/230。兩案各 158 筆其餘圖層及圖元記錄不變，獨立比對圖層表、區塊定義、紙空間通過。未套用 VIEWPORT 例外。
- 四種曲線均通過原生平移 Preview。INSERT、缺失 Handle、同層及不存在圖層均實機拒絕。兩種操作的交易失敗與票據重放由離線模擬覆蓋，未在實機注入交易故障。平移重開時唯讀列舉曾收到不完整回應，恢復前景後成功，未重送寫入。
- 原圖與模板 SHA 未變，登錄恢復唯讀，AutoCAD 已退出，Socket 已移除。驗收資料在私人 `runtime/p4_acceptance/{move,layer}/`，票據及週期標記保留。

## P5 整合驗收

以 `fff06f6f5331` 的正式程式在 Intel Mac、AutoCAD 2027 執行。離線 unittest 95/95。x86_64 Release 以正式路徑 APPLOAD，codesign 嚴格驗證通過。執行檔 SHA-256 `52c348b35e6a23f0d1d741e75734c2000030bf73d22260ab55ede9189995123e`。編譯有 SDK 標頭大小寫及已棄用字串轉換警告。

**固定圖仍為 FAIL**。沿用 P3-A 配對，未重寫。ISO A1 布局、Owner 1B、VIEWPORT 2E、ID 1。Control SHA-256 `fe3b3656710059ce3da5e68fdbb66104c791caf1d737c4c1f1dea35f9a0cc078`，Reopened `9f76de815eaa70a8bce1b1b5a96c9239f434de0cad7c7b928e84194284d1e36f`。同條件仍有前述 10、12、40、41、45 差異。中心及紙面尺寸變化未證明不影響出圖。保留失敗案例及獨立基準，不擴大任何例外。

**v2 非空副本**。從 P1-B 的 150 筆 DWG 建立獨立私人副本 `p5-integration`。以保存後 Reference DXF 起算，逐次使用上一輪通過的 DXF。保持 Model，人工保存、確認相符保存事件、關閉後依新 SHA 唯讀登錄、重開查詢 Handle，再匯出 AutoCAD 2018 DXF。每筆的核准、原生 Request ID、交易、文件世代、重開與表頭逐欄差異留在本機。每次確認完整對帳並停止 Bridge 後才移存該週期兩個 pending 標記。保留永久消耗及嘗試記錄。

正式專案 Codex app-server 在專案工作階段實際列出七項唯讀工具，`get_drawing_info` 經 MCP 與 Bridge 返回正確的 live 路徑及原生來源，Request ID `c90490cbedd247daa81df607c9d761ea`。未重測 VS Code 畫面。預檢及分頁曾遇逾時或不完整回應，回到前景後經唯讀重查成功，無寫入重送。平移讀回檢查一度沿用 P4 的 Y 位移 100，修正私人檢查程式為本次核准的 90，唯讀重查及獨立 DXF 均符合。

| 操作與預期（WCS mm，Z=0） | Handle | Model 筆數 | 相符保存事件組數 | 重開與嚴格 DXF |
|---|---|---:|---:|---|
| LINE (12,185) → (42,197) | 11E | 151 | 2 | PASS |
| 閉合零寬折線 (50,180)、(70,180)、(70,200)、(50,200) | 131 | 152 | 4 | PASS |
| 圓 (90,190)，半徑 10 | 152 | 153 | 2 | PASS |
| 折線平移 (20,90) | AF | 153 | 2 | PASS |
| 圓弧 READBACK_EN → 中文-輪廓 | C1 | 153 | 2 | PASS |

**P5 非空圖全序列嚴格 PASS**。五個獨立核准各有一次 attempt、一次提交，解鎖及交易資源回復均成功。各輪保存事件成對、目標相符、沒有 abortSave。表中組數為觀測事件，不能據此推斷人工操作次數。第五輪於人工保存後中斷，恢復時核對磁碟 SHA、唯讀登錄及原請求標記，未重送或重存。Codex 直接以 MCP 讀回 C1（Request ID `503e4a27137642babe6fe7c071189c19`），同一文件世代 12 頁共 153 筆。最終 DWG SHA-256 `a523243ed6c844f925ca694396e1b10bbed3f64b0f0d5f9835a80f04ea796e82`。

各輪以 AC1032、毫米及九位小數正規化比較 Handle、Owner、圖元標籤（含匯出的 XDATA 及延伸參照）、圖層、普通區塊定義、紙空間及 Layout 設定。新增只多指定圖元。AF 只變三組 10/20，C1 只變 8。表頭逐欄前後值見本機 `runtime/p5_acceptance/1` 至 `5` 的 `strict.json`。各輪版本 GUID、保存時間與使用時間變更，HANDSEED 依序 128 → 13B → 15C → 16F → 181 → 193。前兩輪 EXTMAX 的 Y 隨新幾何由 142.5 增至 197、200。無其他解析出的表頭差異。模板、快照與非空來源 SHA 不變。此範圍不含全 DWG 二進位等價或實際出圖比對。

部署只需正式 Bundle。P1–P4 候選、舊版固定橋接及 P3 診斷版路徑僅供追溯，舊產物不再作為執行相依。保留永久消耗、原生嘗試、交易及保存證據。
