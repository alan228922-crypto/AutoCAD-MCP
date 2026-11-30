# AutoCAD MCP

目前版本為 **Experimental MVP**。

原生橋接讓 VS Code Codex Extension 讀取 AutoCAD for Mac 2027 的核准圖紙，並以一次性核准新增一條固定幾何的 LINE。

- **歷史功能驗收** `PASS_WITH_DOCUMENTED_VIEW_STATE_EXCEPTION`。一次原生寫入、QSAVE 與重開均已實機確認。
- **正式路徑部署** `CLEAN_WITH_DEPLOYMENT_CHECK_PENDING`。目前的 Bundle 對應此工作樹，AutoCAD 載入和 Codex Extension 實機連線待核對。

從 [操作指南](docs/OPERATIONS.md) 開始。其餘紀錄見 [架構](docs/ARCHITECTURE.md)、[開發里程碑](docs/DEVELOPMENT_HISTORY.md)、[驗收](docs/ACCEPTANCE.md) 與 [限制](docs/KNOWN_LIMITATIONS.md)。
