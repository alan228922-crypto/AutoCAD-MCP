# 架構

```mermaid
flowchart LR
    A["VS Code Codex Extension"] -->|"MCP stdio"| B["Python MCP"]
    B -->|"Unix Socket · JSON · Request ID"| C["ObjectARX Bridge"]
    C -->|"主執行緒 · 活動文件"| D["AutoCAD DWG"]
```

- `src/mcp/server.py` 定義 MCP 工具 Schema、固定 DXF 快照、核准檔驗證和消耗標記。快照及幾何驗證重用同目錄的 `readonly_dxf`。
- `src/mcp/socket_client.py` 提供正式入口和寫入前核對。`socket_transport.py` 處理 Socket 連線、Request ID 配對及原生讀取回應驗證。
- `src/objectarx` 保留 Xcode 專案、Autodesk SDK 設定與原生 Bridge。它在 AutoCAD 主執行緒核對實際 MDI 文件路徑，鎖定文件，在交易內建立或編輯一個圖元，再記錄提交與解鎖狀態。
- `get_drawing_info` 支援原生即時或明示的固定 DXF 快照。`list_entities` 在 v1 Bundle 上支援固定快照的 LINE、INSERT 與 VIEWPORT。P1-A 的 v2 Bundle 加入原生 Model Space 摘要。`draw_line` 要求啟動時明確啟用寫入並持有有效的單次核准。

v2 以 drawing_id 解析私人登錄表，副本限於 `runtime/drawings/<id>.dwg`。預覽與 Apply 綁定同一 MCP 行程、文件世代、登錄世代、Revision、SHA 及精確操作。保存後先重新登錄唯讀，再以新的文件身份核對原 Handle。v1 相容固定目標是 `/Users/user/Documents/AutoCAD_MCP/runtime/Approved_Line.dwg`。Python 與原生端均驗證完整路徑。寫入前核對私人 runtime（0700）、獨立 DWG 和核准檔（0600）、SHA-256、期限、操作與幾何。Python 在派送前建立排他的消耗標記，原生端另建立排他的執行標記。

Socket 位於 `/private/tmp/autocad-mcp-<uid>/native.sock`，父目錄 0700、端點 0600，僅接受同 UID。每個請求與回應限 4 KiB。正常退出移除原生端建立的 Socket。原生方法採白名單，Python 提供的快照列舉不經原生端。

## v2.0 工程契約

以下為 P0-A 設計。分期、現有模組改動與實機門檻見 [v2 實作計畫](V2_PLAN.md)。正式目標為 Intel x86_64、Xcode 16.3、ObjectARX for Mac 2027、Python 3.13 及現有 `config/requirements.txt`。保留原生 `get_drawing_info`、固定快照及歷史固定 LINE 工具與嚴格驗證器的相容路徑。v2 支援 Model Space 頂層圖元列舉、五種圖元詳情、Handle、圖層、核准副本、單筆新增及平移與換層、操作者 QSAVE 與重開驗證。

v2 的排除範圍包含任意路徑與自動切圖、原圖修改、遠端或網路檔案、Paper Space 與區塊定義寫入、巢狀圖元編輯、Xref 修改、新增 ARC 或 INSERT、3D 寫入、任意命令、圖層建立、刪除、批次交易及自動保存。快照保留其原有 Paper Space 查詢。

### 版本與傳輸

