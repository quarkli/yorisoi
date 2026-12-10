# 我在 Yorisoi

面向高齡長輩關懷的一對一遠距通話應用。初始版本用於驗證 Flutter Android 開發、測試及 APK 自動建置環境。

## Android 即時來電測試版 0.3.0

- 顯示「我在 / Yorisoi」品牌。
- 陪伴首頁顯示國曆、農曆、節氣、約略月相、選定城市的氣溫與天氣，以及已配對家人留言。天氣資料由 [Open-Meteo](https://open-meteo.com/) 提供（[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)，天氣代碼轉成中文並將氣溫四捨五入）。
- 可選擇「家人端」或「陪伴端」。
- App 自動建立並保存裝置 ID，連接建置時設定的 WebSocket 轉送服務。
- 兩台手機互掃 QR Code 後，家人端可發起測試來電。陪伴端顯示倒數，5 秒後回覆，並可在倒數期間拒絕。
- GitHub Actions 執行配對與轉送測試並編譯 debug APK。

本版測試前景來電和自動回覆流程。影音和背景推送尚待整合。即時轉送服務只發送給在線的裝置，沒有離線信箱。

### 兩台 Android 裝置本機驗證

1. 使用 Node.js 24，在專案內執行 `cd relay`、`npm ci`、`npm start`。服務預設綁定 `127.0.0.1:8080`，不需要帳號或設定憑證。
2. 將兩台 Android 裝置接到同一台電腦，在各裝置啟用 USB 偵錯。用 `adb devices` 確認兩台裝置序號。
3. 對每台裝置執行 `adb -s <裝置序號> reverse tcp:8080 tcp:8080`。
4. 安裝同一份測試 APK。一端選家人端，另一端選陪伴端。等待兩端顯示「即時轉送已連線」。
5. 兩台各顯示配對碼、掃描對方並確認。兩端保持 App 在前景，家人端按「發起測試來電」。陪伴端應顯示倒數，滿 5 秒後家人端應看到已接受的回覆。
6. 再測一次，在陪伴端倒數時按「拒絕」。回到陪伴端首頁使轉送連線關閉，再從家人端測試離線狀態。

0.2.0 的配對資料不適用於本版，請重新互掃。預設 APK 使用 `ws://127.0.0.1:8080/live`。部署後可在建置時用 `--dart-define=YORISOI_RELAY_URL=wss://你的服務/live` 指定固定端點。GitHub 中原有的 `server/` 屬於 0.2.0 測試版，0.3.0 啟動的是 `relay/`。

## Android APK

### 透過網路連線

1. 從含有 `render.yaml` 的分支將即時轉送服務部署到 Render。服務的健康檢查是 `https://<服務網址>/health`，成功時回傳 `{"ok":true}`。
2. 到 GitHub Actions 的 **Build Android APK → Run workflow** 選擇該分支。在 `relay_url` 輸入 `wss://<服務網址>/live`。
3. 下載 `yorisoi-network-debug-apk` 並將其中的 APK 安裝到兩台裝置。各選角色後，App 會向建置時指定的線上服務註冊。等待「即時轉送已連線」再互掃 QR Code。

Render Free 可在閒置時休眠，首次連線可能需要等待服務啟動。此版支援 App 在前景時的測試來電。

### TURN 備援

即時轉送服務可代替 App 向 Cloudflare Realtime TURN 取得短效 ICE 憑證。在 Render 服務設定
`YORISOI_TURN_KEY_ID` 與 `YORISOI_TURN_SECRET` 後，已驗證的裝置會透過既有 WebSocket
取得限時 STUN/TURN 設定。WebRTC 仍會優先選擇可用的點對點路徑，只有 NAT 或防火牆阻擋
直連時才使用 TURN。兩個變數未設定或供應商暫時無法使用時，App 會退回 Cloudflare STUN，
永久 TURN 金鑰不會寫入 APK。

公開測試 APK 可從 [GitHub Releases](https://github.com/quarkli/yorisoi/releases) 下的 **Assets** 直接下載。手動執行 **Build Android APK** 時，勾選 **Publish the APK as a public GitHub pre-release** 才會發布。留空 `relay_url` 會發布 USB 測試版。

每次建置也會保留 GitHub Actions 產物，供已登入 GitHub 的使用者下載。

這是未上架商店的環境驗證版本。Android 首次安裝時需要允許安裝未知來源應用。

## 預定架構

- Flutter Android
- WebRTC 音視訊
- FCM 來電喚醒
- 信令服務
- STUN/TURN
- 裝置金鑰與授權配對
