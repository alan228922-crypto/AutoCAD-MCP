# 已知限制

- MCP 寫入只支援一條固定 WCS LINE，從 `(0,0,0)` 到 `(100,0,0)`，Model Space、圖層 0、毫米單位、空白 Model Space。
- Bridge 只接受一條編入二進位的 DWG 完整路徑。該路徑必須對應獨立的私人副本。
- 核准依完整路徑、DWG SHA、精確參數及期限綁定。派送後即消耗。若結果不明，先唯讀確認圖紙狀態。
- `list_entities` 的完整列舉僅見於 DXF 快照；原生即時查詢提供圖紙資訊、Model Space 數量，以及單一 LINE 的資訊（若有）。
- 較早一次 QSAVE 的失敗根因未確認。歷史驗收涵蓋一次成功的端對端保存與重開，長期穩定性尚未驗證。
- 歷史 VIEWPORT 例外僅適用於指定固定雜湊。新的匯出仍採嚴格比較。
- 目前提供 Intel x86_64 部署 Bundle。新路徑的原生唯讀部署已依專案交接確認實機通過。新路徑寫入、QSAVE 與重開仍待重新驗收。

[v2.0 工程契約](ARCHITECTURE.md#v20-工程契約) 定義後續能力。現行 Bundle 仍使用固定路徑、4 KiB 換行 JSON、原生 metadata 與固定 LINE。live 列舉需 P1，Handle 詳情、圖層與核准副本需 P2，預覽與非空 Model Space 的安全寫入需 P3–P4。v2 持久化與出圖完整性需通過 [P5 驗收](V2_PLAN.md#p5-完整性門檻)。
