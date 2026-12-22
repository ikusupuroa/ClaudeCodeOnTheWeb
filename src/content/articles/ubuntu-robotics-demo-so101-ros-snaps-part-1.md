---
title: 從原型到量產的機器人示範（上）：用 ROS snap 在乾淨的 Ubuntu 上跑起兩支 SO-101 機械手臂
pubDate: 2026-12-09
canonicalTitle: "Ubuntu for robotics demo part 1: installing and running a robot with ROS & snaps"
canonicalUrl: https://ubuntu.com/blog/ubuntu-for-robotics-demo-part-1-installing-and-running-a-robot-with-ros-snaps
canonicalAuthor: Florian Nebout
canonicalPubDate: 2026-12-07T09:00:00Z
sourceFeed: Ubuntu Blog
summary: Canonical 用兩支平價的 SO-101 機械手臂（領導者與跟隨者）示範遙控操作，說明如何從原型走到量產：把驅動與遙控做成各自獨立的 snap，用一行指令安裝，不用編譯、不用處理 rosdep。文中涵蓋嚴格隔離的硬體存取、設定與應用更新分離、依需求加裝遙控功能，以及用 RViz 2 與 PlotJuggler 的 snap 在筆電上診斷，不污染主機系統。
takeaway: 這篇的重點是「模組化」：把機器人拆成驅動、遙控等獨立的 snap，各自更新、各自回復，設定檔不會被更新蓋掉，診斷工具用完就移除。對想做出可以量產的機器人團隊，這是把原型和商品之間的落差補起來的一種做法。原文是教學的上集，沒有說明 CRA 合規怎麼做，也沒有說明需要哪個 Ubuntu 版本。
tags:
  - Robotics
  - Ubuntu
---

## ikusupuroa 觀點

### 1. 先懂幾個名詞

- **ROS**（Robot Operating System，機器人作業系統）：機器人軟體的開源框架。原文說它是 Ubuntu 的主要目標平台，使用者超過 130 萬人，版本發布和 Ubuntu LTS 同步。
- **SO-101 機械手臂**：平價的開源機械手臂。原文用兩支組成「領導者—跟隨者」（leader-follower）的遙控配置：操作員手動移動領導者，跟隨者即時照做。
- **遙控示範資料**：這種配置常用來蒐集真實世界的資料，讓機器人在看過幾次示範後，學會自己完成任務。
- **colcon 工作區、rosdep**：ROS 傳統的建置與相依套件管理工具。
- **snap**：把應用程式與相依套件一起打包的格式，有嚴格隔離與交易式更新。
- **嚴格隔離**（strict confinement）、**interface**（介面）：snap 預設在沙箱裡執行，只能存取你明確授權的硬體與系統資源。
- **OTA**（Over-The-Air）：透過網路遠端更新裝置。
- **Ubuntu Pro、CRA**：Ubuntu Pro 是 Canonical 的安全與支援訂閱；CRA（Cyber Resilience Act）是歐盟的網路韌性法案，本站〈[Quectel 加入 Canonical ODM 夥伴計畫](../quectel-canonical-odm-partner-iot/)〉談過。

### 2. 值得注意的地方：把機器人拆開

原文先講一個很常見的處境：實驗室裡的原型很令人興奮，但要把同一套軟體放到現場的上百台機器，才是多數團隊撞牆的地方。原型到商品之間，通常是自製的 golden image、手工建置的 colcon 工作區、衝突的系統相依性，以及脆弱的 bash 腳本；現場工程師要更新一個控制器節點，往往得重建半個工作區，或在不穩的工廠 Wi-Fi 上下載好幾 GB 的容器映像檔。

原文的做法是不把機器人當成單一的龐大工作區，而是拆成獨立的 snap，每個 snap 帶著自己的功能和精確的 ROS 2 相依套件，所以目標機器上不需要編譯原始碼，也不用處理 rosdep。這次示範的核心堆疊分成兩個：

- **so101-bringup**：在背景以受管理的服務執行兩支手臂的 ros2_control 低階硬體驅動。
- **so101-teleop**：把領導者手臂的關節狀態轉給跟隨者，讓跟隨者即時模仿操作員。

換句話說，要換成自主策略時，可以把遙控拿掉，底下的硬體驅動不用動。

### 3. 值得注意的地方：設定和程式分開

