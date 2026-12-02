# 0.18.3／build 63 播放實測

2026 年 12 月 2 日以 iPhone Duo 模擬器驗證播放、正式官網的劇集頁，以及斷網後從觀看紀錄續播。家中中繼的播放測試使用既有片庫實際提供的兩集影片。

## 上游查核

| 專案與版本 | 在 iPhone 版採用的做法或判斷 |
|---|---|
| [hongguoTV，kotlin-v0.16.28 的停滯測試](https://github.com/N3urda/hongguoTV/blob/4098874e8bd20037087a89f043e58a84d2d257ad/kotlin-tv/app/src/test/kotlin/com/hongguotv/nativeapp/PlaybackStallGuardTest.kt#L19-L48) | 依播放進展判定卡頓。iPhone 額外使用 AVPlayer 的連續緩衝範圍與目前倍速，區分短暫等待與需要換源的缺料。 |
| [hongguoTV 的選集驗收](https://github.com/N3urda/hongguoTV/blob/4098874e8bd20037087a89f043e58a84d2d257ad/kotlin-tv/app/src/androidTest/kotlin/com/hongguotv/nativeapp/Issue144DirectoryAcceptance.kt#L32-L75) | 上游核對當前集數、播放進度與解碼畫面。iPhone 測試也要求換集後能讀到向前的影格，另外核對官網集號與可見連結。 |
| [Open Apex Drama v1.7.1](https://github.com/Sxuan-Coder/open-apex-drama/releases/tag/v1.7.1)、[v1.7.2](https://github.com/Sxuan-Coder/open-apex-drama/releases/tag/v1.7.2) | 上游修過 iOS 發布與取源路線。此版保留使用者選擇的播放模式，並從打包完成的 IPA 讀回 21 個播放資源比對雜湊，其中 14 個 JS 另與版本庫清單核對。 |

原先四個參考專案中，另外三個的最新狀態也已核對。桌面播放器最近的主分支變更為更名與說明文件，jackotom 發行 8.5 後公告暫停更新，aston314 的最近提交則為 Android TV 發布清單。[桌面播放器提交](https://github.com/yangbin1322/hongguo-player/commit/ceca0fb748) · [jackotom 公告](https://github.com/jackotom/hongguo-drama/commit/9177ed785b) · [Android TV 發布紀錄](https://github.com/aston314/hongguo-tv-releases/releases/tag/v0.2.186)

## 官網與片庫的集數

- 《幸得重生不負青梅》官網回傳全劇 91 集。當天核對的 8 份正式頁面都有第 1、2、3 集的公開連結。實作新解析器時，其中 5 份因圖片屬性含空字元而提前停止。正規化該字元後，同一批 8 份均能列出正確連結。另以手機直連目錄與官網目錄分別重新取頁，再核對 Duo 畫面上的三個按鈕。官網集號有間隔時，按鈕依原始集號顯示。
- 同日下午以未登入的 Mac Chrome 逐集打開上述連結，三集各從 0 播到 3.01 秒，均有 360 × 640 的影片影格。另用 Mac 系統 WebKit 以 390 × 844 的行動版頁面實測，第 1 集點中央播放後播到 3.53 秒，共讀到 88 個影格，影片為 720 × 1280。[官網劇頁](https://hongguoduanju.com/detail?series_id=7642275752825605144)
- 第 20 集的正式手機取源未取得影片。當時家中片庫共 6 部，也沒有這部劇。另取片庫中確實存在的劇，由官網目錄模式向中繼查得同劇 33 集。若中繼回傳另一部劇、缺少集號或兩集共用集號，App 會退回錯誤並保留先前的畫面。

## 故障重現與播放驗收

| 測試 | 觀察結果 |
|---|---|
| 瞬時等待時仍有緩衝 | 舊邏輯可在等待 3 秒時啟動換源，接著在真正缺料時耗在換源冷卻期。新邏輯會在準備換源前重讀緩衝範圍，並依倍速換算剩餘可播時間。 |
| 手機直連播放器，受控 H.264 片源 | 2 倍速切斷傳輸 6 秒。恢復後在原緩衝末端以外取得 3 個向前的影格，兩集自動連播至片尾，各取樣 169 幀。 |
| 家中中繼，既有片庫 | 第 1 集進度 2.01 秒時切斷傳輸 6 秒，原本的連續緩衝到 4.62 秒。恢復傳輸後到 6.74 秒，已在舊緩衝以外取得 3 幀。下一集預載首次回 503，1.29 秒後重試。換集時採用預載片頭，0.20 秒出現首幀。第 1、2 集均自然播完，共取樣 935 與 934 幀。 |
| 斷網冷啟動 | 從觀看紀錄第 12 秒開啟第 1 集，於 12.22 秒解出本機影片影格。自動換到已下載的第 2 集後，於 0.21 秒解出影格。 |

家中中繼前一輪也播完兩集，但第一次預載未獲採用，選集後 1.95 秒才出現第 2 集首幀。該次未能確定原因，此版新增 Debug 診斷以保留每次預載與取消時的緩衝範圍。模擬器紀錄中的影格為主動取樣，幀數用於確認有解碼進展。

Swift 測試通過 795 項，中繼 Node 測試通過 45 項。測試使用的網路代理會要求未壓縮的中繼回應。IPA 封裝驗證另涵蓋資源遺漏、位元組損壞、重複、夾帶多餘檔案與清單失效。驗證失敗時會保留上一份已核對的 IPA。
