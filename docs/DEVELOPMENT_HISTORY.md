# 開發里程碑

1. 以固定 ASCII DXF 建立解析器與唯讀 MCP，並在 VS Code Codex Extension 驗證真實快照查詢。
2. Phase 6 以 AutoCAD 原生操作在指定 DWG 副本新增 LINE、保存、重開和匯出 DXF，取得獨立的視圖狀態驗收例外。
3. Python／JXA 路線因 AutoCAD 命令列與焦點控制不可靠而停止。後續採用 Python MCP、Unix Socket 與最小 ObjectARX 外掛。
4. AutoCAD for Mac 2027、Xcode 16.3、ObjectARX 2027 SDK 的 x86_64 Bridge 通過真實原生即時讀取驗收。
5. 最早一次 ObjectARX LINE 寫入成功，QSAVE 失敗，根因仍未確認。其後相同來源的獨立 Control 經原生 LINE 與 QSAVE 成功。
6. Experimental 透過真正的 Codex MCP 新增 LINE、保存、重開。DXF 比對保留嚴格 FAIL，最終依本次固定輸出專屬的 VIEWPORT 例外結案。
7. 工作樹整理後，原始實機證據與既有驗收 Bundle 由 `~/Documents/AutoCAD_MCP_Audit` 保管。部署 Bundle 以新工作樹的固定路徑建置。

ObjectARX 的 Unix stream、換行 JSON 與原生查詢做法部分源自 `chronista-club/autocad-mcp` commit `ffe46b136cfadbc61c94baacc43e6782631c5b64`。MIT 授權見 [LICENSE-upstream](../src/objectarx/LICENSE-upstream)。
