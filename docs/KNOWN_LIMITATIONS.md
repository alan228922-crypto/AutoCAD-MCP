# 已知限制

- MCP 寫入只支援一條固定 WCS LINE，從 `(0,0,0)` 到 `(100,0,0)`，Model Space、圖層 0、毫米單位、空白 Model Space。
- Bridge 只接受一條編入二進位的 DWG 完整路徑。該路徑必須對應獨立的私人副本。
- 核准依完整路徑、DWG SHA、精確參數及期限綁定。派送後即消耗。若結果不明，先唯讀確認圖紙狀態。
- 已部署的 v1 Bundle 提供原生圖紙資訊、Model Space 數量及單一 LINE 資訊，列舉須使用固定 DXF 快照。P1-A 另編譯 v2 Bundle，實作 Model Space 頂層摘要分頁，完整幾何與其他副本登錄留待 P2。
- 較早一次 QSAVE 的失敗根因未確認。歷史驗收涵蓋一次成功的端對端保存與重開，長期穩定性尚未驗證。
- 歷史 VIEWPORT 例外僅適用於指定固定雜湊。新的匯出仍採嚴格比較。
- 目前提供 Intel x86_64 部署 Bundle。新路徑的原生唯讀部署已依專案交接確認實機通過。新路徑寫入、QSAVE 與重開仍待重新驗收。

[v2.0 工程契約](ARCHITECTURE.md#v20-工程契約) 定義後續能力。P1-A 已完成離線測試與編譯，AutoCAD timer context、modal 行為、圖紙首次綁定、`seek()` 和 reactor 的真實事件順序待 P1-B 驗證。離線測試可證明游標在給定的文件世代或 revision 變化後失效，實際未保存修改及 undo/redo 的事件覆蓋仍待實測。v2 持久化與出圖完整性需通過 [P5 驗收](V2_PLAN.md#p5-完整性門檻)。