- 保留現有單連線單請求、UTF-8 JSON 加 LF、`{id,method,params}` 與 `{id,success,data}`。ID 是 32 位小寫 hex，每次交換獨立。P1-A 新增 `v2.capabilities`（空 params）及 `v2.list_entities`。能力回應為 `protocol:2`、`max_frame_bytes:4096` 和 v2 方法清單 `methods`。Python 每次 live list 前探測對端，舊 Bridge 的 `METHOD_NOT_ALLOWED` 或缺少支援版本／方法回 `NATIVE_METHOD_UNAVAILABLE`。
- `wire.h::kMaxFrame=4096` 同時限制請求與回應，含最後 LF。Python 在送件前量測 UTF-8 bytes，送完後關閉寫端。原生 v2 請求在 LF 後等到 EOF 才派送，舊 v1 客戶端仍可在 LF 後直接等回應。可辨識的多幀原生請求、額外的回應資料、無效 UTF-8 及不完整資料皆拒絕。原生 listener 最多接收 4097 bytes，保留分段讀取和送出進度。以完整 envelope 的實際 UTF-8 bytes 裝頁，JSON 跳脫、中文字、ID 和游標均計入。單項放不下回 `ITEM_TOO_LARGE`，請求超限回 `FRAME_TOO_LARGE`，原生可辨認 ID 時回同 ID 的精簡錯誤。
- 現有 endpoint 檢查、0700／0600、同 UID peer 檢查、`SO_NOSIGPIPE` 和依 inode 清除端點繼續適用。Python 檢查連線後的 peer UID。此邊界以本機操作者帳號與其核准資料可信為前提，同 UID 仍能直接接觸其檔案。
- 既有 listener 每 50 ms 主 run loop tick，原生連線期限 2 s，Python Socket 5 s，Codex 設定 12 s。P1 對單次 live list 限 256 個迭代項及目標 25 ms 掃描／序列化工作預算，任一先到即結頁。單次 SDK 呼叫可能超過預算，P1 記錄實測時間。大型圖紙以主動分頁完成。v1 圖紙資訊原本完整計數，v2 metadata 不為回傳總數而全圖掃描。
- MCP live 成功統一外加 `source:"autocad_live"`、`native_source:"autocad_objectarx"`、`live:true`、`request_id`。live 故障回明確錯誤，快照只由 `source:"snapshot"` 明示選取。新原生 `params` 依下列 MCP 欄位傳送，移除 Python 處理的 `source`、`layout`、`offset`，補上正規化預設。無分頁的寫入以外層 Request ID 與已核准預覽識別。MCP 錯誤為 `is_error:true` 與 `{code,message}`，寫入有派送時附 `request_id`。v2 原生失敗 `data.error` 以穩定代碼透傳，詳細 SDK 狀態留診斷。Python 與原生各自驗證方法、欄位、型別及範圍，Python 另驗證回應與請求、目標、Handle 和操作相符。

### 唯讀介面

MCP 名稱與欄位如下。物件欄位採封閉 schema。所有圖元操作限定 `space:"Model"`，live `layout` 如省略即為 `"Model"`。圖紙的 `active_layout` 可為任一頁籤。P1 的 `drawing_id` 固定為 `"legacy"`，P2 加入登錄 ID。舊唯讀簽名省略 `drawing_id` 時只指向 legacy。使用其他副本的所有請求均明示 ID。

| 工具 | 輸入 | 核心回傳 |
|---|---|---|
| `get_drawing_info` | `source?`, `drawing_id?`, `document_token?` | 顯式指定 `drawing_id` 時使用 v2 live，增加 `drawing_id,document_token,revision,model_owner_handle,active_layout`，以及既有 `name,path,layout,insunits,writable,dbmod`。登錄圖另回 `registry_generation`。相容路徑保留舊 `model_space.entity_count/single_line`。v2 即時計數由列舉累積 |
| `list_entities` | live `source?,layout?,drawing_id?,types?,limit?,cursor?,document_token?` | `drawing_id,path,document_token,revision,space,model_owner_handle,entities,next_cursor`，列項 `{handle,owner_handle,type,layer}`。省略 `types` 時包含全部頂層存活圖元，無有效 DXF 名稱時以 `UNKNOWN` 摘要呈現。提供 `types` 時為五種支援類型的非空、去重集合。快照保留舊 `layout,offset,limit,total`。live 的 `offset:0` 相容首頁，offset 與 cursor 同傳回 `INVALID_ARGUMENT`，非 Model layout 回 `UNSUPPORTED_LAYOUT` |
| `get_entity` | `drawing_id,handle,vertex_limit?,cursor?,document_token?` | `drawing_id,path,document_token,revision,space,model_owner_handle,entity`。entity 包含摘要欄位、geometry 和 geometry_error。未知或非標準類型回摘要、`geometry:null`、`geometry_error:"UNSUPPORTED_ENTITY_TYPE"`。僅 LWPOLYLINE 接受頂點分頁欄位 |
| `list_layers` | `drawing_id,limit?,cursor?,document_token?` | `drawing_id,path,document_token,revision,layer_table_handle,layers,next_cursor`。列項含 `handle,name,is_off,is_frozen,is_locked,is_dependent,usable_for_write,linetype,color_aci,true_color`。RGB 用三個 0–255 整數，與 ACI 互斥，未使用的欄位為 null。四個限制旗標均為 false 時 `usable_for_write` 才為 true |
| `list_approved_drawings` | `limit?,cursor?` | `drawings:[{drawing_id,name,writes_allowed,status}],registry_generation,next_cursor`。目錄版本變更使游標失效 |
| `select_drawing` | `drawing_id` | 核對操作者已手動開啟且目前 active/current 的副本，回 `get_drawing_info` 的 v2 欄位。選擇結果由後續工具顯式傳 ID，沒有可被另一 MCP 呼叫覆寫的全域目標 |

