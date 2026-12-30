# Rivals Aimbot（開源免費）

Roblox Rivals 私人伺服器用 Lua 腳本，CC BY-NC-ND 4.0 授權（可分享、不可改編、不可販售）。

## 一鍵載入
```lua
loadstring(game:HttpGet("https://syjhs11450035.github.io/rivals-aimbot/aimbot.lua"))()
```

## 使用說明
- **Q** 自動射擊開關（按住 E 瞄準才射，開鏡 0.5 秒後才射）
- **E** 按住瞄準，放開停
- **Z** 透視：敵人紅黃綠、隊友藍色發光，頭上只顯示血量+武器
- **F** 快速近戰：卡塔納/刀/鐮刀/斧/拳歸納一類，自動拿出來揮，再按切回原武器
- **X** 畫線，紫色準心 = 原本瞄的地方
- **V** Fly（WASD、Space 上、Ctrl 下）
- **B** 穿牆
- **U** 遠模型藏/載入（預設開）
- **P** 設定面板（預瞄步數、地圖距離、目前武器）
- **N** 緊急隱藏全部，再按恢復
- **.** 重置全部

## 顏色
紅 = 他看得見你／黃 = 移動約 20 步看得見你／綠 = 看不見／藍 = 隊友

規格與實現見 `功能與實現.md`。

## 問題回報
有問題可在 GitHub 倉庫提出 Issue：https://github.com/syjhs11450035/rivals-aimbot/issues
