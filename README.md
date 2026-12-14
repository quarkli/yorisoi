# 我在 Yorisoi

面向高齡長輩關懷的一對一遠距通話應用。長輩使用「陪伴端」平板，家人使用「家人端」手機。

## 目前狀態（0.8.96 測試版）

- 開發與發布分支：`voice-family-help`。公開測試 APK 在 [GitHub Releases](https://github.com/quarkli/yorisoi/releases) 的 prerelease。
- 已有功能：QR 配對與主管家人、視訊通話與陪伴端自動接聽、遠端協助（WebRTC／WSS）、照護桌面、家人留言、投影片與拼圖、語音助理（天氣、網路查詢、公開電話、提醒、備忘、家人訊息與 SOS；可參考陪伴端個人資料（基本資料、配偶、家人聯絡方式、興趣、飲食、健康與用藥備註），找附近的地點時預設以住址的路段為中心查詢，回答中的電話、地址、人名、地名與店家會同步顯示在對話窗）、陪伴端使用統計（家人端點狀態卡片查看日／週／月／年的應用與通話次數和時長，保留一年；需開啟「分享裝置使用狀態」）、App 自動更新與診斷。
- 架構：Flutter（`lib/`）＋ Android 原生程式（`android_call/`，建置時注入）＋ Node.js relay（`relay/`，部署在 Render）。`server/` 是 0.2.0 的離線信箱原型，已不再使用，保留作參考。
- 驗收：發布前跑 `flutter test`、`relay` 的 `npm test`，再依 [docs/release-checklist.md](docs/release-checklist.md) 做兩台實機測試。

### 本機開發

- Flutter 3.50.3（與 CI 相同）：`flutter pub get`、`flutter analyze`、`flutter test`。
- Relay：Node.js 24，`cd relay && npm ci --ignore-scripts && npm test && npm start`，預設綁定 `127.0.0.1:8080`。
- 兩台 Android 裝置用 USB 測試時，各執行 `adb -s <序號> reverse tcp:8080 tcp:8080`。未指定 `YORISOI_RELAY_URL` 的 APK 連 `ws://127.0.0.1:8080/live`。

### Relay 環境變數

- `YORISOI_TURN_KEY_ID`、`YORISOI_TURN_SECRET`：Cloudflare TURN，需成對設定。
- `YORISOI_OPENAI_API_KEY`、`YORISOI_VOICE_DEVICE_IDS`：語音助理與允許的陪伴端裝置 ID（逗號分隔）。金鑰需要 Realtime 與 Responses（網路查詢）權限，否則查詢會得到 401。
- `YORISOI_REALTIME_MODEL`：覆寫語音模型（選填）。`YORISOI_SEARCH_MODELS`：覆寫網路查詢模型，逗號分隔，依序嘗試（選填）。
- `YORISOI_HOST`、`YORISOI_PORT`／`PORT`、`YORISOI_SESSION_TIMING=0`（關閉分段計時）。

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

勾選 **release_verification** 時，會另外建置 release 模式 APK，用專案金鑰簽署，只保留在 Actions 產物（`yorisoi-release-verification-apk`），不會公開發布，也不會被自動更新挑中。用來驗證 release 建置能否覆蓋安裝、正常運作。建議單獨執行，不要和公開發布同時勾選。

這是未上架商店的環境驗證版本。Android 首次安裝時需要允許安裝未知來源應用。

## 預定架構

- Flutter Android
- WebRTC 音視訊
- FCM 來電喚醒
- 信令服務
- STUN/TURN
- 裝置金鑰與授權配對