- 可用 `document_token` 限制一次查詢必須屬於先前選定的文件世代。切換、重開或另存造成 token 過期時回 `DOCUMENT_STALE`，續頁則沿用簽章游標的作用域。
- `limit` 和 `vertex_limit` 為整數 1–100，預設 20，實際頁長受 byte 預算限制。所有分頁以 `next_cursor:null` 表示結尾。篩選後本頁可沒有列但有前進游標。空 Model Space 回空列與 null。4 KiB 放不下下一列時，該列延到下一頁。下一頁若仍裝不下單列才回 `ITEM_TOO_LARGE`。
- Model Space 採 BTR iterator 原生順序。游標綁定 Bridge 實例、`drawing_id`、文件世代、revision、查詢方法與正規化篩選，記錄最後已掃描的 Handle。續頁在本次 callback 重開 BTR，解析最後 Handle，`seek(id)` 後從下一項開始。類型篩選不變更游標順序。圖層依 Handle 數值遞增，在 P2 對當前 revision 建立有界的純資料清單，最多 4096 層。超出回 `LAYER_LIMIT_EXCEEDED`。核准副本依 ID ASCII 排序。折線以頂點索引續頁，綁定同一圖元 Handle。游標為 Bridge 簽章的不透明字串，10 分鐘有效，查詢條件不符回 `INVALID_CURSOR`，revision、文件、Bridge 實例變更或逾期回 `CURSOR_STALE`。快照 offset 沿用既有方式。
- Handle 接受 1–16 位非零 hex，輸出大寫且無前導零。原生使用 `db->getAcDbObjectId(id,false,handle,0)`，排除無效／已擦除／跨 DB 物件，開啟後檢查 `ownerId()==modelId`。找不到或擦除回 `ENTITY_NOT_FOUND`，其他空間或區塊回 `ENTITY_OUTSIDE_MODEL`。Handle 只在特定 DWG 內有意義。AutoCAD ObjectId、指標與資料庫物件引用留在原生端。
- P2-A 的 MCP 新工具當時只接受 `drawing_id:"legacy"`，對應 `v2.get_entity`、`v2.list_layers`，由 Python 先探測 Bundle 能力。圖層游標綁定 LayerTable Handle 與上頁最後一筆 Handle，折線游標綁定圖元 Handle 與下一個頂點索引。兩種游標共用 P1 簽章格式並有各自的方法識別。
- Bridge 用隨機 `document_token` 表示一次 active 文件世代，用單調 `revision` 表示該世代的變化。以文件／資料庫及既有儲存 reactor 觀測 append、modify、erase、undo/redo、切換、關閉、開啟及保存。保存與文件上下文失效時旋轉 token。對觀測無法證明安全的狀態保守失效。P1 實測迭代 seek、reactor 失效訊號與高圖元數耗時，P2 實測切圖、重開及同 Handle 跨副本。各 callback 結束釋放 iterator 與已開物件，revision 變更時禁止發佈該頁。
- P1-A 將方法、`legacy` 及 Model 固定在游標用途，HMAC-SHA256 綁定 Bridge 實例、文件世代、Model Owner、revision、types 與最後已掃描的 Handle。原生使用單調時鐘判定 10 分鐘效期。Legacy 目標首次成功核對時記住磁碟檔身份，之後發現替換則拒絕，並以文件事件及成功保存事件管理身份。P1-A 採直接檢查 main thread、application context、active/current、quiescent 及 AppKit modal window。首次綁定前的同路徑檔案替換仍須由操作者保管核准副本，P2 的副本開啟綁定另有較嚴格契約。

