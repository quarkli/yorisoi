# Yorisoi 訊息轉送服務

此服務透過指定裝置 ID 保存與投遞短期訊息，可選擇呼叫 FCM 及發放 Cloudflare TURN 短效憑證。服務沒有使用者帳號、裝置列表或配對資料。裝置間的身分驗證由 Android App 負責。

## 本機執行

需要 Node.js 24。SQLite 資料庫預設放在目前目錄。

```sh
cd server
npm ci
npm test
node -e "console.log(require('node:crypto').randomBytes(32).toString('base64url'))"
```

把輸出的隨機值填入私有的 `.env`，變數名為 `YORISOI_SETUP_TOKEN`。執行 `npm start`，用 `curl http://127.0.0.1:8080/health` 檢查服務。對外部署時，使用 HTTPS 反向代理、持久化資料目錄和受限的請求速率。GitHub Pages 可從 `main` 的 `/docs` 發布靜態入口。

可選設定：

- `YORISOI_DATABASE`、`YORISOI_HOST`、`YORISOI_PORT` 調整儲存位置和監聽地址。
- `YORISOI_FIREBASE_PROJECT` 啟用 FCM。透過 Application Default Credentials 提供服務執行環境的身分。Android 端須使用同一 Firebase 專案。
- `YORISOI_TURN_KEY_ID`、`YORISOI_TURN_SECRET` 啟用 Cloudflare TURN。App 預設可使用 `stun:stun.cloudflare.com:3478`，TURN 憑證由下方 API 發放。Firebase 和 TURN 的服務憑證需保存在部署環境。

## HTTP 介面

請求帶 `Authorization: Bearer <token>`。裝置 ID 和憑證均使用隨機值。設定者先建立兩個信箱，各端保存自己的收件憑證，配對時才和對方交換投遞憑證。

| 請求 | 憑證 | 內容 |
|---|---|---|
| `POST /v1/devices` | 設定憑證 | 取得 `deviceId`、`receiveToken`、`sendToken` |
| `PUT /v1/devices/:id/push` | 收件憑證 | `{token}`，設為 `null` 可停用推送 |
| `POST /v1/devices/:id/messages` | 投遞憑證 | `{id,envelope,expiresAt,notify}` |
| `GET /v1/devices/:id/messages` | 收件憑證 | 取得最多 64 則未確認且未過期的訊息 |
| `DELETE /v1/devices/:id/messages/:messageId` | 收件憑證 | 確認已取件，訊息 ID 保留至到期以防重送 |
| `POST /v1/devices/:id/turn` | 收件憑證 | 取得限時的 `iceServers`，需已設定 TURN |

`expiresAt` 為 Unix 毫秒，最長可設為兩分鐘。建議來電使用 30 秒。用 16 個隨機 bytes 的 Base64URL 建立訊息 ID。`envelope` 是由 App 封裝的 Base64URL 內容。FCM 僅送事件類型與訊息 ID。`wakeAccepted` 只反映 FCM 接受發送請求，來電狀態需由對端回報。

## Android 整合規格

設定者在兩台裝置上掃描配對 QR，交換裝置 ID、公鑰和投遞憑證。收件憑證和私鑰留在自己的裝置。雙方保存配對後，只接受已配對的身分簽署的訊息。簽章涵蓋來源、目標、訊息 ID、通話 ID、到期時間及 SDP／ICE 等內容，並驗證 WebRTC 的 SDP 憑證指紋。信箱服務目前把封套當作資料傳遞，App 需實作封套簽署、驗證與加密。

陪伴端收到事件後讀取訊息，檢查簽章、角色、時效和防重播狀態，才顯示叫號畫面並播放提示音。畫面實際可見後倒數五秒。倒數結束前再次同步取消狀態，連線失敗時停止自動接聽。開啟影音後可選擇直連或 TURN；透過 Wi-Fi／行動網路測試，另設定 ICE relay-only 驗證中繼。

目前 Node 測試以替代服務驗證 FCM 和 TURN 呼叫行為。QR、WebRTC、Android 鎖屏來電和真實供應商尚待整合。
