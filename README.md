# 歲月同安 Yorisoi

面向高齡長輩關懷的一對一遠距通話應用。初始版本用於驗證 Flutter Android 開發、測試及 APK 自動建置環境。

## Android 配對測試版

- 顯示「歲月同安 / Yorisoi」品牌。
- 可選擇「家人端」或「陪伴端」。
- 每台裝置先向信箱伺服器註冊，兩台手機互掃 QR Code 後可互傳加密測試訊息。
- GitHub Actions 執行配對測試並編譯 debug APK。

本版包含手動收取測試訊息。視訊通話、待機推送及自動接聽尚待整合。

### 兩台 Android 裝置本機驗證

1. 依 [伺服器說明](server/README.md) 啟動本機信箱，保持預設的 `127.0.0.1:8080`。
2. 將兩台 Android 裝置接到同一台電腦，在各裝置啟用 USB 偵錯。用 `adb devices` 確認兩台裝置序號。
3. 對每台裝置執行 `adb -s <裝置序號> reverse tcp:8080 tcp:8080`。
4. 安裝同一份測試 APK。一端選家人端，另一端選陪伴端。兩端皆使用 `http://127.0.0.1:8080` 和本機設定憑證完成註冊。
5. 兩台手機各顯示配對碼、掃描對方並確認。任一端按「傳送測試訊息」，另一端在 90 秒內按「查看測試訊息」。

## Android APK

開啟 GitHub Repository 的 **Actions**，選擇最新的 **Build Android APK**，在執行結果下方下載 `yorisoi-debug-apk`。

這是未上架商店的環境驗證版本。Android 首次安裝時需要允許安裝未知來源應用。

## 預定架構

- Flutter Android
- WebRTC 音視訊
- FCM 來電喚醒
- 信令服務
- STUN/TURN
- 裝置金鑰與授權配對