### 座標與幾何

使用 DWG 繪圖單位，`insunits` 僅標示單位。live 讀取保留既有 OCS、角度、非標準法向與高程，所有回傳數值需有限。以下欄位屬 `geometry`。

| 類型 | 讀取欄位與座標 |
|---|---|
| LINE | `start_wcs,end_wcs,length,normal_wcs,thickness`，以 `AcDbLine` 讀取端點和三維距離 |
| LWPOLYLINE | `closed,elevation,normal_wcs,thickness,constant_width,vertex_count,vertex_offset,vertices,next_cursor`。逐點 `{xy_ocs,point_wcs,bulge,start_width,end_width}`，以 `AcDbPolyline::getPointAt` 的 2D／3D overload 與寬度、bulge getter 讀取，無適用的固定寬度傳 null |
| CIRCLE | `center_wcs,radius,normal_wcs,thickness` |
| ARC | `center_wcs,radius,normal_wcs,thickness,start_rad_ocs,end_rad_ocs,sweep_rad`，角度繞 OCS 法向，讀取實際 sweep，跨零不以單純角度相減推測 |
| INSERT | 一般 `AcDbBlockReference` 的 `block_name,insertion_wcs,normal_wcs,scale_xyz,rotation_rad_ocs,is_xref,is_dynamic,block_to_wcs`。4×4 `blockTransform()` 依矩陣列輸出，乘以直欄齊次座標，把區塊定義座標轉到 WCS。取實際引用的 BTR 名稱，可為匿名名稱。屬性、巢狀圖元與 Xref 內容不展開。MINSERT、proxy 或其他非標準衍生類型以摘要呈現 |

