# 驗收

歷史實機驗收日期為 2026-11-29。

**最終功能驗收 `PASS_WITH_DOCUMENTED_VIEW_STATE_EXCEPTION`**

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
