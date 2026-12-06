# 歲月同安 Yorisoi

面向高齡長輩關懷的一對一遠距通話應用。初始版本用於驗證 Flutter Android 開發、測試及 APK 自動建置環境。

## 初始版本

- 顯示「歲月同安 / Yorisoi」品牌。
- 可選擇「家人端」或「陪伴端」。
- 點選角色後顯示環境驗證提示。
- GitHub Actions 自動分析、測試並編譯 debug APK。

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