DXF 的 ARC、CIRCLE、INSERT 中心或插入點可能以 OCS 儲存。驗證轉換遵循 Autodesk 任意軸規則。原生點、DXF 點與 UCS 各自保留其座標標記，角度比較先將 DXF 的度轉成弧度。 [Autodesk OCS](https://help.autodesk.com/cloudhelp/2024/ENU/AutoCAD-DXF/files/GUID-D99F1509-E4E4-47A3-8691-92EA07DC88F5.htm) · [任意軸演算法](https://help.autodesk.com/cloudhelp/2024/ENU/AutoCAD-DXF/files/GUID-E19E5B42-0CC7-4EBA-B29F-5E1D595149EE.htm) · [ObjectARX 2027 ARC](https://help.autodesk.com/cloudhelp/2027/ENU/OARX-RefGuide/files/OARX-RefGuide-__MEMBERTYPE_Methods_AcDbArc.html) · [DXF INSERT](https://help.autodesk.com/cloudhelp/2024/ENU/AutoCAD-DXF/files/GUID-28FA4CFB-9D5E-4880-9F11-36C97578252F.htm)

### 核准副本與文件狀態

1. P2 用固定私人目錄 `runtime/drawings/`（0700）和操作者維護的 `runtime/approved-drawings.json`（0600）擴充 v1 固定路徑。登錄格式為 `{"version":1,"drawings":[{"device":"16777232","drawing_id":"sample-2d","inode":"123","sha256":"<64 hex>","writes_allowed":false}]}`，最多 64 項，ID 唯一且符合 `[a-z0-9][a-z0-9-]{0,47}`，`legacy` 保留。唯一對應路徑為固定根下的 `<drawing_id>.dwg`。操作者在 MCP 之外準備並核對私人獨立副本，由準備工具以原子替換寫入登錄。世代綁定登錄內容與該檔案身份，任何登錄更新會使已有游標與副本開啟證據失效。清單的 `registered` 表示登錄存在，實際磁碟身份在每次圖紙查詢時核對。登錄預設唯讀。P3-A 允許操作者對私人副本明確設置 `writes_allowed:true`，每次寫入仍須獨立核准。工具與原生請求只接受 ID。
2. Python 與原生獨立驗證根目錄及檔案身份。受控目錄以 directory FD 與 `openat`／`O_NOFOLLOW` 錨定，檢查本機 regular file、同 UID、0600、單一 hard link、`AC1032`、大小不超過 32 MiB 及讀取前後 `dev/ino/size/mtime/ctime`。拒絕符號連結、路徑替身、缺檔、非登錄、命令忙碌、modal、未命名、正在保存或 active/current 不一致。以規範路徑與磁碟檔身份核對已開文件，對失去來源關聯的 rename、replace、Save As 旋轉文件世代，要求重開或重新核准。以當前核准登錄及磁碟身份判定，P2 需在 Bridge 已載入後觀測核准圖紙的開啟並建立檔案身份綁定。Bridge 以成對的 `beginDwgOpen` 與 `endDwgOpen` 核對磁碟身份並綁定該資料庫。Bridge 載入時已打開的副本須由操作者關閉重開。主動保存會撤銷該次開啟證明。僅以目前 MDI 路徑及當下磁碟 stat 無法證明已開 DB 來自該檔案。QSAVE 替換 inode 僅能在有 `saveComplete` 證據且重新驗證同一路徑後接受。保留 v1 固定目標的相容流程。
3. live 讀取容許非空、唯讀、未保存的既有文件內容，只要文件身份及 quiescent context 可確認。v2 寫入限定已登錄的副本、Model 頁籤、可寫、登錄允許寫入、`INSUNITS=4`、`DBMOD & ~24 == 0`。非空是正常條件，既有圖元與圖層保留。存在其他未保存的資料庫、圖層、系統變數或欄位修改時回 `UNSAFE_DRAWING_STATE`。每次保存週期允許一筆未保存的 MCP 寫入，沿用 v1 的乾淨磁碟基準；下一筆需先由操作者 QSAVE 並驗證，再重新預覽和核准。DBMOD 為輔助旗標，另外比對文件世代、revision 與 SHA-256。 [Autodesk DBMOD](https://help.autodesk.com/cloudhelp/2025/ENG/AutoCAD-Core/files/GUID-E255E808-2D48-4BDE-A760-FFEA28E5A86F.htm)

### 預覽、核准與寫入

v2 提供 `preview_operation(drawing_id,operation,arguments)` 與 `apply_operation(drawing_id,preview_id)`。P3 支援 `create_line`、`create_lwpolyline`、`create_circle`。P4 支援 `move_entity` 與 `set_entity_layer`。Preview 可在唯讀啟動使用，Apply僅在 `--enable-write`、Codex 工具白名單與原生核准全部成立時啟用。以下為 `operation` enum 與封閉 `arguments`，操作空間一律 Model。

| 操作 | 輸入 | ObjectARX |
|---|---|---|
| `create_line` | `layer,start_wcs,end_wcs` | `AcDbLine` |
| `create_lwpolyline` | `layer,vertices_wcs,closed` | `AcDbPolyline::addVertexAt` 接收平面 OCS 2D 點；此寫入平面下 XY 與 WCS 相同 |
| `create_circle` | `layer,center_wcs,radius` | `AcDbCircle` |
| `move_entity` | `handle,delta_wcs` | `transformBy` 的純平移矩陣 |
| `set_entity_layer` | `handle,layer` | `setLayer(layerId)` |

- 新增與平移的點／向量皆為長度 3 的數字陣列，WCS XY、Z 精確 0、法向 +Z、厚度 0，拒絕布林、NaN、Inf。每分量絕對值 ≤1e9。LINE 長度與非零平移量 ≥1e-8，CIRCLE 半徑 1e-8 至 1e9，圓的 XY 界限亦須在 ±1e9。折線 2–24 頂點，閉合至少 3，連續點／閉合段距離 ≥1e-8，首尾不得重複，僅以 closed 布林旗標封口，bulge、寬度與高程均為 0。wire byte 上限仍須成立。P4 支援既有 LINE、LWPOLYLINE、CIRCLE、ARC 的 WCS XY 平面圖元。既有折線可保留 bulge 與寬度，編輯上限 24 頂點以提供完整預覽。平移後幾何同樣符合界限。換層要求確實變更。
- 只寫頂層且可確認為安全支援類型的 Model Space 圖元，來源和目標圖層均須存在且可用。以 layer record ID 寫入，保留 record 的實際名稱。拒絕 INSERT、Xref、proxy、自訂衍生類別、非平面與有持久 reactor、extension dictionary 或已知關聯依賴的目標，遇到無法確認的依賴回 `ENTITY_NOT_EDITABLE`。不改 current layer 或 UCS。
- 預覽以原生唯讀檢查產生 `preview_id`（隨機 32 位小寫 hex）、`expires_at_unix`（最長 5 分鐘）、`drawing_id,document_token,revision,dwg_sha256,operation,arguments,before,after`。新增的 before 為 null，after 為預期圖元與圖層。編輯包含同一 Handle 的前後幾何及圖層。折線預覽以原有頂點陣列及精確位移／換層值呈現，前後共用不變的寬度、bulge 等欄位，避免序列化重複資料。Python 在同一 MCP 行程保留有界的預覽回傳資料，apply 缺本機預覽時回 `PREVIEW_STALE`。Bridge 以暫存記錄持有已正規化請求、磁碟身份、Handle 與必要的圖元／圖層前態。新增操作的 after 包含 type 與正規化 arguments 的所有欄位，LINE 另含 length。三種預覽均回 `model_owner_handle`、`registry_generation`、`required_write_permission:true` 與 `valid:true`。Apply 在文件鎖內重新核對。預覽超過 frame 則明確拒絕，原生不落圖或建立核准。頂多保留 32 筆未到期預覽，滿載回 `PREVIEW_LIMIT_EXCEEDED`。
- P4 的 `before` 與 `after` 都包含 `handle,type,owner_handle,layer,layer_handle,points_wcs`。LINE 依序列起終點，圓及圓弧列圓心，折線列有序頂點。`before.properties` 是前後共用的不變量，含法向與厚度，圓及弧含半徑，弧另含起終角及掃角（OCS 弧度），折線含高程、閉合旗標與每頂點 `segments` 三元組（bulge、起寬、終寬）。MCP 將輸入 Handle 轉為大寫，票據必須使用預覽的正規化參數。平移用 WCS 位移核對全部座標，換層僅允許圖層名與圖層 Handle 改變。原生端持鎖重驗前態，交易內只寫開目標圖元，提交前核對幾何、不變量、身分及 Model 總數。
- 操作者於私人 `runtime/approvals/` 排他建立 `<preview_id>.json`（0600），欄位為 `preview_id,drawing_id,document_token,revision,dwg_sha256,operation,arguments,expires_at_unix`，期限最晚等於預覽期限。Python 與原生比較同一份預覽的正規化值。數字以有限 IEEE-754 值比對、零正規化、Handle 大寫、圖層用已解析的正式名稱。兩端分別以 `O_EXCL|O_NOFOLLOW` 建立 `<preview_id>.consumed`、`<preview_id>.native-attempt` 並寫入同一 Request ID，確認寫入與同步成功。Python 只為一次送件消耗，原生在最後前態檢查後及任何修改前 claim。標記失敗回拒絕，部分標記保留。兩端另外用相同 Request ID 建立 `<drawing_id>.pending` 與 `<drawing_id>.native-pending`，將待結案的寫入週期保留在磁碟。相同 ID 重送、過期、不同副本、幾何、revision、磁碟 SHA 或前態變更均禁止。有效票據最長 8192 bytes，核准資料不傳 DWG 路徑。
- 原生 DB 存取限定 AutoCAD 主執行緒與成立的 application context、active/current、quiescent；timer 在主執行緒本身不足以保證 context。P1 實機記錄 `isApplicationContext()`、`isQuiescent()` 與 modal、命令狀態。若需 context 切換則用已驗證的 `executeInApplicationContext`，以擁有生命週期的請求資料回到 listener；回呼前重驗 deadline、文件和狀態。禁止以取消使用者命令的 API 取得 context。讀取以 `kForRead`、RAII close。寫入採 `lockDocument(doc,AcAp::kWrite,nullptr,nullptr,false)`，鎖後重驗目標與 DBMOD、磁碟身份、SHA、token/revision、Handle/Owner/圖層及前態。磁碟預雜湊可放在純 I/O worker，任何 SDK 呼叫仍在主執行緒；P3 實測鎖內最終身份與 SHA 核對的耗時。 [ObjectARX 2027 文件管理](https://help.autodesk.com/cloudhelp/2027/ENU/OARX-RefGuide/files/OARX-RefGuide-__MEMBERTYPE_Methods_AcApDocManager.html) · [文件方法](https://help.autodesk.com/cloudhelp/2027/ENU/OARX-RefGuide/files/OARX-RefGuide-__MEMBERTYPE_Methods_AcApDocument.html)
- 使用該 DB 的 transaction manager，起始無其他交易與開啟物件。新增執行 `setDatabaseDefaults`、append Model BTR、`addNewlyCreatedDBRObject`；編輯只寫開已驗證的 id。提交前核對 Handle、Owner、圖層及幾何。任何可確認的中途失敗 abort，確認清理與解鎖，所有路徑檢查交易／開啟物件數回復且鎖釋放。append 後註冊失敗須有獨立清理和唯讀核對。commit、abort、unlock 或傳輸結局不明時回 `WRITE_RESULT_UNCONFIRMED`，停止該圖後續寫入，由操作者根據 markers、原生診斷與唯讀 before/after 解決。新增以預覽時該圖的 Handle 清單／離線基準與後續差異對帳，禁止用同幾何匹配當作唯一證明。無法判定時停止保存。核對完成才能以新的預覽與核准展開下一個操作，禁止自動重送。P3 原生端需在現有私人診斷保存可關聯的結局。已消耗的核准若沒有完整結局，視為待對帳，重啟 Bridge 或 MCP 也不解除該副本的寫入封鎖。操作者保留原 markers 與診斷。已確認保存的操作以保存／重開證據結案，無法確認時隔離該副本並改用新的核准副本。
- 成功回 `{drawing_id,document_token,revision,operation,handle,type,layer,saved:false}` 及 MCP 的來源與 Request ID。成功必須在提交、資源回復與解鎖確認後組回應，不能只仰賴 v1 RAII destructor 診斷。操作者比對原生讀回及診斷後手動 QSAVE，成功事件、關閉重開後同一 Handle 與幾何、DXF 完整性及未改動原圖的 SHA 是持久保存的全部證據。Bridge 沿用 `SaveObserver` 觀測，不代為保存。

### 主要拒絕碼

| 條件 | code |
|---|---|
| 輸入／幾何錯誤 | `INVALID_ARGUMENT`、`INVALID_GEOMETRY` |
| 無原生服務、能力不足或回應壞掉 | `NATIVE_UNAVAILABLE`、`NATIVE_METHOD_UNAVAILABLE`、`BAD_NATIVE_RESPONSE` |
| 未登錄、unsafe 檔案、active/current 不符或主執行緒 context 忙碌 | `DRAWING_NOT_APPROVED`、`UNSAFE_DRAWING_FILE`、`ACTIVE_DRAWING_MISMATCH`、`DRAWING_BUSY` |
| 前態或資源不符 | `PREVIEW_STALE`、`UNSAFE_DRAWING_STATE`、`ENTITY_NOT_EDITABLE`、`LAYER_NOT_USABLE` |
| 寫入 gate、缺票、不符或已用 | `WRITE_DISABLED`、`APPROVAL_REQUIRED`、`APPROVAL_MISMATCH`、`APPROVAL_CONSUMED` |
| 已確認無修改的交易失敗／寫入結局未能核對 | `TRANSACTION_FAILED`／`WRITE_RESULT_UNCONFIRMED` |

有效 Request ID 的原生失敗需保留該 ID。無法判斷是否已越過修改點時，一律回 `WRITE_RESULT_UNCONFIRMED`。Bridge 綁定文件身份、生成 revision 與執行核准的責任，Python 負責 MCP 參數、傳輸和核准前置。檔案檢查失敗與既有 v1 原生回應依各自協定表示。

### P5 部署與對帳

正式入口只允許設定範本中的七項工具，`preview_operation` 不改圖。寫入行程與唯讀服務隔離，新的 Preview 必須與操作者檢閱的文件、版本、參數、前後狀態及 SHA 相符。每個週期只派送一次。依 Request ID 連結 attempt、apply、鎖與資源計數。保存事件依相同 drawing_id、target_matches、單筆待結案修改與時間順序核對，並以保存後 SHA、重開與 DXF 作為獨立證據。保存事件本身沒有逐筆 Request ID，遇到歸屬不明時維持封鎖。只有完整結案且 Bridge、MCP 已停止才可歸檔該週期 pending，永久消耗記錄不刪除。
