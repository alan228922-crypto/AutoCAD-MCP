# AutoCAD MCP

**v2.0 Experimental** · Intel macOS · AutoCAD for Mac 2027 · Python 3.13

在 VS Code Codex Extension 透過本機 Python MCP、私人 Unix Socket 與 ObjectARX 操作已登錄的獨立 DWG 副本。

- 預設唯讀。查圖紙、分頁列舉 Model Space、依 Handle 讀取 LINE、LWPOLYLINE、CIRCLE、ARC、INSERT 詳情及查詢圖層。
- 隔離寫入可新增直線、無弧零寬折線與圓，或對合格的直線、折線、圓及圓弧平移與換層。每次先預覽、獨立核准一次，提交後人工 QSAVE，關閉重開核對。
- 不接受任意路徑，不修改來源圖，不自動保存。回應不明時保留標記，禁止重送。v1 固定 LINE 的紙空間差異仍為 FAIL。

P5 非空圖五輪均通過原生讀回、人工保存、重開與嚴格 DXF 比對。詳見 [整合驗收](docs/ACCEPTANCE.md#p5-整合驗收) 和 [預發布說明](docs/V2_PLAN.md#p5-發布準備)。

從 [操作指南](docs/OPERATIONS.md) 開始。其餘紀錄見 [架構](docs/ARCHITECTURE.md)、[開發里程碑](docs/DEVELOPMENT_HISTORY.md)、[驗收](docs/ACCEPTANCE.md) 與 [限制](docs/KNOWN_LIMITATIONS.md)。

[v2.0 工程契約](docs/ARCHITECTURE.md#v20-工程契約) 與 [六階段實作計畫](docs/V2_PLAN.md) 記錄 P0-A 規格、十二個 Prompt 和驗收門檻。
