# 操作指南

## 準備

使用 Intel macOS、AutoCAD for Mac 2027、VS Code Codex Extension 及 Python 3.13。正式部署固定於 `/Users/user/Documents/AutoCAD_MCP`，與 Bridge 編入的白名單一致。

Git 版本包含 Xcode 工程與原始碼。Bundle 和範例 CAD 由操作者在本機準備。若已有核准的本機 Bundle，可沿用。重建需使用 Xcode 16.3 及位於 `/Library/Developer/Autodesk/ObjectARX 2027` 的官方 SDK。在正式工作樹根目錄執行：

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project src/objectarx/WriteMVPBridge.xcodeproj \
  -target WriteMVPBridge -configuration Release ARCHS=x86_64 \
  SYMROOT="$PWD/build/products" OBJROOT="$PWD/build/objects" build
```

將 Release 產物放至 `build/WriteMVPBridge.bundle` 並核對簽章。自 Git 取得工作樹後，從核准的本機來源提供下列檔案並核對 SHA-256：

| 本機路徑 | SHA-256 |
|---|---|
| `examples/Line_Template.dwg` | `0293599a757f2c9e24f58cc0f7a0263e5f246ccb6da7d4ad439aa62e17c5b93e` |
| `examples/Baseline.dxf` | `d0ff990ded28f44cf0ebfdb27e3e7eb3f89deb5ff20c85cc9f2725a77439acd9` |

DWG 範例提供空白 Model Space 和固定來源。DXF 用於離線快照及比較。準備執行環境：

```sh
python3.13 -m venv .venv
.venv/bin/python -m pip install -r config/requirements.txt
.venv/bin/python -I -B config/prepare_runtime.py
```

準備程式以 0600 建立固定測試副本 `runtime/Approved_Line.dwg`，並保留任何已存在的副本。它同時準備 0700 的 Socket 目錄與私人診斷檔。執行期資料由版本控制排除。

## 啟動與讀取

1. 登錄獨立副本後，先在 AutoCAD 開啟暫用空白圖。
2. 透過 APPLOAD 載入 `build/WriteMVPBridge.bundle`。如有安全提示，以正常授權流程決定是否單次載入，然後關閉 APPLOAD 對話框。再開啟已登錄的副本，核對完整路徑。
3. 在隔離 VS Code 工作區將 [設定範本](../config/codex-mcp.toml) 加入本工作區的 `.codex/config.toml`，由 Codex Extension 載入。以 `codex mcp get autocad-mcp` 確認七項唯讀工具及 `--live`。重新載入工作區後，依序用 `list_approved_drawings`、`select_drawing` 核對 ID 與目前文件。
4. 呼叫 `get_drawing_info(source=live, drawing_id=已登錄ID)`，核對 `path`、`live=true`、`native_source=autocad_objectarx`。快照查詢可指定 `source=snapshot`。

## v1 固定 LINE 相容流程

1. 僅開啟 `runtime/Approved_Line.dwg`，保持保存時的 Layout。目標為 Model BTR，不必切換頁籤。操作者先確認圖紙可寫、`INSUNITS=4`、Model Space 為空、完整路徑正確，並離線核對當前磁碟 SHA-256。使用已核准的獨立副本。
2. 操作者用專屬的一次性核准建立 `runtime/write-approval.json`（0600、私人 regular file、單一硬連結，排他建立）。下列為**欄位格式**，SHA 與到期時間由操作者依本次核准填寫。

   ```json
   {
     "operation": "draw_line",
     "arguments": {
       "target_dwg": "/Users/user/Documents/AutoCAD_MCP/runtime/Approved_Line.dwg",
       "space": "Model",
       "layer": "0",
       "start_wcs": [0, 0, 0],
       "end_wcs": [100, 0, 0]
     },
     "expires_at_unix": 0,
     "dwg_sha256": "<已核准 DWG 的 SHA-256>"
   }
   ```

3. 只在本次隔離設定的 `args` 加入 `--enable-write`，在 `enabled_tools` 加入 `draw_line`。使用與核准完全相同的參數呼叫一次，保存 Request ID 與 Handle。既有的 `write-approval.consumed` 或 `write-approval.native-attempt` 表示該 runtime 有歷史寫入，保留標記和證據。
4. 在 QSAVE 前執行一次 `get_drawing_info(source=live, drawing_id=已登錄ID)`，檢查唯一 LINE 與 `runtime/qsave-diagnostics.jsonl` 的交易、解鎖結果。只有回應、資源及圖元狀態均確認後才在 AutoCAD 保存。若有錯誤或結果不明，停止寫入並保留現有證據。
5. 需要驗證時，在 AutoCAD 重開 DWG，讀取相同 Handle，再將圖紙匯出為獨立 AutoCAD 2018 ASCII DXF。離線驗證命令為 `.venv/bin/python -I -B src/mcp/verify_line.py /absolute/path/to/export.dxf HANDLE`。此命令保留嚴格比較。

## 正常退出

關閉測試圖紙並正常退出測試 AutoCAD。停用隔離設定及其 MCP 程序，確認該次 Socket 消失。保留有價值的執行期證據於專案外的獨立封存位置。


## 操作者登錄唯讀 DWG 副本

執行 `.venv/bin/python -I -B config/prepare_runtime.py` 準備私人目錄。操作者把經確認的獨立副本置於 `runtime/drawings/<drawing_id>.dwg`，設為 0600，從可信來源核對 SHA-256。登錄與撤銷分別執行：

```sh
.venv/bin/python -I -B config/prepare_runtime.py --register <drawing_id> <sha256>
.venv/bin/python -I -B config/prepare_runtime.py --revoke <drawing_id>
```

先載入 Bridge，再由操作者在 AutoCAD 手動開啟該副本並設為 active，建議以 AutoCAD 的唯讀模式開啟。以 `list_approved_drawings` 查目錄，再用 `select_drawing` 取得圖紙身份。每次傳入明確 `drawing_id`，可同時帶回 `document_token` 驗證文件世代。目錄更新或磁碟檔替換後應重跑核准流程並重開圖紙。P2 隔離期間一律以唯讀啟動，結束時關閉驗收圖紙並退出 AutoCAD。

## 一次性 2D 圖元新增與編輯

由操作者比較獨立副本與可信來源的 SHA-256，再執行 `.venv/bin/python -I -B config/prepare_runtime.py --register-write <drawing_id> <sha256>`。掛載新登錄世代後，先載入 Bridge，再手動以可寫模式打開該副本。正式設定預設唯讀。隔離設定才可加入 `--enable-write` 和 `apply_operation`。同一 MCP 行程先呼叫 `preview_operation`，核對圖紙、圖層及操作。LINE 核對起終點與長度，LWPOLYLINE 核對有序頂點及 closed，CIRCLE 核對圓心與半徑。折線不重複首點。編輯前以同一 drawing_id 的 get_entity 核對 Handle、Owner、類型及來源圖層。平移核對 delta_wcs 和全部前後座標，換層核對目標圖層記錄與幾何不變。重開後應保留原 Handle 及 Model 數量。

操作者以 0600 和排他建立的方式在 `runtime/approvals/<preview_id>.json` 寫入 `preview_id,drawing_id,document_token,revision,dwg_sha256,operation,arguments,expires_at_unix`，本次驗收的票據至多 120 秒，且不晚於 Preview 到期時間。票據中的圖層名採原生 Preview 回傳值。核准後呼叫一次 `apply_operation`。核對回傳 Handle、唯讀讀回與 `qsave-diagnostics.jsonl` 中同一 Request ID 的提交和解鎖，再由操作者執行 QSAVE。

確認保存事件後關閉圖紙，以保存後 SHA 重新登錄為唯讀，再重開並比對 Handle 及獨立 DXF。若完成所有對帳且需對同一副本再寫，操作者應在 Bridge 與 MCP 停止後，先把該週期的 `.pending` 與 `.native-pending` 連同保存證據移入私人歸檔，保留核准票據和各 Preview 的 `.consumed`、`.native-attempt`，再以新基準重新授權。結果不明的週期繼續保留兩個遮斷標記。

## 正式路徑驗證及回復

在專案根目錄用 `codesign --verify --strict build/WriteMVPBridge.bundle`、`lipo -archs build/WriteMVPBridge.bundle/Contents/MacOS/WriteMVPBridge` 及 `shasum -a 256 build/WriteMVPBridge.bundle/Contents/MacOS/WriteMVPBridge` 核對當次本機產物。設定與 Bridge 不依賴歷史驗收目錄。先在受信任的專案工作區啟動 MCP，等 AutoCAD 完成開檔再查詢。若列舉失敗，捨棄未完成頁，確認同一文件仍閒置且無對話框，最多兩次唯讀重試。派送寫入後若不確定結果，保留證據並停用寫入，不重送、不自動保存。

回復時停止隔離服務，保留登錄、票據及標記。確認沒有待對帳變更後正常退出 AutoCAD，確認 Socket 消失。從已驗證版本的來源重新建置、核對並替換正式 Bundle，搭配同版本 Python，使用唯讀設定重新驗證。不得以舊版程式繞過未結案週期。