原文用一節說明每台機器人的差異：校準偏移、USB 裝置的編號（`/dev/ttyACM0` 和 `/dev/ttyACM1`）每台都可能不同。傳統做法是 SSH 進機器人直接改 `.yaml` 或 `.launch.py`，但一更新軟體，這些修改不是造成合併衝突，就是被新映像檔蓋掉。

snap 本身是唯讀的，所以更新軟體不會和本機設定衝突，每台機器人的設定在 OTA 更新與回復時都會保留。原文列了幾種管理設定的做法：讓特定 ROS 設定檔可在使用者資料中覆寫、用另一個設定內容 snap 打包、從中央伺服器拉取。像序列埠這種執行期參數，snap 也有內建的鍵值 API（`snap set`、`snap get`），可以從命令列或像 Landscape 這樣的機群管理工具呼叫。

### 4. 操作步驟（原文的做法）

這是原文的實際指令，本站沒有實測。前提是兩支手臂已經依 LeRobot 的 SO-101 指南組裝、校準，並用 USB 接上筆電或運算板；只需要一個乾淨的 Ubuntu，不用預先安裝 ROS。

先安裝驅動層。原文說它會註冊成 systemd 管理的背景服務，機器人重開機或斷電重啟後，驅動堆疊會自動回到已知的狀態：

```bash
sudo snap install so101-bringup
```

接著明確授權驅動 snap 存取序列埠：

```bash
sudo snap connect so101-bringup:raw-usb
```

Linux 會在開機時動態指派 `/dev/ttyACM*`，領導者與跟隨者可能在重開機後對調。原文建議先用 udev 規則把每支手臂的 USB 轉序列轉接器綁到固定的符號連結（例如 `/dev/ttyACM_leader` 與 `/dev/ttyACM_follower`），再設定 snap 並重啟：

```bash
sudo snap set so101-bringup leader-usb-port=/dev/ttyACM_leader
sudo snap set so101-bringup follower-usb-port=/dev/ttyACM_follower
sudo snap restart so101-bringup
```

不做 udev 綁定的話，原文說就改用 `/dev/ttyACM0` 和 `/dev/ttyACM1`。再把遙控功能獨立安裝：

```bash
sudo snap install so101-teleop
```

裝好之後，手動移動領導者手臂，跟隨者就會即時模仿。要修遙控邏輯的錯誤或回復壞掉的更新，`snap refresh` 與 `snap revert` 只作用在 so101-teleop，底下的 so101-bringup 不受影響。

### 5. 診斷工具：用完就移除

原文的觀察是：正式環境的機器人通常跑精簡、無畫面的 Ubuntu Server，不會裝 RViz 或 PlotJuggler。現場技術人員接上筆電診斷時，不該花半小時設定 APT 套件庫、安裝完整的 ROS 桌面版。因為 ROS 2 的開發者工具也有獨立的 snap，所以任何 Ubuntu 筆電都能直接變成診斷站：

```bash
sudo snap install rviz2
sudo snap install plotjuggler
```

- **RViz 2**：看機器人的即時模型（TF 樹與關節狀態），確認實體校準和數位孿生一致。
- **PlotJuggler**：訂閱 `/joint_states` 和 `/dynamic_joint_states`，即時比較領導者的目標軌跡與跟隨者的實際追蹤，在錄製訓練資料前先發現機械摩擦、控制延遲或伺服飽和。

暫時使用的話，用 `snap remove` 就能乾淨移除，主機系統不受影響。

本站〈[用 core26 打包 ROS 2 Lyrical 機器人應用](../ros-2-lyrical-snap-core26/)〉介紹過 snap 在機器人上的基礎，這篇是同一條路線的實作示範。

### 6. 還有哪些疑問

> **待確認**：原文只說需要「乾淨的 Ubuntu」，沒有說明示範用的是哪個 Ubuntu 版本，以及 snap 該選哪個 channel。ROS 發行版在第 2 集有線索：元件共用 `ros-jazzy-ros-base` 內容 snap。

> **待確認**：原文開頭說「Ubuntu Pro 加上 snap 生態系，可以處理長期支援、CRA 合規與遠端維運」，但這集沒有說明 CRA 合規具體要怎麼做，Ubuntu Pro 也沒有出現在操作步驟裡。

> **待確認**：原文沒有說明 udev 規則的寫法，也沒有說明 so101-bringup 與 so101-teleop 的完整設定選項。

