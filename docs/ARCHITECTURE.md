# 架構

```mermaid
flowchart LR
    A["VS Code Codex Extension"] -->|"MCP stdio"| B["Python MCP"]
    B -->|"Unix Socket · JSON · Request ID"| C["ObjectARX Bridge"]
    C -->|"主執行緒 · 活動文件"| D["AutoCAD DWG"]
```

- `src/mcp/server.py` 定義 MCP 工具 Schema、固定 DXF 快照、核准檔驗證和消耗標記。快照及幾何驗證重用同目錄的 `readonly_dxf`。
- `src/mcp/socket_client.py` 提供正式入口和寫入前核對。`socket_transport.py` 處理 Socket 連線、Request ID 配對及原生讀取回應驗證。
- `src/objectarx` 保留 Xcode 專案、Autodesk SDK 設定與原生 Bridge。它在 AutoCAD 主執行緒核對實際 MDI 文件路徑，鎖定文件，在交易內新增 LINE，再記錄提交與解鎖狀態。
- `get_drawing_info` 支援原生即時或明示的固定 DXF 快照。`list_entities` 僅支援快照，列舉 LINE、INSERT 與 VIEWPORT。`draw_line` 要求啟動時明確啟用寫入並持有有效的單次核准。

正式部署固定目標是 `/Users/user/Documents/AutoCAD_MCP/runtime/Approved_Line.dwg`。Python 與原生端均驗證完整路徑。寫入前核對私人 runtime（0700）、獨立 DWG 和核准檔（0600）、SHA-256、期限、操作與幾何。Python 在派送前建立排他的消耗標記，原生端另建立排他的執行標記。

Socket 位於 `/private/tmp/autocad-mcp-<uid>/native.sock`，父目錄 0700、端點 0600，僅接受同 UID。每個請求與回應限 4 KiB。正常退出移除原生端建立的 Socket。Bridge 限制方法為 `get_drawing_info`、`draw_line`，Python 提供的快照列舉不經原生端。
