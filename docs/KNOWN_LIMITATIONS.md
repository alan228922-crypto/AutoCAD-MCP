# 已知限制

- v1 相容寫入只支援一條固定 WCS LINE，從 `(0,0,0)` 到 `(100,0,0)`，Model Space、圖層 0、毫米單位、空白 Model Space。
- v1 寫入權限仍只綁定固定私人 DWG 路徑。P2-B 登錄副本只提供唯讀查詢，必須在 Bridge 載入並完成登錄後手動開啟。
- 核准依完整路徑、DWG SHA、精確參數及期限綁定。派送後即消耗。若結果不明，先唯讀確認圖紙狀態。
- 已部署的 v1 Bundle 提供原生圖紙資訊、Model Space 數量及單一 LINE 資訊，列舉須使用固定 DXF 快照。P1 候選 Bundle 已實機驗證 Model Space 頂層摘要分頁。P2-B 已實機核對五種幾何、圖層旗標及跨副本 Handle 隔離。Xref-dependent=true 目前只在離線測試中涵蓋。
- 較早一次 QSAVE 的失敗根因未確認。歷史驗收涵蓋一次成功的端對端保存與重開，長期穩定性尚未驗證。
- 歷史 VIEWPORT 例外僅適用於指定固定雜湊。新的匯出仍採嚴格比較。
- 目前提供 Intel x86_64 部署 Bundle。新路徑的原生唯讀部署已依專案交接確認實機通過。新路徑寫入、QSAVE 與重開仍待重新驗收。

[v2.0 工程契約](ARCHITECTURE.md#v20-工程契約) 定義後續能力。v2 持久化與出圖完整性需通過 [P5 驗收](V2_PLAN.md#p5-完整性門檻)。

P1-B 實測原生閒置讀取、Busy 拒絕與 revision 失效。開檔模態曾在 Python 端 5 秒逾時，P2-B 的 Save As 模態同樣可能在約 5 秒後逾時。一次 AX 點選圖紙頁籤後也觀測到逾時，正常恢復焦點後可再讀取。AutoCAD 文件切換快捷鍵已成功完成實測。P1-B 亦觀測到 AutoCAD 未計畫保存受控副本，最終已還原空白 runtime。 [P1-B 實機驗收](ACCEPTANCE.md#p1-b-實機驗收)


P3-B 支援 LINE、無弧零寬 LWPOLYLINE（最多 24 點）與 CIRCLE 的 WCS XY 平面新增。Case A 紙空間 VIEWPORT 2E 的嚴格比對維持 FAIL，列入 P5。回覆 `saved:false` 表示交易已提交至記憶體，持久性須由人工 QSAVE、保存事件、重開與獨立 DXF 核對。遭遇逾時、結果不明或部分核准標記時應保留證據，該副本維持封鎖。 [P3-A 驗收](ACCEPTANCE.md#p3-a-line-寫入驗收)
