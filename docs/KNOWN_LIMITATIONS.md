# 已知限制

- MCP 寫入只支援一條固定 WCS LINE，從 `(0,0,0)` 到 `(100,0,0)`，Model Space、圖層 0、毫米單位、空白 Model Space。
- Bridge 只接受一條編入二進位的 DWG 完整路徑。該路徑必須對應獨立的私人副本。
- 核准依完整路徑、DWG SHA、精確參數及期限綁定。派送後即消耗。若結果不明，先唯讀確認圖紙狀態。
- 已部署的 v1 Bundle 提供原生圖紙資訊、Model Space 數量及單一 LINE 資訊，列舉須使用固定 DXF 快照。P1 候選 Bundle 已實機驗證 Model Space 頂層摘要分頁。P2-A 候選 Bundle 新增依 Handle 查詢五種圖元的幾何及圖層清單，ObjectARX 實機幾何、不同文件 Handle 隔離及圖層狀態仍待驗。
- 較早一次 QSAVE 的失敗根因未確認。歷史驗收涵蓋一次成功的端對端保存與重開，長期穩定性尚未驗證。
- 歷史 VIEWPORT 例外僅適用於指定固定雜湊。新的匯出仍採嚴格比較。
- 目前提供 Intel x86_64 部署 Bundle。新路徑的原生唯讀部署已依專案交接確認實機通過。新路徑寫入、QSAVE 與重開仍待重新驗收。

[v2.0 工程契約](ARCHITECTURE.md#v20-工程契約) 定義後續能力。v2 持久化與出圖完整性需通過 [P5 驗收](V2_PLAN.md#p5-完整性門檻)。

P1-B 實測原生閒置讀取、Busy 拒絕與 revision 失效。開檔模態曾在 Python 端 5 秒逾時，P2-A 沿用原生 context 檢查，兩個新工具的模態行為尚未實測。P1-B 亦觀測到 AutoCAD 未計畫保存受控副本，最終已還原空白 runtime。 [P1-B 實機驗收](ACCEPTANCE.md#p1-b-實機驗收)