原文預告的下集已經發布，本站導讀：〈[加一個保護停止功能，再用 Landscape 部署到測試機群](../ubuntu-robotics-demo-so101-ros-snaps-part-2/)〉。

## 原文精華導讀

### 重點

- Ubuntu 長期是機器人的基礎作業系統，是 ROS 的主要目標平台；ROS 有超過 130 萬獨立使用者，版本發布與 Ubuntu LTS 同步。
- 原文主張 Ubuntu 不只適合原型，也能支援量產與商品化：把 Ubuntu Pro（Canonical 的開源安全與支援訂閱）與 snap 生態系結合，可以處理長期支援、CRA 合規與遠端維運。
- 示範方式：用兩支平價 SO-101 機械手臂組成領導者—跟隨者遙控配置，這種配置常用於蒐集真實世界資料，讓手臂在看過幾次示範後學會自己完成任務。
- 上集安裝並執行兩支手臂所需的驅動與軟體，可裝在筆電或 Canonical 夥伴的認證硬體板上。原文附有 YouTube 完整示範影片。

### 為什麼打包對機器人公司很重要

| 傳統做法的問題 | snap 的做法 |
| --- | --- |
| 自製 golden image、手工建置的 colcon 工作區、衝突的系統相依性、脆弱的 bash 腳本 | 每個 snap 帶著特定功能與精確的 ROS 2 相依套件，目標機器上不需要編譯與 rosdep |
| 更新單一節點要重建半個工作區，或在不穩的 Wi-Fi 下載好幾 GB 的容器映像檔 | 獨立、交易式更新的模組，可個別 refresh 與 revert |
| 應用被授予 root 權限或以 `--privileged` 容器執行，才能存取序列匯流排或 USB 感測器 | 預設嚴格隔離，只存取明確用 interface 授權的硬體 |
| 在機器人上 SSH 直接改設定檔，更新時衝突或被蓋掉 | 應用程式唯讀、設定資料可變，更新與回復時設定保留 |

### 核心堆疊

- **so101-bringup**：以受管理的背景服務執行領導者與跟隨者手臂的 ros2_control 低階硬體驅動；由 systemd 管理，重開機或斷電重啟後自動回到已知狀態。
- **so101-teleop**：把領導者的關節狀態橋接到跟隨者，讓跟隨者即時模仿。

### 操作流程

1. 組裝並校準兩支 SO-101 手臂（原文建議依 LeRobot 的 SO-101 指南），用 USB 接到筆電或運算板，準備乾淨的 Ubuntu。
2. `sudo snap install so101-bringup` 安裝驅動。
3. `sudo snap connect so101-bringup:raw-usb` 授權序列埠；視 udev 設定也可以綁定特定序列埠 slot。
4. 用 udev 規則建立固定的符號連結後，以 `snap set` 設定 `leader-usb-port` 與 `follower-usb-port`，再 `snap restart`。
5. `sudo snap install so101-teleop` 加裝遙控。
6. 診斷時在筆電安裝 rviz2 與 plotjuggler 的 snap，用完以 `snap remove` 移除。

### 設定管理的選項

原文列出的做法：讓特定 ROS 設定檔可在使用者資料中覆寫、用獨立的設定內容 snap 打包、從中央伺服器拉取；執行期參數用 `snap set` 與 `snap get`，可由命令列或像 Landscape 的機群管理工具呼叫。

### 下一集

原文預告第二集會在不修改任何現有 bringup 或 teleop snap 的前提下擴充：從 edge channel 引入保護停止的安全層 `so101-safety`，在機器人上驗證，並示範如何用 Canonical Landscape 在 QA 機群上擴大部署、監控機群健康。

### 出處

- 原文：[Ubuntu for robotics demo part 1: installing and running a robot with ROS & snaps](https://ubuntu.com/blog/ubuntu-for-robotics-demo-part-1-installing-and-running-a-robot-with-ros-snaps)（Florian Nebout，Ubuntu Blog，2026 年 12 月 7 日）
- 原文提到的延伸閱讀：[YouTube 示範影片](https://www.youtube.com/watch?v=LjG_Bjsyfw4)、[LeRobot SO-101 指南](https://huggingface.co/docs/lerobot/en/so101)、[so101-bringup](https://snapcraft.io/so101-bringup)、[so101-teleop](https://snapcraft.io/so101-teleop)、[snap 嚴格隔離](https://snapcraft.io/docs/explanation/security/snap-confinement/)、[Landscape](https://ubuntu.com/landscape)
